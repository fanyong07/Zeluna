import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../core/local_store.dart';
import 'download_locations.dart';
import 'media_download_result.dart';
import 'media_download_storage_io.dart';
import 'media_download_task.dart';

part 'download_move_io.dart';

const _folder = 'Zeluna Downloads';
const _marker = '.zeluna-downloads';
const _unavailable = DownloadLocationError('下载目录不可用，请检查磁盘和文件夹权限');
String _key(String path) => downloadStorageKey(path);
bool _same(String a, String b) {
  String exact(String path) {
    // Older directory providers can already include a trailing separator.
    // Compare whole paths (including the drive/authority), never the
    // coarser ownership key that groups an entire HLS package together.
    final uri = File(path).absolute.uri.normalizePath();
    final normalized = uri
        .replace(
          pathSegments: uri.pathSegments.where((part) => part.isNotEmpty),
        )
        .toString();
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  return exact(a) == exact(b);
}

String _name(FileSystemEntity entity) =>
    entity.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty);

class IoDownloadLocations implements DownloadLocations {
  IoDownloadLocations(this._default, this._space);
  final Future<Directory> Function() _default;
  final DownloadAvailableBytesProvider _space;
  EnumerableStore? _storage;

  @override
  void attach(EnumerableStore storage) => _storage = storage;

  Map get _settings {
    final saved = _storage?.get(downloadLocationsKey);
    return saved is Map ? saved : const {};
  }

  // A marker ties a previously selected volume to this device. A reused
  // drive letter must not turn someone else's files into cleanup candidates.
  Map<String, String> get _roots {
    final raw = _settings['roots'];
    if (raw is! Map) return {};
    return {
      for (final entry in raw.entries)
        if (entry.key is String &&
            entry.value is String &&
            _validCustom(entry.key as String))
          entry.key as String: entry.value as String,
    };
  }

  bool _validCustom(String path) {
    if (path.isEmpty ||
        !Directory(path).isAbsolute ||
        path
            .split(RegExp(r'[/\\]'))
            .any((part) => part == '..' || part == '.')) {
      return false;
    }
    if (Platform.isWindows && !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path)) {
      return false;
    }
    return path.endsWith('${Platform.pathSeparator}$_folder');
  }

  String _selected(Directory original) {
    final path = _settings['path'];
    return path is String && _roots.containsKey(path) ? path : original.path;
  }

  Future<List<String>> _androidParents() async {
    if (!Platform.isAndroid) return const [];
    try {
      final directories = await getExternalStorageDirectories(
        type: StorageDirectory.downloads,
      );
      return [
        for (final directory in directories ?? <Directory>[]) directory.path,
      ];
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<DownloadLocation> current() async {
    final original = await _default();
    return DownloadLocation(
      path: _selected(original),
      defaultPath: original.path,
      canBrowse: Platform.isWindows || Platform.isLinux || Platform.isMacOS,
      canReveal: Platform.isWindows,
      storageParents: await _androidParents(),
    );
  }

  Future<Directory> _checkedRoot(String path, String marker) async {
    final root = Directory(path);
    final file = File.fromUri(root.uri.resolve(_marker));
    if (!await root.exists() ||
        !_same(await root.resolveSymbolicLinks(), path) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() != marker.length ||
        await file.readAsString() != marker) {
      throw const FileSystemException('下载磁盘已离线或目录已更改');
    }
    return root;
  }

  Future<Directory?> _owner(String path) async {
    final original = await _default();
    for (final entry in _roots.entries) {
      if (_key(path).startsWith('${_key(entry.key)}/')) {
        return _checkedRoot(entry.key, entry.value);
      }
    }
    if (await managedDownloadFile(original, path) != null) return original;
    return null;
  }

  Future<File?> managed(String path) async {
    final root = await _owner(path);
    if (root == null) return null;
    final file = await managedDownloadFile(root, path);
    if (file == null || _name(file) == _marker) return null;
    return file;
  }

  Future<Directory> forTransfer(String? temporary, String? target) async {
    for (final path in [temporary, target]) {
      if (path == null) continue;
      final root = await _owner(path);
      if (root != null && await managedDownloadFile(root, path) != null) {
        return root;
      }
    }
    final original = await _default();
    final path = _selected(original);
    return _same(original.path, path)
        ? original
        : _checkedRoot(path, _roots[path]!);
  }

  Future<List<MediaDownloadStorageEntry>> entries() async {
    final entries = [...await downloadStorageEntries(await _default())];
    for (final entry in _roots.entries) {
      try {
        final root = await _checkedRoot(entry.key, entry.value);
        for (final item in await downloadStorageEntries(root)) {
          if (_name(File(item.path)) != _marker) entries.add(item);
        }
      } on FileSystemException {
        // A disconnected drive should not hide the other locations.
      }
    }
    return entries;
  }

  @override
  Future<String> target(String? parent) async {
    final original = await _default();
    if (parent == null) return original.path;
    if (parent.isEmpty ||
        !Directory(parent).isAbsolute ||
        Platform.isWindows && !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(parent)) {
      throw const DownloadLocationError('请选择本机磁盘上的文件夹');
    }
    if (Platform.isAndroid && !(await _androidParents()).contains(parent)) {
      throw const DownloadLocationError('请选择应用可用的存储空间');
    }
    final selected = Directory(await Directory(parent).resolveSymbolicLinks());
    if (!await selected.exists()) throw _unavailable;
    if (_same(selected.path, original.path)) return original.path;
    final path = _validCustom(selected.path)
        ? selected.path
        : Directory.fromUri(selected.uri.resolve('$_folder/')).path;
    // Directory.fromUri may preserve a trailing separator.
    final target = path.replaceFirst(RegExp(r'[\\/]+$'), '');
    if (!_validCustom(target)) throw _unavailable;
    for (final known in [original.path, ..._roots.keys]) {
      if (_same(known, target)) return known;
      if (downloadStorageOverlaps(target, [_key(known)])) {
        throw const DownloadLocationError('新旧下载目录不能互相包含，请换一个位置');
      }
    }
    return target;
  }

  @override
  Future<void> reveal(String path) async {
    if (!Platform.isWindows) throw _unavailable;
    final original = await _default();
    final String folder;
    if (_same(path, original.path)) {
      folder = (await original.create(recursive: true)).path;
    } else if (_roots[path] case final marker?) {
      folder = (await _checkedRoot(path, marker)).path;
    } else {
      final file = await managed(path);
      if (file == null ||
          await FileSystemEntity.type(file.path) ==
              FileSystemEntityType.notFound) {
        throw const DownloadLocationError('文件已移动或不存在');
      }
      folder = file.parent.path;
    }
    final system = Platform.environment['SystemRoot'];
    if (system == null || !Directory(system).isAbsolute) throw _unavailable;
    final explorer = File.fromUri(
      Directory(system).uri.resolve('explorer.exe'),
    );
    if (!await explorer.exists() || !await Directory(folder).exists()) {
      throw _unavailable;
    }
    await Process.start(explorer.path, [
      folder,
    ], mode: ProcessStartMode.detached);
  }

  @override
  Future<PreparedDownloads> prepare(
    String path,
    List<MediaDownloadTask> tasks, {
    required void Function(int done, int total) onProgress,
  }) async {
    final original = await _default();
    final roots = _roots;
    final destination = Directory(path);
    final move = _DownloadMove(destination, onProgress);
    try {
      if (_same(path, original.path)) {
        await destination.create(recursive: true);
      } else if (roots[path] case final marker?) {
        await _checkedRoot(path, marker);
      } else {
        if (!_validCustom(path) ||
            !await destination.parent.exists() ||
            !_same(path, await target(destination.parent.path))) {
          throw _unavailable;
        }
        roots[path] = await move.claim();
      }
      await move.checkWritable();
      await move.copyAll(this, tasks);
      return PreparedDownloads(
        settings: {
          'path': _same(path, original.path) ? null : path,
          'roots': roots,
        },
        paths: move.paths,
        rollback: move.rollback,
        retire: move.retire,
      );
    } catch (error) {
      await move.rollback();
      if (error is DownloadLocationError) rethrow;
      if (error is InsufficientDownloadSpace) {
        throw DownloadLocationError(
          '空间不足，请至少留出 ${downloadSizeLabel(error.requiredBytes)}',
        );
      }
      throw const DownloadLocationError('保存失败，请检查磁盘空间、文件是否存在和目录权限。原下载未更改。');
    }
  }
}

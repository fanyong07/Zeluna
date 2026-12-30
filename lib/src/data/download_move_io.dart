part of 'download_locations_io.dart';

/// No download record or source is modified until every copy has passed
/// verification. Publish by renaming within the destination volume only.
class _DownloadMove {
  _DownloadMove(this.root, this.progress);

  final Directory root;
  final void Function(int, int) progress;
  final paths = <String, String>{};
  final _items = <String, _MoveItem>{};
  final _published = <_MoveItem>[];
  File? _newMarker;
  Directory? _staging;

  Future<String> claim() async {
    if (await FileSystemEntity.type(root.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      await root.create();
    }
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !_same(await root.resolveSymbolicLinks(), root.path) ||
        !await root.list().isEmpty) {
      throw const DownloadLocationError('同名文件夹已有其他内容，请选择另一个目录');
    }
    final random = Random.secure();
    final marker = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final file = File.fromUri(root.uri.resolve(_marker));
    await file.create(exclusive: true);
    _newMarker = file;
    await file.writeAsString(marker, flush: true);
    return marker;
  }

  Future<void> checkWritable() async {
    _staging = await root.createTemp('.zeluna-move-');
  }

  Future<void> copyAll(
    IoDownloadLocations locations,
    List<MediaDownloadTask> tasks,
  ) async {
    final targets = <String>{};
    var required = 0;
    for (final task in tasks) {
      final path = task.localPath!;
      final known = await locations.managed(path);
      final owner = await locations._owner(path);
      if (known == null ||
          owner == null ||
          !_same(known.path, path) ||
          !_same(
            File(downloadStoragePath(known.path)).parent.path,
            owner.path,
          ) ||
          !_same(File(downloadStoragePath(path)).parent.path, owner.path) ||
          await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file) {
        throw const DownloadLocationError('原下载不在可用的下载目录内，请先检查文件');
      }
      final source = downloadStoragePath(known.path);
      final name = _name(File(source));
      final target = File.fromUri(root.uri.resolveComponent(name)).path;
      final package = known.path != source;
      if (!package &&
          !RegExp(
            r'\.(mp4|webm|mkv|mov|m4v|flv)$',
            caseSensitive: false,
          ).hasMatch(name)) {
        throw const DownloadLocationError('发现不受支持的下载文件，已保留原目录');
      }
      if (!_items.containsKey(path)) {
        if (!targets.add(_key(target)) ||
            await FileSystemEntity.type(target, followLinks: false) !=
                FileSystemEntityType.notFound) {
          throw const DownloadLocationError('新目录中有同名下载，未覆盖任何文件。请换一个位置。');
        }
        final staged = File.fromUri(_staging!.uri.resolveComponent(name)).path;
        final item = _MoveItem(source, staged, target, package);
        final bytes = await item.inspect();
        if (bytes <= 0 || task.totalBytes > 0 && bytes != task.totalBytes) {
          throw const DownloadLocationError('原下载不完整，已保留原目录');
        }
        required += bytes;
        _items[path] = item;
      }
      paths[task.id] = package
          ? File.fromUri(Directory(target).uri.resolve('index.m3u8')).path
          : target;
    }
    await ensureDownloadCapacity(
      directory: root,
      requiredBytes: required,
      availableBytesProvider: locations._space,
    );
    var done = 0;
    progress(0, required);
    for (final item in _items.values) {
      await item.copy((bytes) {
        done += bytes;
        progress(done, required);
      });
    }
    for (final item in _items.values) {
      if (await FileSystemEntity.type(item.target, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const DownloadLocationError('新目录的文件已变化，已停止迁移');
      }
      if (item.package) {
        await Directory(item.staged).rename(item.target);
      } else {
        await File(item.staged).rename(item.target);
      }
      _published.add(item);
      await item.checkDestination();
    }
    await _staging!.delete();
    _staging = null;
  }

  Future<bool> retire(String path) async {
    final item = _items[path];
    if (item == null) return false;
    try {
      await item.removeVerified(item.source, original: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> rollback() async {
    for (final item in _published) {
      try {
        await item.removeVerified(item.target, original: false);
      } catch (_) {}
    }
    try {
      await _staging?.delete(recursive: true);
    } catch (_) {}
    try {
      await _newMarker?.delete();
    } catch (_) {}
  }
}

extension on Uri {
  Uri resolveComponent(String name) => resolve(Uri.encodeComponent(name));
}

typedef _Stamp = ({int size, DateTime modified});

class _MoveItem {
  _MoveItem(this.source, this.staged, this.target, this.package);
  final String source;
  final String staged;
  final String target;
  final bool package;
  final _files = <String, _Stamp>{};
  final _copies = <String, _Stamp>{};
  final _folders = <String>[];
  static final _part = RegExp(
    r'^(?:index\.m3u8|download\.json|(?:audio|video)/(?:index\.m3u8|segments/(?:segment|init)_\d+\.[a-zA-Z0-9]{2,5}))$',
  );

  Future<int> inspect() async {
    var bytes = 0;
    if (!package) {
      final stat = await File(source).stat();
      _files[''] = (size: stat.size, modified: stat.modified);
      return stat.size;
    }
    final root = Directory(source);
    if (await FileSystemEntity.type(source, followLinks: false) !=
            FileSystemEntityType.directory ||
        !_same(await root.resolveSymbolicLinks(), source)) {
      throw _unavailable;
    }
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      final relative = entity.path
          .substring(source.length + 1)
          .replaceAll('\\', '/');
      if (entity is Directory &&
          const {
            'video',
            'audio',
            'video/segments',
            'audio/segments',
          }.contains(relative)) {
        _folders.add(relative);
      } else if (entity is File && _part.hasMatch(relative)) {
        final stat = await entity.stat();
        if (stat.size <= 0) throw _unavailable;
        _files[relative] = (size: stat.size, modified: stat.modified);
        bytes += stat.size;
      } else {
        throw const DownloadLocationError('离线包内含有其他文件或链接，已停止迁移以保护原文件');
      }
    }
    if (!_files.containsKey('index.m3u8') ||
        !_files.containsKey('video/index.m3u8') ||
        !_files.keys.any(
          (name) => name.startsWith('video/segments/segment_'),
        )) {
      throw const DownloadLocationError('离线包不完整，已保留原目录');
    }
    return bytes;
  }

  File _file(String root, String name) => name.isEmpty
      ? File(root)
      : File.fromUri(Directory(root).uri.resolve(name));

  Future<void> copy(void Function(int bytes) onBytes) async {
    if (package) {
      await Directory(staged).create();
      for (final folder in _folders) {
        await Directory.fromUri(
          Directory(staged).uri.resolve(folder),
        ).create(recursive: true);
      }
    }
    // Hash small HLS files in batches, keeping CPU work off the UI thread
    // without spawning hundreds of independent workers for one episode.
    final batch = <(String, String)>[];
    var pending = 0;
    Future<void> verifyBatch() async {
      if (batch.isEmpty) return;
      if (!await _equalBytes(batch)) {
        throw const DownloadLocationError('文件校验未通过，已保留原目录');
      }
      onBytes(pending);
      batch.clear();
      pending = 0;
    }

    for (final entry in _files.entries) {
      final from = _file(source, entry.key);
      final to = _file(staged, entry.key);
      await _ensureOriginal(from, entry.value);
      await from.copy(to.path);
      final stat = await to.stat();
      if (stat.size != entry.value.size) {
        throw const DownloadLocationError('文件校验未通过，已保留原目录');
      }
      _copies[entry.key] = (size: stat.size, modified: stat.modified);
      batch.add((from.path, to.path));
      pending += stat.size;
      if (batch.length >= 32 || pending >= 8 * 1024 * 1024) await verifyBatch();
    }
    await verifyBatch();
  }

  Future<void> checkDestination() async {
    for (final entry in _copies.entries) {
      await _ensureOriginal(_file(target, entry.key), entry.value);
    }
  }

  Future<void> _ensureOriginal(File file, _Stamp stamp) async {
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size != stamp.size ||
        stat.modified != stamp.modified ||
        !_same(await file.resolveSymbolicLinks(), file.path)) {
      throw const DownloadLocationError('原文件已发生变化，请稍后重试');
    }
  }

  // Never remove a whole user-visible directory recursively. Leave any
  // unexpected additions, locked files and modified sources in place.
  Future<void> removeVerified(String root, {required bool original}) async {
    await checkDestination();
    for (final entry in _files.entries) {
      final file = _file(root, entry.key);
      if (original) await _ensureOriginal(file, entry.value);
      if (await file.length() != entry.value.size) throw _unavailable;
    }
    for (final entry in _files.entries) {
      final file = _file(root, entry.key);
      if (original) await _ensureOriginal(file, entry.value);
      await file.delete();
    }
    if (package) {
      for (final folder in _folders.reversed) {
        await Directory.fromUri(Directory(root).uri.resolve(folder)).delete();
      }
      await Directory(root).delete();
    }
  }
}

Future<bool> _equalBytes(List<(String, String)> files) => Isolate.run(() async {
  for (final (first, second) in files) {
    final a = await sha256.bind(File(first).openRead()).first;
    final b = await sha256.bind(File(second).openRead()).first;
    if (a != b) return false;
  }
  return true;
});

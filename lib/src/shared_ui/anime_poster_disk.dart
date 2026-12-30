part of 'poster_byte_cache.dart';

final class _StoredPoster {
  const _StoredPoster(this.bytes, this.expires, this.validators);
  final Uint8List bytes;
  final int expires;
  final Map<String, String> validators;
}

typedef _ArtFile = ({int size, int used});

/// Public anime images only. A cache hit opens one file without waiting for
/// directory enumeration. Writes and maintenance share one mutation queue.
final class _AnimePosterDisk {
  _AnimePosterDisk(this.root, this.entryLimit, this.byteLimit, this.now)
    : assert(entryLimit > 0 && byteLimit > 0);

  static const _idle = Duration(days: 30);
  static const _headerLimit = 4096;
  static final _name = RegExp(r'^[a-f0-9]{64}\.art$');
  final Future<Directory> Function() root;
  final int entryLimit;
  final int byteLimit;
  final DateTime Function() now;
  final _changes = SerialQueue();
  Future<Directory>? _directory;
  Map<String, _ArtFile>? _files;
  int _bytes = 0;
  DateTime? _lastSweep;
  bool? _legacy;

  Future<Directory> _dir() => _directory ??= root().then(
    (dir) => Directory('${dir.path}/anime-art-v2').create(recursive: true),
  );

  File _file(Directory dir, String id) => File('${dir.path}/$id.art');
  File _cleared(Directory dir) => File('${dir.path}/ignore-legacy');

  Future<bool> allowLegacy() async {
    try {
      return _legacy ??= !await _cleared(await _dir()).exists();
    } on Exception {
      _directory = null;
      return true;
    }
  }

  Future<_StoredPoster?> read(String id) async {
    try {
      final file = _file(await _dir(), id);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      if (stat.size > 4 &&
          stat.size <= PosterByteCache._responseLimit + _headerLimit + 4 &&
          now().difference(stat.modified) < _idle) {
        final data = await file.readAsBytes();
        final entry = _decode(id, data);
        if (entry != null) {
          touch(id, stat: stat);
          return entry;
        }
      }
      await remove(id);
    } on Exception {
      _directory = null;
    }
    return null;
  }

  _StoredPoster? _decode(String id, Uint8List data) {
    if (data.length < 5) return null;
    final end = 4 + ByteData.sublistView(data).getUint32(0);
    if (end > _headerLimit + 4 || end >= data.length) return null;
    try {
      final fields = jsonDecode(utf8.decode(data.sublist(4, end)));
      if (fields is! Map ||
          fields['id'] != id ||
          fields['expires'] is! int ||
          fields['validators'] is! Map) {
        return null;
      }
      final bytes = Uint8List.sublistView(data, end);
      if (bytes.length > PosterByteCache._responseLimit ||
          fields['hash'] != sha256.convert(bytes).toString()) {
        return null;
      }
      final headers = <String, String>{};
      for (final item in (fields['validators'] as Map).entries) {
        if (item.key is! String || item.value is! String) return null;
        headers[item.key as String] = item.value as String;
      }
      return _StoredPoster(
        bytes.asUnmodifiableView(),
        fields['expires'] as int,
        headers,
      );
    } on FormatException {
      return null;
    }
  }

  void touch(String id, {FileStat? stat}) {
    final used = now().millisecondsSinceEpoch;
    final last = _files?[id];
    if (last != null) _files![id] = (size: last.size, used: used);
    final modified = stat?.modified.millisecondsSinceEpoch ?? last?.used;
    if (modified != null && used - modified < 60000) return;
    unawaited(
      _changes.run(() async {
        try {
          final file = _file(await _dir(), id);
          await file.setLastModified(DateTime.fromMillisecondsSinceEpoch(used));
          final entry = _files?[id];
          if (entry != null) _files![id] = (size: entry.size, used: used);
        } on Exception {
          // Recency is advisory if the filesystem is read-only.
        }
      }),
    );
  }

  Future<void> _index(Directory dir) async {
    if (_files != null) return;
    final entries = <String, _ArtFile>{};
    var bytes = 0;
    await for (final file in dir.list(followLinks: false)) {
      if (file is! File) continue;
      final name = file.uri.pathSegments.last;
      if (!_name.hasMatch(name)) continue;
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) continue;
      entries[name.substring(0, 64)] = (
        size: stat.size,
        used: stat.modified.millisecondsSinceEpoch,
      );
      bytes += stat.size;
    }
    _files = entries;
    _bytes = bytes;
    await _trim(dir, sweep: true);
  }

  Future<void> _delete(Directory dir, String id) async {
    final file = _file(dir, id);
    if (await file.exists()) await file.delete();
    _bytes -= _files?.remove(id)?.size ?? 0;
  }

  Future<void> _trim(Directory dir, {bool sweep = false}) async {
    final entries = _files!;
    final full = entries.length >= entryLimit || _bytes >= byteLimit;
    final time = now();
    if (!sweep &&
        !full &&
        _lastSweep != null &&
        time.difference(_lastSweep!) < const Duration(hours: 1)) {
      return;
    }
    _lastSweep = time;
    final cutoff = time.subtract(_idle).millisecondsSinceEpoch;
    for (final entry in entries.entries.toList()) {
      if (entry.value.used <= cutoff ||
          entry.value.size <= 4 ||
          entry.value.size >
              PosterByteCache._responseLimit + _headerLimit + 4) {
        await _delete(dir, entry.key);
      }
    }
    if (!full) return;
    final oldest = entries.entries.toList()
      ..sort((a, b) => a.value.used.compareTo(b.value.used));
    for (final entry in oldest) {
      if (entries.length <= entryLimit * .9 && _bytes <= byteLimit * .9) break;
      await _delete(dir, entry.key);
    }
  }

  Future<void> write(String id, _StoredPoster value) => _changes.run(() async {
    File? pending;
    try {
      final dir = await _dir();
      await _index(dir);
      final header = utf8.encode(
        jsonEncode({
          'id': id,
          'expires': value.expires,
          'hash': sha256.convert(value.bytes).toString(),
          'validators': value.validators,
        }),
      );
      final size = 4 + header.length + value.bytes.length;
      if (header.length > _headerLimit || size > byteLimit) return;
      final data = Uint8List(size);
      ByteData.sublistView(data).setUint32(0, header.length);
      data.setAll(4, header);
      data.setAll(4 + header.length, value.bytes);
      final file = _file(dir, id);
      pending = File('${file.path}.$pid.tmp');
      await pending.writeAsBytes(data);
      await pending.rename(file.path);
      pending = null;
      _bytes += size - (_files![id]?.size ?? 0);
      _files![id] = (size: size, used: now().millisecondsSinceEpoch);
      await _trim(dir);
    } on Exception {
      _directory = null;
      _files = null;
      try {
        await pending?.delete();
      } on FileSystemException {
        // The downloaded image remains available to the caller.
      }
    }
  });

  Future<void> remove(String id) => _changes.run(() async {
    try {
      await _delete(await _dir(), id);
    } on Exception {
      _files = null;
    }
  });

  Future<({int count, int bytes})> usage() => _changes.run(() async {
    final dir = await _dir();
    // A second window or the OS can add or reclaim files between visits.
    // Only an explicit storage inspection needs to refresh the whole index.
    _files = null;
    await _index(dir);
    return (count: _files!.length, bytes: _bytes);
  });

  Future<void> clear() => _changes.run(() async {
    final dir = await _dir();
    // Old slots can belong to other categories. Don't erase them or import
    // them again immediately after the user explicitly emptied this cache.
    await _cleared(dir).writeAsString('1');
    _legacy = false;
    _files = null;
    await _index(dir);
    for (final id in _files!.keys.toList()) {
      await _delete(dir, id);
    }
  });
}

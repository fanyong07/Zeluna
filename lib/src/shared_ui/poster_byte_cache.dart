import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../core/serial_queue.dart';

part 'anime_poster_disk.dart';

/// Both stores share the existing memory budget, but never a cache key.
class PosterMemory {
  PosterMemory(this.limit);
  final int limit;
  final _entries = <(bool, String), ({Uint8List bytes, int expires})>{};
  int _used = 0;

  void _discard((bool, String) key) {
    _used -= _entries.remove(key)?.bytes.length ?? 0;
  }
}

/// Encoded public artwork only. Other catalogues keep the 256 v1 slots.
/// Anime reads those slots on demand, but never evicts another catalogue.
class PosterByteCache {
  PosterByteCache({
    required this.client,
    required this.root,
    int memoryLimit = 0,
    PosterMemory? memory,
    this.anime = false,
    int entryLimit = 2500,
    int byteLimit = 250000000,
    DateTime Function()? now,
  }) : _memory = memory ?? PosterMemory(memoryLimit),
       _now = now ?? DateTime.now,
       _disk = anime
           ? _AnimePosterDisk(root, entryLimit, byteLimit, now ?? DateTime.now)
           : null;
  final bool anime;
  final DateTime Function() _now;
  final _AnimePosterDisk? _disk;
  int _generation = 0;
  final PosterMemory _memory;
  int get memoryLimit => _memory.limit;
  bool get busy => _pending.isNotEmpty;
  bool fresh(String key) =>
      (_memory._entries[(anime, key)]?.expires ?? 0) >
      _now().millisecondsSinceEpoch;

  void _remember(String key, Uint8List bytes, int expires) {
    if (memoryLimit <= 0 || bytes.isEmpty || bytes.length > memoryLimit) return;
    final recent = _memory._entries;
    _memory._discard((anime, key));
    while (recent.isNotEmpty &&
        (recent.length >= 128 || _memory._used + bytes.length > memoryLimit)) {
      _memory._discard(recent.keys.first);
    }
    recent[(anime, key)] = (
      bytes: bytes.asUnmodifiableView(),
      expires: expires,
    );
    _memory._used += bytes.length;
  }

  final http.Client client;
  final Future<Directory> Function() root;
  final _pending = <String, Future<Uint8List>>{};
  final _invalidLegacy = <int, String>{};
  Future<Directory>? _directory;
  static const _slotBytes = 512 * 1024, _headerBytes = 40;
  static const _responseLimit = 12 * 1024 * 1024;

  Future<Uint8List> load(String url) {
    final key = url.trim();
    if (key.isEmpty) {
      return Future.error(const FormatException('Artwork URL is empty.'));
    }
    final recent = _memory._entries.remove((anime, key));
    if (recent != null) {
      if (recent.expires > _now().millisecondsSinceEpoch) {
        _memory._entries[(anime, key)] = recent;
        _disk?.touch(sha256.convert(utf8.encode(key)).toString());
        return Future.value(recent.bytes);
      }
      _memory._used -= recent.bytes.length;
    }
    final generation = _generation;
    return _pending.putIfAbsent(
      key,
      () => _load(key, generation).whenComplete(() {
        if (generation == _generation) _pending.remove(key);
      }),
    );
  }

  Future<({int count, int bytes})> usage() async =>
      await _disk?.usage() ?? (count: 0, bytes: 0);

  Future<void> clearAnimeCovers() async {
    if (_disk == null) return;
    _generation++;
    for (final key in _memory._entries.keys.where((k) => k.$1).toList()) {
      _memory._discard(key);
    }
    _pending.clear();
    await _disk.clear();
  }

  Future<File?> _slot(List<int> digest) async {
    try {
      final dir = await (_directory ??= root().then(
        (r) => Directory('${r.path}/public-art-v1').create(recursive: true),
      ));
      return File('${dir.path}/${digest.first}.img');
    } on Exception {
      _directory = null;
      return null; // Plugin unavailable, read-only filesystem, etc.
    }
  }

  Future<Uint8List?> _entry(File file, List<int> digest) async {
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file ||
        stat.size <= _headerBytes ||
        stat.size > _slotBytes + _headerBytes) {
      return null;
    }
    final data = await file.readAsBytes();
    if (data.length <= _headerBytes) return null;
    for (var i = 0; i < digest.length; i++) {
      if (data[i] != digest[i]) return null;
    }
    return data;
  }

  Future<void> invalidate(String url) async {
    _memory._discard((anime, url.trim()));
    final digest = sha256.convert(utf8.encode(url.trim())).bytes;
    if (_disk != null) {
      // A corrupt legacy payload must not be imported again on every retry.
      // Leave the shared v1 slot untouched for the other catalogues.
      final id = Digest(digest).toString();
      _invalidLegacy[digest.first] = id;
      await _disk.remove(id);
      return;
    }
    final file = await _slot(digest);
    if (file == null) return;
    try {
      if (await _entry(file, digest) != null) await file.delete();
    } on FileSystemException {
      /* Cache is optional. */
    }
  }

  Future<Uint8List> _load(String url, int generation) async {
    final hash = sha256.convert(utf8.encode(url));
    final digest = hash.bytes;
    final id = hash.toString();
    final disk = _disk;
    final stored = await disk?.read(id);
    if (stored != null && stored.expires > _now().millisecondsSinceEpoch) {
      if (generation == _generation) {
        _remember(url, stored.bytes, stored.expires);
      }
      return stored.bytes;
    }
    final file =
        disk == null ||
            (stored == null &&
                _invalidLegacy[digest.first] != id &&
                await disk.allowLegacy())
        ? await _slot(digest)
        : null;
    if (file != null) {
      try {
        final data = await _entry(file, digest);
        if (data != null &&
            ByteData.sublistView(data).getInt64(32) >
                _now().millisecondsSinceEpoch) {
          final bytes = Uint8List.sublistView(data, _headerBytes);
          final expires = ByteData.sublistView(data).getInt64(32);
          if (generation == _generation) {
            _remember(url, bytes, expires);
            await disk?.write(id, _StoredPoster(bytes, expires, const {}));
          }
          return bytes.asUnmodifiableView();
        }
      } on FileSystemException {
        /* Fetch as usual. */
      }
    }
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      'GET',
      Uri.parse(url),
      abortTrigger: abort.future,
    );
    if (stored != null) {
      final validators = _validators(stored.validators);
      if (validators['etag'] case final String tag) {
        request.headers['If-None-Match'] = tag;
      }
      if (validators['last-modified'] case final String modified) {
        request.headers['If-Modified-Since'] = modified;
      }
    }
    final (bytes, headers) = await _download(request, stored).timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        abort.complete();
        throw TimeoutException('Artwork download timed out.');
      },
    );
    final ttl = _freshSeconds(headers);
    final expires = _now().millisecondsSinceEpoch + ttl * 1000;
    if (generation != _generation) return bytes.asUnmodifiableView();
    if (disk != null) {
      final validators = _validators(headers);
      if (_canStore(headers) &&
          (ttl > 0 ||
              validators.containsKey('etag') ||
              validators.containsKey('last-modified'))) {
        await disk.write(id, _StoredPoster(bytes, expires, validators));
      } else if (stored != null) {
        await disk.remove(id);
      }
    } else if (file != null && bytes.length <= _slotBytes && ttl > 0) {
      final data = Uint8List(_headerBytes + bytes.length)
        ..setAll(0, digest)
        ..setAll(_headerBytes, bytes);
      ByteData.sublistView(data).setInt64(32, expires);
      final tmp = File(
        '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      try {
        await tmp.writeAsBytes(data);
        await tmp.rename(file.path);
      } on FileSystemException {
        try {
          await tmp.delete();
        } on FileSystemException {
          /* Best effort. */
        }
      }
    }
    if (ttl > 0 && generation == _generation) _remember(url, bytes, expires);
    return bytes.asUnmodifiableView();
  }

  Future<(Uint8List, Map<String, String>)> _download(
    http.BaseRequest request,
    _StoredPoster? stored,
  ) async {
    final response = await client.send(request);
    if (response.statusCode == 304 &&
        stored != null &&
        (request.headers.containsKey('If-None-Match') ||
            request.headers.containsKey('If-Modified-Since'))) {
      await response.stream.listen(null).cancel();
      return (stored.bytes, {...stored.validators, ...response.headers});
    }
    if (response.statusCode != 200 ||
        (response.contentLength ?? 0) > _responseLimit) {
      await response.stream.listen(null).cancel();
      throw const FormatException('Artwork response unavailable or too large.');
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.stream) {
      if (bytes.length + chunk.length > _responseLimit) {
        throw const FormatException('Artwork too large.');
      }
      bytes.add(chunk);
    }
    if (bytes.isEmpty) throw const FormatException('Empty artwork.');
    return (bytes.takeBytes(), response.headers);
  }

  // Only representation validators and freshness metadata may go to disk.
  // A hit never replays response cookies or unrelated headers.
  static Map<String, String> _validators(Map<String, String> headers) {
    final result = <String, String>{};
    for (final name in const [
      'content-type',
      'cache-control',
      'pragma',
      'expires',
      'etag',
      'last-modified',
    ]) {
      final value = headers[name];
      if (value == null ||
          value.isEmpty ||
          value.length > 512 ||
          value.codeUnits.any((n) => n < 32 || n > 126)) {
        continue;
      }
      if (name == 'etag' && !RegExp(r'^(?:W/)?"[^"]*"$').hasMatch(value)) {
        continue;
      }
      if (name == 'last-modified') {
        try {
          HttpDate.parse(value);
        } on FormatException {
          continue;
        } on HttpException {
          continue;
        }
      }
      result[name] = value;
    }
    return result;
  }

  bool _canStore(Map<String, String> headers) {
    final control = (headers['cache-control'] ?? '').toLowerCase();
    final vary = headers['vary']?.trim().toLowerCase();
    return !control.contains('no-store') &&
        !control.contains('private') &&
        !headers.containsKey('set-cookie') &&
        vary != '*' &&
        (!anime || vary == null || vary.isEmpty || vary == 'accept-encoding') &&
        (headers['content-type'] ?? '').startsWith('image/');
  }

  int _freshSeconds(Map<String, String> headers) {
    final control = (headers['cache-control'] ?? '').toLowerCase();
    if (!_canStore(headers) ||
        control.contains('no-cache') ||
        (control.isEmpty && headers['pragma']?.toLowerCase() == 'no-cache')) {
      return 0;
    }
    // Malformed or duplicate lifetimes cannot grant a new day of reuse.
    int? lifetime;
    for (final part in control.split(',')) {
      final directive = part.trim();
      if (!directive.startsWith('max-age')) continue;
      if (lifetime != null) return 0;
      final match = RegExp(
        r'^max-age\s*=\s*(?:"(\d+)"|(\d+))$',
      ).firstMatch(directive);
      if (match == null) return 0;
      lifetime = int.tryParse(match[1] ?? match[2]!);
      if (lifetime == null) return 0;
    }
    final limit = (anime ? 30 : 7) * 24 * 3600;
    final age = int.tryParse(headers['age'] ?? '0');
    if (age == null || age < 0) return 0;
    final now = _now();
    try {
      final origin = headers['date'] == null
          ? now
          : HttpDate.parse(headers['date']!);
      if (lifetime == null && headers.containsKey('expires')) {
        lifetime = HttpDate.parse(
          headers['expires']!,
        ).difference(origin).inSeconds;
      }
      final elapsed = math.max(age, now.difference(origin).inSeconds);
      return ((lifetime ?? 86400) - elapsed).clamp(0, limit);
    } on Exception {
      return 0;
    }
  }
}

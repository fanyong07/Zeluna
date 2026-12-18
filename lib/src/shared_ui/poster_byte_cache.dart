import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

/// Encoded public artwork only. 256 replaceable 512 KiB slots bound disk use
/// without scanning a directory on the scrolling/render path. A full digest
/// in each entry prevents two URLs sharing a slot from showing the wrong art.
class PosterByteCache {
  PosterByteCache({
    required this.client,
    required this.root,
    this.memoryLimit = 0,
  });
  final int memoryLimit;
  final _recent = <String, ({Uint8List bytes, int expires})>{};
  int _used = 0;

  void _remember(String key, Uint8List bytes, int expires) {
    if (memoryLimit <= 0 || bytes.isEmpty || bytes.length > memoryLimit) return;
    final previous = _recent.remove(key);
    if (previous != null) _used -= previous.bytes.length;
    while (_recent.isNotEmpty &&
        (_recent.length >= 128 || _used + bytes.length > memoryLimit)) {
      _used -= _recent.remove(_recent.keys.first)!.bytes.length;
    }
    _recent[key] = (bytes: bytes.asUnmodifiableView(), expires: expires);
    _used += bytes.length;
  }

  final http.Client client;
  final Future<Directory> Function() root;
  final _pending = <String, Future<Uint8List>>{};
  Future<Directory>? _directory;
  static const _slotBytes = 512 * 1024, _headerBytes = 40;
  static const _responseLimit = 12 * 1024 * 1024;

  Future<Uint8List> load(String url) {
    final key = url.trim();
    if (key.isEmpty) {
      return Future.error(const FormatException('Artwork URL is empty.'));
    }
    final recent = _recent.remove(key);
    if (recent != null) {
      if (recent.expires > DateTime.now().millisecondsSinceEpoch) {
        _recent[key] = recent;
        return Future.value(recent.bytes);
      }
      _used -= recent.bytes.length;
    }
    return _pending.putIfAbsent(
      key,
      () => _load(key).whenComplete(() {
        _pending.remove(key);
      }),
    );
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
    _used -= _recent.remove(url.trim())?.bytes.length ?? 0;
    final digest = sha256.convert(utf8.encode(url.trim())).bytes;
    final file = await _slot(digest);
    if (file == null) return;
    try {
      if (await _entry(file, digest) != null) await file.delete();
    } on FileSystemException {
      /* Cache is optional. */
    }
  }

  Future<Uint8List> _load(String url) async {
    final digest = sha256.convert(utf8.encode(url)).bytes;
    final file = await _slot(digest);
    if (file != null) {
      try {
        final data = await _entry(file, digest);
        if (data != null &&
            ByteData.sublistView(data).getInt64(32) >
                DateTime.now().millisecondsSinceEpoch) {
          final bytes = Uint8List.sublistView(data, _headerBytes);
          _remember(url, bytes, ByteData.sublistView(data).getInt64(32));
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
    final (bytes, headers) = await _download(request).timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        abort.complete();
        throw TimeoutException('Artwork download timed out.');
      },
    );
    final ttl = _freshSeconds(headers);
    final expires = DateTime.now().millisecondsSinceEpoch + ttl * 1000;
    if (file != null && bytes.length <= _slotBytes && ttl > 0) {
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
    if (ttl > 0) _remember(url, bytes, expires);
    return bytes.asUnmodifiableView();
  }

  Future<(Uint8List, Map<String, String>)> _download(
    http.BaseRequest request,
  ) async {
    final response = await client.send(request);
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

  int _freshSeconds(Map<String, String> headers) {
    final control = (headers['cache-control'] ?? '').toLowerCase();
    if (control.contains('no-store') ||
        control.contains('private') ||
        control.contains('no-cache') ||
        headers.containsKey('set-cookie') ||
        headers['vary'] == '*' ||
        !(headers['content-type'] ?? '').startsWith('image/')) {
      return 0;
    }
    final maxAge = RegExp(
      r'(?:^|,)\s*max-age\s*=\s*"?(\d+)',
    ).firstMatch(control);
    const limit = 7 * 24 * 3600;
    final age = math.max(0, int.tryParse(headers['age'] ?? '') ?? 0);
    if (maxAge != null) {
      return math.min(limit, (int.tryParse(maxAge[1]!) ?? 0) - age);
    }
    if (headers.containsKey('expires')) {
      try {
        return math.min(
          limit,
          HttpDate.parse(
            headers['expires']!,
          ).difference(DateTime.now()).inSeconds,
        );
      } on Exception {
        return 0;
      }
    }
    return math.max(0, 86400 - age);
  }
}

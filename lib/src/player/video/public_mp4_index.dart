part of 'native_media_transport_io.dart';

/// Windows mpv opens some files in three reads: the header, an index at EOF,
/// then the first video packet. Keep only the index, scoped to this player.
/// Each new open still goes to the origin before it may use those bytes.
final class _Mp4Indexes {
  final _entries = <String, _Mp4Index>{};
  http.Client? _pending;
  bool _disposed = false;

  static String? key(Uri uri, Map<String, String> headers) {
    if (!VerifiedVodManifests.isPlainResource(uri, headers)) return null;
    return sha256
        .convert(utf8.encode(jsonEncode([uri.toString(), headers])))
        .toString();
  }

  _Mp4Index? read(String key) {
    _entries.removeWhere((_, v) => v.expired);
    return _entries[key];
  }

  void remember(String key, _Mp4Index index) {
    if (_disposed || index.expired) return;
    _entries.remove(key);
    while (_entries.length >= 3) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = index;
  }

  // The primary for the next episode is already client-verified. Fetch
  // only the final metadata box, never a speculative video segment. A new
  // open still validates the representation with its own initial GET.
  Future<void> prepare(Uri uri, Map<String, String> headers) async {
    final identity = key(uri, headers);
    if (_disposed ||
        _pending != null ||
        identity == null ||
        read(identity) != null) {
      return;
    }
    const timeout = Duration(seconds: 12);
    final client = _pending = createNetworkHttpClient(
      const NetworkRequestPolicy(
        service: NetworkServiceKind.mediaResource,
        httpsOnly: true,
        allowPrivateNetwork: false,
        allowSyntheticDns: true,
        maxResponseBytes: _Mp4Index.maxLength,
        requestTimeout: timeout,
      ),
    );
    final timer = Timer(timeout, client.close);
    Future<http.StreamedResponse> fetch(String range, {String? tag}) =>
        client.send(
          http.Request('GET', uri)
            ..headers.addAll({
              ...headers,
              'Accept-Encoding': 'identity',
              'Range': range,
              'If-Range': ?tag,
            }),
        );
    try {
      final response = await fetch('bytes=0-2048');
      final head = VerifiedMediaRange.parse(response);
      if (!_Mp4Index.eligible(response, uri) ||
          head == null ||
          head.first != 0 ||
          head.last != 2048) {
        await response.stream.listen(null).cancel();
        return;
      }
      final prefix = await response.stream.toBytes();
      if (!identical(client, _pending) || prefix.length != 2049) return;
      final offset = _Mp4Index.trailerOffset(prefix, head.total);
      if (offset == null) return;
      final tail = await fetch('bytes=$offset-', tag: response.headers['etag']);
      final range = VerifiedMediaRange.parse(tail);
      if (!_Mp4Index.eligible(tail, uri) ||
          range == null ||
          !head.sameRepresentation(range) ||
          range.first != offset ||
          range.last != head.total - 1) {
        await tail.stream.listen(null).cancel();
        return;
      }
      final bytes = await tail.stream.toBytes();
      if (identical(client, _pending) &&
          bytes.length == head.total - offset &&
          _Mp4Index.isIndex(bytes)) {
        remember(identity, _Mp4Index(range, bytes));
      }
    } catch (_) {
      // Optional preparation must never affect the current episode.
    } finally {
      timer.cancel();
      if (identical(client, _pending)) _pending = null;
      client.close();
    }
  }

  void cancel() {
    final client = _pending;
    _pending = null;
    client?.close();
  }

  void dispose() {
    _disposed = true;
    cancel();
    _entries.clear();
  }
}

final class _Mp4Index {
  _Mp4Index(this.range, this.bytes);
  final VerifiedMediaRange range;
  final Uint8List bytes;
  final _until = DateTime.now().add(const Duration(minutes: 5));
  bool get expired => !DateTime.now().isBefore(_until);
  static const maxLength = 2 * 1024 * 1024;

  static int? trailerOffset(Uint8List prefix, int total) {
    final data = ByteData.sublistView(prefix);
    var offset = 0;
    while (offset + 8 <= prefix.length) {
      final length = data.getUint32(offset);
      final type = String.fromCharCodes(prefix, offset + 4, offset + 8);
      if (length < 8 || (offset == 0 && type != 'ftyp')) return null;
      offset += length;
      if (type == 'mdat') {
        final rest = total - offset;
        return rest >= 116 && rest <= maxLength ? offset : null;
      }
      if (type != 'ftyp' && type != 'free' && type != 'wide') return null;
    }
    return null;
  }

  static bool eligible(http.StreamedResponse response, Uri source) {
    final headers = response.headers;
    return response.statusCode == 206 &&
        response.request?.url == source &&
        headers['content-type']?.split(';').first.trim().toLowerCase() ==
            'video/mp4' &&
        !headers.containsKey('vary') &&
        !headers.containsKey('set-cookie') &&
        !RegExp(
          r'no-store|private',
          caseSensitive: false,
        ).hasMatch(headers['cache-control'] ?? '');
  }

  static bool isIndex(Uint8List bytes) =>
      bytes.length >= 116 &&
      bytes.length <= maxLength &&
      ByteData.sublistView(bytes).getUint32(0) == bytes.length &&
      String.fromCharCodes(bytes, 4, 8) == 'moov' &&
      String.fromCharCodes(bytes, 12, 16) == 'mvhd';
}

/// One open gets a single chance to use the previously observed trailer.
/// Redirects, conditional seeks and changes of representation fall through
/// to the ordinary checked transfer.
final class _Mp4Opening {
  _Mp4Opening(this._prior, this._events);
  final _Mp4Index? _prior;
  final SendPort _events;
  VerifiedMediaRange? _head;
  final _age = Stopwatch();

  bool serve(HttpRequest request, String? requested) {
    final index = _prior;
    if (requested == null || requested == 'bytes=0-') {
      _head = null;
      return false;
    }
    final head = _head;
    if (head == null ||
        index == null ||
        index.expired ||
        _age.elapsed > const Duration(seconds: 15) ||
        requested != 'bytes=${index.range.first}-' ||
        !head.sameRepresentation(index.range)) {
      return false;
    }
    _head = null;
    final r = index.range;
    request.response
      ..statusCode = HttpStatus.partialContent
      ..contentLength = index.bytes.length
      ..headers.set('content-type', 'video/mp4')
      ..headers.set('accept-ranges', 'bytes')
      ..headers.set('content-range', 'bytes ${r.first}-${r.last}/${r.total}')
      ..headers.set('cache-control', 'no-store')
      ..add(index.bytes);
    _events.send('mp4_index');
    return true;
  }

  Stream<List<int>> observe(
    Stream<List<int>> stream,
    Uri source,
    http.StreamedResponse response,
    String? requested,
  ) {
    if (!_Mp4Index.eligible(response, source)) return stream;
    final range = VerifiedMediaRange.parse(response);
    if (range == null || range.last != range.total - 1) return stream;
    if (range.first == 0) {
      _head = range;
      _age
        ..reset()
        ..start();
      return stream;
    }
    final head = _head;
    _head = null;
    final size = range.total - range.first;
    if (head == null ||
        !head.sameRepresentation(range) ||
        _age.elapsed > const Duration(seconds: 15) ||
        requested != 'bytes=${range.first}-' ||
        size < 116 ||
        size > _Mp4Index.maxLength) {
      return stream;
    }
    final copy = BytesBuilder();
    return stream.map((chunk) {
      if (copy.length + chunk.length <= size) {
        copy.add(chunk);
        if (copy.length == size) {
          final bytes = copy.takeBytes();
          if (_Mp4Index.isIndex(bytes)) _events.send(_Mp4Index(range, bytes));
        }
      }
      return chunk;
    });
  }
}

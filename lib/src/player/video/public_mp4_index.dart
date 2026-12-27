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

  static int? trailerOffset(Uint8List prefix, int total) =>
      layout(prefix, total)?.trailer;
  static ({int payload, int trailer})? layout(Uint8List prefix, int total) {
    final data = ByteData.sublistView(prefix);
    var offset = 0;
    while (offset + 8 <= prefix.length) {
      final length = data.getUint32(offset);
      final type = String.fromCharCodes(prefix, offset + 4, offset + 8);
      if (length < 8 || (offset == 0 && type != 'ftyp')) return null;
      offset += length;
      if (type == 'mdat') {
        final rest = total - offset;
        return rest >= 116 && rest <= maxLength
            ? (payload: offset - length + 8, trailer: offset)
            : null;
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

  static bool isIndex(Uint8List bytes, {int? length}) {
    final size = length ?? bytes.length;
    return bytes.length >= 16 &&
        size >= 116 &&
        size <= maxLength &&
        ByteData.sublistView(bytes).getUint32(0) == size &&
        String.fromCharCodes(bytes, 4, 8) == 'moov' &&
        String.fromCharCodes(bytes, 12, 16) == 'mvhd';
  }
}

// During an ordinary MP4 open libavformat leaves the first range to read the
// trailer. Keep only its already-pulled prefix and the paused reader. Do not
// start another request or stage speculative media on a competing socket.
final class _Mp4Stream {
  _Mp4Stream(
    this.bridge,
    this.transfer,
    this.origin,
    this.entity,
    this.offsets,
  ) {
    expiry = Timer(VerifiedVodManifests.lifetime, discard);
  }
  final NativeMediaBridge bridge;
  final _Transfer transfer;
  final http.StreamedResponse origin;
  final VerifiedMediaRange entity;
  final ({int payload, int trailer}) offsets;
  late final Timer expiry;
  Uint8List get remainder =>
      Uint8List.sublistView(_prefix.takeBytes(), offsets.payload);
  final _prefix = BytesBuilder();
  final _age = Stopwatch()..start();
  bool requested = false;
  bool verified = false;
  bool detached = false;
  bool ready = false;

  void add(List<int> part) {
    if (valid && _prefix.length + part.length > 384 * 1024) discard();
    if (valid) _prefix.add(part);
  }

  Future<bool> take() async {
    ready = false;
    final reader = transfer.reader!;
    final watch = Stopwatch()..start();
    // Demand has arrived. Confirm that the parked connection is still
    // useful. A slow socket can otherwise win on the strength of its first
    // few packets alone, particularly when the index took seconds to arrive.
    // Use the existing 224 KiB/s progressive file floor. The first 384
    // KiB are the only bytes we retain before the matching request.
    final required = (_age.elapsedMilliseconds * 224 * 1024 ~/ 1000).clamp(
      512 * 1024,
      1024 * 1024,
    );
    try {
      while (valid && _prefix.length < required) {
        final slack = const Duration(milliseconds: 70) - watch.elapsed;
        if (slack <= Duration.zero || !await reader.moveNext().timeout(slack)) {
          break;
        }
        if (_prefix.length + reader.current.length > 1152 * 1024) break;
        _prefix.add(reader.current);
      }
      if (valid &&
          !transfer.cancelled &&
          !bridge._disposed &&
          _age.elapsed < VerifiedVodManifests.lifetime &&
          _prefix.length >= required) {
        bridge._mp4Stream = null;
        expiry.cancel();
        return true;
      }
    } catch (_) {}
    discard();
    return false;
  }

  bool get valid => identical(bridge._mp4Stream, this);

  static VerifiedMediaRange? _part(Uri target, http.StreamedResponse response) {
    if (!_Mp4Index.eligible(response, target) ||
        !VerifiedVodManifests.canStageBody(response)) {
      return null;
    }
    final range = VerifiedMediaRange.parse(response);
    return range != null && range.last + 1 == range.total ? range : null;
  }

  static _Mp4Stream? capture(
    NativeMediaBridge bridge,
    _Transfer transfer,
    Uri target,
    http.StreamedResponse response,
    List<int> prefix,
  ) {
    final range = _part(target, response);
    if (range == null || range.first != 0) return null;
    final offsets = _Mp4Index.layout(
      Uint8List.fromList(prefix.take(256).toList()),
      range.total,
    );
    if (offsets == null ||
        offsets.trailer <= offsets.payload ||
        offsets.trailer < 512 * 1024) {
      return null;
    }
    return _Mp4Stream(bridge, transfer, response, range, offsets);
  }

  void discard() {
    if (!valid) return;
    bridge._mp4Stream = null;
    expiry.cancel();
    _prefix.clear();
    if (detached) {
      unawaited(
        transfer.cancel().whenComplete(
          () => bridge._transfers.remove(transfer),
        ),
      );
    }
  }

  bool park() {
    if (detached) return true;
    if (!valid ||
        !requested ||
        transfer.cancelled ||
        _prefix.length <= offsets.payload) {
      discard();
      return false;
    }
    detached = true;
    return true;
  }

  Stream<List<int>> watchIndex(
    Stream<List<int>> media,
    Uri target,
    http.StreamedResponse response,
    List<int> prefix,
  ) async* {
    final range = _part(target, response);
    if (range == null ||
        !range.sameRepresentation(entity) ||
        range.first != offsets.trailer ||
        prefix.length < 16 ||
        !_Mp4Index.isIndex(
          Uint8List.fromList(prefix.take(16).toList()),
          length: response.contentLength,
        )) {
      discard();
      yield* media;
      return;
    }
    // An initial read ending inside an MP4 atom can make FFmpeg seek
    // backwards before the trailer and request the same box a second time.
    final start = BytesBuilder(copy: false);
    var count = 0;
    await for (final part in media) {
      count += part.length;
      if (count < 4096) {
        start.add(part);
      } else if (start.isNotEmpty) {
        start.add(part);
        yield start.takeBytes();
      } else {
        yield part;
      }
    }
    if (start.isNotEmpty) yield start.takeBytes();
    verified = count == response.contentLength;
  }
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

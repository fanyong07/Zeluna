part of 'native_media_transport_io.dart';

// Use the final, cleaned VOD timeline. Never rewrite timestamps or rely on
// target duration, which is a maximum and drifts over a long episode.
int? _resumeSegmentIndex(String playlist, Duration position) {
  var elapsed = 0.0;
  var index = 0;
  for (final raw in const LineSplitter().convert(playlist)) {
    final line = raw.trim();
    if (!line.startsWith('#EXTINF:')) continue;
    final seconds = double.tryParse(line.substring(8).split(',').first);
    if (seconds == null || !seconds.isFinite || seconds <= 0) return null;
    elapsed += seconds * Duration.microsecondsPerSecond;
    if (!elapsed.isFinite) return null;
    if (elapsed.round() > position.inMicroseconds) {
      return index > 2 ? index : null;
    }
    index++;
  }
  return null;
}

extension _PublicHlsSegments on NativeMediaBridge {
  // Only ordinary finite, independently addressable VOD segments. Leave the
  // existing direct path in charge of live, master, range, key and init URLs.
  bool _supportsReadAhead(String playlist, Uri base) {
    // Keep the same segment URLs on a re-read, even when speculative
    // requests are suspended. The relay must still enforce origin backoff.
    if (!playlist.contains('#EXT-X-ENDLIST') ||
        !playlist.contains('#EXTINF:') ||
        RegExp(
          r'#EXT-X-(?:MAP|STREAM-INF|BYTERANGE|PART|GAP|I-FRAME-STREAM-INF|I-FRAMES-ONLY|PRELOAD-HINT|SESSION-KEY|DEFINE)\b',
        ).hasMatch(playlist)) {
      return false;
    }
    // Each occurrence occupies a slot, including repeated URLs. Oversized
    // and unusual manifests keep their original direct path.
    var count = 0;
    final remaining = NativeMediaBridge.maxResources - _resources.length;
    for (final raw in const LineSplitter().convert(playlist)) {
      final path = raw.trim();
      if (path.startsWith('#EXT-X-KEY:')) {
        // Ordinary full-segment AES-128 changes no HTTP byte boundaries.
        // The decoder still receives the original key tag and fetches keys
        // directly. Never look ahead for a different key format or method.
        if (path != '#EXT-X-KEY:METHOD=NONE' &&
            (!path.startsWith('#EXT-X-KEY:METHOD=AES-128,') ||
                path.contains('KEYFORMAT=') ||
                !path.contains('URI="'))) {
          return false;
        }
        continue;
      }
      if (path.isEmpty || path.startsWith('#')) continue;
      if (count >= 4096 || count >= remaining) return false;
      final target = base.resolve(path);
      if (target.path.toLowerCase().endsWith('.m3u8')) return false;
      count++;
    }
    return count > 1;
  }

  _AheadRead _openSegment(
    _Resource segment,
    String? range, {
    required bool claimed,
  }) {
    final transfer = _Transfer(_leaseClient(), _releaseClient);
    _transfers.add(transfer);
    final read = _AheadRead(transfer, range);
    if (claimed) read.claim();
    read.ready = read.start(segment, _policy).whenComplete(() {
      read.settled = true;
    });
    return read;
  }

  void _dropAhead(_AheadRead read) {
    read.expiry?.cancel();
    _transfers.remove(read.transfer);
    unawaited(read.transfer.cancel());
  }

  // A second consecutive wait on an already queued segment means the
  // decoder is catching up with the network. Borrow one more bounded read.
  // A seek, retry or six ready segments restores
  // the smaller queue. Never fan out on startup or following a denial.
  void _prime(
    _Resource current,
    String? range, {
    required bool? wasReady,
    _Resource? resumeLead,
  }) {
    if (!_backoff.canPrefetch(current.uri)) return;
    if (wasReady == null) {
      _lateSegments = _readySegments = 0;
    } else if (wasReady) {
      if (_lateSegments < 2 || ++_readySegments >= 6) _lateSegments = 0;
    } else {
      if (_lateSegments < 2) _lateSegments++;
      _readySegments = 0;
    }
    final next = resumeLead ?? current.next;
    final following = next?.next;
    final targets = [next, following, if (_lateSegments >= 2) following?.next];
    for (final entry in _pending.entries.toList()) {
      if (!targets.contains(entry.key) || entry.value.range != range) {
        _pending.remove(entry.key);
        _dropAhead(entry.value);
      }
    }
    for (final target in targets) {
      if (target == null || target == current || _pending.containsKey(target)) {
        continue;
      }
      if (_disposed ||
          _transfers.length >= NativeMediaBridge.maxConcurrentRequests) {
        break;
      }
      _queueAhead(target, range);
    }
  }

  void _queueAhead(_Resource target, String? range) {
    if (_pending.containsKey(target) || !_backoff.canPrefetch(target.uri)) {
      return;
    }
    final read = _openSegment(target, range, claimed: false);
    _pending[target] = read;
    // Slow 10-22s transfers used to evict the *following* completed
    // segment before the decoder could claim it. Bound paused sessions
    // while allowing one slow transfer plus the normal look-ahead window.
    read.expiry = Timer(const Duration(seconds: 45), () {
      if (_pending[target] == read) {
        _pending.remove(target);
        _dropAhead(read);
      }
    });
  }

  Future<void> _serveSegment(
    HttpRequest request,
    _Resource resource,
    String? range,
  ) async {
    // libmpv reads the header at zero before jumping to --start. Spend the
    // same two speculative slots on the keyframe lead and the requested
    // segment. A direct seek or a second open cannot inherit this hint.
    final resumeLead = _firstSegment ? resource.resumeLead : null;
    if (_firstSegment) {
      _firstSegment = false;
      _segmentEvents?.send((firstRange: range != null));
    }
    var prepared = _pending.remove(resource);
    prepared?.expiry?.cancel();
    if (prepared != null && prepared.range != range) {
      _dropAhead(prepared);
      prepared = null;
    }
    final wasReady = prepared?.settled;
    final restoring = prepared == null && !_backoff.canPrefetch(resource.uri);
    // Never hold a cold start, a seek, or a low-buffer request. On an
    // uninterrupted forward read, a short wait can keep a truncated TS
    // away from FFmpeg and leave room for the existing one fresh GET.
    final protect =
        identical(_followingSegment, resource) &&
        _healthyBuffer.isRunning &&
        _healthyBuffer.elapsed < const Duration(seconds: 5) &&
        (range == null || range == 'bytes=0-');
    _followingSegment = resource.next;
    final claimClock = protect ? (Stopwatch()..start()) : null;
    var read = prepared ?? _openSegment(resource, range, claimed: true);
    read.claim(claimClock);
    final out = request.response;
    var disconnected = false;
    Future<void> disconnect() {
      disconnected = true;
      return read.transfer.cancel();
    }

    unawaited(
      out.done.then<void>(
        (_) => disconnect(),
        onError: (Object _) => disconnect(),
      ),
    );
    var complete = false;
    var retried = false;
    try {
      var response = await read.ready;
      if (_disposed || disconnected || read.transfer.cancelled) return;
      // A failed GET can make the demuxer skip a whole segment, even when
      // minutes of frames are already buffered. Allow just one fresh GET,
      // and only before any headers or bytes reach the decoder.
      if (read.canRetry(response)) {
        await read.transfer.finish(reusable: false);
        await Future<void>.delayed(const Duration(milliseconds: 320));
        if (_disposed || disconnected || read.transfer.cancelled) return;
        if (_backoff.isBlocked(resource.uri)) {
          await NativeMediaBridge._reject(request, 403);
          return;
        }
        _transfers.remove(read.transfer);
        prepared = null;
        retried = true;
        _segmentEvents?.send('retry');
        read = _openSegment(resource, range, claimed: true);
        read.claim(claimClock);
        response = await read.ready;
        if (_disposed || disconnected || read.transfer.cancelled) return;
      }
      if (response == null ||
          (response.statusCode != 200 && response.statusCode != 206)) {
        final failure = MediaTransportFailure(
          response == null ? read.failure : MediaTransportFailureKind.http,
          manifest: false,
          status: response?.statusCode,
        );
        _reportFailure(
          resource,
          failure,
          retryAfter: response?.headers['retry-after'],
        );
        final status = response?.statusCode ?? (failure.denied ? 403 : 502);
        await NativeMediaBridge._reject(
          request,
          status >= 400 && status < 500 ? status : 502,
        );
        return;
      }
      // Let the requested segment win the connection first. A cold CDN can
      // throttle all three handshakes if speculative work starts immediately.
      if (!_pausePrefetch) {
        _prime(
          resource,
          range,
          wasReady: retried ? null : wasReady,
          resumeLead: resumeLead,
        );
      }
      out.headers.set('cache-control', 'no-store');
      out.statusCode = response.statusCode;
      NativeMediaBridge._copyMediaHeaders(response, out);
      await out.addStream(
        _streamPublicMedia(
          read.transfer,
          resource.uri,
          resource.headers,
          response,
          read.prefix,
          segment: true,
          exhausted: read.ended,
        ),
      );
      complete = true;
      if (!read.transfer.cancelled) {
        _pausePrefetch = false;
        if (restoring) _backoff.recordSuccess(resource.uri);
        if (retried) _segmentEvents?.send('recovered');
        _segmentEvents?.send(prepared != null);
      }
    } catch (error) {
      if (!read.transfer.cancelled) {
        _reportTransferError(resource, error);
        await NativeMediaBridge._reject(request, 502);
      }
    } finally {
      await read.transfer.finish(reusable: complete);
      _transfers.remove(read.transfer);
      try {
        await out.close();
      } catch (_) {}
    }
  }
}

/// The decoder can claim a pending read at any time. Only the current chunk
/// must finish before streaming begins. Larger segments pause at the limit
/// rather than being re-downloaded or accumulated as one unbounded response.
final class _AheadRead {
  _AheadRead(this.transfer, this.range);
  final _Transfer transfer;
  final String? range;
  late final Future<http.StreamedResponse?> ready;
  Timer? expiry;
  final prefix = <List<int>>[];
  bool claimed = false;
  Stopwatch? _claimClock;
  void claim([Stopwatch? clock]) {
    claimed = true;
    _claimClock = clock;
  }

  bool settled = false;
  MediaTransportFailureKind failure = MediaTransportFailureKind.unknown;
  bool ended = false;
  static const idle = Duration(seconds: 8);
  static const _partialLimit = 2 * 1024 * 1024;
  static const _completeLimit = 8 * 1024 * 1024;

  bool canRetry(http.StreamedResponse? response) {
    if (response == null) {
      return failure == MediaTransportFailureKind.timeout ||
          failure == MediaTransportFailureKind.connection;
    }
    return !response.headers.containsKey('retry-after') &&
        const {408, 500, 502, 503, 504}.contains(response.statusCode);
  }

  Future<http.StreamedResponse?> start(
    _Resource segment,
    NetworkRequestPolicy policy,
  ) async {
    try {
      final client = RedirectingNetworkHttpClient(
        inner: transfer.client,
        policy: policy,
        ownsInner: false,
      );
      final request = http.Request('GET', segment.uri)
        ..headers.addAll(segment.headers);
      request.headers['Accept-Encoding'] = 'identity';
      if (range != null) request.headers['Range'] = range!;
      final response = await client.send(request).timeout(idle);
      final reader = transfer.reader = StreamIterator(response.stream);
      if (transfer.cancelled) {
        await reader.cancel();
        return null;
      }
      if (response.statusCode != 200 && response.statusCode != 206) {
        return response;
      }
      if (response.contentLength == 0) {
        throw const FormatException('Empty media segment');
      }
      // Windows VOD often has 4–8 MiB segments. Stopping every response
      // at 2 MiB serializes most of the transfer behind the decoder. Finish
      // a bounded segment while the previous one plays. Unknown lengths
      // and oversized bodies keep the smaller cap. Never trust a response
      // to honour its declared size when deciding whether to keep reading.
      final length = response.contentLength;
      final bounded = length != null && length > 0 && length <= _completeLimit;
      final limit = bounded ? _completeLimit : _partialLimit;
      var bytes = 0;
      // A chunked 200 may be empty. Check the first bytes even if the
      // decoder claimed this read before the headers arrived.
      while (!transfer.cancelled && bytes < limit) {
        final clock = _claimClock;
        if (bytes > 0 &&
            claimed &&
            (!bounded ||
                clock == null ||
                clock.elapsed >= const Duration(seconds: 10))) {
          break;
        }
        if (!await reader.moveNext().timeout(idle)) {
          if (bytes == 0) throw const FormatException('Empty media segment');
          if (bounded && bytes != length) {
            throw const HttpException('Incomplete prefetched segment');
          }
          ended = true;
          break;
        }
        if (reader.current.isEmpty) continue;
        bytes += reader.current.length;
        prefix.add(reader.current);
      }
      return response;
    } catch (error) {
      failure = NativeMediaBridge._failureKind(error);
      await transfer.finish(reusable: false);
      return null;
    }
  }
}

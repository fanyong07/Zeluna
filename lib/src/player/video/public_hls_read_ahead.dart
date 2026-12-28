part of 'native_media_transport_io.dart';

// Use the final, cleaned VOD timeline. Never rewrite timestamps or rely on
// target duration, which is a maximum and drifts over a long episode.
int? _resumeSegmentIndex(String playlist, Duration position) {
  var elapsed = 0.0;
  var index = 0;
  for (final raw in const LineSplitter().convert(playlist)) {
    final line = raw.trim();
    if (!line.startsWith('#EXTINF:')) continue;
    final seconds = hlsSegmentSeconds(line);
    if (seconds == null) return null;
    elapsed += seconds * Duration.microsecondsPerSecond;
    if (!elapsed.isFinite) return null;
    if (elapsed.round() > position.inMicroseconds) {
      return index > 2 ? index : null;
    }
    index++;
  }
  return null;
}

/// One cursor per media playlist. Interleaved audio must not reset the
/// video decoder's continuity or evict its immediately following segment.
final class _HlsCursor {
  bool first = true;
  bool waitForSelection = false;
  bool coversReserve = false;
  bool singleRendition = true;
  _Resource? opening;
  bool missingOpening = false;
  bool bodyLimited = false;
  int jump = 0;
  _Resource? seekMate;
  int demand = 0;
  _Resource? following;
  int _late = 0;
  int _ready = 0;

  bool needsExtraRead(bool? wasReady) {
    if (wasReady == null) {
      _late = _ready = 0;
    } else if (wasReady) {
      if (_late < 2 || ++_ready >= 6) _late = 0;
    } else {
      if (_late < 2) _late++;
      _ready = 0;
    }
    return _late >= 2;
  }
}

enum _SegmentHit { cold, waiting, prefix, complete }

/// Only completed demand reads count. A complete hit has every byte ready
/// before the decoder asks. A queued GET is not necessarily a cache hit.
final class HlsDeliveryStats {
  final _counts = List<int>.filled(_SegmentHit.values.length, 0);
  int get complete => _counts[_SegmentHit.complete.index];
  int get prefix => _counts[_SegmentHit.prefix.index];
  int get waiting => _counts[_SegmentHit.waiting.index];
  int get served => _counts.fold(0, (sum, n) => sum + n);
  void _record(_SegmentHit hit) => _counts[hit.index]++;
}

// Only a completed check or one receiving bytes can shorten a real open.
// Never put both a speculative timeout and a demand timeout on its path.
final class _OpeningProof {
  late final Future<String?> result;
  _Transfer? active;

  Future<String?> take() async {
    final pending = active;
    if (pending != null) await pending.joinOpening(result);
    if (active == null) return result;
    discard();
    return null;
  }

  void discard() {
    final transfer = active;
    if (transfer != null) unawaited(transfer.cancel());
  }
}

extension _PublicHlsSegments on NativeMediaBridge {
  static const _maxPending = 3;

  bool _openingRejected(
    Uri uri,
    http.StreamedResponse response, {
    required bool manifest,
  }) {
    final failure = MediaTransportFailure(
      MediaTransportFailureKind.http,
      manifest: manifest,
      status: response.statusCode,
    );
    final retry = response.headers['retry-after'];
    if (!failure.denied && retry == null) return false;
    _openingDenied = true;
    _backoff.record(uri, failure, retryAfter: retry);
    _prefetchDenials[uri.origin] = failure;
    return true;
  }

  Future<void> _prepareHlsOpening(
    Uri root,
    String playlistId,
    Map<String, String> headers,
    VerifiedVodManifests plan,
  ) async {
    final transfer = _Transfer(this);
    VerifiedVodManifests? warmed;
    final done = Completer<void>();
    var requested = false;
    _joinOpening = () async {
      requested = true;
      await transfer.joinOpening(done.future);
      if (!done.isCompleted) unawaited(transfer.cancel());
    };
    try {
      warmed = await plan
          .refreshForOpening((uri, exact) async {
            if (transfer.cancelled) throw const HttpException('Cancelled');
            final response = await transfer.client.send(
              http.Request('GET', uri)..headers.addAll(exact),
            );
            if (transfer.cancelled) {
              throw const HttpException('Cancelled');
            }
            _openingRejected(uri, response, manifest: true);
            return response;
          }, transfer.openingByte)
          .timeout(_AheadRead.idle);
      if (warmed != null && !transfer.cancelled) {
        _verifiedVod = warmed;
      }
    } catch (_) {
      return;
    } finally {
      _joinOpening = null;
      done.complete();
      if (warmed == null) {
        await transfer.cancel();
      } else {
        await transfer.finish(reusable: true);
      }
      _transfers.remove(transfer);
    }
    if (requested || transfer.cancelled || warmed == null) return;
    final lead = warmed.opening;
    if (lead == null || !_supportsReadAhead(lead.text, lead.media)) {
      return;
    }
    final checks = openingBreakChecks(lead.text, lead.media);
    if (checks == null) return;
    if (checks.isNotEmpty) {
      final proofs = _openingProofs = <Uri, _OpeningProof>{};
      for (final target in checks) {
        final proof = proofs[target] = _OpeningProof();
        proof.result = _publicSegmentDigest(
          lead.media,
          target,
          headers,
          staging: proof,
        );
      }
    }
    final mediaId = lead.media == root
        ? playlistId
        : _register(lead.media, headers, playlist: true);
    final key = _register(
      lead.first,
      headers,
      track: _resources[mediaId]!.cursor,
      occurrence: '$mediaId:0',
    );
    _queueAhead(_resources[key]!, 'bytes=0-', opening: true);
  }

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
    bool opening = false,
    _Transfer? lease,
  }) {
    final transfer = lease ?? _Transfer(this);
    final read = _AheadRead(transfer, range, opening: opening);
    if (claimed) read.claim();
    read.ready = read.start(segment, _policy, backoff: _backoff).then((
      response,
    ) {
      if (!read.claimed && read.held != null && _pending[segment] == read) {
        _dropAhead(_pending.remove(segment)!);
        return null;
      }
      // Until settlement this clock measures first-byte silence. After it,
      // a failed prefetch is already spending its retry delay in the queue.
      read.settled = true;
      read.age.reset();
      if (opening &&
          !read.claimed &&
          !transfer.cancelled &&
          response != null &&
          read.prefix.isNotEmpty) {
        final until = _verifiedVod?.openingExpiry;
        if (until != null) _segmentEvents?.send((hlsReadyUntil: until));
      }
      if (!read.claimed &&
          !transfer.cancelled &&
          response?.statusCode != 200 &&
          response?.statusCode != 206) {
        final failure = read.asFailure(response);
        final delay = response?.headers['retry-after'];
        if (failure.denied || delay != null) {
          _backoff.record(segment.uri, failure, retryAfter: delay);
          final origin = segment.uri.origin;
          _prefetchDenials[origin] = failure;
          _forgetRecent();
          for (final entry in _pending.entries.toList()) {
            if (entry.key.uri.origin == origin) {
              _pending.remove(entry.key);
              _dropAhead(entry.value);
            }
          }
        }
      }
      return response;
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
    required bool deferTail,
  }) {
    if (!_backoff.canPrefetch(current.uri)) return;
    final track = current.track!;
    final extra = track.needsExtraRead(wasReady);
    final next = resumeLead ?? current.next;
    final following = next?.next;
    final targets = [next, following, if (extra) following?.next];
    for (final entry in _pending.entries.toList()) {
      if (entry.key.track != track) continue;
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
      // A cold jump into long segments needs at most the next TS to
      // rebuild the playback reserve. Let those two share the connection
      // first. Keep any already queued reads and refill on the next GET.
      if (deferTail && target != next) break;
      _queueAhead(target, range);
    }
  }

  void _queueAhead(_Resource target, String? range, {bool opening = false}) {
    if (_pending.containsKey(target) || !_backoff.canPrefetch(target.uri)) {
      return;
    }
    // Keep the same total cap as a single late video stream. A new track
    // may borrow one slot from a peer's distant tail, never its first read.
    if (_pending.length >= _maxPending) {
      if (_pending.keys.any((item) => item.track == target.track)) return;
      final victim = _pending.keys
          .where((item) => item.track!.following != item)
          .lastOrNull;
      if (victim == null) return;
      _dropAhead(_pending.remove(victim)!);
    }
    if (_pending.length >= _maxPending - 1) _forgetRecent();
    final through = opening ? _verifiedVod?.openingExpiry : null;
    if (opening && through == null) return;
    final read = _openSegment(target, range, claimed: false, opening: opening);
    _pending[target] = read;
    // Slow 10-22s transfers used to evict the *following* completed
    // segment before the decoder could claim it. Bound paused sessions
    // while allowing one slow transfer plus the normal look-ahead window.
    read.expiry = Timer(
      through?.difference(DateTime.now()) ?? const Duration(seconds: 45),
      () {
        if (_pending[target] == read) {
          _pending.remove(target);
          _dropAhead(read);
        }
      },
    );
  }

  static const _recentWindow = Duration(seconds: 1);

  void _forgetRecent() {
    _recent?.expiry.cancel();
    _recent = null;
  }

  // The demuxer cannot seek into the final group of pictures until it has
  // the next key frame. It can immediately reopen an already delivered TS.
  // Keep one whole prefix in an unused read-ahead slot, without a lease.
  void _rememberSegment(
    _Resource resource,
    _AheadRead read,
    http.StreamedResponse response,
  ) {
    _forgetRecent();
    final length = response.contentLength;
    final mime = response.headers['content-type']?.split(';').first;
    if (_disposed ||
        _pausePrefetch ||
        _pending.length >= _maxPending ||
        !_backoff.canPrefetch(resource.uri) ||
        resource.track != _singleTrack ||
        _verifiedVod?.supportsOpening != true ||
        read.opening ||
        length == null ||
        length < 188 * 3 ||
        length > _AheadRead._completeLimit ||
        length % 188 != 0 ||
        response.request?.url != resource.uri ||
        mime?.trim().toLowerCase() != 'video/mp2t' ||
        !VerifiedVodManifests.isPlainResource(resource.uri, resource.headers) ||
        response.headers['cache-control']?.contains('max-age=') != true ||
        !VerifiedVodManifests.canStageBody(response) ||
        (response.statusCode == 206
            ? response.headers['content-range'] !=
                  'bytes 0-${length - 1}/$length'
            : response.headers.containsKey('content-range'))) {
      return;
    }
    // An HTTP success can still contain a challenge page or a truncated
    // payload. Check packet boundaries across chunks, without joining them.
    var offset = 0;
    for (final bytes in read.prefix) {
      for (var i = (-offset) % 188; i < bytes.length; i += 188) {
        if (bytes[i] != 0x47) return;
      }
      offset += bytes.length;
    }
    if (offset != length) return;
    _recent = (
      resource: resource,
      range: read.range,
      response: http.StreamedResponse(
        Stream.fromIterable(read.prefix),
        response.statusCode,
        headers: {
          for (final name in NativeMediaBridge._mediaHeaders)
            name: ?response.headers[name],
        },
        contentLength: length,
      ),
      since: Stopwatch()..start(),
      expiry: Timer(_recentWindow, _forgetRecent),
    );
  }

  Future<void> _serveSegment(
    HttpRequest request,
    _Resource resource,
    String? range,
  ) async {
    // libmpv reads the header at zero before jumping to --start. Spend the
    // same two speculative slots on the keyframe lead and the requested
    // segment. A direct seek or a second open cannot inherit this hint.
    final track = resource.track!;
    final demand = ++track.demand;
    final resumeLead = track.first ? resource.resumeLead : null;
    track.first = false;
    if (_firstSegment) {
      _firstSegment = false;
      _segmentEvents?.send((firstRange: range != null));
    }
    final recent = _recent;
    if (recent != null &&
        (recent.resource.next != resource ||
            track.following != resource ||
            recent.range != range)) {
      _forgetRecent();
      if (recent.resource == resource &&
          recent.range == range &&
          track == _singleTrack &&
          recent.since.elapsed < _recentWindow &&
          _verifiedVod?.supportsOpening == true &&
          !_pausePrefetch &&
          _backoff.canPrefetch(resource.uri)) {
        track.following = resource.next;
        final out = request.response;
        try {
          out.headers.set('cache-control', 'no-store');
          out.statusCode = recent.response.statusCode;
          NativeMediaBridge._copyMediaHeaders(recent.response, out);
          await out.addStream(recent.response.stream);
          await out.close();
          // Local delivery must not refresh the upstream progress timer.
          deliveries._record(_SegmentHit.complete);
          _segmentEvents?.send(_SegmentHit.complete);
        } catch (_) {
          // The decoder abandoned a local read. No origin failed.
          await NativeMediaBridge._reject(request, 502);
        }
        return;
      }
    }
    var prepared = _pending.remove(resource);
    prepared?.expiry?.cancel();
    if (prepared != null &&
        (prepared.range != range ||
            prepared.opening && _verifiedVod?.openingConsumed != true)) {
      _dropAhead(prepared);
      prepared = null;
    }
    if (prepared != null && prepared.opening) {
      if (!prepared.settled) {
        prepared.claim();
        await prepared.transfer.joinOpening(prepared.ready);
      }
      if (!prepared.settled ||
          prepared.transfer.cancelled ||
          _verifiedVod?.openingConsumed != true) {
        _dropAhead(prepared);
        if (_disposed) return;
        prepared = null;
      } else {
        _segmentEvents?.send((
          openingBytes: prepared.prefix.fold<int>(0, (n, c) => n + c.length),
        ));
      }
    }
    final wasReady = prepared?.settled;
    final hit = switch (prepared) {
      null => _SegmentHit.cold,
      _AheadRead(ended: true) => _SegmentHit.complete,
      _AheadRead(settled: true, prefix: final p) when p.isNotEmpty =>
        _SegmentHit.prefix,
      _ => _SegmentHit.waiting,
    };
    final restoring = prepared == null && !_backoff.canPrefetch(resource.uri);
    // Never hold a cold start, a seek, or a low-buffer request. On an
    // uninterrupted forward read, a short wait can keep a truncated TS
    // away from FFmpeg and leave room for the existing one fresh GET.
    // Windows probes each variant's first segment, even discarded ones.
    // A repeated probe is not a selection. Only sequential demand or a
    // known resume target should borrow bandwidth for this track.
    final following = identical(track.following, resource);
    if (following || resumeLead != null) track.waitForSelection = false;
    final protect =
        following &&
        _hasPlaybackReserve &&
        (range == null || range == 'bytes=0-');
    // Windows can request two adjacent segments before a seek settles.
    // Limit each to one speculative successor when earlier corrections
    // competed for bandwidth. Neither decoder request ever waits here.
    if (!following) track.jump = demand;
    final second = following && prepared != null && track.seekMate == resource;
    track.seekMate = null;
    final timing =
        _hadHlsCorrection &&
            !following &&
            prepared == null &&
            resource.longPart &&
            resource.next?.longPart == true
        ? (Stopwatch()..start())
        : null;
    track.following = resource.next;
    final claimClock = protect ? (Stopwatch()..start()) : null;
    var read = prepared ?? _openSegment(resource, range, claimed: true);
    read.claim(claimClock);
    final out = request.response;
    out.done.whenComplete(() => read.transfer.cancel()).ignore();
    var complete = false;
    var retried = false;
    var lostPeer = false;
    try {
      // A connection can go silent before the first byte. Move the one
      // permitted retry forward only for a starving, current decoder GET.
      // Never splice bodies or turn an early denial into a second request.
      Future<http.StreamedResponse?> stillWaiting() async {
        if (read.settled ||
            read.opening ||
            read.prefix.isNotEmpty ||
            read.restricted ||
            track.waitForSelection ||
            demand != track.demand ||
            _hasPlaybackReserve ||
            !(VerifiedVodManifests.isPlainResource(
                  resource.uri,
                  resource.headers,
                ) ||
                NativeMediaTransport._publicPageHeaders(
                  resource.uri,
                  resource.headers,
                ))) {
          return read.ready;
        }
        final lease = _beginReadTrial(read.transfer, resource.uri, null);
        if (lease == null) return read.ready;
        retried = true;
        _segmentEvents?.send('retry');
        final spare = _openSegment(
          resource,
          range,
          claimed: true,
          lease: lease,
        );
        out.done.whenComplete(lease.cancel).ignore();
        final trySpare = await Future.any([
          read.ready.then(read.canRetry),
          spare.ready.then((_) => true),
        ]);
        if (trySpare && spare.canSupersede(await spare.ready)) {
          _dropAhead(read);
          read = spare;
        } else {
          lostPeer = spare.lostBeforeData;
          _dropAhead(spare);
        }
        return read.ready;
      }

      // Pre-fetch time already counts. Never start a second reader until
      // the decoder actually requests this segment.
      var response = await (read.settled || !_readAhead
          ? read.ready
          : read.ready.timeout(
              _PublicMediaRelay._stall - read.age.elapsed,
              onTimeout: stillWaiting,
            ));
      if (read.transfer.cancelled) return;
      // A failed GET can make the demuxer skip a whole segment, even when
      // minutes of frames are already buffered. Allow just one fresh GET,
      // and only before any headers or bytes reach the decoder.
      if (!retried && read.canRetry(response)) {
        lostPeer = read.lostBeforeData;
        await read.transfer.finish(reusable: false);
        final remaining = const Duration(milliseconds: 320) - read.age.elapsed;
        if (remaining > Duration.zero) await Future<void>.delayed(remaining);
        if (read.transfer.cancelled) return;
        if (_backoff.isBlocked(resource.uri)) {
          await NativeMediaBridge._reject(request, 403);
          return;
        }
        _transfers.remove(read.transfer);
        retried = true;
        _segmentEvents?.send('retry');
        read = _openSegment(resource, range, claimed: true);
        read.claim(claimClock);
        response = await read.ready;
        if (read.transfer.cancelled) return;
      }
      final blocked = read.held ?? response?.request?.url;
      if (blocked != null &&
          blocked != resource.uri &&
          (read.held != null || _backoff.isBlocked(blocked))) {
        final denial = _prefetchDenials.remove(blocked.origin);
        if (denial != null) _notifyFailure(denial.asBlockedSegment());
        await _deferSegment(request);
        return;
      }
      // This one segment is followed by direct decoder URLs. A partial
      // response cannot stand in for the whole opening segment.
      if (!_readAhead &&
          response != null &&
          (response.statusCode == 200 || response.statusCode == 206) &&
          (!read.canSupersede(response) || read.startsWithDocument)) {
        read.failure = MediaTransportFailureKind.manifest;
        response = null;
      }
      if (response == null ||
          (response.statusCode != 200 && response.statusCode != 206)) {
        // libavformat can treat a failed first GET as a valid start at
        // segment two. Fence this open before notifying the player.
        if ((!_readAhead || demand == 1 && lostPeer && read.lostBeforeData) &&
            track.demand == demand &&
            track.singleRendition &&
            resource == track.opening &&
            _resumePosition == Duration.zero &&
            _delivered == 0) {
          track.missingOpening = true;
        }
        final failure = read.asFailure(
          response,
          openingMissing: track.missingOpening,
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
      // A slow reply from before a seek may still serve its own request,
      // but it must not evict the new position's queue or open old segments.
      final first = timing?.elapsedMilliseconds;
      final measure =
          first != null &&
          !retried &&
          (response.contentLength ?? 0) >= 512 * 1024 &&
          response.contentLength! <= _AheadRead._completeLimit;
      if (!_pausePrefetch &&
          demand == track.demand &&
          !track.waitForSelection) {
        final pair = measure && demand > 1 && track.bodyLimited;
        if (pair) track.seekMate = resource.next;
        _prime(
          resource,
          range,
          wasReady: retried ? null : wasReady,
          resumeLead: resumeLead,
          deferTail:
              pair ||
              second ||
              demand > 1 &&
                  !following &&
                  prepared == null &&
                  track == _singleTrack &&
                  track.coversReserve,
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
          comparisonEndpoint: read.comparisonEndpoint,
          exhausted: read.ended,
        ),
      );
      complete = true;
      if (!read.transfer.cancelled) {
        if (measure && demand == track.jump) {
          // Avoid deferring requests on small files or when starting
          // the next connection costs more than finishing the body.
          final body = timing!.elapsedMilliseconds - first;
          track.bodyLimited = body >= max(500, first * 2);
        }
        _pauseReason = null;
        if (restoring) _backoff.recordSuccess(resource.uri);
        if (read.restoring case final endpoint?
            when response.request?.url == endpoint) {
          _backoff.recordSuccess(endpoint);
          _prefetchDenials.remove(endpoint.origin);
        }
        if (retried) _segmentEvents?.send('recovered');
        if (demand == track.demand && prepared == read && following) {
          _rememberSegment(resource, read, response);
        }
        final result = retried ? _SegmentHit.cold : hit;
        deliveries._record(result);
        _segmentEvents?.send(result);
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

// A redirected GET is never an opening or replay proof. For a demanded
// transfer only, remember whether every checked hop kept exactly the same
// public page context. The existing policy client still owns every request.
final class _SegmentHops extends http.BaseClient {
  _SegmentHops(this._read, this._get, this._backoff, this._allowed);
  final _AheadRead _read;
  final http.Request _get;
  final SegmentBackoff _backoff;
  bool _allowed;

  static bool matches(
    http.BaseRequest? sent,
    Uri endpoint,
    Map<String, String> headers,
  ) =>
      sent != null &&
      sent.method == 'GET' &&
      sent.url == endpoint &&
      sent.headers.length == headers.length &&
      headers.entries.every((e) => sent.headers[e.key] == e.value);

  static final _safeDirective = RegExp(
    r'^(?:public|(?:s-maxage|max-age)=\d{1,10}|immutable)$',
  );
  static bool unrestricted(http.BaseResponse response) {
    final h = response.headers;
    return !h.keys.any(
          (n) => n != n.toLowerCase() || isSensitiveNetworkHeader(n),
        ) &&
        !const [
          'vary',
          'pragma',
          'content-encoding',
          'www-authenticate',
          'proxy-authenticate',
          'retry-after',
          'set-cookie2',
        ].any(h.containsKey) &&
        (h['cache-control']
                ?.toLowerCase()
                .split(',')
                .every((s) => _safeDirective.hasMatch(s.trim())) ??
            true);
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest hop) async {
    // Cool down the responding origin only. A different public CDN behind
    // the same playlist remains independently usable.
    if (hop.url != _get.url && !_backoff.canPrefetch(hop.url)) {
      if (!_read.claimed || _backoff.isBlocked(hop.url)) {
        _read.held = hop.url;
        throw const _SegmentOnHold();
      }
      _read.restoring = hop.url;
    }
    final response = await _read.transfer.client.send(hop);
    final public = unrestricted(response);
    if (!public ||
        response.isRedirect ||
        response.headers.containsKey('location')) {
      _read.restricted = true;
    }
    _allowed =
        _allowed &&
        matches(response.request, hop.url, _get.headers) &&
        VerifiedVodManifests.isPlainResource(hop.url, const {}) &&
        public;
    return response;
  }

  Uri? endpoint(http.StreamedResponse response) {
    final url = response.request?.url;
    if (!_allowed ||
        response.isRedirect ||
        url == _get.url ||
        response.statusCode != 206 ||
        response.headers.containsKey('location')) {
      return null;
    }
    final range = VerifiedMediaRange.parse(response);
    return range != null && range.first == 0 && range.last + 1 == range.total
        ? url
        : null;
  }
}

final class _SegmentOnHold implements Exception {
  const _SegmentOnHold();
}

/// The decoder can claim a pending read at any time. Only the current chunk
/// must finish before streaming begins. Larger segments pause at the limit
/// rather than being re-downloaded or accumulated as one unbounded response.
final class _AheadRead {
  _AheadRead(this.transfer, this.range, {this.opening = false});
  final bool opening;
  Uri? comparisonEndpoint;
  Uri? held;
  Uri? restoring;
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

  final age = Stopwatch()..start();
  bool restricted = false;
  bool settled = false;
  MediaTransportFailureKind failure = MediaTransportFailureKind.unknown;
  bool ended = false;
  static const idle = Duration(seconds: 8);
  static const _partialLimit = 2 * 1024 * 1024;
  static const _completeLimit = 8 * 1024 * 1024;

  bool get lostBeforeData =>
      prefix.isEmpty &&
      (failure == MediaTransportFailureKind.connection ||
          failure == MediaTransportFailureKind.timeout);

  // Some hosts return their error page with status 200. Mislabelled TS
  // is common, so reject explicit documents, not the MIME type alone.
  bool get startsWithDocument {
    if (prefix.isEmpty) return false;
    final text = utf8
        .decode(prefix.first.take(128).toList(), allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    return text.startsWith('<!doctype html') ||
        text.startsWith('<html') ||
        text.startsWith('<?xml') ||
        text.startsWith('{"') ||
        text.startsWith('#extm3u');
  }

  MediaTransportFailure asFailure(
    http.StreamedResponse? response, {
    bool openingMissing = false,
  }) => MediaTransportFailure(
    response == null ? failure : MediaTransportFailureKind.http,
    manifest: false,
    status: response?.statusCode,
    openingMissing: openingMissing,
  );

  // Honour refusals and cooldowns. An empty or partial spare must never
  // displace an original GET that could still deliver the whole segment.
  bool canSupersede(http.StreamedResponse? response) {
    if (held != null || asFailure(response).denied) return true;
    if (response == null) return false;
    if (response.statusCode >= 400) {
      return response.headers.containsKey('retry-after');
    }
    if (prefix.isEmpty) return false;
    if (response.statusCode == 200) {
      return !response.headers.containsKey('content-range');
    }
    final span = mediaRange(response);
    return response.statusCode == 206 &&
        span != null &&
        span.first == 0 &&
        span.last + 1 == span.total;
  }

  bool canRetry(http.StreamedResponse? response) {
    if (response == null) {
      return failure == MediaTransportFailureKind.timeout ||
          failure == MediaTransportFailureKind.connection ||
          opening && failure == MediaTransportFailureKind.manifest;
    }
    return !response.headers.containsKey('retry-after') &&
        (const {408, 500, 502, 503, 504}.contains(response.statusCode) ||
            opening &&
                const {301, 302, 303, 307, 308}.contains(response.statusCode));
  }

  Future<http.StreamedResponse?> start(
    _Resource segment,
    NetworkRequestPolicy policy, {
    bool openingFile = false,
    SegmentBackoff? backoff,
  }) async {
    try {
      // File redirects must wait for the decoder and go through the same
      // policy as any ordinary seek. Nothing is followed speculatively.
      final request = http.Request('GET', segment.uri)
        ..headers.addAll(segment.headers);
      request.headers['Accept-Encoding'] = 'identity';
      if (range != null) request.headers['Range'] = range!;
      final hops = openingFile || opening
          ? null
          : _SegmentHops(
              this,
              request,
              backoff!,
              range == 'bytes=0-' &&
                  segment.track?.singleRendition == true &&
                  NativeMediaTransport._publicPageHeaders(
                    segment.uri,
                    segment.headers,
                  ) &&
                  VerifiedVodManifests.isPlainResource(segment.uri, {
                    for (final e in segment.headers.entries)
                      if (e.key.toLowerCase() != 'origin') e.key: e.value,
                  }),
            );
      final client = hops == null
          ? transfer.client
          : RedirectingNetworkHttpClient(
              inner: hops,
              policy: policy,
              ownsInner: false,
            );
      final response = await client.send(request).timeout(idle);
      comparisonEndpoint = hops?.endpoint(response);
      final reader = transfer.attach(response);
      if (reader == null) return null;
      if (response.statusCode != 200 && response.statusCode != 206) {
        return response;
      }
      if (opening &&
          (response.request?.url != segment.uri ||
              (response.statusCode == 206
                  ? !(response.headers['content-range'] ?? '').startsWith(
                      'bytes 0-',
                    )
                  : response.headers.containsKey('content-range')))) {
        throw const FormatException('Invalid opening segment range');
      }
      // Do not park a restricted GET or its socket until the transition.
      if (opening && !VerifiedVodManifests.canStageBody(response)) {
        await transfer.cancel();
        return null;
      }
      if (openingFile &&
          (response.headers['content-type']
                      ?.split(';')
                      .first
                      .trim()
                      .toLowerCase() !=
                  'video/mp4' ||
              response.headers.containsKey('set-cookie') ||
              RegExp(
                r'no-store|private',
                caseSensitive: false,
              ).hasMatch(response.headers['cache-control'] ?? ''))) {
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
      final limit = openingFile
          ? 384 * 1024
          : !opening && bounded
          ? _completeLimit
          : _partialLimit;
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
        if (opening) transfer.openingByte();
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

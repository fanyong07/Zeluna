part of 'native_media_transport_io.dart';

// The original response may already be on the loopback socket. Carry only
// the continuation's status and delay to the same backoff policy as a GET.
final class _ResumeHttpFailure implements Exception {
  const _ResumeHttpFailure(this.status, this.retryAfter);
  final int status;
  final String? retryAfter;
}

typedef _ReadTrial = ({Uint8List bytes, bool rescue});

extension _PublicMediaRelay on NativeMediaBridge {
  // At most one comparison per minute per open, using the same request
  // limits, connection pool, representation and origin as the current read.
  bool _canCompareRedirect(Uri? endpoint) {
    if (endpoint == null) return !_pausePrefetch;
    // A network reset suspends speculation. The next actively requested
    // segment can still compare a validated tail after sustained starvation.
    return (!_pausePrefetch ||
            _pauseReason == MediaTransportFailureKind.connection) &&
        !_hasPlaybackReserve &&
        _backoff.canPrefetch(endpoint);
  }

  _Transfer? _beginReadTrial(_Transfer active, Uri target, Uri? endpoint) {
    if (_disposed ||
        active.cancelled ||
        !_canCompareRedirect(endpoint) ||
        !_backoff.canPrefetch(target) ||
        _transfers.length >= NativeMediaBridge.maxConcurrentRequests ||
        _readTrialCooldown.isRunning &&
            _readTrialCooldown.elapsed < const Duration(minutes: 1)) {
      return null;
    }
    _readTrialCooldown
      ..reset()
      ..start();
    final trial = _Transfer(_leaseClient(), _releaseClient);
    _transfers.add(trial);
    return trial;
  }

  bool get _hasPlaybackReserve =>
      _healthyBuffer.isRunning &&
      _healthyBuffer.elapsed < const Duration(seconds: 5);

  static const _stall = Duration(seconds: 2);

  Future<_ReadTrial?> _readTrialBurst(
    _Transfer active,
    _Transfer trial,
    Uri target,
    Map<String, String> headers,
    VerifiedMediaRange expected,
    int offset, {
    required bool segment,
    Uri? comparisonEndpoint,
    Stopwatch? fileWait,
  }) async {
    final range = expected.continuationHeaders(offset);
    if (range == null) return null;
    final limit = Duration(seconds: segment ? 3 : 4);
    final elapsed = Stopwatch()..start();
    try {
      final endpoint = comparisonEndpoint ?? target;
      final request = http.Request('GET', endpoint)
        ..headers.addAll(headers)
        ..headers.addAll(range);
      final tail = await trial.client.send(request).timeout(limit);
      final reader = trial.reader = StreamIterator(tail.stream);
      if (_disposed || active.cancelled || trial.cancelled) return null;
      if (tail.statusCode >= 400 || tail.headers.containsKey('retry-after')) {
        final failure = MediaTransportFailure(
          MediaTransportFailureKind.http,
          manifest: false,
          status: tail.statusCode,
        );
        final retryAfter = tail.headers['retry-after'];
        _backoff.record(endpoint, failure, retryAfter: retryAfter);
        if (comparisonEndpoint != null && !_backoff.canPrefetch(endpoint)) {
          _prefetchDenials[endpoint.origin] = failure;
        }
        return null;
      }
      if (tail.request?.url != endpoint ||
          !expected.accepts(tail, offset) ||
          comparisonEndpoint != null &&
              (!_SegmentHops.matches(tail.request, endpoint, {
                    ...headers,
                    ...range,
                  }) ||
                  tail.isRedirect ||
                  tail.headers.containsKey('location') ||
                  !_SegmentHops.unrestricted(tail))) {
        return null;
      }
      final admitted = fileWait != null && _Mp4Index.eligible(tail, target);
      final burst = BytesBuilder(copy: false);
      final size = segment
          ? FileReadComparison.segmentBurstBytes
          : FileReadComparison.burstBytes;
      final headersAt = elapsed.elapsed;
      const window = Duration(milliseconds: 1500);
      final first = headersAt + window;
      final fast = first < limit ? first : limit;
      // Connection setup and a sustained body sample have separate limits.
      // Keep the original deadline for every single-burst win.
      var deadline = comparisonEndpoint != null
          ? first
          : segment
          ? fast
          : limit;
      var midpoint = false;
      var required = size;
      var rescue = false;
      while (burst.length < required) {
        final left = deadline - elapsed.elapsed;
        if (left <= Duration.zero || !await reader.moveNext().timeout(left)) {
          return null;
        }
        if (_disposed || active.cancelled || trial.cancelled) return null;
        // A moving file reader can no longer be replaced after 2.4 s.
        // Stop duplicate traffic then. A completely silent one may use the
        // remaining trial time, with the same full burst and overlap checks.
        if (!segment &&
            elapsed.elapsed - headersAt > const Duration(milliseconds: 2400)) {
          if (!admitted ||
              _hasPlaybackReserve ||
              !fileWait.isRunning ||
              fileWait.elapsed < _stall) {
            return null;
          }
          rescue = true;
        }
        if (reader.current.isEmpty) continue;
        if (burst.length + reader.current.length > size + 512 * 1024) {
          return null;
        }
        final before = burst.length;
        burst.add(reader.current);
        if (comparisonEndpoint == null) continue;
        // A slower challenger has to prove sustained progress while the
        // current reader keeps delivering. Each 160 KiB must fit one
        // window. Demand a third sample for late wins. A brief burst,
        // a recovering reader or a full playback reserve stops the trial.
        final now = elapsed.elapsed;
        if (now > deadline || _hasPlaybackReserve) return null;
        if (before < size ~/ 2 &&
            burst.length >= size ~/ 2 &&
            burst.length <= size - FileReadComparison.minimumLead) {
          midpoint = true;
          deadline = now + window;
        } else if (before < size && burst.length >= size && now > fast) {
          if (!midpoint) return null;
          required = min(size + size ~/ 2, tail.contentLength!);
          if (burst.length != tail.contentLength &&
              required - burst.length < FileReadComparison.minimumLead) {
            return null;
          }
          deadline = now + window;
        }
      }
      final tooLate = elapsed.elapsed > deadline;
      if (tooLate || !_backoff.canPrefetch(target)) {
        return null;
      }
      return (bytes: burst.takeBytes(), rescue: rescue);
    } catch (_) {
      // This optional comparison never discards a working connection.
      return null;
    }
  }

  // Count demand reads only. A background segment, manifest or advertisement
  // check must never keep a stalled open alive. Coalesce worker messages even
  // when a local cache supplies hundreds of chunks in a single burst.
  void _recordDelivery(int bytes) {
    _delivered += bytes;
    if (_segmentEvents == null) return;
    if (_delivered - _reported < 32 * 1024 ||
        _deliveryInterval.isRunning &&
            _deliveryInterval.elapsedMilliseconds < 400) {
      return;
    }
    _reported = _delivered;
    _deliveryInterval
      ..reset()
      ..start();
    _segmentEvents!.send((deliveredKiB: deliveredKiB));
  }

  // A decoder can still have minutes of usable frames when the CDN drops
  // a connection. Preserve the current open. Continue only at the exact
  // byte offset of the same representation on the same validated endpoint.
  Stream<List<int>> _streamPublicMedia(
    _Transfer transfer,
    Uri target,
    Map<String, String> headers,
    http.StreamedResponse response,
    Iterable<List<int>> prefix, {
    bool segment = false,
    Uri? comparisonEndpoint,
    bool exhausted = false,
    bool compareFile = false,
    _Mp4Stream? handoff,
    int handoffOffset = 0,
  }) async* {
    final expected = response.request?.url == target
        ? VerifiedMediaRange.parse(response)
        : null;
    // An approved final hop only permits a live, byte-compared read.
    // It cannot authorize an ordinary reconnect or satisfy a later request.
    final comparison = comparisonEndpoint == null
        ? expected
        : VerifiedMediaRange.parse(response);
    final idle = segment
        ? _AheadRead.idle
        : expected == null
        ? NativeMediaBridge._idleTimeout
        : const Duration(seconds: 15);
    var sent = handoffOffset;
    final budget = MediaResumeBudget(segment: segment);
    final window =
        comparison != null &&
            (segment
                ? comparisonEndpoint != null ||
                      VerifiedVodManifests.isPlainResource(target, headers)
                : compareFile && comparison.total >= 192 * 1024 * 1024)
        ? MediaReadWindow(segment: segment)
        : null;
    final waiting = window == null ? null : Stopwatch();
    var resumed = false;
    var rescueUntil = 0;
    List<int> previous = const [];
    for (final chunk in prefix) {
      if (transfer.cancelled || _disposed) return;
      sent += chunk.length;
      previous = chunk;
      handoff?.add(chunk);
      _recordDelivery(chunk.length);
      yield chunk;
    }
    while (!transfer.cancelled && !_disposed) {
      var reader = transfer.reader!;
      var compare = false;
      try {
        while (!exhausted) {
          waiting
            ?..reset()
            ..start();
          // Throughput samples cannot see a socket that never produces
          // another chunk. Race a *demanded* read, not a paused consumer.
          // Keep that read alive for the overlap check or a rejected trial.
          // A retained connection can go quiet after its queued bytes.
          // Race it only on actual startup demand, with the existing overlap
          // proof and cooldown. Keep the current bytes flowing if we lose.
          final opening =
              handoffOffset > 0 &&
              sent < 4096 * 1024 &&
              expected != null &&
              expected.total - sent >= FileReadComparison.burstBytes;
          Future<bool>? outstanding;
          if (!compare &&
              !resumed &&
              sent > 16384 &&
              previous.isNotEmpty &&
              (opening ||
                  window != null &&
                      window.canCompare(response.contentLength! - sent)) &&
              !_hasPlaybackReserve) {
            outstanding = reader.moveNext().timeout(idle);
            await outstanding.timeout(
              opening ? const Duration(milliseconds: 240) : _stall,
              onTimeout: () {
                compare = true;
                window?.requestComparison();
                return false;
              },
            );
          }
          // Once a comparison starts this head is no longer a single
          // uninterrupted read. Never hand it to a future socket.
          if (compare) handoff?.discard();
          if (handoff?.detached == true && (compare || outstanding == null)) {
            return;
          }
          final trial = compare
              ? _beginReadTrial(transfer, target, comparisonEndpoint)
              : null;
          if (trial == null) {
            final timeout = sent < rescueUntil ? _stall : idle;
            if (!await (outstanding ?? reader.moveNext().timeout(timeout))) {
              break;
            }
            waiting?.stop();
            if (transfer.cancelled || _disposed) return;
            previous = reader.current;
            handoff?.add(previous);
            if (handoff?.detached == true) return;
            sent += previous.length;
            _recordDelivery(previous.length);
            yield previous;
            compare =
                !resumed &&
                window != null &&
                window.record(
                  elapsed: waiting!.elapsed,
                  bytes: previous.length,
                  remaining: response.contentLength! - sent,
                );
          } else {
            var retiring = false;
            void retire() {
              if (retiring) return;
              retiring = true;
              // Keep counting the losing socket until cancellation completes.
              unawaited(
                trial.cancel().whenComplete(() => _transfers.remove(trial)),
              );
            }

            compare = false;
            try {
              // The current reader must keep feeding the decoder
              // while the new connection starts. Retain a bounded overlap
              // only until the comparison completes or the first read wins.
              final overlap = BytesBuilder(copy: false);
              overlap.add(previous.sublist(max(0, previous.length - 16384)));
              previous = const [];
              final fileWait =
                  !segment && !opening && _Mp4Index.eligible(response, target)
                  ? waiting
                  : null;
              final pending = _readTrialBurst(
                transfer,
                trial,
                target,
                headers,
                comparison!,
                sent - overlap.length,
                segment: segment,
                comparisonEndpoint: comparisonEndpoint,
                fileWait: fileWait,
              );
              final limit = segment
                  ? FileReadComparison.segmentBurstBytes
                  : FileReadComparison.burstBytes;
              // Each race owns exactly one upstream read. A rejected trial
              // must still deliver that read. A verified winner cancels it
              // as part of retiring the losing lease. Cap the number of
              // callbacks on the trial even for pathological tiny chunks.
              for (var i = 0; i < 128 && overlap.length < limit; i++) {
                // Count only time inside a demanded upstream read. Yielding
                // to a paused decoder is never evidence of a stalled CDN.
                if (outstanding == null) {
                  fileWait
                    ?..reset()
                    ..start();
                }
                final next = outstanding ?? reader.moveNext().timeout(idle);
                outstanding = null;
                final winner = await Future.any<Object?>([next, pending]);
                if (_disposed || transfer.cancelled) return;
                if (winner is _ReadTrial &&
                    !trial.cancelled &&
                    (comparisonEndpoint == null ||
                        _canCompareRedirect(comparisonEndpoint)) &&
                    _backoff.canPrefetch(target)) {
                  final tail = FileReadComparison.remainder(
                    overlap.takeBytes(),
                    winner.bytes,
                  );
                  if (tail != null && budget.claim(sent)) {
                    transfer.exchangeReader(trial);
                    retire();
                    reader = transfer.reader!;
                    resumed = true;
                    _segmentEvents?.send('resumed');
                    sent += tail.length;
                    // A late winner can also dry up just after its burst.
                    // Keep one burst under the existing stall deadline.
                    // Any continuation must still claim the same budget.
                    if (winner.rescue) {
                      rescueUntil = sent + FileReadComparison.burstBytes;
                    }
                    _recordDelivery(tail.length);
                    yield tail;
                    break;
                  }
                }
                if (winner is! bool) retire();
                if (!(winner is bool ? winner : await next)) {
                  exhausted = true;
                  break;
                }
                if (_disposed || transfer.cancelled) return;
                fileWait?.stop();
                final more = reader.current;
                sent += more.length;
                final stop =
                    winner is! bool ||
                    overlap.length + more.length >= limit ||
                    i == 127;
                if (stop) retire();
                _recordDelivery(more.length);
                yield more;
                if (stop) break;
                overlap.add(more);
              }
            } finally {
              retire();
            }
          }
        }
        if (sent == 0) throw const FormatException('Empty media response');
        if (comparison == null || sent == response.contentLength) return;
        if (expected == null) {
          throw const HttpException('Incomplete redirected segment');
        }
      } catch (error) {
        if (expected == null ||
            (error is! http.ClientException &&
                error is! IOException &&
                error is! TimeoutException)) {
          handoff?.discard();
          rethrow;
        }
      }
      if (transfer.cancelled || _disposed) return;
      if (handoff?.detached == true) return;
      // A reconstructed header or index cannot authorize a handoff.
      _mp4Stream?.discard();
      rescueUntil = 0;
      final continuation = expected.continuationHeaders(sent);
      if (continuation == null || !budget.claim(sent)) {
        throw const HttpException('Incomplete media response');
      }
      await reader.cancel();
      if (transfer.cancelled || _disposed) return;
      if (segment && _backoff.isBlocked(target)) {
        throw const HttpException('Segment requests suspended');
      }
      final request = http.Request('GET', target)
        ..headers.addAll(headers)
        ..headers.addAll(continuation);
      // The policy client disables redirects. Reject a changed entity, a
      // redirect or a CDN that ignored Range before forwarding any new bytes.
      late final http.StreamedResponse remaining;
      try {
        remaining = await transfer.client.send(request).timeout(idle);
      } catch (_) {
        // A cancelled async generator can no longer report an error to its
        // subscriber. A late socket-close from that request belongs to it.
        if (transfer.cancelled || _disposed) return;
        rethrow;
      }
      transfer.reader = StreamIterator(remaining.stream);
      if (transfer.cancelled || _disposed) {
        await transfer.reader!.cancel();
        return;
      }
      if (remaining.statusCode >= 400) {
        throw _ResumeHttpFailure(
          remaining.statusCode,
          remaining.headers['retry-after'],
        );
      }
      if (remaining.request?.url != target ||
          !expected.accepts(remaining, sent)) {
        throw const HttpException('Media changed during resume');
      }
      exhausted = false;
      resumed = true;
      _segmentEvents?.send('resumed');
    }
  }
}

part of 'native_media_transport_io.dart';

// The original response may already be on the loopback socket. Carry only
// the continuation's status and delay to the same backoff policy as a GET.
final class _ResumeHttpFailure implements Exception {
  const _ResumeHttpFailure(this.status, this.retryAfter);
  final int status;
  final String? retryAfter;
}

extension _PublicMediaRelay on NativeMediaBridge {
  // At most one comparison per minute per open, using the same request
  // limits, connection pool, representation and origin as the current read.
  _Transfer? _beginReadTrial(_Transfer active, Uri target) {
    if (_disposed ||
        active.cancelled ||
        _pausePrefetch ||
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

  Future<Uint8List?> _readTrialBurst(
    _Transfer active,
    _Transfer trial,
    Uri target,
    Map<String, String> headers,
    VerifiedMediaRange expected,
    int offset, {
    required bool segment,
  }) async {
    final range = expected.continuationHeaders(offset);
    if (range == null) return null;
    final limit = Duration(seconds: segment ? 3 : 4);
    final elapsed = Stopwatch()..start();
    try {
      final request = http.Request('GET', target)
        ..headers.addAll(headers)
        ..headers.addAll(range);
      final tail = await trial.client.send(request).timeout(limit);
      final reader = trial.reader = StreamIterator(tail.stream);
      if (_disposed || active.cancelled || trial.cancelled) return null;
      if (tail.statusCode >= 400 || tail.headers.containsKey('retry-after')) {
        _backoff.record(
          target,
          MediaTransportFailure(
            MediaTransportFailureKind.http,
            manifest: false,
            status: tail.statusCode,
          ),
          retryAfter: tail.headers['retry-after'],
        );
        return null;
      }
      if (tail.request?.url != target || !expected.accepts(tail, offset)) {
        return null;
      }
      final burst = BytesBuilder(copy: false);
      final size = segment
          ? FileReadComparison.segmentBurstBytes
          : FileReadComparison.burstBytes;
      final headersAt = elapsed.elapsed;
      while (burst.length < size) {
        final left = limit - elapsed.elapsed;
        if (left <= Duration.zero || !await reader.moveNext().timeout(left)) {
          return null;
        }
        if (_disposed || active.cancelled || trial.cancelled) return null;
        if (reader.current.isEmpty) continue;
        if (burst.length + reader.current.length > size + 512 * 1024) {
          return null;
        }
        burst.add(reader.current);
      }
      if (elapsed.elapsed - headersAt >
              Duration(milliseconds: segment ? 1500 : 2400) ||
          !_backoff.canPrefetch(target)) {
        return null;
      }
      return burst.takeBytes();
    } catch (_) {
      // This optional comparison never discards a working connection.
      return null;
    }
  }

  // Count demand reads only. A background segment, manifest or advertisement
  // check must never keep a stalled open alive. Coalesce worker messages even
  // when a local cache supplies hundreds of chunks in a single burst.
  void _recordDelivery(int bytes) {
    if (_segmentEvents == null) return;
    _delivered += bytes;
    if (_delivered - _reported < 32 * 1024 ||
        _deliveryInterval.isRunning &&
            _deliveryInterval.elapsedMilliseconds < 400) {
      return;
    }
    _reported = _delivered;
    _deliveryInterval
      ..reset()
      ..start();
    _segmentEvents!.send((deliveredKiB: _delivered ~/ 1024));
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
    bool exhausted = false,
    bool compareFile = false,
  }) async* {
    final expected = response.request?.url == target
        ? VerifiedMediaRange.parse(response)
        : null;
    final idle = segment
        ? _AheadRead.idle
        : expected == null
        ? NativeMediaBridge._idleTimeout
        : const Duration(seconds: 15);
    var sent = 0;
    final budget = MediaResumeBudget(segment: segment);
    final window =
        expected != null &&
            (segment
                ? VerifiedVodManifests.isPlainResource(target, headers)
                : compareFile && expected.total >= 192 * 1024 * 1024)
        ? MediaReadWindow(segment: segment)
        : null;
    final waiting = window == null ? null : Stopwatch();
    var resumed = false;
    for (final chunk in prefix) {
      if (transfer.cancelled || _disposed) return;
      sent += chunk.length;
      _recordDelivery(chunk.length);
      yield chunk;
    }
    while (!transfer.cancelled && !_disposed) {
      var reader = transfer.reader!;
      try {
        while (!exhausted) {
          waiting
            ?..reset()
            ..start();
          if (!await reader.moveNext().timeout(idle)) break;
          waiting?.stop();
          if (transfer.cancelled || _disposed) return;
          final chunk = reader.current;
          sent += chunk.length;
          _recordDelivery(chunk.length);
          yield chunk;
          if (!resumed &&
              window != null &&
              window.record(
                elapsed: waiting!.elapsed,
                bytes: chunk.length,
                remaining: response.contentLength! - sent,
              )) {
            final trial = _beginReadTrial(transfer, target);
            if (trial == null) continue;
            try {
              // The current reader must keep feeding the decoder
              // while the new connection starts. Retain a bounded overlap
              // only until the comparison completes or the first read wins.
              final overlap = BytesBuilder(copy: false);
              overlap.add(chunk.sublist(max(0, chunk.length - 16384)));
              var done = false;
              final pending =
                  _readTrialBurst(
                    transfer,
                    trial,
                    target,
                    headers,
                    expected!,
                    sent - overlap.length,
                    segment: segment,
                  ).whenComplete(() {
                    done = true;
                  });
              final limit = segment
                  ? FileReadComparison.segmentBurstBytes
                  : FileReadComparison.burstBytes;
              while (!done && overlap.length < limit) {
                if (!await reader.moveNext().timeout(idle)) {
                  exhausted = true;
                  break;
                }
                if (_disposed || transfer.cancelled) return;
                final more = reader.current;
                sent += more.length;
                _recordDelivery(more.length);
                if (overlap.length + more.length <= limit) {
                  overlap.add(more);
                } else {
                  // The current reader has already caught up. Do not retain
                  // a large chunk or compare an incomplete overlap.
                  overlap.clear();
                  yield more;
                  break;
                }
                yield more;
              }
              if (!done || exhausted || overlap.isEmpty) continue;
              final burst = await pending;
              if (_disposed || transfer.cancelled) return;
              if (burst == null ||
                  trial.cancelled ||
                  !_backoff.canPrefetch(target)) {
                continue;
              }
              final tail = FileReadComparison.remainder(
                overlap.takeBytes(),
                burst,
              );
              if (tail == null || !budget.claim(sent)) continue;
              transfer.exchangeReader(trial);
              reader = transfer.reader!;
              resumed = true;
              exhausted = false;
              _segmentEvents?.send('resumed');
              sent += tail.length;
              _recordDelivery(tail.length);
              yield tail;
            } finally {
              await trial.cancel();
              _transfers.remove(trial);
            }
          }
        }
        if (sent == 0) throw const FormatException('Empty media response');
        if (expected == null || sent == response.contentLength) return;
      } catch (error) {
        if (expected == null ||
            (error is! http.ClientException &&
                error is! IOException &&
                error is! TimeoutException)) {
          rethrow;
        }
      }
      if (transfer.cancelled || _disposed) return;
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
      final remaining = await transfer.client.send(request).timeout(idle);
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

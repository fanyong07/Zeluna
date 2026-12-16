import 'dart:io';

import 'media_transport_failure.dart';

/// The VOD demuxer can immediately request the next segment (or the same
/// segment via a different Range) after a denial. Share a short pause across
/// that origin, scoped to this open. No signed path, header or body is kept.
final class SegmentBackoff {
  SegmentBackoff({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final _until = <String, DateTime>{};

  bool isBlocked(Uri target) {
    if (_until.isEmpty) return false;
    return _until[target.origin]?.isAfter(_now()) ?? false;
  }

  /// Elapsed time alone permits a normal decoder request, not a burst of
  /// speculative traffic. Restore only the origin that delivered a new
  /// requested segment after its own cooling period.
  bool canPrefetch(Uri target) =>
      _until.isEmpty || !_until.containsKey(target.origin);

  void recordSuccess(Uri target) {
    if (_until.isNotEmpty && !isBlocked(target)) _until.remove(target.origin);
  }

  void record(Uri target, MediaTransportFailure failure, {String? retryAfter}) {
    if (!failure.denied && retryAfter == null) return;
    final now = _now();
    var until = now.add(const Duration(seconds: 30));
    if (retryAfter != null) {
      final value = retryAfter.trim();
      final seconds = int.tryParse(value);
      if (seconds != null && seconds > 0) {
        // A response can contain an arbitrarily large value.
        until = now.add(Duration(seconds: seconds.clamp(1, 86400)));
      } else {
        try {
          final date = HttpDate.parse(value);
          if (date.isAfter(now)) until = date;
        } catch (_) {
          // HttpDate can throw for malformed or out-of-range calendar values.
          // Keep the short default pause without interrupting the decoder.
        }
      }
    }
    // Origins are bounded by the number of resources in this finite VOD.
    // A parallel response cannot shorten another request's retry window.
    final previous = _until[target.origin];
    if (previous == null || previous.isBefore(until)) {
      _until[target.origin] = until;
    }
  }
}

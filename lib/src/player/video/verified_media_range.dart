import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Measures time spent waiting for upstream bytes. A paused decoder or a
/// completed prefetch sitting in the queue must not trigger another GET.
final class MediaReadWindow {
  MediaReadWindow({required this.segment});

  static const fileFloorKiB = 224;
  final bool segment;
  Duration _elapsed = Duration.zero;
  int _bytes = 0;
  bool _requested = false;

  bool canCompare(int remaining) =>
      !_requested && remaining >= (segment ? 384 : 8192) * 1024;

  void requestComparison() => _requested = true;

  bool record({
    required Duration elapsed,
    required int bytes,
    required int remaining,
  }) {
    if (!canCompare(remaining)) return false;
    _elapsed += elapsed;
    _bytes += bytes;
    if (_elapsed.inSeconds < (segment ? 6 : 4)) return false;
    // A connection delivering only a few KiB every second never reaches the
    // socket idle timeout. At this rate even the minimum tail takes >8 s.
    // A long progressive download has no parallel segment queue. Even
    // 200 KiB/s failed to keep up with a 1080p episode's opening scene.
    final minimumKiB = !segment
        ? fileFloorKiB
        : remaining >= 2 * 1024 * 1024
        ? 96
        : 48;
    _requested = _bytes * 1000 < minimumKiB * 1024 * _elapsed.inMilliseconds;
    _elapsed = Duration.zero;
    _bytes = 0;
    return _requested;
  }
}

/// A file comparison is useful only if the new reader is demonstrably
/// ahead of the one still feeding the player. Check every overlapping byte
/// in addition to the strong validator and Content-Range.
final class FileReadComparison {
  static const burstBytes = 768 * 1024;
  static const segmentBurstBytes = 320 * 1024;
  static const minimumLead = 128 * 1024;

  static Uint8List? remainder(Uint8List played, Uint8List candidate) {
    if (played.isEmpty || candidate.length - played.length < minimumLead) {
      return null;
    }
    for (var i = 0; i < played.length; i++) {
      if (played[i] != candidate[i]) return null;
    }
    return Uint8List.sublistView(candidate, played.length);
  }
}

/// The byte interval belongs to a single HTTP representation. Never combine
/// partial responses using just the file length, timestamp or a weak ETag.
final class VerifiedMediaRange {
  const VerifiedMediaRange._(this.first, this.last, this.total, this._tag);

  final int first;
  final int last;
  final int total;
  final String _tag;

  /// Compare two responses only after the caller has matched their request
  /// origin, resource and headers. A validator isn't unique across URLs.
  bool sameRepresentation(VerifiedMediaRange other) =>
      total == other.total && _tag == other._tag;
  static final _strongTag = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]+"$');
  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  static VerifiedMediaRange? parse(http.BaseResponse response) {
    final length = response.contentLength;
    final tag = response.headers['etag'];
    if (length == null ||
        length <= 0 ||
        tag == null ||
        !_strongTag.hasMatch(tag) ||
        response.headers.containsKey('content-encoding')) {
      return null;
    }
    if (response.statusCode == 200 &&
        response.headers['accept-ranges']?.toLowerCase() == 'bytes' &&
        !response.headers.containsKey('content-range')) {
      return VerifiedMediaRange._(0, length - 1, length, tag);
    }
    if (response.statusCode != 206) return null;
    final range = _contentRange.firstMatch(
      response.headers['content-range'] ?? '',
    );
    if (range == null) return null;
    final first = int.tryParse(range[1]!);
    final last = int.tryParse(range[2]!);
    final total = int.tryParse(range[3]!);
    if (first == null ||
        last == null ||
        total == null ||
        first < 0 ||
        last >= total ||
        last - first + 1 != length) {
      return null;
    }
    return VerifiedMediaRange._(first, last, total, tag);
  }

  // A local timing hint, never permission to cache, resume or replay bytes.
  bool isIndexTail(String? requested, List<int> prefix) =>
      first > 0 &&
      last + 1 == total &&
      (requested == 'bytes=$first-' || requested == 'bytes=$first-$last') &&
      prefix.length >= 8 &&
      String.fromCharCodes(prefix, 4, 8) == 'moov' &&
      (prefix[0] << 24 | prefix[1] << 16 | prefix[2] << 8 | prefix[3]) ==
          total - first;

  Map<String, String>? continuationHeaders(int sent) {
    if (sent <= 0 || sent > last - first) return null;
    return {
      'Range': 'bytes=${first + sent}-$last',
      'If-Range': _tag,
      'Accept-Encoding': 'identity',
    };
  }

  bool accepts(http.BaseResponse response, int sent) {
    if (response.statusCode != 206 || sent <= 0 || sent > last - first) {
      return false;
    }
    final actual = parse(response);
    return actual != null &&
        actual.first == first + sent &&
        actual.last == last &&
        sameRepresentation(actual);
  }
}

/// A long-running file may outlive several CDN connections. Transfer failures
/// close together must still stop, even if the server keeps sending headers.
final class MediaResumeBudget {
  MediaResumeBudget({required this.segment});

  final bool segment;
  int _resumes = 0;
  int _lastOffset = 0;
  int _total = 0;

  bool claim(int sent) {
    if (sent <= _lastOffset || _total >= 16) return false;
    if (!segment && sent - _lastOffset >= 8 * 1024 * 1024) _resumes = 0;
    if (_resumes >= (segment ? 1 : 2)) return false;
    _lastOffset = sent;
    _resumes++;
    _total++;
    return true;
  }
}

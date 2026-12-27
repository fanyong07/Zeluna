import '../core/identity/stable_identity.dart';

/// The identity belongs to one inspected cut of a VOD. It is neither an
/// ad verdict nor authority to request media. Compare with the requested
/// work after leaving the shared URL probe cache.
final class ReviewedHls {
  const ReviewedHls._(this._misfiled, [this._until]);

  final DateTime? _until;

  // A different label on the same request can borrow a finding only while
  // its owner is valid. Do not change the alias's URL or its own expiry.
  ReviewedHls until(DateTime? expiry) {
    if (_misfiled.isEmpty ||
        expiry == null ||
        (_until != null && !expiry.isBefore(_until))) {
      return this;
    }
    return ReviewedHls._(_misfiled, expiry);
  }

  bool get active => _until == null || DateTime.now().isBefore(_until);

  // Reviewed conflicts only. A different catalogue can legitimately carry
  // this same cut. The digest is evidence of an observed misfiling, not a
  // universal video ID or a claim about every byte of the rest of the film.
  final Set<String> _misfiled;
  static const _byContent = {
    'c66a90f1e1539a98a486d65164156fd7dae6cedf3d79dfaec47c25bfd15ed199':
        ReviewedHls._({
          'tmdb:movie:615453',
          'bangumi:231261',
          'bangumi:311673',
        }),
  };

  bool conflictsWith(String key) => _misfiled.contains(key) && active;

  static final _keys = {
    for (final entry in _byContent.values) ...entry._misfiled,
  };
  static bool hasConflictFor(String key) => _keys.contains(key);

  // A cheap prefilter alone can only trigger verification. Independent
  // movies can use exactly the same segment cadence.
  static bool needsCheck(num? seconds) =>
      seconds != null && seconds.isFinite && (seconds - 6739.983).abs() < .0025;

  static bool validDigest(Object? value) =>
      value is String && value.length == 64 && _hex.hasMatch(value);
  static final _hex = RegExp(r'^[0-9a-f]{64}$');

  // Absence of evidence cannot clear a previous finding. A different
  // complete digest can. Never retain unrecognized hashes in the model.
  static const other = ReviewedHls._({});
  static ReviewedHls? byContent(Object? digest) =>
      validDigest(digest) ? (_byContent[digest] ?? other) : null;

  static ReviewedHls? inspect(List<String> lines, String? prefix) {
    if (!validDigest(prefix)) return null;
    if (lines.any(
      (line) =>
          line.startsWith('#EXT-X-SKIP') ||
          line.startsWith('#EXT-X-STREAM-INF') ||
          line.startsWith('#EXT-X-PART:'),
    )) {
      return null;
    }
    final clock = timelineDigest(lines);
    return clock == null ? null : byContent(stableDigest('$clock:$prefix'));
  }

  static bool coversOpening(int bytes, String? range) {
    if (bytes < 2048) return false;
    // A declared byte window must actually cover the opening. Some
    // existing sources omit Content-Range on a successful zero-based read.
    if (range == null) return true;
    final match = RegExp(
      r'^bytes 0-(\d+)/(\d+|\*)$',
    ).firstMatch(range.trim().toLowerCase());
    if (match == null) return false;
    final end = int.tryParse(match[1]!);
    return end != null &&
        end >= 2047 &&
        (match[2] == '*' || (int.tryParse(match[2]!) ?? 0) > end);
  }

  static const maxSegments = 4096;

  static String? timelineDigest(List<String> lines) {
    if (lines.firstOrNull != '#EXTM3U') return null;
    final lengths = <int>[];
    int? pending;
    var ended = false;
    for (final line in lines) {
      if (line.isEmpty) continue;
      if (ended) return null;
      if (line == '#EXT-X-ENDLIST') {
        ended = true;
      } else if (line.startsWith('#EXTINF:')) {
        if (pending != null) return null;
        final end = line.indexOf(',');
        if (end < 9) return null;
        final value = double.tryParse(line.substring(8, end));
        if (value == null || !value.isFinite || value <= 0 || value > 120) {
          return null;
        }
        pending = (value * 1000).round();
      } else if (!line.startsWith('#')) {
        if (pending == null || pending <= 0 || lengths.length >= maxSegments) {
          return null;
        }
        lengths.add(pending);
        pending = null;
      }
    }
    return ended && pending == null && lengths.isNotEmpty
        ? stableDigest(lengths.join(','))
        : null;
  }
}

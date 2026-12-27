import '../domain/anime_models.dart';
import '../domain/reviewed_hls.dart';
import 'playback_request_identity.dart';

/// A reviewed conflict follows an exact media request across its labels.
/// Scoped to the current batch. Never cache keys, promote trust or lend a
/// successful measurement to an alias.
final class ReviewedRequests {
  ReviewedRequests._();
  final _known = <(PlaybackRequestKey, bool), ReviewedHls>{};

  // Windows can add catalogue-specific headers to public-only requests.
  static (PlaybackRequestKey, bool) _key(PlaybackLine row) =>
      (playbackMediaRequestKey(row), _catalog(row));
  static bool _catalog(PlaybackLine row) =>
      row.publicHttpOnly && row.sourceInventoryId.isNotEmpty;

  static bool same(PlaybackLine a, PlaybackLine b) =>
      _catalog(a) == _catalog(b) && playbackRepeatsMediaRequest(a, b);

  // A successful device selection can choose a different child of the
  // same HLS master. Missing child evidence cannot inherit an older cut.
  static bool reselected(PlaybackLine row) =>
      row.reviewedHls == null && row.selectedRendition;

  static bool _vod(PlaybackLine row) =>
      row.acceptsPublicProbe &&
      !row.isLive &&
      row.clientResolver == null &&
      !reselected(row) &&
      row.url?.trim().isNotEmpty == true &&
      (row.cacheState != 'stale' || row.clientVerified);

  static ReviewedHls? observation(PlaybackLine row, {DateTime? now}) {
    final tag = row.reviewedHls;
    if (tag == null ||
        !tag.active ||
        !row.available ||
        !(row.serverVerified || row.clientVerified) ||
        !_vod(row) ||
        (row.expiresAt != null &&
            !row.expiresAt!.isAfter(now ?? DateTime.now()))) {
      return null;
    }
    final uri = Uri.tryParse(row.url!.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return null;
    }
    return tag.until(row.expiresAt);
  }

  static bool flagged(PlaybackLine row) =>
      row.reviewedHls != null &&
      row.reviewedHls != ReviewedHls.other &&
      row.reviewedHls!.active;

  static ReviewedRequests? collect(
    ReviewedRequests? index,
    PlaybackLine row, {
    DateTime? now,
  }) {
    if (!flagged(row)) return index;
    final review = observation(row, now: now);
    if (review == null) return index;
    final result = index ?? ReviewedRequests._();
    result._known[_key(row)] = review;
    return result;
  }

  // A fresh complete alternative can retire an *older* veto even when
  // its card was relabelled. It cannot override a concurrent conflict.
  static ReviewedRequests? corrections(Iterable<PlaybackLine> updates) {
    ReviewedRequests? changed;
    for (final row in updates) {
      if (row.reviewedHls == ReviewedHls.other && observation(row) != null) {
        (changed ??= ReviewedRequests._())._known[_key(row)] =
            ReviewedHls.other;
      }
    }
    return changed;
  }

  bool contains(PlaybackLine row) =>
      _vod(row) && _known[_key(row)]?.active == true;

  PlaybackLine apply(PlaybackLine row) {
    if (!_vod(row)) return row;
    final veto = _known[_key(row)];
    if (veto == null ||
        !veto.active ||
        row.reviewedHls == veto ||
        (veto != ReviewedHls.other && flagged(row))) {
      return row;
    }
    return row.withEvidence(reviewedHls: veto);
  }

  /// Look at all evidence before narrowing to a preferred provider, a
  /// ready reserve or a warmup slot. Keep object identity on the usual path.
  static List<PlaybackLine> view(List<PlaybackLine> rows, String key) {
    if (rows.length < 2 || !ReviewedHls.hasConflictFor(key)) return rows;
    ReviewedRequests? index;
    for (var i = 0; i < rows.length; i++) {
      index = collect(index, rows[i]);
    }
    return index?.project(rows) ?? rows;
  }

  List<PlaybackLine> project(List<PlaybackLine> rows) {
    List<PlaybackLine>? out;
    for (var i = 0; i < rows.length; i++) {
      final row = apply(rows[i]);
      if (!identical(row, rows[i])) (out ??= List.of(rows))[i] = row;
    }
    return out == null ? rows : List.unmodifiable(out);
  }
}

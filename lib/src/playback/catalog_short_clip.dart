import '../domain/anime_models.dart';
import 'live_action_routes.dart';

/// Unlike a Range sample, only a measured *whole file* can rule out a feature.
const catalogShortClipMessage = '疑似站点贴片广告或无效短片，已自动跳过';
const incompleteEpisodeMessage = '这条线路的片长明显不足，已跳过。';

/// Compare only a known catalogue runtime with a finite VOD duration.
/// The app also generates a two-field "24:00" placeholder for missing
/// episodes. It must never disqualify a real short programme.
bool incompleteCatalogEpisode(String runtime, num? seconds) {
  if (seconds == null || !seconds.isFinite || seconds <= 0) return false;
  final expected = longCatalogRuntimeSeconds(runtime);
  return expected != null &&
      expected - seconds >= 300 &&
      3 * seconds < 2 * expected;
}

int? longCatalogRuntimeSeconds(String runtime, {int maxSeconds = 10800}) {
  final match = RegExp(
    r'^(\d{1,2}):([0-5]\d):([0-5]\d)$',
  ).firstMatch(runtime.trim());
  if (match == null) return null;
  final expected =
      int.parse(match[1]!) * 3600 +
      int.parse(match[2]!) * 60 +
      int.parse(match[3]!);
  // Leave short programmes, missing songs, alternate edits, and implausible
  // metadata alone. A 2 or 12 minute extract of a 24 minute episode fails.
  return expected >= 600 && expected <= maxSeconds ? expected : null;
}

/// A runtime is not proof of identity. Keep unusually different feature cuts
/// for explicit selection. A rounded catalogue minute, studio logos, credits
/// or a modest speed change must not by themselves disqualify a film.
bool conflictingFeatureDuration(String runtime, num? measuredSeconds) {
  if (measuredSeconds == null ||
      !measuredSeconds.isFinite ||
      measuredSeconds <= 0) {
    return false;
  }
  final expected = longCatalogRuntimeSeconds(runtime, maxSeconds: 6 * 3600);
  if (expected == null || expected < 3600) return false;
  final gap = (expected - measuredSeconds).abs();
  return gap >= 900 && gap > expected * .12;
}

/// A measured cut may be a different title even when its season and number
/// agree. Only veto automatic use. This never confers playback eligibility.
bool catalogEditionConflict(
  PlaybackLine line, {
  required bool movie,
  required String catalogKey,
  double? measuredSeconds,
}) {
  if (line.isLive || !line.acceptsPublicProbe) return false;
  if (line.reviewedHls?.conflictsWith(catalogKey) == true) return true;
  final counts = !movie && line.managedLiveAction
      ? line.seriesEpisodeCounts
      : null;
  if (counts != null && counts.release > counts.catalog) return true;
  if (!movie &&
      line.managedLiveAction &&
      reviewedSeriesConflict(line, catalogKey, measuredSeconds)) {
    return true;
  }
  if (line.catalogRuntime.isEmpty) return false;
  final seconds = measuredSeconds ?? line.vodSeconds;
  if (movie) {
    if (!conflictingFeatureDuration(line.catalogRuntime, seconds)) return false;
  } else {
    // Preserve ordinary edits and double-length specials. A missing duration
    // or the synthetic two-field runtime is not evidence of another title.
    if (seconds == null || !seconds.isFinite || seconds < 2400) return false;
    final expected = longCatalogRuntimeSeconds(line.catalogRuntime);
    if (counts != null &&
        counts.release * 2 == counts.catalog &&
        expected != null &&
        seconds >= 1.6 * expected &&
        seconds <= 2.4 * expected) {
      return true;
    }
    if (expected == null ||
        seconds <= 2 * expected ||
        seconds - expected < 1800) {
      return false;
    }
  }
  final uri = Uri.tryParse(line.url ?? '');
  return uri != null &&
      uri.host.isNotEmpty &&
      (uri.isScheme('http') || uri.isScheme('https'));
}

bool catalogShortClip(
  Uri uri, {
  String format = '',
  int? bytes,
  bool estimated = false,
  num? seconds,
  bool live = false,
  bool catalog = false,
}) {
  final path = uri.path.toLowerCase();
  final type = format.toLowerCase();
  if (live ||
      {'hls', 'm3u8', 'dash', 'mpd'}.contains(type) ||
      path.endsWith('.m3u8') ||
      path.endsWith('.mpd')) {
    return false;
  }
  if (uri.host == 'highlight-video.cdn.bcebos.com' &&
      path.startsWith('/video/6s/')) {
    return true;
  }
  final single =
      {'mp4', 'webm', 'mkv', 'flv', 'm4v'}.contains(type) ||
      RegExp(r'\.(mp4|webm|mkv|flv|m4v)$').hasMatch(path);
  if (!single) return false;
  if (path.contains('/video/6s/')) return true;
  final adPath =
      uri.host.startsWith('ad.') ||
      uri.pathSegments.any(
        (s) => {
          'ad',
          'ads',
          'advert',
          'advertisement',
          'preroll',
        }.contains(s.toLowerCase()),
      );
  if (estimated || bytes == null || bytes <= 0 || bytes >= 5 * 1024 * 1024) {
    return false;
  }
  final validDuration = seconds != null && seconds.isFinite && seconds >= 0
      ? seconds
      : null;
  if (validDuration != null) {
    return validDuration < 60;
  }
  return catalog || adPath;
}

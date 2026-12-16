/// Unlike a Range sample, only a measured *whole file* can rule out a feature.
const catalogShortClipMessage = '疑似站点贴片广告或无效短片，已自动跳过';
const incompleteEpisodeMessage = '这条线路的片长明显不足，已跳过。';

/// Compare only a known catalogue runtime with a finite VOD duration.
/// The app also generates a two-field "24:00" placeholder for missing
/// episodes. It must never disqualify a real short programme.
bool incompleteCatalogEpisode(String runtime, num? seconds) {
  if (seconds == null || !seconds.isFinite || seconds <= 0) return false;
  final match = RegExp(
    r'^(\d{1,2}):([0-5]\d):([0-5]\d)$',
  ).firstMatch(runtime.trim());
  if (match == null) return false;
  final expected =
      int.parse(match[1]!) * 3600 +
      int.parse(match[2]!) * 60 +
      int.parse(match[3]!);
  // Leave short programmes, missing songs, alternate edits, and implausible
  // metadata alone. A 2 or 12 minute extract of a 24 minute episode fails.
  return expected >= 600 &&
      expected <= 10800 &&
      expected - seconds >= 300 &&
      3 * seconds < 2 * expected;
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

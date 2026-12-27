import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../playback/catalog_short_clip.dart';
import '../playback/local_route_ranker.dart';
import '../playback/reviewed_playback_requests.dart';
import 'media_download_kind.dart';

/// Offline selection is automatic, even when the user chose the episode.
/// A direct MP4 must never outrank a safer HLS rendition solely by format.
List<PlaybackLine> automaticDownloadCandidates(
  Iterable<PlaybackLine> lines, {
  required AnimeSubject subject,
  required AnimeEpisode episode,
  required DateTime now,
}) {
  final ranker = LocalRouteRanker.instance;
  final key = subject.identityKey;
  final movie = subjectContentTypeOf(subject) == SubjectContentType.movie;
  final allowFallback = LocalRouteRanker.allowsBurnedInFallbackFor(subject);
  ReviewedRequests? vetoes;
  final eligible = lines.where((line) {
    if (line.reviewedHls?.conflictsWith(key) == true) {
      vetoes = ReviewedRequests.collect(vetoes, line, now: now);
    }
    return line.episodeId == episode.id &&
        !line.isLive &&
        !catalogEditionConflict(line, movie: movie, catalogKey: key) &&
        (!line.requiresClientProbe || line.clientVerified) &&
        (line.expiresAt == null || line.expiresAt!.isAfter(now)) &&
        !ranker.manualOnly(line, allowBurnedInFallback: allowFallback);
  }).toList();
  if (vetoes case final blocked?) eligible.removeWhere(blocked.contains);
  final groups = List.generate(
    RouteAdRisk.values.length,
    (_) => <PlaybackLine>[],
  );
  for (final line in [
    ...singleFileDownloadCandidates(eligible),
    ...hlsDownloadCandidates(eligible),
  ]) {
    groups[ranker.adRisk(line).index].add(line);
  }
  return groups.expand((group) => group).toList(growable: false);
}

List<PlaybackLine> singleFileDownloadCandidates(Iterable<PlaybackLine> lines) {
  final candidates = _downloadable(lines, hls: false).toList();
  candidates.sort((left, right) {
    final score = _singleFileScore(left).compareTo(_singleFileScore(right));
    if (score != 0) return score;
    final latency = (left.latency ?? const Duration(days: 1)).compareTo(
      right.latency ?? const Duration(days: 1),
    );
    if (latency != 0) return latency;
    return left.providerName.compareTo(right.providerName);
  });
  return candidates;
}

List<PlaybackLine> hlsDownloadCandidates(Iterable<PlaybackLine> lines) =>
    _downloadable(lines, hls: true).toList(growable: false);

Iterable<PlaybackLine> _downloadable(
  Iterable<PlaybackLine> lines, {
  required bool hls,
}) sync* {
  for (final line in lines) {
    if (!line.available) continue;
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      continue;
    }
    final kind = downloadMediaKind(uri, line.format);
    if (kind != DownloadMediaKind.dash &&
        (kind == DownloadMediaKind.hls) == hls) {
      yield line;
    }
  }
}

int _singleFileScore(PlaybackLine line) {
  final url = line.url!.toLowerCase();
  final format = line.format.toLowerCase();
  if (_hasSingleFileExtension(url)) return 0;
  if (_isKnownSingleFileFormat(format)) return 1;
  return 2;
}

DownloadMediaKind _kind(PlaybackLine line) =>
    downloadMediaKind(Uri.tryParse(line.url?.trim() ?? ''), line.format);

bool isSegmentedDownloadLine(PlaybackLine line) => switch (_kind(line)) {
  DownloadMediaKind.hls || DownloadMediaKind.dash => true,
  DownloadMediaKind.file || DownloadMediaKind.checkMp4 => false,
};

bool isHlsDownloadLine(PlaybackLine line) =>
    _kind(line) == DownloadMediaKind.hls;

bool _hasSingleFileExtension(String value) => RegExp(
  r'\.(?:mp4|webm|mkv|mov|m4v|flv)(?:$|[?#])',
  caseSensitive: false,
).hasMatch(value);

bool _isKnownSingleFileFormat(String value) =>
    value.contains('mp4') ||
    value.contains('webm') ||
    value.contains('matroska') ||
    value == 'mkv' ||
    value == 'mov' ||
    value == 'm4v' ||
    value == 'flv';

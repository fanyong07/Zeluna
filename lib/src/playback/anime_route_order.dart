import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import 'anime_playback_history.dart';
import 'anime_route_preferences.dart';
import 'catalog_short_clip.dart';
import 'local_route_ranker.dart';
import 'playback_request_identity.dart';
import 'reviewed_playback_requests.dart';

/// A snapshot of one account's preferences for one episode. The inventory
/// owner must already have applied the source switches and account scope.
/// Neither order nor history can create a route or upgrade its verification.
final class AnimeRouteOrder {
  AnimeRouteOrder({
    required this.episodeId,
    required this.catalogKey,
    required this.choice,
    this.catalogMovie = false,
    this.history,
  }) : _contextVersion = history?.contextVersion;

  final int episodeId;
  final String catalogKey;
  final bool catalogMovie;
  final AnimeRouteChoice choice;
  final AnimePlaybackHistory? history;
  final int? _contextVersion;

  static AnimeRouteOrder? forEpisode({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required AnimeRoutePreferences preferences,
    required AnimePlaybackHistory history,
    required bool rememberLine,
  }) {
    if (episode.subjectId != subject.id ||
        preferences.contextVersion != history.contextVersion ||
        !usesAnimePlaybackPolicy(subject)) {
      return null;
    }
    return AnimeRouteOrder(
      episodeId: episode.id,
      catalogKey: subject.identityKey,
      catalogMovie: subjectContentTypeOf(subject) == SubjectContentType.movie,
      choice: preferences.choiceFor(
        subject,
        episode,
        rememberLine: rememberLine,
      ),
      history: history,
    );
  }

  bool get isCurrent => _contextVersion == history?.contextVersion;

  /// A shared provider and episode number are not evidence that a TV
  /// episode belongs to a feature film or vice versa.
  bool admits(PlaybackLine line) =>
      isCurrent &&
      line.episodeId == episodeId &&
      !AnimeRoutePreferences.sourceBlocked(line) &&
      (!line.animeMirror ||
          (line.animePlaybackMirror &&
              line.animeFeatureMirror == catalogMovie));

  static String deliveryHost(PlaybackLine line) {
    final host = LocalRouteRanker.hostOf(line.url);
    return host.endsWith('.') ? host.substring(0, host.length - 1) : host;
  }

  bool activeFor(Iterable<PlaybackLine> lines) =>
      isCurrent &&
      (choice.hasPreference ||
          choice.hasMemory ||
          (history != null &&
              lines.any((l) => admits(l) && history!.rankFor(l) != null)));

  bool _eligible(
    PlaybackLine line, {
    required bool probing,
    bool allowManual = false,
  }) {
    if (!admits(line) ||
        line.isLive ||
        line.managedLiveAction ||
        line.isChapterResolution ||
        !line.hasRouteUrl ||
        (!line.available && !(probing && line.requiresClientProbe))) {
      return false;
    }
    // Preserve private or local playback. No public probe or persistent
    // preference may grant access to such a request.
    if (!line.acceptsPublicProbe || line.url!.startsWith('file://')) {
      return !probing && line.available;
    }
    if ((!probing &&
            (line.needsDeviceCheck ||
                !(line.clientVerified || line.serverVerified))) ||
        line.expiresAt?.isAfter(
              DateTime.now().add(const Duration(seconds: 15)),
            ) ==
            false ||
        incompleteCatalogEpisode(line.catalogRuntime, line.vodSeconds)) {
      return false;
    }
    if (!allowManual &&
        (LocalRouteRanker.instance.manualOnly(line) ||
            catalogEditionConflict(
              line,
              movie: catalogMovie,
              catalogKey: catalogKey,
            ))) {
      return false;
    }
    final uri = Uri.tryParse(line.url!.trim());
    return uri != null &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        (uri.isScheme('https') || uri.isScheme('http')) &&
        !catalogShortClip(
          uri,
          format: line.format,
          bytes: line.sizeBytes,
          estimated: line.sizeEstimated,
          seconds: line.vodSeconds,
          catalog: true,
        );
  }

  bool isReady(PlaybackLine line) => _eligible(line, probing: false);
  bool canProbe(PlaybackLine line) => _eligible(line, probing: true);

  /// An explicitly chosen edit or reported row can remain visible. All
  /// membership, source, verification and media checks still apply.
  bool isSelectable(PlaybackLine line) =>
      _eligible(line, probing: false, allowManual: true);

  /// Only an explicit choice can promote a recovery source over a healthy
  /// domestic mirror. History is read once per score so an expiring cooldown
  /// cannot change the comparator during a sort.
  List<int> priority(
    PlaybackLine line, {
    bool probing = false,
    int? backupHostPenalty,
  }) {
    final ranker = LocalRouteRanker.instance;
    final network = ranker.networkOrder(line);
    final performance = history?.orderFor(line) ?? const <int>[];
    return [
      ranker.autoplayPenalty(line),
      network == 0 ? 0 : 1,
      ...choice.explicitRank(line),
      network,
      if (!probing) line.clientVerified ? 0 : 1,
      // A temporary cooldown precedes automatic memory. It cannot veto
      // the last playable version or erase the viewer's explicit choice.
      if (performance.isNotEmpty) performance.first,
      // Only for a reserve. A fresh host cannot overrule an explicit
      // version, a safer request, stronger verification or a cooldown.
      ?backupHostPenalty,
      ...choice.memoryRank(line),
      for (var i = 1; i < performance.length; i++) performance[i],
    ];
  }

  static int _compare(List<int> a, List<int> b) {
    assert(a.length == b.length);
    for (var i = 0; i < a.length; i++) {
      final c = a[i].compareTo(b[i]);
      if (c != 0) return c;
    }
    return 0;
  }

  /// Keep ties for the existing per-session provider, latency and quality
  /// rules. The caller supplies current, reviewed, failure-filtered rows.
  List<PlaybackLine> bestReadyGroup(
    Iterable<PlaybackLine> lines, {
    int Function(PlaybackLine)? backupHostPenalty,
  }) {
    final best = <PlaybackLine>[];
    List<int>? leading;
    for (final line in lines) {
      if (!isReady(line)) continue;
      final key = priority(
        line,
        backupHostPenalty: backupHostPenalty?.call(line),
      );
      final comparison = leading == null ? -1 : _compare(key, leading);
      if (comparison < 0) {
        best.clear();
        leading = key;
      }
      if (comparison <= 0) best.add(line);
    }
    return best;
  }

  /// Null means the caller should retain the original startup policy.
  PlaybackLine? preferReady(List<PlaybackLine> lines) {
    if (!activeFor(lines)) return null;
    final candidates = bestReadyGroup(ReviewedRequests.view(lines, catalogKey));
    return LocalRouteRanker.instance.firstReady(candidates);
  }

  /// A retry requests a version, not permission to open a conflicting edit.
  /// Apply evidence from the existing list before narrowing to the matching
  /// source. Only returned candidates can be opened or checked.
  List<PlaybackLine> retryCandidates(
    List<PlaybackLine> rows, {
    Iterable<PlaybackLine> evidence = const [],
  }) {
    if (!isCurrent || !choice.hasPreference || rows.isEmpty) return const [];
    final reviewed = ReviewedRequests.view([
      for (final row in evidence)
        if (row.episodeId == episodeId) row,
      ...rows,
    ], catalogKey);
    return [
      for (final row in reviewed.skip(reviewed.length - rows.length))
        if (choice.matchesPreferred(row) &&
            (isReady(row) || row.requiresClientProbe && canProbe(row)))
          row,
    ];
  }

  /// Reorder only existing probe slots. A pending choice still needs the
  /// same device verification as every other request.
  List<PlaybackLine> prioritizeForProbe(
    List<PlaybackLine> lines, {
    int Function(PlaybackLine)? backupHostPenalty,
  }) {
    if (lines.length < 2 ||
        !isCurrent ||
        (backupHostPenalty == null && !activeFor(lines))) {
      return lines;
    }
    final reviewed = ReviewedRequests.view(lines, catalogKey);
    final entries = [
      for (final (index, line) in reviewed.indexed)
        if (canProbe(line))
          (
            index: index,
            score: priority(
              line,
              probing: true,
              backupHostPenalty: backupHostPenalty?.call(line),
            ),
          ),
    ];
    final slots = entries.map((item) => item.index).toList(growable: false);
    entries.sort((left, right) {
      final rank = _compare(left.score, right.score);
      return rank != 0 ? rank : left.index.compareTo(right.index);
    });
    List<PlaybackLine>? ordered;
    for (final (i, item) in entries.indexed) {
      if (slots[i] != item.index) {
        (ordered ??= List.of(lines))[slots[i]] = lines[item.index];
      }
    }
    return ordered ?? lines;
  }
}

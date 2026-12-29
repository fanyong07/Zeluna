import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../data/anime_controller.dart';
import '../data/bangumi_metadata_repository.dart';
import '../domain/anime_models.dart';
import '../domain/episode_schedule.dart';

@immutable
class FollowingUpdateStatus {
  const FollowingUpdateStatus({
    required this.latestAiredEpisode,
    required this.watchedEpisode,
    this.watchingEpisode,
    this.watchedCount,
    this.airedCount,
  });

  final int latestAiredEpisode;
  final int watchedEpisode;
  final int? watchingEpisode;
  final int? watchedCount;
  final int? airedCount;

  @override
  bool operator ==(Object other) =>
      other is FollowingUpdateStatus &&
      latestAiredEpisode == other.latestAiredEpisode &&
      watchedEpisode == other.watchedEpisode &&
      watchedCount == other.watchedCount &&
      airedCount == other.airedCount &&
      watchingEpisode == other.watchingEpisode;

  @override
  int get hashCode => Object.hash(
    latestAiredEpisode,
    watchedEpisode,
    watchingEpisode,
    watchedCount,
    airedCount,
  );

  int get unwatchedCount {
    final count = watchedCount ?? watchedEpisode;
    final total = airedCount ?? latestAiredEpisode;
    return total > count ? total - count : 0;
  }

  bool get hasUpdates => unwatchedCount > 0;

  String get detailLabel {
    if (latestAiredEpisode > 0) {
      return hasUpdates
          ? '更新至第 $latestAiredEpisode 集 · 未看 $unwatchedCount 集'
          : '已追平 · 共 ${airedCount ?? latestAiredEpisode} 集';
    }
    if (watchingEpisode != null) return '看到第 $watchingEpisode 集';
    if (watchedEpisode > 0) return '已看到第 $watchedEpisode 集';
    return '';
  }

  String? get shortBadge => hasUpdates
      ? '未看 $unwatchedCount 集'
      : latestAiredEpisode > 0
      ? '已追平'
      : null;
}

int latestAiredEpisodeNumber(
  List<AnimeEpisode> episodes, {
  DateTime? now,
  int fallbackTotal = 0,
}) {
  return _airedEpisodes(episodes, now ?? DateTime.now(), fallbackTotal).latest;
}

// Absolute source numbers address playback. A split part can start at 39
// and have only twelve regular episodes. Count the actual aired identities.
({int latest, List<AnimeEpisode> episodes}) _airedEpisodes(
  List<AnimeEpisode> episodes,
  DateTime now,
  int fallback,
) {
  final regular = episodes.where((e) => e.number > 0).toList();
  final aired = <AnimeEpisode>[];
  var dated = false;
  for (final episode in regular) {
    final time = episodeAirTime(episode);
    if (time == null) continue;
    dated = true;
    if (!time.isAfter(now)) aired.add(episode);
  }
  final visible = dated ? aired : regular;
  var latest = regular.isEmpty ? fallback : 0;
  for (final ep in visible) {
    if (ep.displayNumber > latest) latest = ep.displayNumber;
  }
  return (latest: latest, episodes: visible);
}

FollowingUpdateStatus computeFollowingUpdateStatus({
  required LibraryEntry followingEntry,
  LibraryEntry? historyEntry,
  int? latestAiredEpisodeOverride,
  Map<String, int>? airedKeys,
}) {
  final source = historyEntry ?? followingEntry;
  final number = source.episode?.displayNumber ?? 0;
  final progress = source.playbackProgress;
  final inProgress =
      source.isFirstFrameOnly ||
      source.watchStage == EpisodeWatchStage.watching ||
      (progress != null && progress < episodeWatchedThreshold);
  // Only old snapshots and explicit imports infer a contiguous watched prefix.
  // Starting the last episode of a new series must not mark all earlier ones.
  final exact =
      source.watchStage != null &&
      source.watchStage != EpisodeWatchStage.imported &&
      source.previousEpisodes.values.every(
        (point) =>
            point.stage != null && point.stage != EpisodeWatchStage.imported,
      );
  final active = source.episode;
  final activeKey = active == null ? null : source.checkpointKey(active);
  final ordinal = airedKeys?[activeKey];
  var watched = 0;
  if (exact) {
    for (final point in source.previousEpisodes.entries) {
      if (point.key != activeKey &&
          point.value.watched &&
          (airedKeys == null || airedKeys.containsKey(point.key))) {
        watched++;
      }
    }
    if (active != null &&
        source.checkpoint.watched &&
        (airedKeys == null || ordinal != null)) {
      watched++;
    }
  } else if (ordinal != null) {
    watched = inProgress ? ordinal - 1 : ordinal;
  }
  final prefix = followingEntry.watchStage == EpisodeWatchStage.imported
      ? followingEntry.episode?.number ?? 0
      : 0;
  final local = inProgress ? (number - 1).clamp(0, 9999) : number;
  if (prefix > 0) {
    // A watched count covers a prefix. Count only explicit watches outside
    // that prefix and never add the same episode twice.
    final covered = <int>{};
    if (exact && airedKeys != null) {
      void include(String? key, EpisodeCheckpoint point) {
        final index = airedKeys[key];
        if (point.watched && index != null && index > prefix) {
          covered.add(index);
        }
      }

      include(activeKey, source.checkpoint);
      source.previousEpisodes.forEach(include);
    }
    final imported = prefix + covered.length;
    if (imported > watched) watched = imported;
    if (!exact && ordinal == null && local > watched) watched = local;
  }
  return FollowingUpdateStatus(
    airedCount: active == null || exact || ordinal != null || prefix > 0
        ? airedKeys?.length
        : null,
    watchedCount: exact || ordinal != null || prefix > 0 ? watched : null,
    latestAiredEpisode:
        latestAiredEpisodeOverride ?? followingEntry.subject.totalEpisodes,
    watchedEpisode: prefix > local ? prefix : local,
    watchingEpisode: inProgress ? source.episode?.displayNumber : null,
  );
}

final followingUpdateTrackerProvider =
    ChangeNotifierProvider<FollowingUpdateTracker>(
      (ref) =>
          FollowingUpdateTracker(ref.watch(bangumiMetadataRepositoryProvider)),
    );

class FollowingUpdateTracker extends ChangeNotifier {
  FollowingUpdateTracker(this._repository, {DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  final BangumiMetadataRepository _repository;
  final DateTime Function() _clock;
  final _cache =
      <String, ({int aired, Map<String, int>? keys, DateTime expires})>{};
  final _pending = <String, Completer<void>>{};
  final _queue = Queue<AnimeSubject>();
  int _workers = 0;
  bool _disposed = false;

  bool get refreshing => _pending.isNotEmpty;
  int? latestAiredFor(String subjectKey) {
    final value = _cache[subjectKey];
    return value != null && _clock().isBefore(value.expires)
        ? value.aired
        : null;
  }

  FollowingUpdateStatus statusFor(
    LibraryEntry entry,
    List<LibraryEntry> history,
  ) => statusForEntry(
    entry,
    history
        .where((item) => sameSubjectIdentity(item.subject, entry.subject))
        .firstOrNull,
  );

  FollowingUpdateStatus statusForEntry(
    LibraryEntry entry,
    LibraryEntry? history,
  ) {
    final key = entry.subject.identityKey;
    final latest = latestAiredFor(key);
    return computeFollowingUpdateStatus(
      followingEntry: entry,
      historyEntry: history,
      latestAiredEpisodeOverride: latest,
      airedKeys: latest == null ? null : _cache[key]?.keys,
    );
  }

  Future<void> refreshForSubjects(
    Iterable<AnimeSubject> subjects, {
    bool force = false,
  }) async {
    final wasRefreshing = refreshing;
    final work = <Future<void>>[];
    for (final subject in subjects) {
      final key = subject.identityKey;
      if (subject.source != 'bangumi' || subject.id <= 0) continue;
      if (!force && latestAiredFor(key) != null && !_pending.containsKey(key)) {
        continue;
      }
      final done = _pending.putIfAbsent(key, () {
        _queue.add(subject);
        return Completer<void>();
      });
      work.add(done.future);
    }
    while (_workers < 3 && _queue.isNotEmpty) {
      unawaited(_drain());
    }
    if (!wasRefreshing && refreshing) notifyListeners();
    await Future.wait(work);
  }

  Future<void> _drain() async {
    _workers++;
    while (_queue.isNotEmpty) {
      final subject = _queue.removeFirst();
      final key = subject.identityKey;
      try {
        if (_disposed) continue;
        final episodes = await _repository.episodesForSubject(subject);
        final aired = _airedEpisodes(episodes, _clock(), subject.totalEpisodes);
        final ordinals = <String, int>{};
        for (final ep in aired.episodes) {
          ordinals.putIfAbsent(
            ep.scopedKey(subjectKey: key),
            () => ordinals.length + 1,
          );
        }
        _cache[key] = (
          aired: aired.latest,
          keys: ordinals.isEmpty ? null : ordinals,
          expires: _clock().add(const Duration(minutes: 15)),
        );
      } on Exception {
        // One unavailable subject does not invalidate other results or get a fresh TTL.
        continue;
      } finally {
        _pending.remove(key)!.complete();
        if (!_disposed) notifyListeners();
      }
    }
    _workers--;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

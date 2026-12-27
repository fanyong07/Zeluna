import 'dart:async';

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../core/identity/account_scope.dart';
import '../core/identity/stable_identity.dart';
import '../core/local_store.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';
import '../sync/cloud_sync_transport.dart';

final class LibraryMutationContext {
  const LibraryMutationContext({
    required this.accountId,
    required this.contextVersion,
  });

  final String? accountId;
  final int contextVersion;
}

typedef LibrarySnapshotPublisher = void Function(LibrarySnapshot snapshot);
typedef LibraryHistorySynchronizer =
    Future<void> Function(
      LibraryMutationContext context,
      AnimeSubject subject,
      AnimeEpisode? episode,
    );
typedef LibraryCloudMutationWriter =
    Future<bool> Function(
      LibraryMutationContext context,
      CloudSyncRecordType type,
      LibraryEntry entry, {
      required bool deleted,
    });
typedef LibraryHistoryClearWriter =
    Future<bool> Function(LibraryMutationContext, List<LibraryEntry>);
typedef LibraryPlaybackMutationWriter =
    Future<bool> Function(LibraryMutationContext context, LibraryEntry entry);

final class LibrarySnapshot {
  const LibrarySnapshot({
    this.favorites = const [],
    this.history = const [],
    this.following = const [],
    this.imageFavorites = const [],
    this.feedbacks = const [],
  });

  final List<LibraryEntry> favorites;
  final List<LibraryEntry> history;
  final List<LibraryEntry> following;
  final List<LibraryEntry> imageFavorites;
  final List<LocalFeedback> feedbacks;

  LibrarySnapshot copyWith({
    Iterable<LibraryEntry>? favorites,
    Iterable<LibraryEntry>? history,
    Iterable<LibraryEntry>? following,
    Iterable<LibraryEntry>? imageFavorites,
    Iterable<LocalFeedback>? feedbacks,
  }) {
    List<T> replace<T>(Iterable<T>? rows, List<T> previous) =>
        rows == null || identical(rows, previous)
        ? previous
        : List<T>.unmodifiable(rows);

    return LibrarySnapshot(
      favorites: replace(favorites, this.favorites),
      history: replace(history, this.history),
      following: replace(following, this.following),
      imageFavorites: replace(imageFavorites, this.imageFavorites),
      feedbacks: replace(feedbacks, this.feedbacks),
    );
  }
}

/// Owns account-scoped local library state and ordered persistence.
///
/// Cloud synchronization remains an explicit port so the later Sync domain can
/// consume mutations without taking ownership of local Hive state.
final class LibraryController {
  LibraryController({
    required BatchStore storage,
    required LibrarySnapshotPublisher publishSnapshot,
    required LibraryHistorySynchronizer syncHistory,
    LibraryCloudMutationWriter? writeCloudMutation,
    LibraryPlaybackMutationWriter? writePlaybackMutation,
    LibraryHistoryClearWriter? writeHistoryClear,
    DateTime Function()? now,
  }) : _storage = storage,
       _publishSnapshot = publishSnapshot,
       _syncHistory = syncHistory,
       _writeCloudMutation = writeCloudMutation,
       _writePlaybackMutation = writePlaybackMutation,
       _writeHistoryClear = writeHistoryClear,
       _now = now ?? DateTime.now;

  final BatchStore _storage;
  final LibrarySnapshotPublisher _publishSnapshot;
  final LibraryHistorySynchronizer _syncHistory;
  final LibraryCloudMutationWriter? _writeCloudMutation;
  final LibraryPlaybackMutationWriter? _writePlaybackMutation;
  final LibraryHistoryClearWriter? _writeHistoryClear;
  final DateTime Function() _now;

  LibrarySnapshot _snapshot = const LibrarySnapshot();
  final _scope = AccountScopeGate<LibraryController>(
    notLoaded: 'LibraryController has not been loaded',
    closed: 'LibraryController has been disposed',
    interrupted: () => const AccountException('账号已切换，请重新打开媒体库'),
    stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
  );
  final _mutationQueue = SerialQueue();

  LibrarySnapshot get snapshot => _snapshot;
  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  bool get isLoaded => _scope.loaded;

  Future<LibrarySnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) async {
    final scope = _scope.begin(accountId, contextVersion);
    await _mutationQueue.settled;
    _scope.ensureConfigured(scope);
    _snapshot = const LibrarySnapshot().copyWith(
      favorites: _readEntries(scope, 'favorites'),
      history: _readHistory(scope),
      following: _readEntries(scope, 'following'),
      imageFavorites: _readEntries(scope, 'imageFavorites'),
      feedbacks: _read(
        scope,
        'feedbacks',
        LocalFeedback.fromJson,
        (value) => value.title,
      ),
    );
    _scope.ready(scope);
    return _snapshot;
  }

  Future<bool> toggleFavorite(AnimeSubject subject) =>
      _toggle(subject, CloudSyncRecordType.favorite);

  Future<bool> toggleFollowing(AnimeSubject subject) =>
      _toggle(subject, CloudSyncRecordType.following);

  Future<bool> _toggle(
    AnimeSubject subject,
    CloudSyncRecordType type,
  ) => _mutate((scope) async {
    final favorite = type == CloudSyncRecordType.favorite;
    final rows = favorite ? _snapshot.favorites : _snapshot.following;
    final previous = _entryForSubject(rows, subject);
    final entry = previous ?? LibraryEntry(subject: subject, updatedAt: _now());
    final next = previous == null
        ? [entry, ...rows]
        : rows.where((row) => !sameSubjectIdentity(row.subject, subject));
    await _recordCloudLibrary(scope, type, entry, deleted: previous != null);
    await _commit(
      scope,
      favorite
          ? _snapshot.copyWith(favorites: next)
          : _snapshot.copyWith(following: next),
    );
    return previous == null;
  });

  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedContextVersion,
  }) => _mutate((scope) async {
    if (expectedContextVersion != null &&
        expectedContextVersion != scope.contextVersion) {
      return false;
    }
    final previous = _entryForSubject(_snapshot.history, subject);
    final saved = episode == null ? null : previous?.checkpointFor(episode);
    final entry = LibraryEntry(
      subject: subject,
      episode: episode,
      updatedAt: _now(),
      note: episode == null ? '打开详情' : '播放到 ${episode.displayTitle}',
      positionSeconds: saved?.position ?? 0,
      durationSeconds: saved?.duration ?? 0,
      watchStage: episode == null
          ? null
          : episode.id < 0 && subject.source == 'bangumi'
          ? EpisodeWatchStage.imported
          : saved?.stage ??
                (saved == null ? EpisodeWatchStage.firstFrame : null),
      previousEpisodes: previous?.archiveFor(episode) ?? const {},
    );
    final next = <LibraryEntry>[
      entry,
      ..._snapshot.history.where(
        (item) => !sameSubjectIdentity(item.subject, subject),
      ),
    ].take(80);
    await _recordCloudLibrary(scope, CloudSyncRecordType.history, entry);
    await _commit(scope, _snapshot.copyWith(history: next));
    await _syncHistory(_context(scope), subject, episode);
    return _scope.isCurrent(scope);
  });

  Future<void> updatePlaybackProgress(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Duration position,
    required Duration duration,
    int? expectedContextVersion,
  }) => _mutate((scope) async {
    if (expectedContextVersion != null &&
        expectedContextVersion != scope.contextVersion) {
      return;
    }
    final ended = duration > Duration.zero && position >= duration;
    if (!ended && position.inSeconds < 5) return;
    final completed = playbackReachedEnd(
      position,
      duration,
      ratio: 0.98,
      margin: const Duration(seconds: 15),
    );
    final positionSeconds = completed ? 0 : position.inSeconds;
    // Round the offset down and total up so stored seconds cannot manufacture
    // completion. A real sub-second EOF still needs a positive v1 duration.
    final durationSeconds = duration <= Duration.zero
        ? 0
        : (duration.inMicroseconds / Duration.microsecondsPerSecond).ceil();
    final rows = _snapshot.history;
    final index = rows.indexWhere(
      (item) =>
          sameSubjectIdentity(item.subject, subject) &&
          item.matchesEpisode(episode),
    );
    if (index < 0) return;
    final current = rows[index];
    final stage = _stage(positionSeconds, durationSeconds);
    if (current.positionSeconds == positionSeconds &&
        current.durationSeconds == durationSeconds &&
        current.watchStage == stage) {
      return;
    }
    final updated = current.copyWith(
      positionSeconds: positionSeconds,
      durationSeconds: durationSeconds,
      watchStage: stage,
      updatedAt: _now(),
    );
    final next = rows.toList(growable: false)..[index] = updated;
    // Suppress identical ticks only after the local checkpoint is durable.
    await _commit(scope, _snapshot.copyWith(history: next), progress: updated);
    await _journal(
      scope,
      (context) => _writePlaybackMutation?.call(context, updated),
    );
  });

  Future<void> addImageFavorite(AnimeSubject subject) => _mutate((scope) async {
    final next = <LibraryEntry>[
      LibraryEntry(subject: subject, updatedAt: _now(), note: '收藏封面图'),
      ..._snapshot.imageFavorites.where(
        (item) => !sameSubjectIdentity(item.subject, subject),
      ),
    ].take(80);
    await _commit(scope, _snapshot.copyWith(imageFavorites: next));
  });

  Future<void> clear(String key) => _mutate((scope) async {
    final next = switch (key) {
      'history' => _snapshot.copyWith(history: []),
      'imageFavorites' => _snapshot.copyWith(imageFavorites: []),
      'feedbacks' => _snapshot.copyWith(feedbacks: []),
      _ => null,
    };
    if (next == null) return;
    if (key == 'history' && scope.accountId != null) {
      final clear = _writeHistoryClear;
      if (clear != null) {
        await _journal(scope, (context) => clear(context, _snapshot.history));
      } else {
        for (final entry in _snapshot.history) {
          await _recordCloudLibrary(
            scope,
            CloudSyncRecordType.history,
            entry,
            deleted: true,
          );
        }
      }
    }
    await _commit(scope, next);
  });

  Future<void> submitFeedback({
    required String title,
    required String content,
    AnimeSubject? subject,
  }) => _mutate((scope) async {
    final timestamp = _now();
    final normalizedTitle = title.trim().isEmpty ? '未命名反馈' : title.trim();
    final normalizedContent = content.trim();
    final feedback = LocalFeedback(
      id: 'feedback:$stableIdentityVersion:${stableDigest('${scope.accountId ?? 'guest'}|${timestamp.toUtc().toIso8601String()}|$normalizedTitle|$normalizedContent')}',
      title: normalizedTitle,
      content: normalizedContent,
      createdAt: timestamp,
      subject: subject,
    );
    final next = <LocalFeedback>[feedback, ..._snapshot.feedbacks].take(80);
    await _commit(scope, _snapshot.copyWith(feedbacks: next));
  });

  Future<void> settleWrites() => _mutationQueue.settled;

  Future<void> applyRemoteRecord(CloudSyncRecord record) =>
      applyRemoteRecords([record]);

  /// One serialized library mutation per received page. Parse first, check the
  /// account scope and publish once. A partial storage failure leaves the sync
  /// cursor untouched and the same page can be applied again without echo.
  Future<void> applyRemoteRecords(
    Iterable<CloudSyncRecord> records,
  ) => _mutate((scope) async {
    Map<String, LibraryEntry>? favorites, following, history;
    Map<String, LibraryEntry> index(List<LibraryEntry> rows) => {
      for (final row in rows.reversed) row.subject.identityKey: row,
    };
    for (final record in records) {
      final items = switch (record.type) {
        CloudSyncRecordType.favorite => favorites ??= index(
          _snapshot.favorites,
        ),
        CloudSyncRecordType.following => following ??= index(
          _snapshot.following,
        ),
        CloudSyncRecordType.history || CloudSyncRecordType.playbackPosition =>
          history ??= index(_snapshot.history),
        _ => throw ArgumentError.value(record.type, 'record'),
      };
      final position = record.type == CloudSyncRecordType.playbackPosition;
      if (record.deleted && !position) {
        final current = items[record.recordId];
        final cutoff = DateTime.tryParse(
          record.payload['updatedAt']?.toString() ?? '',
        );
        if (current == null ||
            cutoff == null ||
            !current.updatedAt.isAfter(cutoff)) {
          items.remove(record.recordId);
        } else if (identical(items, history)) {
          // An episode watched after another device cleared history can arrive
          // first. Preserve it while retiring the older resume checkpoints.
          items[record.recordId] = current.copyWith(
            previousEpisodes: Map.unmodifiable(
              {...current.previousEpisodes}
                ..removeWhere((_, point) => !point.time.isAfter(cutoff)),
            ),
          );
        }
        continue;
      }
      final entry = LibraryEntry.fromJson(record.payload);
      final subjectKey = entry.subject.identityKey;
      final id = position
          ? entry.episode?.identityKey(subjectKey: subjectKey)
          : subjectKey;
      if (id != record.recordId) {
        throw const FormatException('Remote library identity mismatch.');
      }
      if (identical(items, history)) {
        final result = _mergeHistory(items[subjectKey], entry, record);
        if (result != null) items[subjectKey] = result;
      } else {
        items.remove(subjectKey);
        items[subjectKey] = entry;
      }
    }
    if (favorites == null && following == null && history == null) return;
    final recent = history?.values.toList()
      ?..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    await _commit(
      scope,
      _snapshot.copyWith(
        favorites: favorites?.values.toList().reversed,
        following: following?.values.toList().reversed,
        history: recent?.take(80),
      ),
    );
  });

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
  }

  Future<T> _mutate<T>(Future<T> Function(_LibraryScope scope) action) {
    final scope = _scope.capture();
    return _mutationQueue.run(() {
      _scope.ensureCurrent(scope);
      return action(scope);
    });
  }

  // Position ticks change just the first row in normal playback. The compact
  // checkpoint names its exact persisted base, so a crash, import, older app
  // write or replacement of the episode can never apply it to another row.
  List<Object?>? _historyBase;
  String _checkpointKey(_LibraryScope scope) =>
      _storageKey(scope.accountId, historyCheckpointKey);

  List<Object?>? _baseFor(LibraryEntry? row) {
    final episode = row?.episode;
    if (row == null || episode == null) return null;
    return [
      row.subject.identityKey,
      row.checkpointKey(episode),
      storedMediaId(episode.id),
      row.updatedAt.microsecondsSinceEpoch,
      row.positionSeconds,
    ];
  }

  List<LibraryEntry> _readHistory(_LibraryScope scope) {
    final entries = _readEntries(scope, 'history');
    final base = _historyBase = _baseFor(entries.firstOrNull);
    if (base == null) return entries;
    final raw = _storage.get(_checkpointKey(scope));
    if (raw is! List || raw.length != base.length + 1) return entries;
    for (final (i, field) in base.indexed) {
      if (raw[i] != field) return entries;
    }
    final point = EpisodeCheckpoint.tryRead(raw.last);
    if (point != null && point.stage != null) {
      entries[0] = entries.first.copyWith(
        positionSeconds: point.position,
        durationSeconds: point.duration,
        watchStage: point.stage,
        updatedAt: point.time,
      );
    }
    return entries;
  }

  // Fold back into the v1 list once when the player leaves, for legacy builds.
  Future<void> flushProgress() => _mutate((scope) async {
    if (_storage.get(_checkpointKey(scope)) != null) {
      await _commit(scope, _snapshot, flush: true);
    }
  });

  List<LibraryEntry> _readEntries(_LibraryScope scope, String key) =>
      _read(scope, key, LibraryEntry.fromJson, (value) => value.subject.title);

  List<T> _read<T>(
    _LibraryScope scope,
    String key,
    T Function(Map<String, dynamic>) decode,
    String Function(T) title,
  ) {
    final value = _storage.get(_storageKey(scope.accountId, key));
    final rows = <T>[];
    if (value is! List) return rows;
    for (final raw in value.whereType<Map>()) {
      try {
        final row = decode(raw.cast<String, dynamic>());
        if (title(row).trim().isNotEmpty) rows.add(row);
      } catch (_) {
        // Ignore one damaged row without dropping the rest.
      }
    }
    return rows;
  }

  // A page gets one Hive write. Frames can still be torn between keys, so
  // keep the history base check and only publish after the full write succeeds.
  Future<void> _commit(
    _LibraryScope scope,
    LibrarySnapshot next, {
    LibraryEntry? progress,
    bool flush = false,
  }) async {
    _scope.ensureCurrent(scope);
    String key(String name) => _storageKey(scope.accountId, name);
    List<Object?> encode(List<LibraryEntry> rows) =>
        rows.map((item) => item.toJson()).toList(growable: false);
    final base = _historyBase;
    final overlay =
        base != null &&
            progress != null &&
            progress.positionSeconds != 0 &&
            identical(progress, next.history.firstOrNull)
        ? [...base, progress.checkpoint.toJson()]
        : null;
    final replaceHistory =
        overlay == null &&
        (flush || !identical(next.history, _snapshot.history));
    final writes = {
      if (!identical(next.favorites, _snapshot.favorites))
        key('favorites'): encode(next.favorites),
      if (!identical(next.following, _snapshot.following))
        key('following'): encode(next.following),
      if (!identical(next.imageFavorites, _snapshot.imageFavorites))
        key('imageFavorites'): encode(next.imageFavorites),
      if (!identical(next.feedbacks, _snapshot.feedbacks))
        key('feedbacks'): next.feedbacks
            .map((item) => item.toJson())
            .toList(growable: false),
      if (replaceHistory) key('history'): encode(next.history),
      if (overlay != null ||
          replaceHistory && _storage.get(_checkpointKey(scope)) != null)
        _checkpointKey(scope): overlay,
    };
    await _storage.putAll(writes);
    _scope.ensureCurrent(scope);
    if (replaceHistory) _historyBase = _baseFor(next.history.firstOrNull);
    if (!flush) {
      _snapshot = next;
      _publishSnapshot(_snapshot);
      _scope.ensureCurrent(scope);
    }
  }

  LibraryMutationContext _context(_LibraryScope scope) =>
      LibraryMutationContext(
        accountId: scope.accountId,
        contextVersion: scope.contextVersion,
      );

  Future<void> _recordCloudLibrary(
    _LibraryScope scope,
    CloudSyncRecordType type,
    LibraryEntry entry, {
    bool deleted = false,
  }) => _journal(
    scope,
    (context) => _writeCloudMutation?.call(
      context,
      type,
      deleted ? entry.copyWith(updatedAt: _now()) : entry,
      deleted: deleted,
    ),
  );

  Future<void> _journal(
    _LibraryScope scope,
    Future<bool>? Function(LibraryMutationContext) write,
  ) async {
    if (scope.accountId == null) return;
    try {
      await write(_context(scope));
    } catch (_) {
      // Keep local edits available. The sync domain reports journal failures.
    }
    _scope.ensureCurrent(scope);
  }

  static EpisodeWatchStage _stage(int position, int duration) {
    if (position == 0) {
      return duration > 0
          ? EpisodeWatchStage.completed
          : EpisodeWatchStage.firstFrame;
    }
    return duration > 0 && position / duration >= episodeWatchedThreshold
        ? EpisodeWatchStage.watched
        : EpisodeWatchStage.watching;
  }

  // Subject history is a projection. The timestamp of episode B must not
  // prevent importing a valid, older resume point for A.
  LibraryEntry? _mergeHistory(
    LibraryEntry? current,
    LibraryEntry incoming,
    CloudSyncRecord record,
  ) {
    final next = _mergePoint(current, incoming, record);
    if (next == null || incoming.previousEpisodes.isEmpty) return next;
    final activeKey = next.episode == null
        ? null
        : next.checkpointKey(next.episode!);
    final previous = {...next.previousEpisodes};
    for (final MapEntry(:key, :value) in incoming.previousEpisodes.entries) {
      if (key == activeKey) continue;
      final saved = previous[key];
      if (saved == null || value.time.isAfter(saved.time)) {
        previous[key] = value;
      }
    }
    return next.copyWith(previousEpisodes: Map.unmodifiable(previous));
  }

  LibraryEntry? _mergePoint(
    LibraryEntry? current,
    LibraryEntry incoming,
    CloudSyncRecord record,
  ) {
    final episode = incoming.episode;
    final same =
        episode != null &&
        (episode.seasonNumber != null || incoming.previousEpisodes.isEmpty) &&
        current?.matchesEpisode(episode) == true;
    final saved = episode == null ? null : current?.checkpointFor(episode);
    // A first frame is a navigation event, not a newer playback position.
    // A slow initial pull may still carry the only actual resume point.
    if (same &&
        current != null &&
        current.isFirstFrameOnly &&
        !record.deleted &&
        record.type == CloudSyncRecordType.playbackPosition &&
        incoming.durationSeconds > 0 &&
        current.updatedAt.isAfter(incoming.updatedAt)) {
      return current.copyWith(
        positionSeconds: incoming.positionSeconds,
        durationSeconds: incoming.durationSeconds,
        watchStage: _stage(incoming.positionSeconds, incoming.durationSeconds),
      );
    }
    if (saved != null && saved.time.isAfter(incoming.updatedAt)) return current;
    if (record.deleted) {
      if (current == null || episode == null) return current;
      if (same) {
        return current.copyWith(
          positionSeconds: 0,
          durationSeconds: 0,
          watchStage: EpisodeWatchStage.firstFrame,
          updatedAt: incoming.updatedAt,
        );
      }
      return current.copyWith(
        previousEpisodes: Map.unmodifiable(
          {...current.previousEpisodes}..remove(current.checkpointKey(episode)),
        ),
      );
    }
    final imported = episode?.id == 0 && incoming.subject.source == 'bangumi';
    final stage =
        incoming.watchStage ??
        (imported
            ? EpisodeWatchStage.imported
            : _stage(incoming.positionSeconds, incoming.durationSeconds));
    final entry = incoming.copyWith(watchStage: stage);
    if (current != null && current.updatedAt.isAfter(entry.updatedAt)) {
      if (episode == null || same) return current;
      return current.copyWith(
        previousEpisodes: Map.unmodifiable({
          ...current.previousEpisodes,
          current.checkpointKey(episode): entry.checkpoint,
        }),
      );
    }
    if (same && current != null) {
      // v1 drops season metadata. Never replace a known local identity with
      // the lossy response to our own write.
      if (current.updatedAt.isAtSameMomentAs(entry.updatedAt) &&
          record.type == CloudSyncRecordType.history &&
          current.watchStage != null) {
        return current;
      }
      return current.copyWith(
        episode:
            current.episode?.seasonNumber == null &&
                episode.seasonNumber != null
            ? episode
            : null,
        positionSeconds: entry.positionSeconds,
        durationSeconds: entry.durationSeconds,
        updatedAt: entry.updatedAt,
        watchStage: stage,
      );
    }
    return entry.copyWith(
      episode: imported
          ? AnimeEpisode.fromJson({...episode!.toJson(), 'id': -episode.number})
          : null,
      previousEpisodes: current?.archiveFor(episode) ?? const {},
    );
  }

  String _storageKey(String? accountId, String key) =>
      AccountController.libraryKeyFor(accountId, key);
}

typedef _LibraryScope = AccountScope<LibraryController>;

LibraryEntry? _entryForSubject(
  List<LibraryEntry> entries,
  AnimeSubject subject,
) {
  for (final entry in entries) {
    if (sameSubjectIdentity(entry.subject, subject)) return entry;
  }
  return null;
}

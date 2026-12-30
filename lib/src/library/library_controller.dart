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
typedef LibraryCloudMutationWriter =
    Future<bool> Function(
      LibraryMutationContext context,
      CloudSyncRecordType type,
      LibraryEntry entry, {
      required bool deleted,
    });
typedef PendingFollowingReader =
    Future<Map<String, int>> Function(LibraryMutationContext);
typedef LibraryFollowingWriter =
    Future<bool> Function(
      LibraryMutationContext,
      ({Iterable<LibraryEntry> follows, Iterable<LibraryEntry> completions}),
    );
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

  Iterable<AnimeSubject> get subjects sync* {
    for (final rows in [history, favorites, following, imageFavorites]) {
      yield* rows.map((row) => row.subject);
    }
    yield* feedbacks.map((row) => row.subject).whereType<AnimeSubject>();
  }

  // Filter only the published view. Keep the original lists for persistence,
  // sync and resuming progress, and preserve unchanged list identities.
  LibrarySnapshot visibleTo(bool Function(AnimeSubject) allows) {
    List<T> filter<T>(List<T> rows, AnimeSubject? Function(T) subjectOf) {
      bool visible(T row) {
        final subject = subjectOf(row);
        return subject == null || allows(subject);
      }

      if (rows.every(visible)) return rows;
      return List.unmodifiable(rows.where(visible));
    }

    return LibrarySnapshot(
      history: filter(history, (row) => row.subject),
      favorites: filter(favorites, (row) => row.subject),
      following: filter(following, (row) => row.subject),
      imageFavorites: filter(imageFavorites, (row) => row.subject),
      feedbacks: filter(feedbacks, (row) => row.subject),
    );
  }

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
    LibraryCloudMutationWriter? writeCloudMutation,
    LibraryPlaybackMutationWriter? writePlaybackMutation,
    LibraryHistoryClearWriter? writeHistoryClear,
    PendingFollowingReader? readPendingFollowing,
    LibraryFollowingWriter? writeFollowing,
    DateTime Function()? now,
  }) : _storage = storage,
       _publishSnapshot = publishSnapshot,
       _writeCloudMutation = writeCloudMutation,
       _writePlaybackMutation = writePlaybackMutation,
       _writeHistoryClear = writeHistoryClear,
       _readPendingFollowing = readPendingFollowing,
       _writeFollowing = writeFollowing,
       _now = now ?? DateTime.now;

  final BatchStore _storage;
  final LibrarySnapshotPublisher _publishSnapshot;
  final LibraryCloudMutationWriter? _writeCloudMutation;
  final LibraryPlaybackMutationWriter? _writePlaybackMutation;
  final LibraryHistoryClearWriter? _writeHistoryClear;
  final PendingFollowingReader? _readPendingFollowing;
  final LibraryFollowingWriter? _writeFollowing;
  static const _maxHistoryWorks = 160;
  final DateTime Function() _now;

  LibrarySnapshot _snapshot = const LibrarySnapshot();
  final _scope = AccountScopeGate<LibraryController>(
    notLoaded: 'LibraryController has not been loaded',
    closed: 'LibraryController has been disposed',
    interrupted: () => const AccountException('账号已切换，请重新打开媒体库'),
    stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
  );
  final _mutationQueue = SerialQueue();
  // Only a failed first frame can authorize a missing row to be created by a
  // progress tick. A late tick after a clear or a different open must not.
  LibraryEntry? _failedFirstFrame;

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
    _failedFirstFrame = null;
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

  /// Bangumi's watched count belongs to the follow, not to playback recency.
  /// Keep old imported history readable. No new synthetic playback is created.
  Future<(int, int)> importWatching(
    Iterable<(AnimeSubject, int)> rows,
    int expectedVersion,
  ) => _mutate((scope) async {
    if (expectedVersion != scope.contextVersion) {
      throw const AccountException('账号已变更，已停止导入');
    }
    final incoming = <String, (AnimeSubject, int)>{};
    for (final row in rows) {
      final key = row.$1.identityKey;
      if ((incoming[key]?.$2 ?? -1) < row.$2) incoming[key] = row;
    }
    // A previous import may have reached the account journal just before the
    // local box failed or the account changed. Honor it even while offline.
    final readPending = _readPendingFollowing;
    final pending = scope.accountId == null || readPending == null
        ? const <String, int>{}
        : await readPending(_context(scope));
    _scope.ensureCurrent(scope);
    final follows = _snapshot.following;
    final changes = <String, LibraryEntry>{};
    final toJournal = <LibraryEntry>[];
    final additions = <LibraryEntry>[];
    final completions = <LibraryEntry, LibraryEntry>{};
    var updated = 0;
    for (final (subject, watched) in incoming.values) {
      final previous = _entryForSubject(follows, subject);
      final base =
          previous ?? LibraryEntry(subject: subject, updatedAt: _now());
      final key = base.subject.identityKey;
      final seen = changes[key] ?? previous;
      final imported = seen?.watchStage == EpisodeWatchStage.imported
          ? seen?.episode?.number ?? 0
          : 0;
      final accepted = pending[key] ?? -1;
      if (seen != null && watched <= imported && accepted <= imported) continue;
      if (seen == null) additions.add(base);
      final count = accepted > watched ? accepted : watched;
      final next = count == 0 ? base : _withWatchedCount(base, count);
      changes[key] = next;
      if (accepted >= watched) continue;
      toJournal.add(next);
      if (count == 0) continue;
      final local = _entryForSubject(_snapshot.history, subject);
      final episode = local?.episode;
      final number = episode?.displayNumber ?? 0;
      if (number > watched ||
          number == watched && local?.checkpoint.watched == true) {
        continue;
      }
      updated++;
      // Preserve the existing exact partial-completion rule. The count alone
      // cannot disambiguate seasons or manufacture a missing duration.
      if (local != null &&
          episode != null &&
          episode.number == watched &&
          episode.seasonNumber == null &&
          local.durationSeconds > 0) {
        completions[local] = local.copyWith(
          positionSeconds: 0,
          watchStage: EpisodeWatchStage.completed,
        );
      }
    }
    if (changes.isEmpty) return (0, 0);
    final next = _snapshot.copyWith(
      following: [
        for (final entry in [...additions.reversed, ...follows])
          changes[entry.subject.identityKey] ?? entry,
      ],
      history: completions.isEmpty
          ? null
          : _snapshot.history.map((e) => completions[e] ?? e),
    );
    final queued =
        toJournal.isEmpty ||
        await _requireJournal(scope, _writeFollowing, (
          follows: toJournal,
          completions: completions.values,
        ));
    await _commit(scope, next, queued: queued);
    return (additions.length, updated);
  });

  // v1 serializes a synthetic episode ID as zero. Restore its local sentinel
  // only on a Bangumi follow, never as an official playable episode.
  static LibraryEntry _withWatchedCount(LibraryEntry entry, int count) =>
      entry.copyWith(
        episode: AnimeEpisode.fromJson({
          'id': -count,
          'subjectId': entry.subject.id,
          'number': count,
        }),
        watchStage: EpisodeWatchStage.imported,
      );

  Future<bool> addHistory(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    int? expectedContextVersion,
  }) => _mutate((scope) async {
    if (expectedContextVersion != null &&
        expectedContextVersion != scope.contextVersion) {
      return false;
    }
    _failedFirstFrame = null;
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
    ].take(_maxHistoryWorks);
    await _recordCloudLibrary(scope, CloudSyncRecordType.history, entry);
    try {
      await _commit(scope, _snapshot.copyWith(history: next));
    } catch (_) {
      if (episode != null && _scope.isCurrent(scope)) _failedFirstFrame = entry;
      rethrow;
    }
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
    final target = episode.scopedKey(subjectKey: subject.identityKey);
    bool matches(LibraryEntry row) =>
        sameSubjectIdentity(row.subject, subject) &&
        row.episode != null &&
        row.checkpointKey(row.episode!) == target;
    final index = rows.indexWhere(matches);
    final failed = _failedFirstFrame;
    final recover = failed != null && matches(failed);
    if (index < 0 && !recover) return;
    final current = recover ? failed : rows[index];
    final stage = _stage(positionSeconds, durationSeconds);
    if (!recover &&
        current.positionSeconds == positionSeconds &&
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
    final next = recover
        ? [
            updated,
            ...rows.where((e) => !sameSubjectIdentity(e.subject, subject)),
          ].take(_maxHistoryWorks)
        : (rows.toList(growable: false)..[index] = updated);
    // A recovered row needs a durable base before compact writes are safe.
    await _commit(
      scope,
      _snapshot.copyWith(history: next),
      progress: recover ? null : updated,
    );
    if (recover) _failedFirstFrame = null;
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

  Future<void> clear(
    String key, {
    List<LibraryEntry>? expectedHistory,
    bool Function(AnimeSubject)? visible,
  }) => _mutate((scope) async {
    if (key == 'history' &&
        expectedHistory != null &&
        !identical(_snapshot.history, expectedHistory)) {
      throw const AccountException('观看记录已变化，请重新确认');
    }
    bool hidden(AnimeSubject? row) =>
        row != null && visible != null && !visible(row);
    final next = switch (key) {
      'history' => _snapshot.copyWith(
        history: _snapshot.history.where((e) => hidden(e.subject)),
      ),
      'imageFavorites' => _snapshot.copyWith(
        imageFavorites: _snapshot.imageFavorites.where(
          (e) => hidden(e.subject),
        ),
      ),
      'feedbacks' => _snapshot.copyWith(
        feedbacks: _snapshot.feedbacks.where((e) => hidden(e.subject)),
      ),
      _ => null,
    };
    if (next == null) return;
    var queued = false;
    if (key == 'history' && scope.accountId != null) {
      final clear = _writeHistoryClear;
      // A full history cutoff would also delete hidden progress. When
      // clearing a projection use only the existing per-work tombstones.
      if (clear != null && next.history.isEmpty) {
        queued = await _requireJournal(scope, clear, _snapshot.history);
        if (queued) _failedFirstFrame = null;
      } else {
        for (final entry in _snapshot.history) {
          if (hidden(entry.subject)) continue;
          await _recordCloudLibrary(
            scope,
            CloudSyncRecordType.history,
            entry,
            deleted: true,
          );
        }
      }
    }
    await _commit(scope, next, queued: queued);
    if (key == 'history') _failedFirstFrame = null;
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
      if (identical(items, history) &&
          record.deleted &&
          _failedFirstFrame?.subject.identityKey == record.recordId) {
        _failedFirstFrame = null;
      }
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
        final previous = items[subjectKey];
        var next = entry;
        if (record.type == CloudSyncRecordType.following &&
            entry.subject.source == 'bangumi') {
          final imported = entry.episode?.id == 0 ? entry.episode!.number : 0;
          final saved = previous?.watchStage == EpisodeWatchStage.imported
              ? previous?.episode?.number ?? 0
              : 0;
          if (saved > 0 && saved >= imported) continue;
          if (previous != null &&
              previous.episode == null &&
              entry.episode == null &&
              previous.updatedAt.isAtSameMomentAs(entry.updatedAt) &&
              previous.subject.title == entry.subject.title) {
            // An echo of an unwatched follow must not promote it to the top.
            continue;
          }
          if (imported > 0) next = _withWatchedCount(entry, imported);
        }
        items.remove(subjectKey);
        items[subjectKey] = next;
      }
    }
    bool unchanged(
      Map<String, LibraryEntry>? merged,
      List<LibraryEntry> rows,
    ) =>
        merged != null &&
        merged.length == rows.length &&
        rows.every((row) => identical(merged[row.subject.identityKey], row));
    if (unchanged(following, _snapshot.following)) following = null;
    if (unchanged(history, _snapshot.history)) history = null;
    if (favorites == null && following == null && history == null) return;
    final recent = history?.values.toList()
      ?..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    await _commit(
      scope,
      _snapshot.copyWith(
        favorites: favorites?.values.toList().reversed,
        following: following?.values.toList().reversed,
        history: recent?.take(_maxHistoryWorks),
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
    bool queued = false,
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
    // Prepare inside the guarded write. Reading the old checkpoint can also
    // fail after the account journal has already accepted this operation.
    late final writes = {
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
    try {
      await _storage.putAll(writes);
    } catch (_) {
      if (!queued) rethrow;
      // The journal can already be in flight. Retry this exact local write
      // once. Do not issue a second operation or promise a rollback.
      _scope.ensureCurrent(scope);
      try {
        await _storage.putAll(writes);
      } catch (_) {
        _scope.ensureCurrent(scope);
        throw const AccountException('操作已加入同步队列，本机暂未更新。请检查存储并稍后刷新。');
      }
    }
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

  // A repeated import is a no-op. A cleared list has no retry button.
  // Both therefore need a durable account journal before publishing locally.
  Future<bool> _requireJournal<T>(
    _LibraryScope scope,
    Future<bool> Function(LibraryMutationContext, T)? write,
    T entries,
  ) async {
    if (scope.accountId == null || write == null) return false;
    var saved = false;
    try {
      saved = await write(_context(scope), entries);
    } catch (_) {
      // Surface the same actionable message for rejected and failed writes.
    }
    _scope.ensureCurrent(scope);
    if (!saved) throw const AccountException('无法保存同步记录，请检查本机存储后重试');
    return true;
  }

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
    // One local season does not prove a shared v1 key belongs to it. A
    // legacy common position with its own qualified archive is merged below.
    final active = current?.episode;
    final remote = incoming.episode;
    if (active != null &&
        active.seasonNumber != null &&
        remote != null &&
        incoming.previousEpisodes.isEmpty &&
        (remote.seasonNumber == null ||
            (remote.seasonNumber == active.seasonNumber &&
                active.seasonEpisodeNumber != null &&
                remote.seasonEpisodeNumber == null)) &&
        active.identityKey(subjectKey: incoming.subject.identityKey) ==
            remote.identityKey(subjectKey: incoming.subject.identityKey)) {
      return current;
    }
    final next = _mergePoint(current, incoming, record);
    if (next == null || incoming.previousEpisodes.isEmpty) return next;
    final activeKey = next.episode == null
        ? null
        : next.checkpointKey(next.episode!);
    Map<String, EpisodeCheckpoint>? previous;
    for (final MapEntry(:key, :value) in incoming.previousEpisodes.entries) {
      if (key == activeKey) continue;
      final saved = next.previousEpisodes[key];
      if (saved == null || value.time.isAfter(saved.time)) {
        (previous ??= {...next.previousEpisodes})[key] = value;
      }
    }
    return previous == null
        ? next
        : next.copyWith(previousEpisodes: Map.unmodifiable(previous));
  }

  LibraryEntry? _mergePoint(
    LibraryEntry? current,
    LibraryEntry incoming,
    CloudSyncRecord record,
  ) {
    final episode = incoming.episode;
    final same = episode != null && current?.matchesEpisode(episode) == true;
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
      final enrich =
          current.episode?.seasonNumber == null && episode.seasonNumber != null;
      if (!enrich &&
          current.updatedAt.isAtSameMomentAs(entry.updatedAt) &&
          current.positionSeconds == entry.positionSeconds &&
          current.durationSeconds == entry.durationSeconds &&
          current.watchStage == stage) {
        return current;
      }
      return current.copyWith(
        episode: enrich ? episode : null,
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

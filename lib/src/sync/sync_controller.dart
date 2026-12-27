import 'dart:async';
import 'dart:math';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../core/identity/account_scope.dart';
import '../domain/anime_models.dart';
import 'cloud_sync_transport.dart';

typedef SyncHistoryUploader =
    Future<bool> Function(
      AnimeSubject subject,
      AnimeEpisode? episode,
      ExternalServiceSettings services,
    );
typedef SyncContextGuard = bool Function(int contextVersion);
typedef SyncLocalSnapshotReader = SyncLocalSnapshot Function();
typedef SyncRecordApplier = Future<void> Function(CloudSyncRecord record);
typedef SyncStatusPublisher = void Function(SyncStatus status);

abstract interface class SyncStorage {
  Object? get(String key);

  Future<void> put(String key, Object? value);
}

final class HiveSyncStorage implements SyncStorage {
  const HiveSyncStorage(this._box);

  final Box<dynamic> _box;

  @override
  Object? get(String key) => _box.get(key);

  @override
  Future<void> put(String key, Object? value) => _box.put(key, value);
}

enum SyncPhase { localOnly, checking, pending, synced, offline, expired, error }

final class SyncStatus {
  const SyncStatus({
    required this.phase,
    this.pendingMutations = 0,
    this.lastSyncedAt,
  });

  const SyncStatus.localOnly()
    : phase = SyncPhase.localOnly,
      pendingMutations = 0,
      lastSyncedAt = null;

  final SyncPhase phase;
  final int pendingMutations;
  final DateTime? lastSyncedAt;

  bool get isCloudCurrent => phase == SyncPhase.synced;
}

final class SyncLocalSnapshot {
  const SyncLocalSnapshot({
    this.favorites = const [],
    this.following = const [],
    this.history = const [],
    this.appearance = const AppearanceSettings(),
    this.playback = const PlaybackSettings(),
  });

  final List<LibraryEntry> favorites;
  final List<LibraryEntry> following;
  final List<LibraryEntry> history;
  final AppearanceSettings appearance;
  final PlaybackSettings playback;
}

/// Owns account-scoped cloud synchronization and the retained compatibility
/// collection side effect.
///
/// Cloud mutations use a durable write-ahead queue. Local controllers publish
/// UI state first, append here before writing their ordinary snapshot, and let
/// remote records enter through [applyRecord] so a pull never creates an echo
/// mutation. Authentication remains inside [CloudSyncTransport].
final class SyncController {
  SyncController({
    required SyncHistoryUploader uploadHistory,
    required SyncContextGuard isContextCurrent,
    CloudSyncTransport? cloudTransport,
    SyncStorage? storage,
    SyncLocalSnapshotReader? readLocalSnapshot,
    SyncRecordApplier? applyRecord,
    Future<void> Function(Iterable<CloudSyncRecord>)? applyLibraryRecords,
    SyncStatusPublisher? publishStatus,
    this.operationTimeout = const Duration(seconds: 10),
    this.retryDelay = const Duration(seconds: 30),
    DateTime Function()? now,
    Random? secureRandom,
  }) : assert(operationTimeout > Duration.zero),
       assert(retryDelay > Duration.zero),
       _uploadHistory = uploadHistory,
       _scope = AccountScopeGate<SyncController>(
         notLoaded: 'Sync controller is not configured.',
         closed: 'Sync controller is disposed.',
         isContextCurrent: isContextCurrent,
       ),
       _cloudTransport = cloudTransport,
       _storage = storage,
       _readLocalSnapshot = readLocalSnapshot,
       _applyRecord = applyRecord,
       _applyLibraryRecords = applyLibraryRecords,
       _publishStatus = publishStatus,
       _now = now ?? DateTime.now,
       _secureRandom = secureRandom ?? Random.secure();

  static const _deviceKey = 'sync.device.v1';
  static const _stateSuffix = 'syncState.v1';
  static const _schemaVersion = 1;
  static const _maxReceipts = 200;
  static const _yieldEveryBatches = 20;

  final SyncHistoryUploader _uploadHistory;
  final AccountScopeGate<SyncController> _scope;
  final CloudSyncTransport? _cloudTransport;
  final SyncStorage? _storage;
  final SyncLocalSnapshotReader? _readLocalSnapshot;
  final SyncRecordApplier? _applyRecord;
  final Future<void> Function(Iterable<CloudSyncRecord>)? _applyLibraryRecords;
  final SyncStatusPublisher? _publishStatus;
  final DateTime Function() _now;
  final Random _secureRandom;
  final Duration operationTimeout;
  final Duration retryDelay;

  var _compatibilityEpoch = 0;
  var _cloudReady = false;
  var _authExpired = false;
  ExternalServiceSettings _services = const ExternalServiceSettings();
  _PersistentSyncState _persistentState = const _PersistentSyncState();
  SyncStatus _status = const SyncStatus.localOnly();
  Future<void> _compatibilityQueue = Future<void>.value();
  Future<void> _writeQueue = Future<void>.value();
  Future<void> _networkQueue = Future<void>.value();
  int? _queuedEpoch;
  Timer? _retryTimer;

  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  SyncStatus get status => _status;

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
    required ExternalServiceSettings services,
  }) {
    _scope.ensureOpen();
    _retryTimer?.cancel();
    _retryTimer = null;
    final scope = _scope.begin(accountId, contextVersion);
    _services = services;
    _scope.ready(scope);
    _cloudReady = false;
    _authExpired = false;
    _persistentState = const _PersistentSyncState();
    if (accountId == null || !_hasCloudDependencies) {
      _setStatus(scope, const SyncStatus.localOnly());
      return;
    }
    _setStatus(scope, const SyncStatus(phase: SyncPhase.checking));
    unawaited(
      _write<void>(() async {
        if (!_scope.isCurrent(scope)) return;
        try {
          _persistentState = _readPersistentState(accountId);
          await _ensureDeviceId();
          if (!_scope.isCurrent(scope)) return;
          _cloudReady = true;
          _setStatus(
            scope,
            SyncStatus(
              phase: _persistentState.queue.isEmpty
                  ? SyncPhase.checking
                  : SyncPhase.pending,
              pendingMutations: _persistentState.queue.length,
              lastSyncedAt: _persistentState.lastSyncedAt,
            ),
          );
          _scheduleCloudSync(scope);
        } on FormatException {
          _setStatus(
            scope,
            SyncStatus(
              phase: SyncPhase.error,
              lastSyncedAt: _persistentState.lastSyncedAt,
            ),
          );
        } on Object {
          _setStatus(
            scope,
            SyncStatus(
              phase: SyncPhase.error,
              lastSyncedAt: _persistentState.lastSyncedAt,
            ),
          );
        }
      }),
    );
  }

  void applyServices(
    ExternalServiceSettings services, {
    required int contextVersion,
  }) {
    final scope = _scope.capture();
    if (scope.contextVersion != contextVersion || !_scope.isCurrent(scope)) {
      return;
    }
    final syncEnabledChanged =
        _services.publicCollectionSyncEnabled !=
        services.publicCollectionSyncEnabled;
    _services = services;
    // This switch controls only the optional public collection uploader.
    if (syncEnabledChanged) _compatibilityEpoch++;
  }

  Future<bool> enqueueLibrary({
    required String? accountId,
    required int contextVersion,
    required CloudSyncRecordType type,
    required LibraryEntry entry,
    bool deleted = false,
  }) => _enqueueCloudMutation(
    accountId: accountId,
    contextVersion: contextVersion,
    create: (mutationId) => CloudSyncMutation.library(
      mutationId: mutationId,
      type: type,
      entry: entry,
      deleted: deleted,
    ),
  );

  /// One durable barrier for the user's explicit clear. v1 has only per-work
  /// tombstones, so the cutoff protects this device from older position rows
  /// delivered later. It neither guesses nor deletes unknown server keys.
  Future<bool> enqueueHistoryClear({
    required String? accountId,
    required int contextVersion,
    required List<LibraryEntry> entries,
  }) async {
    final scope = _scope.capture();
    if (accountId == null ||
        scope.accountId != accountId ||
        scope.contextVersion != contextVersion ||
        !_scope.isCurrent(scope)) {
      return false;
    }
    final stored = await _write<bool>(() async {
      if (!_scope.isCurrent(scope) || !_cloudReady) return false;
      final clearedAt = _now().toUtc();
      final existing = _persistentState.queue;
      final deletions = {
        for (final mutation in existing)
          if (mutation.type == CloudSyncRecordType.history)
            mutation.recordId: LibraryEntry.fromJson(mutation.payload),
        for (final entry in entries) entry.subject.identityKey: entry,
      };
      final queue = [
        for (final item in existing)
          if (item.type != CloudSyncRecordType.history &&
              item.type != CloudSyncRecordType.playbackPosition)
            item,
        for (final entry in deletions.values)
          CloudSyncMutation.library(
            mutationId: _nextMutationIdSync(),
            type: CloudSyncRecordType.history,
            entry: entry.copyWith(updatedAt: clearedAt),
            deleted: true,
          ),
      ];
      _persistentState = _persistentState.copyWith(
        queue: queue,
        historyClearedAt: clearedAt,
      );
      await _persistState(scope);
      if (!_scope.isCurrent(scope)) return false;
      _setStatus(
        scope,
        SyncStatus(
          phase: _authExpired ? SyncPhase.expired : SyncPhase.pending,
          pendingMutations: queue.length,
          lastSyncedAt: _persistentState.lastSyncedAt,
        ),
      );
      return true;
    });
    if (stored && !_authExpired) _scheduleCloudSync(scope);
    return stored;
  }

  Future<bool> enqueuePlaybackPosition({
    required String? accountId,
    required int contextVersion,
    required LibraryEntry entry,
  }) {
    if (!_canSyncPosition(entry)) return Future.value(false);
    return _enqueueCloudMutation(
      accountId: accountId,
      contextVersion: contextVersion,
      create: (mutationId) => CloudSyncMutation.playbackPosition(
        mutationId: mutationId,
        entry: entry,
      ),
    );
  }

  Future<bool> enqueueAppearance({
    required String? accountId,
    required int contextVersion,
    required AppearanceSettings settings,
  }) => _enqueueCloudMutation(
    accountId: accountId,
    contextVersion: contextVersion,
    create: (mutationId) => CloudSyncMutation.appearance(
      mutationId: mutationId,
      settings: settings,
    ),
  );

  Future<bool> enqueuePlaybackSettings({
    required String? accountId,
    required int contextVersion,
    required PlaybackSettings settings,
  }) => _enqueueCloudMutation(
    accountId: accountId,
    contextVersion: contextVersion,
    create: (mutationId) => CloudSyncMutation.playbackSettings(
      mutationId: mutationId,
      settings: settings,
    ),
  );

  Future<void> synchronize() async {
    final scope = _scope.capture();
    if (scope.accountId == null || !_cloudReady || _authExpired) return;
    _scheduleCloudSync(scope);
    await _networkQueue;
  }

  Future<bool> syncHistory({
    required String? accountId,
    required int contextVersion,
    required AnimeSubject subject,
    required AnimeEpisode? episode,
  }) {
    final scope = _scope.capture();
    if (scope.accountId != accountId ||
        scope.contextVersion != contextVersion ||
        !_scope.isCurrent(scope) ||
        !_services.publicCollectionSyncEnabled) {
      return Future<bool>.value(false);
    }
    final services = _services;
    final epoch = _compatibilityEpoch;
    bool isCurrent() => _scope.isCurrent(scope) && epoch == _compatibilityEpoch;
    final completer = Completer<bool>();
    final operation = _compatibilityQueue.then((_) async {
      if (!isCurrent()) {
        completer.complete(false);
        return;
      }
      var acknowledged = false;
      try {
        acknowledged = await _uploadHistory(
          subject,
          episode,
          services,
        ).timeout(operationTimeout);
      } catch (_) {
        // This optional compatibility side effect is isolated from the durable
        // Zeluna sync protocol and from the already-persisted local mutation.
      }
      completer.complete(isCurrent() && acknowledged);
    });
    _compatibilityQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return completer.future;
  }

  Future<void> settle() async {
    await _compatibilityQueue;
    await _writeQueue;
    await _networkQueue;
    await _writeQueue;
  }

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  bool get _hasCloudDependencies =>
      _cloudTransport != null &&
      _storage != null &&
      _readLocalSnapshot != null &&
      _applyRecord != null;

  Future<bool> _enqueueCloudMutation({
    required String? accountId,
    required int contextVersion,
    required CloudSyncMutation Function(String mutationId) create,
  }) async {
    final scope = _scope.capture();
    if (scope.accountId == null ||
        scope.accountId != accountId ||
        scope.contextVersion != contextVersion ||
        !_scope.isCurrent(scope)) {
      return false;
    }
    final stored = await _write<bool>(() async {
      if (!_scope.isCurrent(scope) || !_cloudReady) return false;
      final mutation = create(_nextMutationIdSync());
      final compacted =
          _persistentState.queue
              .where((item) => !mutation.supersedes(item))
              .toList(growable: true)
            ..add(mutation);
      _persistentState = _persistentState.copyWith(queue: compacted);
      await _persistState(scope);
      if (!_scope.isCurrent(scope)) return false;
      _setStatus(
        scope,
        SyncStatus(
          phase: _authExpired ? SyncPhase.expired : SyncPhase.pending,
          pendingMutations: compacted.length,
          lastSyncedAt: _persistentState.lastSyncedAt,
        ),
      );
      return true;
    });
    if (stored && !_authExpired) _scheduleCloudSync(scope);
    return stored;
  }

  void _scheduleCloudSync(_SyncScope scope) {
    if (!_scope.isCurrent(scope) || !_cloudReady || _authExpired) return;
    // At most one queued pass per account epoch, in addition to the in-flight
    // pass. Later edits compact into the durable outbox before the next push.
    if (_queuedEpoch == scope.epoch) return;
    _queuedEpoch = scope.epoch;
    final operation = _networkQueue.then((_) {
      if (_queuedEpoch == scope.epoch) _queuedEpoch = null;
      return _runCloudSync(scope);
    });
    _networkQueue = operation.then<void>((_) {}, onError: (_, _) {});
  }

  Future<void> _runCloudSync(_SyncScope scope) async {
    if (!_scope.isCurrent(scope) || !_cloudReady || _authExpired) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    try {
      await _pushPending(scope);
      if (!_scope.isCurrent(scope)) return;
      if (!_persistentState.migrated) {
        // Capture only local candidates before applying the first remote row.
        // Retrying a partially applied page cannot turn a remote key into a
        // baseline mutation. The candidate set shrinks with each durable page.
        if (_persistentState.migrationCandidates == null) {
          await _write<void>(() async {
            if (!_scope.isCurrent(scope)) return;
            _persistentState = _persistentState.copyWith(
              cursor: 0,
              migrationCandidates: _migrationPlan().keys.toSet(),
            );
            await _persistState(scope);
          });
        }
        await _pullPages(scope);
        if (!_scope.isCurrent(scope)) return;
        await _write<void>(() async {
          if (!_scope.isCurrent(scope)) return;
          final eligible = {..._persistentState.migrationCandidates!};
          for (final item in _persistentState.queue) {
            eligible.remove(_recordIdentity(item.type, item.recordId));
          }
          final queue = [
            ..._persistentState.queue,
            for (final item in _migrationPlan().entries)
              if (eligible.contains(item.key)) item.value(),
          ];
          _persistentState = _persistentState.copyWith(
            migrated: true,
            queue: queue,
          );
          await _persistState(scope);
        });
        await _pushPending(scope);
      }
      if (!_scope.isCurrent(scope)) return;
      await _pullPages(scope);
      if (!_scope.isCurrent(scope)) return;
      final syncedAt = _now().toUtc();
      await _write<void>(() async {
        if (!_scope.isCurrent(scope)) return;
        _persistentState = _persistentState.copyWith(lastSyncedAt: syncedAt);
        await _persistState(scope);
      });
      _setStatus(
        scope,
        SyncStatus(
          phase: _persistentState.queue.isEmpty
              ? SyncPhase.synced
              : SyncPhase.pending,
          pendingMutations: _persistentState.queue.length,
          lastSyncedAt: syncedAt,
        ),
      );
    } on CloudSyncAuthenticationException {
      if (!_scope.isCurrent(scope)) return;
      _authExpired = true;
      _setStatus(
        scope,
        SyncStatus(
          phase: SyncPhase.expired,
          pendingMutations: _persistentState.queue.length,
          lastSyncedAt: _persistentState.lastSyncedAt,
        ),
      );
    } on TimeoutException {
      _markOffline(scope);
    } on CloudSyncUnavailableException {
      _markOffline(scope);
    } on Object {
      if (!_scope.isCurrent(scope)) return;
      _setStatus(
        scope,
        SyncStatus(
          phase: SyncPhase.error,
          pendingMutations: _persistentState.queue.length,
          lastSyncedAt: _persistentState.lastSyncedAt,
        ),
      );
    }
  }

  void _markOffline(_SyncScope scope) {
    if (!_scope.isCurrent(scope)) return;
    _setStatus(
      scope,
      SyncStatus(
        phase: SyncPhase.offline,
        pendingMutations: _persistentState.queue.length,
        lastSyncedAt: _persistentState.lastSyncedAt,
      ),
    );
    _retryTimer = Timer(retryDelay, () {
      if (_scope.isCurrent(scope) && !_authExpired) _scheduleCloudSync(scope);
    });
  }

  Future<void> _pushPending(_SyncScope scope) async {
    var limit = 100;
    for (var batch = 0; _scope.isCurrent(scope); batch++) {
      if (batch > 0 && batch % _yieldEveryBatches == 0) {
        await Future<void>.delayed(Duration.zero);
      }
      await _writeQueue;
      if (!_scope.isCurrent(scope)) return;
      final pending = _persistentState.queue
          .take(limit)
          .toList(growable: false);
      if (pending.isEmpty) return;
      final CloudSyncPushResult result;
      try {
        result = await _cloudTransport!.push(pending).timeout(operationTimeout);
      } on CloudSyncPageTooLarge {
        if (pending.length <= 1) rethrow;
        // The server may already have committed this batch. Keep the same
        // mutation IDs so resubmitting smaller groups remains idempotent.
        limit = pending.length ~/ 2;
        continue;
      }
      if (!_scope.isCurrent(scope)) return;
      final expected = {for (final item in pending) item.mutationId: item};
      final acknowledged = result.acknowledged;
      if (acknowledged.length != pending.length) {
        throw const CloudSyncProtocolException();
      }
      // A merged payload may differ, but every submitted mutation must have
      // exactly one receipt for its own record before any local side effects.
      for (final record in acknowledged) {
        final sent = expected.remove(record.clientMutationId);
        if (sent == null ||
            sent.type != record.type ||
            sent.recordId != record.recordId) {
          throw const CloudSyncProtocolException();
        }
      }
      await _applyRecords(scope, acknowledged);
      if (!_scope.isCurrent(scope)) return;
      final acknowledgedIds = acknowledged
          .map((item) => item.clientMutationId)
          .toSet();
      await _write<void>(() async {
        if (!_scope.isCurrent(scope)) return;
        final receipts = [
          ..._persistentState.receipts,
          ...acknowledged.map(
            (item) => _SyncReceipt(
              mutationId: item.clientMutationId,
              serverRevision: item.serverRevision,
            ),
          ),
        ];
        // Push receipts cover only submitted mutations, not intervening remote
        // records. Only an applied pull page may advance the pull cursor.
        _persistentState = _persistentState.copyWith(
          queue: _persistentState.queue
              .where((item) => !acknowledgedIds.contains(item.mutationId))
              .toList(growable: false),
          receipts: receipts.length <= _maxReceipts
              ? receipts
              : receipts.sublist(receipts.length - _maxReceipts),
        );
        await _persistState(scope);
      });
    }
  }

  Future<void> _pullPages(_SyncScope scope) async {
    var limit = 200;
    for (var page = 1; _scope.isCurrent(scope); page++) {
      final cursor = _persistentState.cursor;
      final CloudSyncPullResult result;
      try {
        result = await _cloudTransport!
            .pull(afterRevision: cursor, limit: limit)
            .timeout(operationTimeout);
      } on CloudSyncPageTooLarge {
        if (limit <= 1) rethrow;
        limit ~/= 2;
        continue;
      }
      if (!_scope.isCurrent(scope)) return;
      var lastRevision = cursor;
      for (final record in result.records) {
        if (record.serverRevision <= lastRevision) {
          throw const CloudSyncProtocolException();
        }
        lastRevision = record.serverRevision;
      }
      if (result.nextRevision != lastRevision ||
          (result.records.isEmpty && result.hasMore == true)) {
        throw const CloudSyncProtocolException();
      }
      if (result.records.isEmpty) return;
      await _applyRecords(scope, result.records);
      if (!_scope.isCurrent(scope)) return;
      await _write<void>(() async {
        if (!_scope.isCurrent(scope)) return;
        final remaining = _persistentState.migrationCandidates?.toSet();
        for (final record in result.records) {
          remaining?.remove(_recordIdentity(record.type, record.recordId));
        }
        _persistentState = _persistentState.copyWith(
          cursor: lastRevision,
          migrationCandidates: remaining,
        );
        await _persistState(scope);
      });
      if (!(result.hasMore ?? result.records.length >= limit)) return;
      if (page % _yieldEveryBatches == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
  }

  Future<void> _applyRecords(
    _SyncScope scope,
    Iterable<CloudSyncRecord> records,
  ) async {
    final batch = _applyLibraryRecords;
    final pending = <CloudSyncRecord>[];
    List<CloudSyncMutation>? indexed;
    var newest = <String, String>{};

    bool accepts(CloudSyncRecord record) {
      if (!_scope.isCurrent(scope)) return false;
      final cleared = _persistentState.historyClearedAt;
      if (cleared != null &&
          !record.deleted &&
          (record.type == CloudSyncRecordType.history ||
              record.type == CloudSyncRecordType.playbackPosition)) {
        final updated = DateTime.tryParse(
          record.payload['updatedAt']?.toString() ?? '',
        );
        if (updated == null || !updated.isAfter(cleared)) return false;
      }
      final queue = _persistentState.queue;
      if (!identical(queue, indexed)) {
        newest = {
          for (final item in queue)
            _recordIdentity(item.type, item.recordId): item.mutationId,
        };
        indexed = queue;
      }
      final mutation = newest[_recordIdentity(record.type, record.recordId)];
      return mutation == null || mutation == record.clientMutationId;
    }

    Future<void> flush() async {
      if (pending.isEmpty || !_scope.isCurrent(scope)) return;
      // Re-check eligibility when the library's serialized write actually
      // starts. A local edit can be queued ahead of a network response.
      await batch!(pending.where(accepts));
      pending.clear();
    }

    for (final record in records) {
      if (!_scope.isCurrent(scope)) return;
      if (batch != null &&
          record.type != CloudSyncRecordType.appearanceSettings &&
          record.type != CloudSyncRecordType.playbackSettings) {
        pending.add(record);
      } else {
        if (pending.isNotEmpty) await flush();
        if (accepts(record)) await _applyRecord!(record);
      }
    }
    if (pending.isNotEmpty) await flush();
  }

  // Both sides of migration must use the same identities. Allocate operation
  // IDs only for keys that survived the remote scan and have no pending edit.
  Map<String, CloudSyncMutation Function()> _migrationPlan() {
    final snapshot = _readLocalSnapshot!();
    final plan = <String, CloudSyncMutation Function()>{};
    void add(CloudSyncRecordType type, Iterable<LibraryEntry> entries) {
      for (final entry in entries) {
        plan[_recordIdentity(type, entry.subject.identityKey)] = () =>
            CloudSyncMutation.library(
              mutationId: _nextMutationIdSync(),
              type: type,
              entry: entry,
            );
      }
    }

    add(CloudSyncRecordType.favorite, snapshot.favorites);
    add(CloudSyncRecordType.following, snapshot.following);
    add(CloudSyncRecordType.history, snapshot.history);
    for (final entry in snapshot.history.where(_canSyncPosition)) {
      final key = entry.episode!.identityKey(
        subjectKey: entry.subject.identityKey,
      );
      plan[_recordIdentity(CloudSyncRecordType.playbackPosition, key)] = () =>
          CloudSyncMutation.playbackPosition(
            mutationId: _nextMutationIdSync(),
            entry: entry,
          );
    }
    plan[_recordIdentity(
      CloudSyncRecordType.appearanceSettings,
      'settings:appearance',
    )] = () => CloudSyncMutation.appearance(
      mutationId: _nextMutationIdSync(),
      settings: snapshot.appearance,
    );
    plan[_recordIdentity(
      CloudSyncRecordType.playbackSettings,
      'settings:playback',
    )] = () => CloudSyncMutation.playbackSettings(
      mutationId: _nextMutationIdSync(),
      settings: snapshot.playback,
    );
    return plan;
  }

  // The position wire format rejects positive offsets without a duration.
  // Keep such history locally and sync its position once duration is known.
  static bool _canSyncPosition(LibraryEntry entry) =>
      entry.episode != null &&
      (entry.positionSeconds <= 0 || entry.durationSeconds > 0);

  String _nextMutationIdSync() {
    final deviceId = _persistentState.deviceId;
    if (deviceId == null || deviceId.isEmpty) {
      throw const FormatException('Cloud sync device identity is unavailable.');
    }
    final counter = _persistentState.counter + 1;
    _persistentState = _persistentState.copyWith(counter: counter);
    return 'sync:v1:$deviceId:${counter.toRadixString(16).padLeft(12, '0')}';
  }

  Future<void> _ensureDeviceId() async {
    final storage = _storage!;
    final existing = storage.get(_deviceKey)?.toString().trim() ?? '';
    final deviceId = _validDeviceId(existing) ? existing : _newDeviceId();
    if (existing != deviceId) await storage.put(_deviceKey, deviceId);
    _persistentState = _persistentState.copyWith(deviceId: deviceId);
  }

  _PersistentSyncState _readPersistentState(String accountId) {
    final value = _storage!.get(_stateKey(accountId));
    if (value == null) return const _PersistentSyncState();
    if (value is! Map) throw const FormatException('Invalid sync state.');
    final json = value.map((key, value) => MapEntry(key.toString(), value));
    if (json['schemaVersion'] != _schemaVersion) {
      throw const FormatException('Unsupported sync state schema.');
    }
    final cursor = _nonNegativeInt(json['cursor']);
    final counter = _nonNegativeInt(json['counter']);
    final rawQueue = json['queue'];
    final rawReceipts = json['receipts'];
    if (rawQueue is! List || rawReceipts is! List) {
      throw const FormatException('Invalid sync state collections.');
    }
    final queue = <CloudSyncMutation>[];
    for (final item in rawQueue) {
      final row = _stringMap(item);
      try {
        queue.add(CloudSyncMutation.fromJson(row));
      } on FormatException {
        if (!_hasLocalCopyOfLegacyPosition(row)) rethrow;
      }
    }
    final receipts = rawReceipts
        .map((item) => _SyncReceipt.fromJson(_stringMap(item)))
        .toList(growable: false);
    final syncedRaw = json['lastSyncedAt']?.toString() ?? '';
    final syncedAt = syncedRaw.isEmpty ? null : DateTime.tryParse(syncedRaw);
    if (syncedRaw.isNotEmpty && syncedAt == null) {
      throw const FormatException('Invalid sync timestamp.');
    }
    final clearedRaw = json['historyClearedAt']?.toString() ?? '';
    final clearedAt = DateTime.tryParse(clearedRaw);
    if (clearedRaw.isNotEmpty && clearedAt == null) {
      throw const FormatException('Invalid history cutoff.');
    }
    final candidates = json['migrationCandidates'];
    if (candidates != null &&
        (candidates is! List || candidates.any((item) => item is! String))) {
      throw const FormatException('Invalid sync migration checkpoint.');
    }
    return _PersistentSyncState(
      historyClearedAt: clearedAt,
      migrationCandidates: candidates == null
          ? null
          : (candidates as List).cast<String>().toSet(),
      migrated: json['migrated'] as bool? ?? false,
      cursor: cursor,
      counter: counter,
      queue: queue,
      receipts: receipts.length <= _maxReceipts
          ? receipts
          : receipts.sublist(receipts.length - _maxReceipts),
      lastSyncedAt: syncedAt?.toUtc(),
    );
  }

  // Older clients could queue a positive position before the duration was
  // available. Never discard the sole copy or weaken incoming wire validation.
  bool _hasLocalCopyOfLegacyPosition(Map<String, dynamic> row) {
    if (row['type'] != CloudSyncRecordType.playbackPosition.wireName ||
        row['deleted'] != false) {
      return false;
    }
    final payload = _stringMap(row['payload']);
    final seconds = payload['positionSeconds'];
    if (payload['durationSeconds'] != 0 ||
        payload['completed'] != false ||
        seconds is! int ||
        seconds <= 0) {
      return false;
    }
    // Validate the envelope, timestamp and episode identity in isolation.
    // This temporary copy is never persisted or sent to the server.
    CloudSyncMutation.fromJson({
      ...row,
      'payload': {...payload, 'positionSeconds': 0},
    });
    final entry = LibraryEntry.fromJson(payload);
    return _readLocalSnapshot!().history.any(
      (local) =>
          local.subject.identityKey == entry.subject.identityKey &&
          local.matchesEpisode(entry.episode!) &&
          local.positionSeconds == seconds &&
          !local.updatedAt.isBefore(entry.updatedAt),
    );
  }

  Future<void> _persistState(_SyncScope scope) async {
    if (!_scope.isCurrent(scope) || scope.accountId == null) return;
    await _storage!.put(_stateKey(scope.accountId!), _persistentState.toJson());
    if (!_scope.isCurrent(scope)) return;
  }

  Future<T> _write<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final operation = _writeQueue.then((_) async {
      final before = _persistentState;
      final epoch = _scope.epoch;
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        // A failed storage write must not advance the live cursor, retire
        // an outbox record, or complete migration. Never recycle a used ID.
        if (epoch == _scope.epoch) {
          _persistentState = before.copyWith(
            counter: max(before.counter, _persistentState.counter),
          );
        }
        completer.completeError(error, stackTrace);
      }
    });
    _writeQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return completer.future;
  }

  void _setStatus(_SyncScope scope, SyncStatus status) {
    if (!_scope.isCurrent(scope)) return;
    _status = status;
    _publishStatus?.call(status);
  }

  String _newDeviceId() {
    final bytes = List<int>.generate(16, (_) => _secureRandom.nextInt(256));
    return bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
  }

  static bool _validDeviceId(String value) =>
      RegExp(r'^[a-f0-9]{32}$').hasMatch(value);

  static String _stateKey(String accountId) =>
      'account.$accountId.$_stateSuffix';

  static String _recordIdentity(CloudSyncRecordType type, String recordId) =>
      '${type.wireName}|$recordId';
}

final class _PersistentSyncState {
  const _PersistentSyncState({
    this.deviceId,
    this.migrated = false,
    this.migrationCandidates,
    this.historyClearedAt,
    this.cursor = 0,
    this.counter = 0,
    this.queue = const [],
    this.receipts = const [],
    this.lastSyncedAt,
  });

  final String? deviceId;
  final bool migrated;
  final Set<String>? migrationCandidates;
  final DateTime? historyClearedAt;
  final int cursor;
  final int counter;
  final List<CloudSyncMutation> queue;
  final List<_SyncReceipt> receipts;
  final DateTime? lastSyncedAt;

  _PersistentSyncState copyWith({
    String? deviceId,
    bool? migrated,
    Set<String>? migrationCandidates,
    DateTime? historyClearedAt,
    int? cursor,
    int? counter,
    List<CloudSyncMutation>? queue,
    List<_SyncReceipt>? receipts,
    DateTime? lastSyncedAt,
  }) => _PersistentSyncState(
    deviceId: deviceId ?? this.deviceId,
    migrated: migrated ?? this.migrated,
    historyClearedAt: historyClearedAt ?? this.historyClearedAt,
    migrationCandidates: (migrated ?? this.migrated)
        ? null
        : migrationCandidates ?? this.migrationCandidates,
    cursor: cursor ?? this.cursor,
    counter: counter ?? this.counter,
    queue: queue ?? this.queue,
    receipts: receipts ?? this.receipts,
    lastSyncedAt: lastSyncedAt ?? this.lastSyncedAt,
  );

  Map<String, dynamic> toJson() => {
    'schemaVersion': SyncController._schemaVersion,
    'migrated': migrated,
    if (historyClearedAt != null)
      'historyClearedAt': historyClearedAt!.toUtc().toIso8601String(),
    if (migrationCandidates != null)
      'migrationCandidates': migrationCandidates!.toList(growable: false),
    'cursor': cursor,
    'counter': counter,
    'queue': queue.map((item) => item.toJson()).toList(growable: false),
    'receipts': receipts.map((item) => item.toJson()).toList(growable: false),
    if (lastSyncedAt != null)
      'lastSyncedAt': lastSyncedAt!.toUtc().toIso8601String(),
  };
}

final class _SyncReceipt {
  const _SyncReceipt({required this.mutationId, required this.serverRevision});

  factory _SyncReceipt.fromJson(Map<String, dynamic> json) {
    final mutationId = json['mutationId']?.toString() ?? '';
    if (mutationId.length < 16 ||
        mutationId.length > 100 ||
        !RegExp(r'^[A-Za-z0-9:_-]+$').hasMatch(mutationId)) {
      throw const FormatException('Invalid persisted sync receipt.');
    }
    return _SyncReceipt(
      mutationId: mutationId,
      serverRevision: _nonNegativeInt(json['serverRevision']),
    );
  }

  final String mutationId;
  final int serverRevision;

  Map<String, dynamic> toJson() => {
    'mutationId': mutationId,
    'serverRevision': serverRevision,
  };
}

typedef _SyncScope = AccountScope<SyncController>;

Map<String, dynamic> _stringMap(Object? value) {
  if (value is! Map) throw const FormatException('Expected persisted map.');
  return value.map((key, value) => MapEntry(key.toString(), value));
}

int _nonNegativeInt(Object? value) {
  if (value is! num || !value.isFinite || value < 0 || value.toInt() != value) {
    throw const FormatException('Expected a non-negative integer.');
  }
  return value.toInt();
}

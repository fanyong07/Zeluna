import 'dart:async';
import 'dart:math';

import '../core/identity/account_scope.dart';
import '../core/local_store.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';
import '../library/library_controller.dart';
import 'cloud_sync_transport.dart';

typedef SyncContextGuard = bool Function(int contextVersion);
typedef SyncLocalSnapshotReader = SyncLocalSnapshot Function();
typedef SyncRecordApplier = Future<void> Function(CloudSyncRecord record);
typedef SyncStatusPublisher = void Function(SyncStatus status);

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

/// Owns the account's durable outbound queue and applies remote records
/// without echoing them. Authentication stays inside [CloudSyncTransport].
final class SyncController {
  SyncController({
    required SyncContextGuard isContextCurrent,
    CloudSyncTransport? cloudTransport,
    ValueStore? storage,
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

  final AccountScopeGate<SyncController> _scope;
  final CloudSyncTransport? _cloudTransport;
  final ValueStore? _storage;
  final SyncLocalSnapshotReader? _readLocalSnapshot;
  final SyncRecordApplier? _applyRecord;
  final Future<void> Function(Iterable<CloudSyncRecord>)? _applyLibraryRecords;
  final SyncStatusPublisher? _publishStatus;
  final DateTime Function() _now;
  final Random _secureRandom;
  final Duration operationTimeout;
  final Duration retryDelay;

  var _cloudReady = false;
  var _authExpired = false;
  _Checkpoint _checkpoint = _Checkpoint();
  late String _deviceId;
  var _counter = 0;
  SyncStatus _status = const SyncStatus.localOnly();
  final _writeQueue = SerialQueue();
  final _networkQueue = SerialQueue();
  int? _queuedEpoch;
  Timer? _retryTimer;

  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  SyncStatus get status => _status;

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) {
    _scope.ensureOpen();
    _retryTimer?.cancel();
    _retryTimer = null;
    final scope = _scope.begin(accountId, contextVersion);
    _scope.ready(scope);
    _cloudReady = false;
    _authExpired = false;
    _checkpoint = _Checkpoint();
    if (accountId == null || !_hasCloudDependencies) {
      _setStatus(scope, const SyncStatus.localOnly());
      return;
    }
    _setStatus(scope, const SyncStatus(phase: SyncPhase.checking));
    unawaited(
      _writeQueue.run(() async {
        if (!_scope.isCurrent(scope)) return;
        try {
          final (state, counter) = _readPersistentState(accountId);
          final device = await _ensureDeviceId();
          if (!_scope.isCurrent(scope)) return;
          _deviceId = device;
          _checkpoint = state;
          _counter = counter;
          _cloudReady = true;
          _report(scope, SyncPhase.checking);
          _scheduleCloudSync(scope);
        } catch (_) {
          _report(scope, SyncPhase.error);
        }
      }),
    );
  }

  LibraryController createLibrary({
    required BatchStore storage,
    required LibrarySnapshotPublisher publishSnapshot,
  }) => LibraryController(
    storage: storage,
    publishSnapshot: publishSnapshot,
    readPendingFollowing: (context) async {
      await _writeQueue.settled;
      if (accountId != context.accountId ||
          contextVersion != context.contextVersion) {
        return const {};
      }
      return {
        for (final mutation in _checkpoint.queue)
          if (mutation.type == CloudSyncRecordType.following &&
              !mutation.deleted)
            mutation.recordId: switch (mutation.payload['episode']) {
              {'id': 0, 'number': final int count} => count,
              _ => 0,
            },
      };
    },
    writeFollowing: (context, batch) =>
        _enqueue(context.accountId, context.contextVersion, (state) {
          final entries = batch.follows;
          final ids = {for (final entry in entries) entry.subject.identityKey};
          state.queue
            ..removeWhere(
              (item) =>
                  item.type == CloudSyncRecordType.following &&
                  ids.contains(item.recordId),
            )
            ..addAll(
              entries.map(
                (entry) => CloudSyncMutation.library(
                  mutationId: _nextMutationIdSync(),
                  type: CloudSyncRecordType.following,
                  entry: entry,
                ),
              ),
            );
          // A partial episode completed by this import must survive a crash
          // between the journal and the ordinary library snapshot as well.
          for (final entry in batch.completions) {
            final position = CloudSyncMutation.playbackPosition(
              mutationId: _nextMutationIdSync(),
              entry: entry,
            );
            state.queue
              ..removeWhere(position.supersedes)
              ..add(position);
          }
        }),
    writeHistoryClear: (context, entries) => enqueueHistoryClear(
      accountId: context.accountId,
      contextVersion: context.contextVersion,
      entries: entries,
    ),
    writeCloudMutation: (context, type, entry, {required deleted}) =>
        enqueueLibrary(
          accountId: context.accountId,
          contextVersion: context.contextVersion,
          type: type,
          entry: entry,
          deleted: deleted,
        ),
    writePlaybackMutation: (context, entry) => enqueuePlaybackPosition(
      locallySaved: true,
      accountId: context.accountId,
      contextVersion: context.contextVersion,
      entry: entry,
    ),
  );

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
  }) => _enqueue(accountId, contextVersion, (state) {
    final clearedAt = _now().toUtc();
    final deletions = {
      for (final mutation in state.queue)
        if (mutation.type == CloudSyncRecordType.history)
          mutation.recordId: LibraryEntry.fromJson(mutation.payload),
      for (final entry in entries) entry.subject.identityKey: entry,
    };
    state.historyClearedAt = clearedAt;
    state.queue
      ..removeWhere(
        (item) =>
            item.type == CloudSyncRecordType.history ||
            item.type == CloudSyncRecordType.playbackPosition,
      )
      ..addAll(
        deletions.values.map(
          (entry) => CloudSyncMutation.library(
            mutationId: _nextMutationIdSync(),
            type: CloudSyncRecordType.history,
            entry: entry.copyWith(updatedAt: clearedAt),
            deleted: true,
          ),
        ),
      );
  });

  Future<bool> enqueuePlaybackPosition({
    required String? accountId,
    required int contextVersion,
    required LibraryEntry entry,
    bool locallySaved = false,
  }) {
    if (!_canSyncPosition(entry)) return Future.value(false);
    return _enqueueCloudMutation(
      accountId: accountId,
      contextVersion: contextVersion,
      locallySaved: locallySaved,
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
    await _networkQueue.settled;
  }

  Future<void> settle() async {
    await _writeQueue.settled;
    await _networkQueue.settled;
    await _writeQueue.settled;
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
    bool locallySaved = false,
  }) => _enqueue(accountId, contextVersion, (state) {
    final mutation = create(_nextMutationIdSync());
    state.queue
      ..removeWhere(mutation.supersedes)
      ..add(mutation);
  }, locallySaved: locallySaved);

  // A clear and an ordinary edit have exactly the same durable commit point.
  Future<bool> _enqueue(
    String? accountId,
    int version,
    void Function(_Checkpoint) edit, {
    bool locallySaved = false,
  }) async {
    final scope = _scope.capture();
    if (accountId == null ||
        scope.accountId != accountId ||
        scope.contextVersion != version ||
        !_scope.isCurrent(scope)) {
      return false;
    }
    if (!await _commit(scope, edit, locallySaved: locallySaved)) return false;
    _report(scope, _authExpired ? SyncPhase.expired : SyncPhase.pending);
    _scheduleCloudSync(scope);
    return true;
  }

  void _scheduleCloudSync(_SyncScope scope) {
    if (!_scope.isCurrent(scope) || !_cloudReady || _authExpired) return;
    // At most one queued pass per account epoch, in addition to the in-flight
    // pass. Later edits compact into the durable outbox before the next push.
    if (_queuedEpoch == scope.epoch) return;
    _queuedEpoch = scope.epoch;
    unawaited(
      _networkQueue.run(() {
        if (_queuedEpoch == scope.epoch) _queuedEpoch = null;
        return _runCloudSync(scope);
      }),
    );
  }

  Future<void> _runCloudSync(_SyncScope scope) async {
    if (!_scope.isCurrent(scope) || !_cloudReady || _authExpired) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    try {
      await _pushPending(scope);
      if (!_scope.isCurrent(scope)) return;
      if (!_checkpoint.migrated) {
        // Capture only local candidates before applying the first remote row.
        // Retrying a partially applied page cannot turn a remote key into a
        // baseline mutation. The candidate set shrinks with each durable page.
        if (_checkpoint.migrationCandidates == null) {
          await _commit(scope, (state) {
            state.cursor = 0;
            state.migrationCandidates = _migrationPlan().keys.toSet();
          });
        }
        await _pullPages(scope);
        if (!_scope.isCurrent(scope)) return;
        await _commit(scope, (state) {
          final eligible = state.migrationCandidates!;
          for (final item in state.queue) {
            eligible.remove(_recordIdentity(item.type, item.recordId));
          }
          for (final item in _migrationPlan().entries) {
            if (eligible.contains(item.key)) state.queue.add(item.value());
          }
          state.migrated = true;
          state.migrationCandidates = null;
        });
        await _pushPending(scope);
      }
      if (!_scope.isCurrent(scope)) return;
      await _pullPages(scope);
      if (!_scope.isCurrent(scope)) return;
      await _commit(scope, (state) => state.lastSyncedAt = _now().toUtc());
      _report(scope, SyncPhase.synced);
    } on CloudSyncAuthenticationException {
      if (!_scope.isCurrent(scope)) return;
      _authExpired = true;
      _report(scope, SyncPhase.expired);
    } on TimeoutException {
      _markOffline(scope);
    } on CloudSyncUnavailableException {
      _markOffline(scope);
    } on Object {
      _report(scope, SyncPhase.error);
    }
  }

  void _markOffline(_SyncScope scope) {
    if (!_scope.isCurrent(scope)) return;
    _report(scope, SyncPhase.offline);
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
      await _writeQueue.settled;
      if (!_scope.isCurrent(scope)) return;
      final pending = _checkpoint.queue.take(limit).toList(growable: false);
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
      await _commit(scope, (state) {
        state.receipts = _recentReceipts([
          ...state.receipts,
          for (final item in acknowledged)
            _receipt(item.clientMutationId, item.serverRevision),
        ]);
        // Push receipts cover only submitted mutations, not intervening remote
        // records. Only an applied pull page may advance the pull cursor.
        state.queue.removeWhere(
          (item) => acknowledgedIds.contains(item.mutationId),
        );
      });
    }
  }

  Future<void> _pullPages(_SyncScope scope) async {
    var limit = 200;
    for (var page = 1; _scope.isCurrent(scope); page++) {
      final cursor = _checkpoint.cursor;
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
      await _commit(scope, (state) {
        state.cursor = lastRevision;
        for (final record in result.records) {
          state.migrationCandidates?.remove(
            _recordIdentity(record.type, record.recordId),
          );
        }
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
    Future<void>? observedWrites;
    bool accepts(CloudSyncRecord record) =>
        _scope.isCurrent(scope) && _checkpoint.accepts(record);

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
        // Settings can publish another edit while a previous write is still
        // blocked. Observe the latest queue tail before applying the remote
        // value, without holding a journal slot during the callback.
        while (!identical(observedWrites, _writeQueue.settled)) {
          observedWrites = _writeQueue.settled;
          await observedWrites;
          if (!_scope.isCurrent(scope)) return;
        }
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
    final counter = ++_counter;
    return 'sync:v1:$_deviceId:${counter.toRadixString(16).padLeft(12, '0')}';
  }

  Future<String> _ensureDeviceId() async {
    final storage = _storage!;
    final existing = storage.get(_deviceKey)?.toString().trim() ?? '';
    final deviceId = _validDeviceId(existing) ? existing : _newDeviceId();
    if (existing != deviceId) await storage.put(_deviceKey, deviceId);
    return deviceId;
  }

  (_Checkpoint, int) _readPersistentState(String accountId) {
    final value = _storage!.get(_stateKey(accountId));
    if (value == null) return (_Checkpoint(), 0);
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
    final receipts = <Map<String, Object>>[];
    for (final item in rawReceipts) {
      final row = _stringMap(item);
      final id = row['mutationId']?.toString() ?? '';
      receipts.add(_receipt(id, _nonNegativeInt(row['serverRevision'])));
    }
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
    return (
      _Checkpoint(
        historyClearedAt: clearedAt,
        migrationCandidates: candidates == null
            ? null
            : (candidates as List).cast<String>().toSet(),
        migrated: json['migrated'] as bool? ?? false,
        cursor: cursor,
        queue: queue,
        receipts: _recentReceipts(receipts),
        lastSyncedAt: syncedAt?.toUtc(),
      ),
      counter,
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

  // Only confirmed writes are visible to pull filtering. Failed edits leave
  // the previous cursor and outbox intact; allocated sequence IDs stay spent.
  Future<bool> _commit(
    _SyncScope scope,
    void Function(_Checkpoint) edit, {
    bool locallySaved = false,
  }) => _writeQueue.run(() async {
    if (!_scope.isCurrent(scope) || !_cloudReady) return false;
    final next = _checkpoint.fork();
    edit(next);
    final key = _stateKey(scope.accountId!);
    final data = next.toJson(_counter);
    final value = locallySaved ? Map<String, dynamic>.unmodifiable(data) : data;
    try {
      await _storage!.put(key, value);
    } catch (_) {
      if (!locallySaved || !_scope.isCurrent(scope)) rethrow;
      // Only playback already committed to the library can reach here.
      // Repeat the same write once, never allocate another mutation ID.
      try {
        await _storage!.put(key, value);
      } catch (_) {
        _report(scope, SyncPhase.error);
        rethrow;
      }
    }
    if (!_scope.isCurrent(scope)) return false;
    _checkpoint = next;
    return true;
  });

  static Map<String, Object> _receipt(String id, int revision) {
    validateSyncMutationId(id);
    return Map.unmodifiable({'mutationId': id, 'serverRevision': revision});
  }

  static List<Map<String, Object>> _recentReceipts(
    List<Map<String, Object>> rows,
  ) => List.unmodifiable(rows.skip(max(0, rows.length - _maxReceipts)));

  void _report(_SyncScope scope, SyncPhase phase) {
    final pending = _checkpoint.queue.length;
    if (pending > 0 &&
        (phase == SyncPhase.synced || phase == SyncPhase.checking)) {
      phase = SyncPhase.pending;
    }
    _setStatus(
      scope,
      SyncStatus(
        phase: phase,
        pendingMutations: pending,
        lastSyncedAt: _checkpoint.lastSyncedAt,
      ),
    );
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

final class _Checkpoint {
  _Checkpoint({
    this.migrated = false,
    this.migrationCandidates,
    this.historyClearedAt,
    this.cursor = 0,
    this.queue = const [],
    this.receipts = const [],
    this.lastSyncedAt,
  });

  bool migrated;
  Set<String>? migrationCandidates;
  DateTime? historyClearedAt;
  int cursor;
  final List<CloudSyncMutation> queue;
  List<Map<String, Object>> receipts;
  DateTime? lastSyncedAt;

  _Checkpoint fork() => _Checkpoint(
    migrated: migrated,
    historyClearedAt: historyClearedAt,
    migrationCandidates: migrationCandidates?.toSet(),
    cursor: cursor,
    queue: queue.toList(),
    receipts: receipts,
    lastSyncedAt: lastSyncedAt,
  );

  late final _newest = {
    for (final item in queue) (item.type, item.recordId): item.mutationId,
  };

  // Keep the same season and local-number boundaries used by supersedes().
  // Older responses without coordinates still require the latest wire ID.
  late final _positions = {
    for (final item in queue)
      if (item.type == CloudSyncRecordType.playbackPosition)
        (
          item.recordId,
          item.episodeContext?['seasonNumber'],
          item.episodeContext?['seasonEpisodeNumber'],
        ): item.mutationId,
  };

  bool accepts(CloudSyncRecord record) {
    final cleared = historyClearedAt;
    if (cleared != null &&
        !record.deleted &&
        (record.type == CloudSyncRecordType.history ||
            record.type == CloudSyncRecordType.playbackPosition)) {
      final updated = DateTime.tryParse(
        record.payload['updatedAt']?.toString() ?? '',
      );
      if (updated == null || !updated.isAfter(cleared)) return false;
    }
    final episode = record.payload['episode'];
    if (record.type == CloudSyncRecordType.playbackPosition &&
        episode is Map &&
        episode['seasonNumber'] != null) {
      final pending =
          _positions[(
            record.recordId,
            episode['seasonNumber'],
            episode['seasonEpisodeNumber'],
          )];
      return pending == null || pending == record.clientMutationId;
    }
    final mutation = _newest[(record.type, record.recordId)];
    return mutation == null || mutation == record.clientMutationId;
  }

  Map<String, dynamic> toJson(int counter) => {
    'schemaVersion': SyncController._schemaVersion,
    'migrated': migrated,
    if (historyClearedAt != null)
      'historyClearedAt': historyClearedAt!.toUtc().toIso8601String(),
    if (migrationCandidates != null)
      'migrationCandidates': migrationCandidates!.toList(growable: false),
    'cursor': cursor,
    'counter': counter,
    'queue': queue.map((item) => item.journalRow).toList(growable: false),
    'receipts': receipts,
    if (lastSyncedAt != null)
      'lastSyncedAt': lastSyncedAt!.toUtc().toIso8601String(),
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

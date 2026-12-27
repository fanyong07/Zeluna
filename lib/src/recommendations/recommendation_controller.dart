import '../core/identity/account_scope.dart';
import '../core/serial_queue.dart';
import 'recommendation_models.dart';
import 'recommendation_profile.dart';

const recommendationBehaviorLimit = 500;
const recommendationBehaviorRetention = Duration(days: 180);
const recommendationServedLimit = 300;
const recommendationServedRetention = Duration(days: 14);

typedef RecommendationSnapshotListener =
    void Function(RecommendationSnapshot snapshot);

class RecommendationSnapshot {
  RecommendationSnapshot({
    required this.accountId,
    required this.contextVersion,
    required List<RecommendationEvent> behaviors,
    required List<RecommendationServedEvent> served,
    RecommendationProfile? profile,
    required this.generatedAt,
  }) : _providedProfile = profile,
       behaviors = List<RecommendationEvent>.unmodifiable(behaviors),
       served = List<RecommendationServedEvent>.unmodifiable(served);

  factory RecommendationSnapshot.empty({
    String? accountId,
    int contextVersion = 0,
    DateTime? generatedAt,
  }) => RecommendationSnapshot(
    accountId: accountId,
    contextVersion: contextVersion,
    behaviors: const <RecommendationEvent>[],
    served: const <RecommendationServedEvent>[],
    profile: RecommendationProfile.empty(),
    generatedAt: generatedAt ?? DateTime.fromMillisecondsSinceEpoch(0),
  );

  final String? accountId;
  final int contextVersion;
  final List<RecommendationEvent> behaviors;
  final List<RecommendationServedEvent> served;
  // Impression writes don't need to replay the entire viewing timeline.
  final RecommendationProfile? _providedProfile;
  late final RecommendationProfile profile =
      _providedProfile ??
      RecommendationProfile.fromEvents(
        behaviors: behaviors,
        served: served,
        now: generatedAt,
      );
  final DateTime generatedAt;
}

/// Owns the bounded, account-scoped local recommendation event timeline.
///
/// It deliberately knows nothing about Hive, Riverpod or UI widgets. A caller
/// supplies a tiny store adapter and an account context version. Every queued
/// write re-checks its captured scope so an old account cannot write into a
/// newly selected account.
final class RecommendationController {
  RecommendationController({
    required RecommendationEventStore store,
    RecommendationSnapshotListener? onChanged,
    DateTime Function()? clock,
  }) : _store = store,
       _onChanged = onChanged,
       _clock = clock ?? DateTime.now;

  final RecommendationEventStore _store;
  final RecommendationSnapshotListener? _onChanged;
  final DateTime Function() _clock;

  RecommendationSnapshot _snapshot = RecommendationSnapshot.empty();
  final _scope = AccountScopeGate<RecommendationController>(
    notLoaded: 'RecommendationController is not loaded.',
    closed: 'RecommendationController is disposed.',
    stale: () => StateError('Recommendation account context changed.'),
  );
  final _writeQueue = SerialQueue();
  int _pageVersion = 0;

  RecommendationSnapshot get snapshot => _snapshot;
  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  bool get isLoaded => _scope.loaded;

  Future<RecommendationSnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) async {
    _scope.ensureOpen();
    final scope = _scope.begin(_normalizeAccountId(accountId), contextVersion);
    await _writeQueue.settled;
    _scope.ready(scope);
    _restore(scope);
    return _snapshot;
  }

  void _restore(_RecommendationScope scope) {
    final now = _clock();
    final id = scope.accountId;
    _publish(
      scope,
      _cached(() => _behaviors.read(_store, id, now)) ?? const [],
      _cached(() => _served.read(_store, id, now)) ?? const [],
      now,
    );
  }

  Future<bool> record(
    RecommendationEvent event, {
    int? expectedContextVersion,
  }) => _mutate((scope) async {
    final now = _clock();
    final id = scope.accountId;
    final current = _behaviors.read(_store, id, now, _snapshot.behaviors);
    final next = _behaviors.bound([
      event,
      ...current.where((item) => item.id != event.id),
    ], now);
    await _behaviors.write(_store, id, next);
    _publish(scope, next, _snapshot.served, now);
  }, version: expectedContextVersion);

  Object? readDailySelection() =>
      _cached<Object?>(() => _store.read(_dailyKey(accountId)));

  Future<void> saveDailySelection(Object? value) => _mutate((scope) {
    final key = _dailyKey(scope.accountId);
    return value == null ? _store.deleteAll([key]) : _store.write(key, value);
  }, page: true);

  String _dailyKey(String? id) =>
      recommendationScopedStorageKey(id, recommendationDailyRotationStorageKey);

  Future<bool> recordServed(
    Iterable<RecommendationServedEvent> events, {
    bool oncePerDay = false,
    int? expectedContextVersion,
  }) => _mutate(
    (scope) async {
      final incoming = events.toList(growable: false);
      if (incoming.isEmpty) return;
      final now = _clock();
      final id = scope.accountId;
      final current = _served.read(_store, id, now, _snapshot.served);
      final first = incoming.first;
      if (oncePerDay &&
          current.any(
            (item) =>
                item.surface == first.surface &&
                sameRecommendationDay(item.servedAt, first.servedAt),
          )) {
        return;
      }
      final ids = incoming.map((item) => item.id).toSet();
      final next = _served.bound([
        ...incoming,
        ...current.where((item) => !ids.contains(item.id)),
      ], now);
      await _served.write(_store, id, next);
      _publish(scope, _snapshot.behaviors, next, now);
    },
    version: expectedContextVersion,
    page: true,
  );

  Future<void> clearForCurrentAccount({int? expectedContextVersion}) =>
      _mutate((scope) async {
        await _deleteScope(scope.accountId);
        _scope.ensureCurrent(scope);
      }, version: expectedContextVersion);

  /// Merges guest events into a new account without overwriting existing
  /// account events, then removes the guest keys. This is idempotent by event
  /// ID and can safely be retried after an interrupted registration.
  Future<void> migrateGuestToAccount(String accountId) async {
    _scope.ensureOpen();
    final normalized = _normalizeAccountId(accountId);
    if (normalized == null) throw ArgumentError.value(accountId, 'accountId');
    return _writeQueue.run(() async {
      final now = _clock();
      final behaviors = await _behaviors.migrate(_store, normalized, now);
      final served = await _served.migrate(_store, normalized, now);
      await _deleteScope(null);
      if (_scope.loaded && _scope.accountId == normalized) {
        final scope = _scope.capture();
        _publish(scope, behaviors, served, now);
      }
    });
  }

  Future<void> clearForAccount(String? accountId) {
    _scope.ensureOpen();
    return _writeQueue.run(() => _deleteScope(_normalizeAccountId(accountId)));
  }

  Future<void> settleWrites() => _writeQueue.settled;

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
  }

  Future<bool> _mutate(
    Future<void> Function(_RecommendationScope scope) action, {
    int? version,
    bool page = false,
  }) {
    final scope = _scope.capture();
    final issued = _pageVersion;
    return _writeQueue.run(() async {
      _scope.ensureCurrent(scope);
      if (version != null && version != scope.contextVersion ||
          page && issued != _pageVersion) {
        return false;
      }
      await action(scope);
      return true;
    });
  }

  void _publish(
    _RecommendationScope scope,
    List<RecommendationEvent> behaviors,
    List<RecommendationServedEvent> served,
    DateTime now,
  ) {
    _scope.ensureCurrent(scope);
    _snapshot = RecommendationSnapshot(
      accountId: scope.accountId,
      contextVersion: scope.contextVersion,
      behaviors: behaviors,
      served: served,
      generatedAt: now,
    );
    _onChanged?.call(_snapshot);
  }

  Future<void> _deleteScope(String? id) async {
    try {
      await _store.deleteAll([
        _behaviors.key(id),
        _served.key(id),
        _dailyKey(id),
      ]);
    } finally {
      if (_scope.loaded && accountId == id) {
        // A late page must not undo the clear. Re-read even on errors since
        // the store may have committed before reporting a failure.
        _pageVersion++;
        _restore(_scope.capture());
      }
    }
  }
}

// Failed reads may degrade display, never a write or migration.
T? _cached<T>(T Function() read) {
  try {
    return read();
  } catch (_) {
    return null;
  }
}

typedef _RecommendationScope = AccountScope<RecommendationController>;

const _behaviors = _Timeline(
  recommendationBehaviorStorageKey,
  recommendationBehaviorRetention,
  recommendationBehaviorLimit,
  RecommendationEvent.fromJson,
);
const _served = _Timeline(
  recommendationServedStorageKey,
  recommendationServedRetention,
  recommendationServedLimit,
  RecommendationServedEvent.fromJson,
);

final class _Timeline<T extends RecommendationLogEntry> {
  const _Timeline(this.name, this.retention, this.limit, this.decode);
  final String name;
  final Duration retention;
  final int limit;
  final T Function(Map<String, dynamic>) decode;

  String key(String? id) => recommendationScopedStorageKey(id, name);

  List<T> read(
    RecommendationEventStore store,
    String? id,
    DateTime now, [
    List<T>? cached,
  ]) {
    // An empty UI can also mean a transient failure. Recheck before replacing it.
    if (cached != null && cached.isNotEmpty) return cached;
    final raw = store.read(key(id));
    final rows = raw is Map ? raw['events'] : raw;
    if (rows is! Iterable) return [];
    final events = <T>[];
    for (final row in rows.whereType<Map>()) {
      try {
        events.add(decode(row.cast<String, dynamic>()));
      } catch (_) {
        // Ignore only the malformed row.
      }
    }
    return bound(events, now);
  }

  List<T> bound(Iterable<T> events, DateTime now) {
    final cutoff = now.subtract(retention);
    final byId = <String, T>{};
    final aliases = <String>{};
    for (final event in events) {
      if (event.recordedAt.isBefore(cutoff)) continue;
      final current = byId[event.id];
      if (current == null || event.recordedAt.isAfter(current.recordedAt)) {
        byId[event.id] = event;
      }
    }
    for (final event in byId.values) {
      if (event.legacyPlaybackId case final id?) aliases.add(id);
    }
    for (final alias in aliases) {
      byId.remove(alias);
    }
    final next = byId.values.toList(growable: false)
      ..sort((a, b) {
        final time = b.recordedAt.compareTo(a.recordedAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });
    return next.take(limit).toList(growable: false);
  }

  Future<void> write(
    RecommendationEventStore store,
    String? id,
    List<T> events,
  ) => store.write(key(id), {
    'version': 1,
    'events': events.map((e) => e.toJson()).toList(growable: false),
  });

  Future<List<T>> migrate(
    RecommendationEventStore store,
    String id,
    DateTime now,
  ) async {
    final merged = bound([
      ...read(store, id, now),
      ...read(store, null, now),
    ], now);
    await write(store, id, merged);
    return merged;
  }
}

String? _normalizeAccountId(String? value) {
  final normalized = value?.trim() ?? '';
  return normalized.isEmpty ? null : normalized;
}

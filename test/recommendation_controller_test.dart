import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/recommendations/recommendations.dart';
import 'package:flutter_test/flutter_test.dart';

final class _MemoryStore implements RecommendationEventStore {
  final values = <String, Object>{};

  final deletions = <List<String>>[];
  final unreadable = <String>{};
  bool failDelete = false, failAfterDelete = false;

  @override
  Future<void> deleteAll(Iterable<String> storageKeys) async {
    deletions.add(storageKeys.toList());
    if (failDelete) throw StateError('interrupted reset');
    storageKeys.forEach(values.remove);
    if (failAfterDelete) throw StateError('error after deletion');
  }

  @override
  Object? read(String storageKey) {
    if (unreadable.contains(storageKey)) throw StateError('read failed');
    return values[storageKey];
  }

  @override
  Future<void> write(String storageKey, Object value) async {
    values[storageKey] = value;
  }
}

RecommendationEvent _behavior(int index, DateTime at) => RecommendationEvent(
  id: 'behavior-$index',
  type: RecommendationEventType.effectiveWatch,
  workKey: 'work-$index',
  occurredAt: at,
  contentType: SubjectContentType.anime,
);

RecommendationServedEvent _served(int index, DateTime at) =>
    RecommendationServedEvent(
      id: 'served-$index',
      workKey: 'served-work-$index',
      servedAt: at,
      contentType: SubjectContentType.anime,
      surface: 'home',
    );

void main() {
  test('reset retires pending old pages but accepts a new event', () async {
    final store = _MemoryStore();
    final now = DateTime.utc(2026, 8, 9);
    final c = RecommendationController(store: store, clock: () => now);
    addTearDown(c.dispose);
    await c.loadForAccount(accountId: 'a', contextVersion: 1);
    await c.record(_behavior(1, now));
    await c.recordServed([_served(1, now)]);
    await c.saveDailySelection({'old': true});
    final reset = c.clearForCurrentAccount(expectedContextVersion: 1);
    final old = c.recordServed([_served(2, now)], oncePerDay: true);
    final page = c.saveDailySelection({'late': true});
    final fresh = c.record(_behavior(2, now));
    await reset;
    expect(await old, isFalse);
    await page;
    expect(await fresh, isTrue);
    expect(
      store.deletions.single,
      unorderedEquals([
        'account.a.$recommendationBehaviorStorageKey',
        'account.a.$recommendationServedStorageKey',
        'account.a.$recommendationDailyRotationStorageKey',
      ]),
    );
    expect(c.snapshot.behaviors.single.id, 'behavior-2');
    expect(c.snapshot.served, isEmpty);
    expect(c.readDailySelection(), isNull);
    await c.recordServed([_served(3, now)], oncePerDay: true);
    expect(c.snapshot.served.single.id, 'served-3');
  });

  test(
    'failed batch reset leaves the current page and other accounts valid',
    () async {
      final store = _MemoryStore();
      final now = DateTime.utc(2026, 8, 9);
      final c = RecommendationController(store: store, clock: () => now);
      addTearDown(c.dispose);
      await c.loadForAccount(accountId: null, contextVersion: 1);
      await c.record(_behavior(1, now));
      await c.recordServed([_served(1, now)]);
      await c.saveDailySelection({'old': true});
      final before = c.snapshot;
      store.failDelete = true;
      await expectLater(c.clearForCurrentAccount(), throwsStateError);
      expect(c.snapshot.behaviors.single.id, before.behaviors.single.id);
      expect(c.snapshot.served.single.id, before.served.single.id);
      expect(store.values, hasLength(3));
      store.failDelete = false;
      final clearOther = c.clearForAccount('another');
      final current = c.recordServed([_served(2, now)]);
      await clearOther;
      expect(await current, isTrue);
      expect(c.snapshot.served, hasLength(2));
      store.failAfterDelete = true;
      await expectLater(c.clearForCurrentAccount(), throwsStateError);
      expect(store.values, isEmpty);
      expect(c.snapshot.behaviors, isEmpty);
      expect(c.snapshot.served, isEmpty);
      await c.record(_behavior(2, now));
      expect(c.snapshot.behaviors.single.id, 'behavior-2');
    },
  );

  test(
    'a failed read is recoverable without replacing a live timeline',
    () async {
      final store = _MemoryStore();
      final now = DateTime.utc(2026, 8, 9);
      final c = RecommendationController(store: store, clock: () => now);
      addTearDown(c.dispose);
      await c.loadForAccount(accountId: null, contextVersion: 1);
      await c.record(_behavior(1, now));
      await c.recordServed([_served(1, now)]);
      await c.saveDailySelection({'old': true});
      final original = Map.of(store.values);
      store.unreadable.addAll(original.keys);
      await c.loadForAccount(accountId: null, contextVersion: 2);
      expect(c.snapshot.behaviors, isEmpty);
      expect(c.snapshot.served, isEmpty);
      expect(c.readDailySelection(), isNull);
      await expectLater(c.record(_behavior(2, now)), throwsStateError);
      await expectLater(c.recordServed([_served(2, now)]), throwsStateError);
      await expectLater(c.migrateGuestToAccount('b'), throwsStateError);
      expect(store.values, original);
      store.unreadable.clear();
      await c.record(_behavior(2, now));
      await c.recordServed([_served(2, now)]);
      await c.loadForAccount(accountId: null, contextVersion: 3);
      expect(
        c.snapshot.behaviors.map((e) => e.id),
        unorderedEquals(['behavior-1', 'behavior-2']),
      );
      expect(
        c.snapshot.served.map((e) => e.id),
        unorderedEquals(['served-1', 'served-2']),
      );
      expect(c.readDailySelection(), {'old': true});
    },
  );

  test(
    'legacy aliases deduplicate after mixed writers and respect retention',
    () async {
      final store = _MemoryStore();
      final now = DateTime.utc(2026, 8, 9);
      final controller = RecommendationController(
        store: store,
        clock: () => now,
      );
      addTearDown(controller.dispose);
      const prefix = 'recommendation:playback:completed:work-1:';
      RecommendationEvent event(String key, int days, {int id = 101}) =>
          RecommendationEvent(
            id: '$prefix$key',
            type: RecommendationEventType.completed,
            workKey: 'work-1',
            sessionId: 'episode:$id',
            occurredAt: now.subtract(Duration(days: days)),
            contentType: SubjectContentType.anime,
          );
      final old = event('101', 0);
      final first = event('season:1|1|ep', 1);
      final second = event('season:2|1|ep', 2);
      final expired = event('season:3|1|ep', 181, id: 102);
      final fresh = event('102', 0, id: 102);
      for (final rows in [
        [old, first, second],
        [second, first, old],
      ]) {
        store.values[recommendationBehaviorStorageKey] = {
          'version': 1,
          'events': [
            for (final row in [...rows, expired, fresh]) row.toJson(),
          ],
        };
        final snapshot = await controller.loadForAccount(
          accountId: null,
          contextVersion: 1,
        );
        expect(snapshot.behaviors.map((e) => e.id).toSet(), {
          first.id,
          second.id,
          fresh.id,
        });
        await controller.record(old);
        await controller.record(first);
        await controller.migrateGuestToAccount('a');
        final migrated = await controller.loadForAccount(
          accountId: 'a',
          contextVersion: 2,
        );
        expect(migrated.behaviors.map((e) => e.id).toSet(), {
          first.id,
          second.id,
          fresh.id,
        });
        expect(
          migrated.behaviors.where((e) => e.sessionId == 'episode:101'),
          hasLength(2),
        );
      }
    },
  );

  test('uses the two agreed account-scoped storage keys', () async {
    final store = _MemoryStore();
    final now = DateTime.utc(2026, 8, 9);
    final controller = RecommendationController(store: store, clock: () => now);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.record(_behavior(1, now));
    await controller.recordServed([_served(1, now)]);

    expect(
      store.values,
      contains('account.a.$recommendationBehaviorStorageKey'),
    );
    expect(store.values, contains('account.a.$recommendationServedStorageKey'));
    expect(store.values, isNot(contains(recommendationBehaviorStorageKey)));
  });

  test('caps behavior at 500 and served history at 300', () async {
    final store = _MemoryStore();
    final now = DateTime.utc(2026, 8, 9);
    final controller = RecommendationController(store: store, clock: () => now);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    for (var i = 0; i < 520; i++) {
      await controller.record(_behavior(i, now.subtract(Duration(minutes: i))));
    }
    await controller.recordServed([
      for (var i = 0; i < 320; i++)
        _served(i, now.subtract(Duration(minutes: i))),
    ]);

    expect(controller.snapshot.behaviors, hasLength(500));
    expect(controller.snapshot.served, hasLength(300));
    expect(controller.snapshot.behaviors.first.id, 'behavior-0');
    expect(controller.snapshot.served.first.id, 'served-0');
  });

  test(
    'drops behavior older than 180 days and served rows older than 14 days',
    () async {
      final store = _MemoryStore();
      final now = DateTime.utc(2026, 8, 9);
      store.values[recommendationBehaviorStorageKey] = {
        'version': 1,
        'events': [
          _behavior(1, now.subtract(const Duration(days: 181))).toJson(),
          _behavior(2, now.subtract(const Duration(days: 180))).toJson(),
        ],
      };
      store.values[recommendationServedStorageKey] = {
        'version': 1,
        'events': [
          _served(1, now.subtract(const Duration(days: 15))).toJson(),
          _served(2, now.subtract(const Duration(days: 14))).toJson(),
        ],
      };
      final controller = RecommendationController(
        store: store,
        clock: () => now,
      );
      await controller.loadForAccount(accountId: null, contextVersion: 1);

      expect(controller.snapshot.behaviors.single.id, 'behavior-2');
      expect(controller.snapshot.served.single.id, 'served-2');
    },
  );

  test(
    'account switch isolates snapshots and rejects an old context version',
    () async {
      final store = _MemoryStore();
      final now = DateTime.utc(2026, 8, 9);
      final controller = RecommendationController(
        store: store,
        clock: () => now,
      );
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      expect(await controller.record(_behavior(1, now)), isTrue);
      await controller.loadForAccount(accountId: 'b', contextVersion: 2);

      expect(controller.snapshot.behaviors, isEmpty);
      expect(
        await controller.record(_behavior(2, now), expectedContextVersion: 1),
        isFalse,
      );
      expect(controller.snapshot.behaviors, isEmpty);
      await controller.loadForAccount(accountId: 'a', contextVersion: 3);
      expect(controller.snapshot.behaviors.single.id, 'behavior-1');
    },
  );

  test('guest migration merges by event ID and clears guest keys', () async {
    final store = _MemoryStore();
    final now = DateTime.utc(2026, 8, 9);
    store.values[recommendationBehaviorStorageKey] = {
      'version': 1,
      'events': [_behavior(1, now).toJson()],
    };
    store.values[recommendationServedStorageKey] = {
      'version': 1,
      'events': [_served(1, now).toJson()],
    };
    store.values['account.a.$recommendationBehaviorStorageKey'] = {
      'version': 1,
      'events': [_behavior(1, now).toJson(), _behavior(2, now).toJson()],
    };
    final controller = RecommendationController(store: store, clock: () => now);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.migrateGuestToAccount('a');

    expect(controller.snapshot.behaviors, hasLength(2));
    expect(controller.snapshot.served, hasLength(1));
    expect(store.values, isNot(contains(recommendationBehaviorStorageKey)));
    expect(store.values, isNot(contains(recommendationServedStorageKey)));
  });

  test('malformed rows are skipped without losing the valid profile', () async {
    final store = _MemoryStore();
    final now = DateTime.utc(2026, 8, 9);
    store.values[recommendationBehaviorStorageKey] = {
      'version': 1,
      'events': [
        {'type': 'not-a-type'},
        _behavior(1, now).toJson(),
      ],
    };
    final controller = RecommendationController(store: store, clock: () => now);
    await controller.loadForAccount(accountId: null, contextVersion: 1);

    expect(controller.snapshot.behaviors.single.id, 'behavior-1');
    expect(controller.snapshot.profile.workWeights['work-1'], 2);
  });
}

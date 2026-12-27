import 'package:anime/src/core/identity/account_scope.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  AccountScopeGate<Object> create({bool Function(int)? guard}) =>
      AccountScopeGate<Object>(
        notLoaded: 'loading',
        closed: 'closed',
        isContextCurrent: guard,
      );

  test('a late restore cannot publish into the same account generation', () {
    final interrupted = StateError('load lost');
    final stale = StateError('write lost');
    final gate = AccountScopeGate<Object>(
      notLoaded: 'loading',
      closed: 'closed',
      interrupted: () => interrupted,
      stale: () => stale,
    );
    final first = gate.begin('A', 7);
    expect(gate.isConfigured(first), isTrue);
    expect(gate.isCurrent(first), isFalse);
    expect(gate.capture, throwsStateError);
    final second = gate.begin('A', 7);
    expect(() => gate.ready(first), throwsA(same(interrupted)));
    expect(gate.loaded, isFalse);
    gate.ready(second);
    expect(gate.capture(), same(second));
    expect(() => gate.ensureCurrent(first), throwsA(same(stale)));
    expect(gate.capture(), same(second));
  });

  test(
    'cache changes retire same-version work and preserve controller ownership',
    () {
      final gate = create();
      final other = create();
      final first = gate.begin(null, 4);
      gate.ready(first);
      other.ready(other.begin(null, 4));
      expect(other.isCurrent(first), isFalse);
      expect(gate.capture(), same(first));
      gate.invalidate();
      final next = gate.capture();
      expect(next.epoch, first.epoch + 1);
      expect(next.accountId, isNull);
      expect(next.contextVersion, 4);
      expect(gate.isCurrent(first), isFalse);
      expect(gate.isCurrent(next), isTrue);
    },
  );

  test('the external account guard is live and only sees current work', () {
    final calls = <int>[];
    var allowed = false;
    final gate = create(
      guard: (v) {
        calls.add(v);
        return allowed;
      },
    );
    final first = gate.begin('A', 9);
    gate.ready(first);
    expect(gate.isCurrent(first), isFalse);
    allowed = true;
    expect(gate.isCurrent(first), isTrue);
    final next = gate.begin('B', 10);
    expect(gate.isCurrent(first), isFalse);
    expect(gate.isCurrent(next), isFalse);
    gate.ready(next);
    gate.dispose();
    gate.dispose();
    expect(gate.epoch, next.epoch + 1);
    expect(gate.isCurrent(next), isFalse);
    expect(calls, [9, 9]);
    expect(gate.capture, throwsStateError);
  });

  test('old work is stale before callbacks observe the previous identity', () {
    final gate = create();
    final old = gate.begin('A', 1);
    gate.ready(old);
    final next = gate.begin(
      'B',
      2,
      retire: () {
        expect(gate.isCurrent(old), isFalse);
        expect(gate.accountId, 'A');
        expect(gate.contextVersion, 1);
        expect(gate.epoch, old.epoch + 1);
        gate.invalidate();
      },
    );
    gate.ready(next);
    expect(next.epoch, old.epoch + 2);
    expect(next.accountId, 'B');
    expect(gate.isCurrent(next), isTrue);
  });

  test('no new work can start in the identity being retired', () {
    final gate = create();
    gate.ready(gate.begin('A', 5));
    final next = gate.begin(
      'A',
      5,
      retire: () {
        expect(gate.loaded, isFalse);
        expect(gate.capture, throwsStateError);
      },
    );
    gate.ready(next);
    expect(gate.capture(), same(next));
  });

  for (final publish in [true, false]) {
    test('a nested restore owns the scope even if published=$publish', () {
      final gate = create();
      gate.ready(gate.begin('A', 1));
      late AccountScope<Object> latest;
      expect(
        () => gate.begin(
          'B',
          2,
          retire: () {
            latest = gate.begin('B', 2, retire: () {});
            if (publish) gate.ready(latest);
          },
        ),
        throwsStateError,
      );
      expect(gate.isConfigured(latest), isTrue);
      if (!publish) gate.ready(latest);
      expect(gate.capture(), same(latest));
    });
  }

  test('a failed retirement cannot resume work under the old identity', () {
    final gate = create();
    gate.ready(gate.begin('A', 1));
    expect(
      () => gate.begin('B', 2, retire: () => throw StateError('cancel')),
      throwsStateError,
    );
    expect(gate.capture, throwsStateError);
    gate.ready(gate.begin('C', 3));
    expect(gate.capture().accountId, 'C');
  });

  test('an external guard cannot revive work that it invalidated', () {
    late AccountScopeGate<Object> gate;
    gate = create(
      guard: (_) {
        gate.invalidate();
        return true;
      },
    );
    final scope = gate.begin('A', 1);
    gate.ready(scope);
    expect(gate.isCurrent(scope), isFalse);
    expect(() => gate.ensureCurrent(scope), throwsStateError);
  });

  test('reentrant disposal cannot reopen playback during cancellation', () {
    final gate = create();
    gate.ready(gate.begin('A', 1));
    expect(() => gate.begin('B', 2, retire: gate.dispose), throwsStateError);
    expect(gate.disposed, isTrue);
    expect(gate.loaded, isFalse);
    expect(gate.accountId, 'A');
    expect(() => gate.begin('B', 2), throwsStateError);
  });
}

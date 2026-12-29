import 'dart:async';

import 'package:anime/src/accounts/cloud_account_repository.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';

// Simulate the platform boundary that failed on cold launch (5f00295).
// No platform channel, device storage, account or network is involved.
void main() {
  const old = CloudAccountCredentials(
    accessToken: 'fixture-old',
    refreshToken: 'fixture-old-renewal',
  );
  const next = CloudAccountCredentials(
    accessToken: 'fixture-new',
    refreshToken: 'fixture-new-renewal',
  );
  const v1 = 'zeluna.cloud.account.token.v1';
  const v2 = 'zeluna.cloud.account.access.v2';
  const renewal = 'zeluna.cloud.account.refresh.v2';
  const marker = 'zeluna.cloud.account.write-state.v1';

  testWidgets(
    'offline logout never succeeds before the sign-out marker is durable',
    (tester) async {
      final storage = _SimulatedStorage();
      final store = SecureCloudAccountTokenStore(storage: storage);
      await store.writeCredentials(old);
      final client = MockClient((_) async => throw StateError('offline'));
      final repo = CloudAccountRepository(
        tokenStore: store,
        client: client,
        baseUrl: 'https://example.invalid',
      );
      addTearDown(client.close);
      addTearDown(repo.close);
      final blocked = Completer<void>();
      storage.pauseWrite = (key, value) =>
          key == marker && value == 'signedOut' ? blocked.future : null;
      final result = repo.logout().then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      final failure = await result;
      final persisted = storage.data[marker];
      blocked.complete();
      await tester.pump();
      expect(failure, isA<AccountException>());
      expect(persisted, 'committed');
      expect(await store.read(), isNull);
    },
  );

  testWidgets('two simultaneous writes never combine different sessions', (
    tester,
  ) async {
    final storage = _SimulatedStorage();
    final store = SecureCloudAccountTokenStore(storage: storage);
    final blocked = Completer<void>();
    storage.pauseWrite = (key, value) =>
        key == renewal && value == old.refreshToken ? blocked.future : null;
    final a = store.writeCredentials(old);
    await tester.pump();
    final b = store.writeCredentials(next);
    await tester.pump();
    blocked.complete();
    await tester.pump();
    await Future.wait([a, b]);
    final row = await store.readCredentials();
    expect(row?.accessToken, next.accessToken);
    expect(row?.refreshToken, next.refreshToken);
  });

  testWidgets('a timed out platform cleanup cannot erase the next login', (
    tester,
  ) async {
    final storage = _SimulatedStorage();
    final store = SecureCloudAccountTokenStore(storage: storage);
    await store.writeCredentials(old);
    final blocked = Completer<void>();
    storage.pauseDelete = (key) => key == v2 ? blocked.future : null;
    final oldLogout = store.delete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    final replacement = store.writeCredentials(next);
    await tester.pump();
    blocked.complete();
    await tester.pump();
    await Future.wait([oldLogout, replacement]);
    final row = await store.readCredentials();
    expect(row?.accessToken, next.accessToken);
    expect(row?.refreshToken, next.refreshToken);
  });

  test('an interrupted credential replacement never mixes accounts', () async {
    final storage = _SimulatedStorage();
    final store = SecureCloudAccountTokenStore(storage: storage);
    await store.writeCredentials(old);
    // Platform refuses the new renewal secret, wherever it is persisted.
    storage.forbidden = next.refreshToken;
    await expectLater(store.writeCredentials(next), throwsStateError);
    final restored = await SecureCloudAccountTokenStore(
      storage: storage,
    ).readCredentials();
    expect(restored?.accessToken, old.accessToken);
    expect(restored?.refreshToken, old.refreshToken);
  });

  for (final key in [v1, v2]) {
    test(
      'legacy clients see the complete replacement and sign-out ($key)',
      () async {
        final storage = _SimulatedStorage();
        storage.data[key] = old.accessToken;
        storage.data[renewal] = 'stale';
        if (key == v2) {
          storage.data[v1] = 'older';
          storage.data[renewal] = old.refreshToken!;
        }
        final store = SecureCloudAccountTokenStore(storage: storage);
        expect(await store.read(), old.accessToken);
        expect(
          (await store.readCredentials())?.refreshToken,
          key == v1 ? isNull : old.refreshToken,
        );
        await store.writeCredentials(next);
        expect(await store.read(), next.accessToken);
        // A rolled-back client must also see the new account, with no
        // obsolete login left in any of its compatibility fields.
        expect(storage.data[v1], next.accessToken);
        expect(storage.data[v2], next.accessToken);
        expect(storage.data[renewal], next.refreshToken);
        expect(storage.data.values.join(), isNot(contains('fixture-old')));
        await store.delete();
        expect(
          await SecureCloudAccountTokenStore(storage: storage).read(),
          isNull,
        );
        expect(storage.data.values.join(), isNot(contains('fixture-')));
        expect(storage.data[v1], isNull);
        expect(storage.data[v2], isNull);
        expect(storage.data[renewal], isNull);
      },
    );
  }

  test(
    'a failed legacy replacement retains one complete original session',
    () async {
      final storage = _SimulatedStorage();
      storage.data[v2] = old.accessToken;
      storage.data[renewal] = old.refreshToken!;
      storage.forbidden = next.refreshToken;
      final store = SecureCloudAccountTokenStore(storage: storage);
      await expectLater(store.writeCredentials(next), throwsStateError);
      final restored = await SecureCloudAccountTokenStore(
        storage: storage,
      ).readCredentials();
      expect(restored?.accessToken, old.accessToken);
      expect(restored?.refreshToken, old.refreshToken);
    },
  );

  test(
    'invalid, unavailable or retired session cannot fall back to a legacy key',
    () async {
      final storage = _SimulatedStorage();
      final store = SecureCloudAccountTokenStore(storage: storage);
      storage.data[v1] = old.accessToken;
      storage.data[marker] = 'unknown';
      expect(await store.read(), isNull);
      expect(await store.readCredentials(), isNull);
      storage.data[marker] = 'writing';
      expect(await store.read(), isNull);
      storage.unreadable = marker;
      expect(await store.read(), isNull);
      storage.unreadable = null;
      await store.delete();
      storage.data[v2] = old.accessToken;
      expect(
        await SecureCloudAccountTokenStore(storage: storage).read(),
        isNull,
      );
    },
  );

  test('sign out also clears an unreadable legacy credential', () async {
    final storage = _SimulatedStorage();
    storage.data[v1] = old.accessToken;
    storage.unreadable = v1;
    final store = SecureCloudAccountTokenStore(storage: storage);
    final client = MockClient(
      (_) async => throw StateError('unexpected request'),
    );
    addTearDown(client.close);
    final repo = CloudAccountRepository(
      client: client,
      tokenStore: store,
      baseUrl: 'https://example.invalid',
    );
    addTearDown(repo.close);
    await repo.logout();
    storage.unreadable = null;
    expect(await store.read(), isNull);
  });

  test(
    'a platform storage exception cannot abort startup or mutate data',
    () async {
      final storage = _ReadOnlyStorage(() async => throw StateError('offline'));
      final store = SecureCloudAccountTokenStore(storage: storage);
      expect(await store.readCredentials(), isNull);
      expect(storage.calls, isNotEmpty);
      expect(storage.calls, everyElement(#read));
    },
  );

  testWidgets(
    'a stalled platform read expires and late failure stays contained',
    (tester) async {
      final pending = Completer<String?>();
      final storage = _ReadOnlyStorage(() => pending.future);
      final store = SecureCloudAccountTokenStore(storage: storage);
      var finished = false;
      final result = store.readCredentials().whenComplete(
        () => finished = true,
      );
      await tester.pump(const Duration(seconds: 4));
      expect(finished, isTrue);
      expect(await result, isNull);
      pending.completeError(StateError('late platform failure'));
      await tester.pump();
      expect(storage.calls, isNotEmpty);
      expect(storage.calls, everyElement(#read));
    },
  );
}

final class _SimulatedStorage implements FlutterSecureStorage {
  final data = <String, String>{};
  String? forbidden;
  String? unreadable;
  Future<void>? Function(String, String)? pauseWrite;
  Future<void>? Function(String)? pauseDelete;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final key = invocation.namedArguments[#key] as String;
    switch (invocation.memberName) {
      case #read:
        if (key == unreadable) {
          return Future<String?>.error(StateError('temporarily unavailable'));
        }
        return Future<String?>.value(data[key]);
      case #write:
        final value = invocation.namedArguments[#value] as String;
        if (forbidden != null && value.contains(forbidden!)) {
          throw StateError('simulated platform failure');
        }
        return Future<void>.value(pauseWrite?.call(key, value)).then<void>((_) {
          data[key] = value;
        });
      case #delete:
        return Future<void>.value(pauseDelete?.call(key)).then<void>((_) {
          data.remove(key);
        });
      default:
        throw UnsupportedError('unexpected platform operation');
    }
  }
}

final class _ReadOnlyStorage implements FlutterSecureStorage {
  _ReadOnlyStorage(this._read);
  final Future<String?> Function() _read;
  final calls = <Symbol>[];

  @override
  dynamic noSuchMethod(Invocation invocation) {
    calls.add(invocation.memberName);
    if (invocation.memberName == #read) return _read();
    throw UnsupportedError('Read-only test store');
  }
}

import 'dart:async';

import 'package:anime/src/accounts/cloud_account_repository.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// Simulate the platform boundary that failed on cold launch (5f00295).
// No platform channel, device storage, account or network is involved.
void main() {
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

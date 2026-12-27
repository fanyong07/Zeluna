import 'dart:async';

import 'package:anime/src/core/serial_queue.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'sync and async failures belong to the caller and never poison the tail',
    () async {
      final queue = SerialQueue();
      final error = StateError('failed write');
      final sync = queue.run<int>(() => throw error);
      final async = queue.run<int>(() async => throw error);
      final success = queue.run(() => 42);
      await Future.wait([
        expectLater(sync, throwsA(same(error))),
        expectLater(async, throwsA(same(error))),
        expectLater(success, completion(42)),
        queue.settled,
      ]);
    },
  );

  test(
    'a barrier covers exactly its submissions, including ordered reentry',
    () async {
      final queue = SerialQueue();
      final order = <int>[];
      final release = Completer<void>();
      final blocked = Completer<void>();
      late Future<void> third;
      final first = queue.run(() async {
        order.add(1);
        third = queue.run(() async {
          blocked.complete();
          await release.future;
          order.add(4);
        });
        await Future<void>.delayed(Duration.zero);
        order.add(2);
      });
      final next = queue.run(() => order.add(3));
      final barrier = queue.settled;
      await Future.wait([first, next, barrier, blocked.future]);
      expect(order, [1, 2, 3]);
      expect(await SerialQueue().run(() => 'separate'), 'separate');
      release.complete();
      await third;
      expect(order, [1, 2, 3, 4]);
    },
  );
}

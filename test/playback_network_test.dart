import 'dart:async';

import 'package:anime/src/downloads/download_network.dart';
import 'package:anime/src/playback/playback_network.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a same-type route change retires old probes, capability noise does not',
    () async {
      final changes = StreamController<void>.broadcast(sync: true);
      var generation = 1;
      var constrained = false;
      final monitor = PlaybackNetworkMonitor(
        readStatus: () async => ['wifi', generation, constrained],
        changes: changes.stream,
      );
      addTearDown(() async {
        monitor.dispose();
        await changes.close();
      });
      var updates = 0;
      monitor.addListener(() => updates++);
      expect(monitor.kind, 'unknown');
      expect(monitor.constrained, isTrue);
      await monitor.start();
      await monitor.start();
      final first = monitor.key;
      expect(monitor.kind, 'wifi');
      expect(monitor.unmetered, isTrue);
      expect(monitor.constrained, isFalse);
      changes.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(monitor.key, same(first));
      expect(updates, 1);
      generation++;
      changes.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(monitor.key, isNot(same(first)));
      expect(updates, 2);
      final second = monitor.key;
      constrained = true;
      await monitor.refresh();
      expect(monitor.constrained, isTrue);
      expect(monitor.unmetered, isFalse);
      expect(
        monitor.key,
        same(second),
        reason: 'limiting traffic does not change the route',
      );
      expect(updates, 3);
    },
  );

  test(
    'only known unconstrained Wi-Fi, ethernet or unrestricted cost can boost',
    () async {
      Object? status;
      final monitor = PlaybackNetworkMonitor(readStatus: () async => status);
      addTearDown(monitor.dispose);
      await monitor.start();
      for (final kind in [
        'wifi',
        'ethernet',
        'unmetered',
        'metered',
        'cellular',
        'unknown',
        'offline',
      ]) {
        final eligible = {'wifi', 'ethernet', 'unmetered'}.contains(kind);
        status = [kind, 1, false];
        await monitor.refresh();
        expect(monitor.kind, kind);
        expect(monitor.unmetered, eligible);
        expect(monitor.constrained, !eligible);
      }
      for (final bad in <Object?>[
        null,
        ['wifi'],
        ['wifi', -1, false],
        ['wifi', 'device', false],
        ['ssid', 1, false],
        ['wifi', 1, 'false'],
        ['wifi', 1, false, 'network name'],
      ]) {
        status = bad;
        await monitor.refresh();
        expect(monitor.kind, 'unknown');
        expect(monitor.constrained, isTrue);
        expect(monitor.unmetered, isFalse);
      }
    },
  );

  test(
    'out-of-order native replies cannot restore an old route or notify after disposal',
    () async {
      final changes = StreamController<void>.broadcast(sync: true);
      final pending = <Completer<Object?>>[];
      final monitor = PlaybackNetworkMonitor(
        readStatus: () {
          final reply = Completer<Object?>();
          pending.add(reply);
          return reply.future;
        },
        changes: changes.stream,
      );
      var updates = 0;
      monitor.addListener(() => ++updates);
      final first = monitor.start();
      pending.single.complete(['wifi', 1, false]);
      await first;
      final old = monitor.refresh();
      final recent = monitor.refresh();
      pending.last.complete(['cellular', 2, true]);
      await recent;
      final current = monitor.key;
      pending[1].complete(['wifi', 1, false]);
      await old;
      expect(monitor.kind, 'cellular');
      expect(monitor.key, same(current));
      final late = monitor.refresh();
      monitor.dispose();
      expect(changes.hasListener, isFalse);
      pending.last.complete(['wifi', 3, false]);
      await late;
      expect(updates, 2);
      await changes.close();
    },
  );

  test(
    'a reader or event error stops speculative traffic and a later signal recovers',
    () async {
      final changes = StreamController<void>.broadcast(sync: true);
      var throwError = false;
      final monitor = PlaybackNetworkMonitor(
        readStatus: () async {
          if (throwError) throw MissingPluginException();
          return ['unmetered', 1, false];
        },
        changes: changes.stream,
      );
      addTearDown(() async {
        monitor.dispose();
        await changes.close();
      });
      await monitor.start();
      final route = monitor.key;
      changes.addError(PlatformException(code: 'network_unavailable'));
      await Future<void>.delayed(Duration.zero);
      expect(monitor.constrained, isTrue);
      await monitor.refresh();
      expect(monitor.constrained, isTrue, reason: 'the listener is still down');
      changes.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(monitor.key, isNot(same(route)));
      expect(monitor.unmetered, isTrue);
      throwError = true;
      await monitor.refresh();
      expect(monitor.kind, 'unknown');
      expect(monitor.unmetered, isFalse);
    },
  );

  testWidgets(
    'resume refreshes the cost once, a hung query never grants an unrestricted budget',
    (tester) async {
      var requests = 0;
      final late = Completer<Object?>();
      final monitor = PlaybackNetworkMonitor(
        readStatus: () {
          requests++;
          return requests == 1
              ? late.future
              : Future<Object?>.value(['metered', 1, true]);
        },
      );
      final first = monitor.start();
      await tester.pump(const Duration(seconds: 3));
      await first;
      expect(monitor.kind, 'unknown');
      monitor.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 2));
      expect(requests, 1);
      monitor.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(requests, 2);
      expect(monitor.kind, 'metered');
      late.complete(['wifi', 7, false]);
      await tester.pump();
      expect(monitor.kind, 'metered');
      monitor.dispose();
    },
  );

  test('a closed listener invalidates the route', () async {
    final changes = StreamController<void>.broadcast();
    final monitor = PlaybackNetworkMonitor(
      readStatus: () async => ['unmetered', 1, false],
      changes: changes.stream,
    );
    addTearDown(monitor.dispose);
    await monitor.start();
    expect(monitor.unmetered, isTrue);
    await changes.close();
    expect(monitor.kind, 'unknown');
    expect(monitor.constrained, isTrue);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    test('players share the download listener on $platform', () async {
      debugDefaultTargetPlatformOverride = platform;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const method = MethodChannel('app.anime.anime/network-status');
      const event = MethodChannel('app.anime.anime/download-network-changes');
      final calls = <String>[];
      var generation = 0;
      messenger.setMockMethodCallHandler(method, (call) async {
        expect(call.method, 'playbackNetwork');
        expect(call.arguments, isNull);
        return ['wifi', generation, false];
      });
      messenger.setMockMethodCallHandler(event, (call) async {
        calls.add(call.method);
        return null;
      });
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        messenger.setMockMethodCallHandler(method, null);
        messenger.setMockMethodCallHandler(event, null);
      });
      var downloadEvents = 0;
      final download = downloadNetworkChanges.listen((_) => downloadEvents++);
      final first = PlaybackNetworkMonitor();
      final second = PlaybackNetworkMonitor();
      await first.start();
      await second.start();
      final old = second.key;
      first.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['listen']);
      generation++;
      await messenger.handlePlatformMessage(
        event.name,
        event.codec.encodeSuccessEnvelope(null),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(second.key, isNot(same(old)));
      second.dispose();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['listen']);
      expect(downloadEvents, 1);
      await download.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['listen', 'cancel']);
    });
  }
}

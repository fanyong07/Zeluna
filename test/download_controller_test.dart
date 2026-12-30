import 'dart:async';
import 'dart:io';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/media_download_backend.dart';
import 'package:anime/src/data/media_download_line_selector.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:anime/src/data/media_download_storage_io.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/playback/playback_discovery_controller.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'revoking opt-in pauses an in-flight request and keeps the hidden task',
    () async {
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      final pending = Completer<List<PlaybackLine>>();
      var optIn = true;
      var lookups = 0;
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        canAccessSubject: (s) => optIn || !s.isRestricted,
        resolveLines: (_, _) {
          lookups++;
          return pending.future;
        },
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'one', contextVersion: 1);
      final hidden = _subject.copyWith(restrictedContent: true);
      await controller.queueOffline(hidden, _episode);
      await _waitUntil(() => lookups == 1);
      final id = controller.snapshot.tasks.single.id;
      optIn = false;
      await controller.pauseRestrictedDownloads();
      await controller.quiesce().timeout(const Duration(seconds: 1));
      pending.complete(const []);
      await _flushAsync();
      await controller.resumeDownload(id);
      await controller.clearDownloads();
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );
      expect(controller.snapshot.tasks.single.id, id);
      expect(backend.calls, isEmpty);
      expect(lookups, 1);
    },
  );

  for (final mode in ['pause', 'cancel', 'shared', 'blocked', 'allowed']) {
    test('download inventory follows its own lifetime on $mode', () async {
      final firstReply = Completer<List<PlaybackLine>>();
      final tokens = <RulePlaybackCancellationToken>[];
      var fallbackCalls = 0;
      final discovery = PlaybackDiscoveryController(
        backendRepository: (_) => _DownloadInventory((token) async {
          tokens.add(token);
          if (tokens.length == 1) return firstReply.future;
          return const [];
        }),
        ruleRepository: (_) => _DownloadInventory((_) async {
          fallbackCalls++;
          return const [];
        }),
        verifyLine:
            (
              line, {
              enrichMetadata = true,
              forceRefresh = false,
              cancellationToken,
            }) async => throw StateError('No media expected'),
        isContextCurrent: (version) => version == 1,
        clearRuleRuntimeCaches: () {},
      );
      addTearDown(discovery.dispose);
      discovery.loadForAccount(
        accountId: 'a',
        contextVersion: 1,
        services: const ExternalServiceSettings(
          playbackBackendEnabled: true,
          playbackBackendEndpoint: 'https://backend.example',
        ),
        ruleState: const RulePluginState(enabledIds: {'fixture'}),
        history: const [],
      );
      final route = StreamController<void>.broadcast(sync: true);
      addTearDown(route.close);
      final latest = Completer<bool?>();
      final service = MediaDownloadService(
        backend: _ControlledDownloadBackend(),
      );
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        networkChanges: route.stream,
        networkCheck: () => tokens.isEmpty ? Future.value(true) : latest.future,
        resolveLines: discovery.downloadLinesForEpisode,
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => tokens.isNotEmpty);
      final id = controller.snapshot.tasks.single.id;
      final other = mode == 'shared'
          ? discovery.downloadLinesForEpisode(_subject, _episode)
          : null;
      if (mode == 'pause') {
        await controller.pauseDownload(id);
      } else if (mode == 'cancel' || other != null) {
        await controller.cancelDownload(id);
      } else {
        route.add(null);
      }
      expect(tokens.single.isCancelled, other == null);
      firstReply.complete(const []);
      await _flushAsync();
      expect(fallbackCalls, other != null ? 1 : 0);
      expect(tokens, hasLength(1));
      latest.complete(mode == 'allowed');
      await other;
      await _flushAsync();
      expect(tokens, hasLength(mode == 'allowed' ? 2 : 1));
      expect(fallbackCalls, mode == 'allowed' || other != null ? 1 : 0);
      expect(controller.snapshot.tasks.single.status, switch (mode) {
        'allowed' =>
          MediaDownloadTaskStatus.failed, // The new inventory is empty.
        'cancel' || 'shared' => MediaDownloadTaskStatus.cancelled,
        _ => MediaDownloadTaskStatus.paused,
      });
    });
  }

  test(
    'network policy shares route updates across parallel tasks and retries',
    () async {
      var listens = 0;
      var releases = 0;
      final changes = StreamController<void>.broadcast(
        sync: true,
        onListen: () => listens++,
        onCancel: () => releases++,
      );
      addTearDown(changes.close);
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        networkChanges: changes.stream,
        networkCheck: () async => true,
        retryBaseDelay: const Duration(milliseconds: 1),
        resolveLines: (_, episode) async => [_lineFor(episode)],
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      for (var round = 1; round <= 3; round++) {
        final start = backend.calls.length;
        await controller.loadForAccount(
          accountId: 'a$round',
          contextVersion: round,
        );
        await controller.queueOfflineBatch(_subject, [_episode, _episode2]);
        await _waitUntil(() => backend.calls.length == start + 2);
        final first = backend.calls[start];
        first.completeFailure();
        await _waitUntil(() => backend.calls.length == start + 3);
        expect(backend.calls.last.control, same(first.control));
        expect(listens, round);
        for (var i = 0; i < 4; i++) {
          changes.add(null);
        }
        await _flushAsync();
        expect(first.control.isStopped, isFalse);
        final tasks = controller.snapshot.tasks;
        await controller.cancelDownload(tasks.first.id);
        expect(changes.hasListener, isTrue);
        await controller.cancelDownload(tasks.last.id);
        expect(changes.hasListener, isFalse);
        expect(releases, round);
        for (final call in backend.calls.skip(start + 1)) {
          expect(call.control.reason, MediaDownloadStopReason.cancel);
          call.completeFailure();
        }
        await controller.quiesce();
        expect(backend.calls, hasLength(start + 3));
      }
    },
  );

  test('network policy cancellation releases a pending line lookup', () async {
    final events = StreamController<void>.broadcast(sync: true);
    addTearDown(events.close);
    final lookup = Completer<List<PlaybackLine>>();
    final backend = _ControlledDownloadBackend();
    final service = MediaDownloadService(backend: backend);
    addTearDown(service.dispose);
    final started = Completer<void>();
    final controller = DownloadController(
      storage: _MemoryDownloadStorage(),
      service: service,
      networkChanges: events.stream,
      networkCheck: () async => true,
      resolveLines: (_, episode) {
        started.complete();
        return lookup.future;
      },
      publishSnapshot: (_) {},
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await started.future;
    expect(events.hasListener, isTrue);
    await controller.cancelDownload(controller.snapshot.tasks.single.id);
    expect(events.hasListener, isFalse);
    await controller.quiesce().timeout(const Duration(seconds: 1));
    lookup.completeError(StateError('late failure'));
    await _flushAsync();
    expect(
      controller.snapshot.tasks.single.status,
      MediaDownloadTaskStatus.cancelled,
    );
    expect(backend.calls, isEmpty);
  });

  for (final mobileOnce in [false, true]) {
    test(
      'network policy rechecks before resolving a line mobileOnce=$mobileOnce',
      () async {
        final changes = StreamController<void>.broadcast(sync: true);
        addTearDown(changes.close);
        final first = Completer<bool?>();
        var checks = 0;
        var lookups = 0;
        final backend = _ControlledDownloadBackend();
        final service = MediaDownloadService(backend: backend);
        addTearDown(service.dispose);
        final controller = DownloadController(
          storage: _MemoryDownloadStorage(),
          service: service,
          networkChanges: changes.stream,
          networkCheck: () =>
              ++checks == 1 ? first.future : Future.value(false),
          resolveLines: (_, episode) async {
            lookups++;
            return [_lineFor(episode)];
          },
          publishSnapshot: (_) {},
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        await controller.queueOffline(
          _subject,
          _episode,
          allowMobile: mobileOnce,
        );
        await _waitUntil(() => checks == 1);
        changes.add(null);
        await _flushAsync();
        final earlyLookups = lookups;
        first.complete(true);
        await _waitUntil(
          () =>
              backend.calls.isNotEmpty ||
              !controller.snapshot.tasks.single.isActive,
        );
        expect(lookups, mobileOnce ? 1 : 0);
        expect(earlyLookups, lookups);
        expect(backend.calls, hasLength(lookups));
        if (mobileOnce) {
          backend.calls.single.completeSuccess('cached.mp4');
          await _waitUntil(() => !controller.snapshot.tasks.single.isActive);
        } else {
          expect(
            controller.snapshot.tasks.single.status,
            MediaDownloadTaskStatus.paused,
          );
        }
        await _flushAsync();
        expect(changes.hasListener, isFalse);
      },
    );
  }

  test(
    'network policy holds bytes read during a pending route check',
    () async {
      final changes = StreamController<void>.broadcast(sync: true);
      addTearDown(changes.close);
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      final route = Completer<bool>();
      var checks = 0;
      final control = MediaDownloadControl(
        networkAllowed: () => ++checks == 1 ? Future.value(true) : route.future,
        networkChanges: changes.stream,
      );
      addTearDown(control.finish);
      final client = MockClient.streaming(
        (_, _) async => http.StreamedResponse(body.stream, 200),
      );
      addTearDown(client.close);
      final reply = await control.sendDownload(
        client,
        Uri.parse('https://example.test/clip.mp4'),
        {},
      );
      addTearDown(reply.close);
      var finished = false;
      final stopped = reply
          .take()
          .then(
            (_) => false,
            onError: (Object error) => error is DownloadStopped,
          )
          .whenComplete(() => finished = true);
      changes.add(null);
      body.add([1]);
      await Future<void>.delayed(Duration.zero);
      final readEarly = finished;
      route.complete(false);
      expect(await stopped, isTrue);
      expect(readEarly, isFalse);
      expect(control.reason, MediaDownloadStopReason.pause);
    },
  );

  for (final latestAllowed in [false, true]) {
    test(
      'network policy uses only the latest route decision allowed=$latestAllowed',
      () async {
        final changes = StreamController<void>.broadcast(sync: true);
        addTearDown(changes.close);
        final first = Completer<bool>();
        final latest = Completer<bool>();
        var checks = 0;
        final control = MediaDownloadControl(
          networkAllowed: () => (++checks == 1 ? first : latest).future,
          networkChanges: changes.stream,
        );
        addTearDown(control.finish);
        var sends = 0;
        final client = MockClient((request) async {
          sends++;
          return http.Response('body', 200);
        });
        addTearDown(client.close);
        final work = control
            .sendDownload(
              client,
              Uri.parse('https://example.test/clip.mp4'),
              {},
            )
            .then(
              (reply) async {
                await reply.close();
                return true;
              },
              onError: (Object error) {
                if (error is DownloadStopped) return false;
                throw error;
              },
            );
        changes.add(null);
        // The old reply must neither authorize a request nor delay a new permit.
        (latestAllowed ? latest : first).complete(true);
        await Future<void>.delayed(Duration.zero);
        final earlySends = sends;
        (latestAllowed ? first : latest).complete(false);
        expect(await work, latestAllowed);
        await Future<void>.delayed(Duration.zero);
        expect(checks, 2);
        expect(earlySends, latestAllowed ? 1 : 0);
        expect(sends, latestAllowed ? 1 : 0);
        expect(control.isStopped, !latestAllowed);
      },
    );
  }

  test(
    'network policy releases listener without waiting for a stuck backend',
    () async {
      final changes = StreamController<void>.broadcast();
      addTearDown(changes.close);
      final control = MediaDownloadControl(
        networkAllowed: () async => true,
        networkChanges: changes.stream,
      );
      expect(changes.hasListener, isTrue);
      control.cancel();
      expect(changes.hasListener, isFalse);
      control.finish();
      expect(control.reason, MediaDownloadStopReason.cancel);
    },
  );
  test(
    'network policy releases listener after synchronous start error',
    () async {
      final changes = StreamController<void>.broadcast();
      addTearDown(changes.close);
      final backend = _ControlledDownloadBackend()..failOnStart = true;
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      await expectLater(
        Future.sync(
          () => service.download(
            taskId: 'fail',
            url: 'https://example.test/clip.mp4',
            title: 'clip',
            headers: const {},
            format: 'mp4',
            networkAllowed: () async => true,
            networkChanges: changes.stream,
          ),
        ),
        throwsStateError,
      );
      expect(changes.hasListener, isFalse);
      expect(service.isActive('fail'), isFalse);
    },
  );

  test(
    'network policy rechecks a large response without Android callbacks',
    () async {
      var wifi = true;
      final client = MockClient.streaming(
        (request, _) async => http.StreamedResponse(
          Stream.fromIterable([
            List.filled(256 * 1024, 1),
            [2],
          ]),
          200,
        ),
      );
      addTearDown(client.close);
      final control = MediaDownloadControl(networkAllowed: () async => wifi);
      addTearDown(control.finish);
      final reply = await control.sendDownload(
        client,
        Uri.parse('https://example.test/clip.mp4'),
        {},
      );
      addTearDown(reply.close);
      expect(await reply.take(), hasLength(256 * 1024));
      wifi = false;
      await expectLater(reply.take(), throwsA(isA<DownloadStopped>()));
      expect(control.reason, MediaDownloadStopReason.pause);
      expect(control.pauseMessage, downloadNetworkPause);
    },
  );
  test(
    'network policy keeps mobile permission on one queued run only',
    () async {
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      final storage = _MemoryDownloadStorage();
      bool? wifi = false;
      final controller = DownloadController(
        storage: storage,
        service: service,
        networkCheck: () async => wifi,
        maxConcurrentDownloads: 1,
        resolveLines: (_, episode) async => [_lineFor(episode)],
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode, allowMobile: true);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.queueOffline(_subject, _episode2);
      final first = controller.snapshot.tasks.firstWhere(
        (t) => t.episode.number == _episode.number,
      );
      await controller.pauseDownload(first.id);
      backend.calls.single.result.complete(
        const MediaDownloadResult(
          outcome: MediaDownloadOutcome.paused,
          message: 'paused',
        ),
      );
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => !t.isActive),
      );
      expect(backend.calls, hasLength(1));
      await controller.resumeDownload(first.id);
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => !t.isActive),
      );
      expect(backend.calls, hasLength(1));
      wifi = null;
      await controller.resumeDownload(first.id, allowMobile: true);
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => !t.isActive),
      );
      expect(backend.calls, hasLength(1));
      wifi = false;
      await controller.loadForAccount(accountId: 'a', contextVersion: 2);
      await controller.resumeDownload(first.id);
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => !t.isActive),
      );
      expect(backend.calls, hasLength(1));
      await controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
      ], allowMobile: true);
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.last.completeSuccess('first.mp4');
      await _waitUntil(() => backend.calls.length == 3);
      backend.calls.last.completeSuccess('second.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => t.isPlayable),
      );
    },
  );

  test(
    'network policy pauses an outstanding MP4 request on route loss',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-network-mp4-');
      addTearDown(() => root.delete(recursive: true));
      final changes = StreamController<void>.broadcast(sync: true);
      addTearDown(changes.close);
      var wifi = true;
      final started = Completer<void>();
      final slow = Completer<http.Response>();
      final service = MediaDownloadService(
        backend: IoMediaDownloadBackend(
          directoryProvider: () async => root,
          availableBytesProvider: (_) async => 1000000000,
          clientFactory: () => MockClient((_) async {
            started.complete();
            return slow.future;
          }),
        ),
      );
      addTearDown(service.dispose);
      final result = service.download(
        taskId: 'network-large',
        title: 'test',
        url: 'https://example.test/video.mp4',
        format: 'MP4',
        headers: const {},
        networkAllowed: () async => wifi,
        networkChanges: changes.stream,
      );
      await started.future.timeout(const Duration(seconds: 3));
      wifi = false;
      changes.add(null);
      final stopped = await result.timeout(const Duration(seconds: 3));
      expect(stopped.paused, isTrue);
      expect(stopped.message, downloadNetworkPause);
      expect(changes.hasListener, isFalse);
      slow.complete(http.Response('ignored', 500));
    },
  );

  test(
    'network policy checks allow a user-disabled restriction without a bridge',
    () async {
      final service = MediaDownloadService(
        backend: _ControlledDownloadBackend(),
      );
      addTearDown(service.dispose);
      var lookups = 0;
      var checks = 0;
      final c = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        networkCheck: () async {
          checks++;
          throw StateError('not available');
        },
        wifiOnly: () => false,
        resolveLines: (_, _) async {
          lookups++;
          return [];
        },
        publishSnapshot: (_) {},
      );
      addTearDown(c.dispose);
      await c.loadForAccount(accountId: 'a', contextVersion: 1);
      await c.queueOffline(_subject, _episode);
      await _waitUntil(() => !c.snapshot.tasks.single.isActive);
      expect([lookups, checks], [1, 0]);
    },
  );

  test(
    'network policy stops a queued task and a retry after a switch',
    () async {
      final backend = _ControlledDownloadBackend();
      final resolved = <int>[];
      var wifi = true;
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        networkCheck: () async => wifi,
        service: service,
        maxConcurrentDownloads: 1,
        retryBaseDelay: const Duration(milliseconds: 1),
        resolveLines: (_, episode) async {
          resolved.add(episode.number);
          return [_lineFor(episode)];
        },
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOfflineBatch(_subject, [_episode, _episode2]);
      await _waitUntil(() => backend.calls.isNotEmpty);
      wifi = false;
      backend.calls.single.completeFailure();
      await _waitUntil(
        () =>
            backend.calls.length > 1 ||
            controller.snapshot.tasks.every((t) => !t.isActive),
      );
      expect(wifi, isFalse);
      expect(backend.calls, hasLength(1));
      expect(resolved, [_episode.number]);
      expect(
        controller.snapshot.tasks.every(
          (t) => t.status == MediaDownloadTaskStatus.paused,
        ),
        isTrue,
      );
    },
  );

  test(
    'network policy stops between HLS segments and keeps the checkpoint',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-network-hls-');
      addTearDown(() => root.delete(recursive: true));
      var wifi = true;
      final requests = <String>[];
      final line = _lineFor(_episode, hls: true);
      final service = MediaDownloadService(
        backend: IoMediaDownloadBackend(
          directoryProvider: () async => root,
          availableBytesProvider: (_) async => 1000000000,
          clientFactory: () => MockClient((request) async {
            requests.add(request.url.path);
            if (request.url.path.endsWith('.m3u8')) {
              return http.Response(
                '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n'
                '#EXTINF:4,\nb.ts\n#EXT-X-ENDLIST\n',
                200,
                headers: {'etag': '"playlist"'},
              );
            }
            if (request.url.path == '/a.ts') wifi = false;
            return http.Response.bytes(
              List.filled(1024, 1),
              200,
              headers: {'content-type': 'video/mp2t', 'etag': '"segment"'},
            );
          }),
        ),
      );
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        networkCheck: () async => wifi,
        service: service,
        resolveLines: (_, episode) async => [line],
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => !controller.snapshot.tasks.single.isActive);
      expect(wifi, isFalse);
      expect(requests, isNot(contains('/b.ts')));
      final paused = controller.snapshot.tasks.single;
      expect(paused.status, MediaDownloadTaskStatus.paused);
      expect(paused.completedUnits, 1);
      expect(paused.downloadedBytes, greaterThan(0));
      wifi = true;
      await controller.resumeDownload(paused.id);
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      expect(requests.where((u) => u == '/a.ts'), hasLength(1));
      expect(requests.where((u) => u == '/b.ts'), hasLength(1));
    },
  );

  test(
    'failed clear and restart preserve shared MP4 and HLS owners on disk',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-clear-files-');
      final files = await Directory('${root.path}/media').create();
      Hive.init(root.path);
      addTearDown(() async {
        await Hive.close();
        await root.delete(recursive: true);
      });

      final rows = <Map<String, dynamic>>[];
      for (final id in ['shared', 'owned']) {
        final bundle = await Directory('${files.path}/$id.hls').create();
        final index = File('${bundle.path}/index.m3u8');
        await index.writeAsString(
          '#EXTM3U\n#EXTINF:4,\n0.ts\n#EXT-X-ENDLIST\n',
        );
        await File(
          '${bundle.path}/0.ts',
        ).writeAsBytes(List<int>.filled(188, 0)..first = 0x47);
        final video = File('${files.path}/$id.mp4');
        await video.writeAsBytes(List<int>.filled(512, 2));
        final part = File('${video.path}.part');
        await part.writeAsBytes([1, 2, 3]);
        rows.addAll([
          _task(
            '$id-hls',
            MediaDownloadTaskStatus.completed,
            localPath: index.path,
          ).toJson(),
          _task(
            '$id-video',
            MediaDownloadTaskStatus.completed,
            localPath: video.path,
          ).toJson(),
          _task(
            '$id-pending',
            MediaDownloadTaskStatus.paused,
            temporaryPath: part.path,
            downloadedBytes: 3,
            totalBytes: 6,
          ).toJson(),
        ]);
      }
      final other = AccountController.libraryKeyFor('b', 'offlineTasks');
      final shared = rows.take(3).toList();
      var box = await Hive.openBox<dynamic>('clear-restart');
      await box.put('offlineTasks', rows);
      await box.put(other, shared);

      final service = MediaDownloadService(
        backend: IoMediaDownloadBackend(directoryProvider: () async => files),
      );
      addTearDown(service.dispose);
      Future<DownloadController> load() async {
        final controller = DownloadController(
          storage: HiveStore(box),
          service: service,
          resolveLines: (_, _) => throw StateError('local fixtures only'),
          publishSnapshot: (_) {},
        );
        addTearDown(controller.dispose);
        final snapshot = await controller.loadForAccount(
          accountId: null,
          contextVersion: 1,
        );
        expect(snapshot.tasks, hasLength(6));
        return controller;
      }

      final first = await load();
      await box.close();
      await expectLater(first.clearDownloads(), throwsA(isA<HiveError>()));
      expect(first.snapshot.tasks, hasLength(6));
      expect(files.listSync(), hasLength(6));
      box = await Hive.openBox<dynamic>('clear-restart');
      final second = await load();
      final writes = <BoxEvent>[];
      final sub = box.watch(key: 'offlineTasks').listen(writes.add);
      await second.clearDownloads();
      await box.flush();
      await sub.cancel();
      expect(writes, hasLength(1));
      await box.close();
      box = await Hive.openBox<dynamic>('clear-restart');
      expect(box.get('offlineTasks'), isEmpty);
      expect(box.get(other), shared);
      expect(files.listSync(), hasLength(3));
      expect(await File('${files.path}/shared.mp4').length(), 512);
      expect(await File('${files.path}/shared.mp4.part').readAsBytes(), [
        1,
        2,
        3,
      ]);
      expect(
        await File('${files.path}/shared.hls/index.m3u8').exists(),
        isTrue,
      );
      expect(await File('${files.path}/shared.hls/0.ts').length(), 188);
    },
  );

  if (const bool.fromEnvironment('ZELUNA_RESTORE_BENCH')) {
    test(
      'benchmark restores against Hive and real HLS package files',
      _benchmarkRestore,
      timeout: const Timeout(Duration(minutes: 10)),
    );
  }
  if (const bool.fromEnvironment('ZELUNA_DOWNLOAD_BENCH')) {
    test(
      'benchmark durable download enqueue with Hive',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'zeluna-queue-',
        );
        Hive.init(directory.path);
        addTearDown(() async {
          await Hive.close();
          await directory.delete(recursive: true);
        });
        final episodes = List.generate(
          200,
          (i) => AnimeEpisode(
            id: i + 1,
            subjectId: _subject.id,
            number: i + 1,
            title: '',
            airdate: null,
            duration: '',
            description: '',
          ),
        );
        Future<int> measure(bool batch) async {
          final box = await Hive.openBox<dynamic>('enqueue');
          final service = MediaDownloadService(
            backend: _ControlledDownloadBackend(),
          );
          final gate = Completer<List<PlaybackLine>>();
          final controller = DownloadController(
            storage: HiveStore(box),
            service: service,
            resolveLines: (_, _) => gate.future,
            publishSnapshot: (_) {},
          );
          try {
            await controller.loadForAccount(accountId: null, contextVersion: 1);
            final watch = Stopwatch()..start();
            if (batch) {
              await controller.queueOfflineBatch(_subject, episodes);
            } else {
              for (final episode in episodes) {
                await controller.queueOffline(_subject, episode);
              }
            }
            await controller.settleWrites();
            await box.flush();
            watch.stop();
            expect(
              (box.get('offlineTasks') as List),
              hasLength(episodes.length),
            );
            return watch.elapsedMicroseconds;
          } finally {
            controller.dispose();
            gate.complete([]);
            service.dispose();
            await box.deleteFromDisk();
          }
        }

        final single = <int>[];
        final batch = <int>[];
        for (var round = 0; round < 6; round++) {
          for (final useBatch in [round.isEven, round.isOdd]) {
            final elapsed = await measure(useBatch);
            if (round != 0) (useBatch ? batch : single).add(elapsed);
          }
        }
        single.sort();
        batch.sort();
        // ignore: avoid_print
        print(
          'download enqueue, 200 episodes, Hive, microseconds: single=$single batch=$batch median speedup=${single[2] / batch[2]}',
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }
  DownloadController makeController(
    _MemoryDownloadStorage storage,
    _ControlledDownloadBackend backend, {
    int slots = 2,
    DownloadSnapshotPublisher? publish,
  }) {
    final service = MediaDownloadService(backend: backend);
    final controller = DownloadController(
      storage: storage,
      service: service,
      maxConcurrentDownloads: slots,
      resolveLines: (_, episode) async => [_lineFor(episode)],
      publishSnapshot: publish ?? (_) {},
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    addTearDown(service.dispose);
    addTearDown(controller.dispose);
    return controller;
  }

  for (final batch in [false, true]) {
    test('reused numeric IDs cannot redirect a retry (batch=$batch)', () async {
      final calls = <String>[];
      final service = MediaDownloadService(
        backend: _ControlledDownloadBackend(),
      );
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        resolveLines: (subject, _) async {
          calls.add(subject.identityKey);
          return const [];
        },
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final episode = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'stableKey': 'source:episode:1',
      });
      final first = _subject.copyWith(stableKey: 'work:1');
      final second = _subject.copyWith(stableKey: 'work:2');
      await controller.queueOffline(first, episode);
      await _flushAsync();
      if (batch) {
        await controller.queueOfflineBatch(second, [episode]);
      } else {
        await controller.queueOffline(second, episode);
      }
      await _flushAsync();
      expect(calls, ['work:1', 'work:2']);
      expect(controller.snapshot.tasks, hasLength(2));
    });
  }

  test(
    'separate controllers never address the same new download file',
    () async {
      final backend = _ControlledDownloadBackend();
      final first = makeController(_MemoryDownloadStorage(), backend);
      final second = makeController(_MemoryDownloadStorage(), backend);
      for (final controller in [first, second]) {
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        await controller.queueOffline(_subject, _episode);
      }
      await _waitUntil(() => backend.calls.length == 2);
      final ids = backend.calls.map((call) => call.request.taskId).toSet();
      expect(ids, hasLength(2));
      for (final call in backend.calls) {
        call.completeSuccess('file-${call.request.taskId}.mp4');
      }
      await _waitUntil(
        () =>
            first.snapshot.tasks.single.isPlayable &&
            second.snapshot.tasks.single.isPlayable,
      );
    },
  );

  test(
    'a progress burst commits the leading and final snapshot across all slots',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOfflineBatch(_subject, [_episode, _episode2]);
      await _waitUntil(() => backend.calls.length == 2);
      await controller.settleWrites();
      storage.writeKeys.clear();
      for (var round = 1; round <= 3; round++) {
        for (final (slot, call) in backend.calls.indexed) {
          call.onProgress(
            MediaDownloadProgress(
              downloadedBytes: round * 10 + slot,
              totalBytes: 100,
              temporaryPath: '$slot.part',
              targetPath: '$slot.mp4',
              etag: '"v1"',
            ),
          );
        }
      }
      await controller.settleWrites();
      expect(storage.writeKeys, hasLength(2));
      final rows = storage.tasksFor('a');
      expect(
        rows.map((row) => row['downloadedBytes']),
        unorderedEquals([30, 31]),
      );
      for (final (slot, call) in backend.calls.indexed) {
        call.completeSuccess('$slot.mp4');
      }
      await _waitUntil(
        () => controller.snapshot.tasks.every((task) => task.isPlayable),
      );
    },
  );

  test('a concurrent enqueue cannot restore an earlier failed batch', () async {
    final storage = _MemoryDownloadStorage()
      ..blockNextWrite()
      ..failBlockedWrite = true;
    final backend = _ControlledDownloadBackend();
    final service = MediaDownloadService(backend: backend);
    final resolving = Completer<List<PlaybackLine>>();
    final controller = DownloadController(
      storage: storage,
      service: service,
      resolveLines: (_, _) => resolving.future,
      publishSnapshot: (_) {},
    );
    addTearDown(() {
      storage.releaseBlockedWrite();
      controller.dispose();
      service.dispose();
      resolving.complete([]);
    });
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    final first = controller.queueOfflineBatch(_subject, [_episode]);
    await _waitUntil(() => storage.blockedWriteKey != null);
    final second = controller.queueOfflineBatch(_subject, [_episode2]);
    storage.releaseBlockedWrite();
    await expectLater(first, throwsA(isA<FileSystemException>()));
    expect(await second, 1);
    await controller.settleWrites();
    final retained = controller.snapshot.tasks.single;
    expect(retained.episode.id, _episode2.id);
    expect(storage.tasksFor('a').map((row) => row['id']), [retained.id]);
  });

  for (final fail in [false, true]) {
    for (final switchAccount in [false, true]) {
      test(
        'progress during a batch survives failure=$fail, switch=$switchAccount',
        () async {
          final storage = _MemoryDownloadStorage();
          final backend = _ControlledDownloadBackend();
          final controller = makeController(storage, backend);
          await controller.loadForAccount(accountId: 'a', contextVersion: 1);
          await controller.queueOffline(_subject, _episode);
          await _waitUntil(() => backend.calls.isNotEmpty);
          await controller.settleWrites();
          storage.blockNextWrite();
          storage.failBlockedWrite = fail;
          final queued = controller.queueOfflineBatch(_subject, [_episode2]);
          await _waitUntil(() => storage.blockedWriteKey != null);
          backend.calls.first.onProgress(
            const MediaDownloadProgress(
              downloadedBytes: 10,
              totalBytes: 60,
              temporaryPath: 'a.part',
              targetPath: 'a.mp4',
              etag: '"v1"',
            ),
          );
          final changing = switchAccount
              ? controller.loadForAccount(accountId: 'b', contextVersion: 2)
              : null;
          storage.releaseBlockedWrite();
          if (fail) {
            await expectLater(queued, throwsA(isA<FileSystemException>()));
          } else if (switchAccount) {
            await expectLater(queued, throwsA(isA<AccountException>()));
          } else {
            expect(await queued, 1);
          }
          await changing;
          await controller.settleWrites();
          final rows = storage.tasksFor('a');
          expect(rows, hasLength(fail ? 1 : 2));
          expect(rows.last['downloadedBytes'], 10);
          expect(rows.last['temporaryPath'], 'a.part');
          if (switchAccount) {
            expect(storage.tasksFor('b'), isEmpty);
            expect(controller.snapshot.tasks, isEmpty);
          } else {
            expect(controller.snapshot.tasks.last.downloadedBytes, 10);
          }
          for (final call in backend.calls) {
            call.result.complete(
              const MediaDownloadResult(
                outcome: MediaDownloadOutcome.paused,
                message: 'paused',
              ),
            );
          }
          await _flushAsync();
        },
      );
    }
  }

  test(
    'cleanup checks each path after the preceding deletion completes',
    () async {
      final storage = _MemoryDownloadStorage()
        ..seed('a', [
          _task(
            'both',
            MediaDownloadTaskStatus.paused,
            temporaryPath: 'one.part',
            localPath: r'C:\media\shared.mp4',
          ),
        ]);
      final backend = _ControlledDownloadBackend(
        existingPaths: {'one.part', r'C:\media\shared.mp4'},
      );
      backend.beforeDelete = (path) async {
        if (path == 'one.part') {
          storage.seed('b', [
            _task(
              'adopted',
              MediaDownloadTaskStatus.completed,
              localPath: 'c:/media/SHARED.mp4',
            ),
          ]);
        }
      };
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.clearDownloads();
      expect(backend.deletedPaths, ['one.part']);
      expect(backend.existingPaths, contains(r'C:\media\shared.mp4'));
    },
  );

  for (final toHls in [false, true]) {
    test(
      'an unbound format switch never reuses the other format’s target (to HLS=$toHls)',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'zeluna-format-switch-',
        );
        addTearDown(() => root.delete(recursive: true));
        final oldPart = toHls
            ? '${root.path}/old.part'
            : '${root.path}/old.hls.part';
        final prefix = File(toHls ? oldPart : '$oldPart/0.ts');
        await prefix.parent.create(recursive: true);
        await prefix.writeAsBytes(List.filled(512, 23));
        final oldTarget = File(
          toHls ? '${root.path}/old.mp4' : '${root.path}/old.hls/index.m3u8',
        );
        await oldTarget.parent.create(recursive: true);
        await oldTarget.writeAsString('previous completed target');
        final storage = _MemoryDownloadStorage()
          ..seed('a', [
            _task(
              'switch',
              MediaDownloadTaskStatus.paused,
              temporaryPath: oldPart,
              localPath: oldTarget.path,
              downloadedBytes: 512,
              totalBytes: 1024,
            ).copyWith(
              etag: '"old"',
              lineId: _line.id,
              format: toHls ? 'MP4' : 'HLS',
            ),
          ]);
        var ready = false;
        final service = MediaDownloadService(
          backend: IoMediaDownloadBackend(
            directoryProvider: () async => root,
            availableBytesProvider: (_) async => 1000000000,
            clientFactory: () => MockClient((request) async {
              expect(request.headers[HttpHeaders.rangeHeader], isNull);
              if (!ready) return http.Response('busy', 503);
              if (request.url.path.endsWith('.m3u8')) {
                return http.Response(
                  '#EXTM3U\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST\n',
                  200,
                  headers: {'content-type': 'application/vnd.apple.mpegurl'},
                );
              }
              return http.Response.bytes(
                List.filled(188 * 8, 0x47),
                200,
                headers: {'content-type': toHls ? 'video/mp2t' : 'video/mp4'},
              );
            }),
          ),
        );
        final controller = DownloadController(
          storage: storage,
          service: service,
          retryAttemptsPerLine: 1,
          resolveLines: (_, episode) async => [_lineFor(episode, hls: toHls)],
          publishSnapshot: (_) {},
        );
        addTearDown(service.dispose);
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        await controller.resumeDownload('switch');
        await _waitUntil(
          () =>
              controller.snapshot.tasks.single.status ==
              MediaDownloadTaskStatus.failed,
        );
        await controller.settleWrites();
        expect(await prefix.length(), 512);
        expect(controller.snapshot.tasks.single.temporaryPath, oldPart);
        expect(controller.snapshot.tasks.single.hasUnboundCheckpoint, isTrue);
        ready = true;
        await controller.loadForAccount(accountId: 'a', contextVersion: 2);
        await controller.resumeDownload('switch');
        await _waitUntil(() => !controller.snapshot.tasks.single.isActive);
        await controller.settleWrites();
        final task = controller.snapshot.tasks.single;
        expect(task.isPlayable, isTrue, reason: task.message);
        expect(task.localPath, endsWith(toHls ? '.m3u8' : '.mp4'));
        await controller.quiesce();
        expect(await oldTarget.readAsString(), 'previous completed target');
        expect(
          await FileSystemEntity.type(oldPart),
          FileSystemEntityType.notFound,
        );
      },
    );
  }

  for (final exact in [false, true]) {
    test(
      'I/O restart with an equal ETag needs the original request (known=$exact)',
      () async {
        final root = await Directory.systemTemp.createTemp('zeluna-restart-');
        addTearDown(() => root.delete(recursive: true));
        final part = File('${root.path}/previous.part');
        final media = List.generate(1024, (i) => i % 127);
        final original = exact
            ? media.take(512).toList()
            : List.filled(512, 135);
        await part.writeAsBytes(original);
        final row = _task(
          'partial',
          MediaDownloadTaskStatus.paused,
          temporaryPath: part.path,
          downloadedBytes: 512,
          totalBytes: 1024,
        ).copyWith(etag: '"same"', lineId: _line.id).toJson();
        if (exact) row['url'] = _line.url;
        final storage = _MemoryDownloadStorage()
          ..values[AccountController.libraryKeyFor('a', 'offlineTasks')] = [
            row,
          ];
        final ranges = <String?>[];
        final service = MediaDownloadService(
          backend: IoMediaDownloadBackend(
            directoryProvider: () async => root,
            availableBytesProvider: (_) async => 1000000000,
            clientFactory: () => MockClient((request) async {
              final range = request.headers[HttpHeaders.rangeHeader];
              ranges.add(range);
              if (ranges.length == 1) return http.Response('busy', 503);
              return http.Response.bytes(
                range == null ? media : media.sublist(512),
                range == null ? 200 : 206,
                headers: {
                  'content-type': 'video/mp4',
                  'etag': '"same"',
                  if (range != null) 'content-range': 'bytes 512-1023/1024',
                },
              );
            }),
          ),
        );
        final controller = DownloadController(
          storage: storage,
          service: service,
          retryAttemptsPerLine: 1,
          resolveLines: (_, _) async => const [_line],
          publishSnapshot: (_) {},
        );
        addTearDown(service.dispose);
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        await controller.resumeDownload('partial');
        await _waitUntil(
          () =>
              controller.snapshot.tasks.single.status ==
              MediaDownloadTaskStatus.failed,
        );
        await controller.settleWrites();
        expect(await part.readAsBytes(), original);
        await controller.loadForAccount(accountId: 'a', contextVersion: 2);
        await controller.resumeDownload('partial');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        await controller.settleWrites();
        expect(ranges, exact ? ['bytes=512-', 'bytes=512-'] : [null, null]);
        final local = File(controller.snapshot.tasks.single.localPath!);
        expect(await local.readAsBytes(), media);
        expect(await part.exists(), isFalse);
      },
    );
  }

  test('clear commits once and retains another account’s files', () async {
    final records = [
      for (var i = 0; i < 200; i++)
        _task('$i', MediaDownloadTaskStatus.paused, temporaryPath: '$i.part'),
    ];
    final storage = _MemoryDownloadStorage()
      ..seed('a', records)
      ..seed('b', [records.first]);
    final backend = _ControlledDownloadBackend();
    final updates = <DownloadSnapshot>[];
    final controller = makeController(storage, backend, publish: updates.add);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    storage.writeKeys.clear();
    await controller.clearDownloads();
    expect(storage.writeKeys, hasLength(1));
    expect(updates, hasLength(1));
    expect(updates.single.tasks, isEmpty);
    expect(storage.tasksFor('a'), isEmpty);
    expect(storage.tasksFor('b').single['temporaryPath'], '0.part');
    expect(
      backend.deletedPaths,
      unorderedEquals([for (var i = 1; i < records.length; i++) '$i.part']),
    );
    await controller.clearDownloads();
    expect(storage.writeKeys, hasLength(1));
  });

  for (final action in ['clear', 'remove']) {
    test('failed $action retains the transfer and can be retried', () async {
      final record = _task(
        'temp',
        MediaDownloadTaskStatus.paused,
        temporaryPath: 'saved.part',
        downloadedBytes: 7,
        totalBytes: 22,
      );
      final storage = _MemoryDownloadStorage()..seed('a', [record]);
      final backend = _ControlledDownloadBackend(existingPaths: {'saved.part'});
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      Future<void> drop() => action == 'clear'
          ? controller.clearDownloads()
          : controller.removeDownload(record.id);
      storage.failNextWrite = true;
      await expectLater(drop(), throwsA(isA<FileSystemException>()));
      expect(controller.snapshot.tasks.single.status, record.status);
      expect(controller.snapshot.tasks.single.downloadedBytes, 7);
      expect(storage.tasksFor('a').single['temporaryPath'], 'saved.part');
      expect(backend.deletedPaths, isEmpty);
      await drop();
      expect(storage.tasksFor('a'), isEmpty);
      expect(controller.snapshot.tasks, isEmpty);
      expect(backend.deletedPaths, ['saved.part']);
    });
  }

  test('a delayed transfer cannot hold up cleanup of finished files', () async {
    final storage = _MemoryDownloadStorage()
      ..seed('a', [
        _task(
          'saved',
          MediaDownloadTaskStatus.completed,
          localPath: 'done.mp4',
        ),
      ]);
    final backend = _ControlledDownloadBackend(existingPaths: {'done.mp4'});
    final controller = makeController(storage, backend);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode2);
    await _waitUntil(() => backend.calls.isNotEmpty);
    await controller.clearDownloads();
    expect(backend.deletedPaths, ['done.mp4']);
    backend.calls.single.completeSuccess('late.mp4');
    await _waitUntil(() => backend.deletedPaths.contains('late.mp4'));
    expect(storage.tasksFor('a'), isEmpty);
  });

  test(
    'a failed clear preserves order and pauses the active transfer',
    () async {
      final storage = _MemoryDownloadStorage()
        ..seed('a', [
          _task(
            'saved',
            MediaDownloadTaskStatus.completed,
            localPath: 'done.mp4',
          ),
        ]);
      final backend = _ControlledDownloadBackend(existingPaths: {'done.mp4'});
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode2);
      await _waitUntil(() => backend.calls.isNotEmpty);
      final active = backend.calls.single;
      active.onProgress(
        const MediaDownloadProgress(
          downloadedBytes: 7,
          totalBytes: 22,
          temporaryPath: 'active.part',
          targetPath: 'active.mp4',
        ),
      );
      await controller.settleWrites();
      storage.failNextWrite = true;
      await expectLater(
        controller.clearDownloads(),
        throwsA(isA<FileSystemException>()),
      );
      expect(active.control.reason, MediaDownloadStopReason.pause);
      active.completeFailure();
      await _flushAsync();
      final paused = controller.snapshot.tasks.first;
      expect(paused.status, MediaDownloadTaskStatus.paused);
      expect(paused.downloadedBytes, 7);
      expect(backend.deletedPaths, isEmpty);
      storage.failNextWrite = true;
      await expectLater(
        controller.removeDownload(paused.id),
        throwsA(isA<FileSystemException>()),
      );
      expect(controller.snapshot.tasks.map((t) => t.id), [paused.id, 'saved']);
    },
  );

  test('clear retires an old run before requeuing the same id', () async {
    final storage = _MemoryDownloadStorage();
    final backend = _ControlledDownloadBackend();
    final controller = makeController(storage, backend);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.isNotEmpty);
    final first = backend.calls.single;
    await controller.clearDownloads();
    expect(first.control.isStopped, isTrue);
    expect(controller.snapshot.tasks, isEmpty);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 2);
    backend.calls.last.completeSuccess('kept.mp4');
    await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    first.completeSuccess('old.mp4');
    await _waitUntil(() => backend.deletedPaths.contains('old.mp4'));
    expect(backend.existingPaths, {'kept.mp4'});
    expect(storage.tasksFor('a').single['localPath'], 'kept.mp4');
  });

  test(
    'failed resume commit keeps the task retryable and starts no transfer',
    () async {
      final storage = _MemoryDownloadStorage()
        ..seed('a', [_task('paused', MediaDownloadTaskStatus.paused)]);
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      storage.failNextWrite = true;
      await expectLater(
        controller.resumeDownload('paused'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );
      expect(backend.calls, isEmpty);
      await controller.resumeDownload('paused');
      await _waitUntil(() => backend.calls.isNotEmpty);
      backend.calls.single.completeSuccess('good.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      await controller.settleWrites();
      expect(storage.tasksFor('a').single['localPath'], 'good.mp4');
    },
  );

  test(
    'persistent write failure during background transfer cannot escape the run',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.isNotEmpty);
      storage.writeUnavailable = true;
      backend.calls.single.completeFailure();
      await _waitUntil(
        () =>
            controller.snapshot.tasks.single.status ==
            MediaDownloadTaskStatus.failed,
      );
      await _flushAsync();
      await controller.settleWrites();
      expect(backend.calls, hasLength(1));
      storage.writeUnavailable = false;
      await controller.quiesce();
      expect(storage.tasksFor('a').single['status'], 'failed');
    },
  );

  test(
    'old v3 ID cannot collide with another season or a seasonless row',
    () async {
      final stable = _subject.identityKey;
      final s1 = AnimeEpisode.fromJson({
        ..._episode.toJson(subjectKey: stable),
        'seasonNumber': 1,
        'seasonEpisodeNumber': 1,
      });
      final s2 = AnimeEpisode.fromJson({...s1.toJson(), 'seasonNumber': 2});
      final oldId = stableDownloadTaskKey(
        subjectKey: stable,
        episodeKey: s1.identityKey(subjectKey: stable),
      );
      final storage = _MemoryDownloadStorage()
        ..seed('a', [
          _task(
            oldId,
            MediaDownloadTaskStatus.completed,
            localPath: 's1.mp4',
          ).copyWith(episode: s1),
        ]);
      final backend = _ControlledDownloadBackend(existingPaths: {'s1.mp4'});
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      expect(
        await controller.queueOfflineBatch(_subject, [s1, s2, _episode]),
        2,
      );
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.first.completeSuccess('second.mp4');
      backend.calls.last.completeSuccess('third.mp4');
      await _flushAsync();
      await controller.settleWrites();
      final rows = storage.tasksFor('a');
      expect(rows.map((r) => r['id']).toSet(), hasLength(3));
      final first = rows.singleWhere((r) => r['episode']['seasonNumber'] == 1);
      expect(first['localPath'], 's1.mp4');
      expect(first['legacyIds'], contains(oldId));
      expect(backend.deletedPaths, isEmpty);
      await controller.loadForAccount(accountId: 'a', contextVersion: 2);
      expect(controller.snapshot.tasks.every((t) => t.isPlayable), isTrue);
      expect(
        await controller.queueOfflineBatch(_subject, [s1, s2, _episode]),
        0,
      );
    },
  );

  test(
    'two seasons sharing an episode ID get separate persisted downloads',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      AnimeEpisode part(int season) => AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'stableKey': 'same-source-episode-id',
        'seasonNumber': season,
        'seasonEpisodeNumber': 1,
      });
      expect(
        await controller.queueOfflineBatch(_subject, [
          part(1),
          part(1),
          part(2),
        ]),
        2,
      );
      expect(
        storage.tasksFor('a').map((row) => row['id']).toSet(),
        hasLength(2),
      );
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.first.completeSuccess('s1.mp4');
      backend.calls.last.completeSuccess('s2.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => t.isPlayable),
      );
      await controller.settleWrites();
      expect(
        storage
            .tasksFor('a')
            .map((row) => row['episode']['seasonNumber'])
            .toSet(),
        {1, 2},
      );
    },
  );

  test(
    'an estimated release date never blocks an available download',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final ep = AnimeEpisode.fromJson({
        ..._episode.toJson(),
        'airdate': '2099-01-03',
      });
      expect(await controller.queueOffline(_subject, ep), '已加入下载队列');
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(controller.snapshot.tasks.single.episode.id, ep.id);
      backend.calls.single.completeSuccess('early.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    },
  );

  test(
    'a batch is stored once, deduplicated, and starts within the slot cap',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend, slots: 1);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final count = await controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
        _episode,
      ]);
      expect(count, 2);
      expect(await controller.queueOfflineBatch(_subject, [_episode]), 0);
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(backend.calls, hasLength(1));
      expect(storage.tasksFor('account-a'), hasLength(2));
      expect(
        storage.tasksFor('account-a').first['episode']['id'],
        _episode2.id,
      );
      backend.calls.first.completeSuccess('one.mp4');
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.last.completeSuccess('two.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((t) => t.isPlayable),
      );
    },
  );

  test(
    'an anime batch rejects caption ads and another episode before preferring single files',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, episode) async => [
          _lineFor(_episode2),
          _lineFor(episode, captionAdRisk: true),
          _lineFor(episode, hls: true),
        ],
        publishSnapshot: (_) {},
      );
      addTearDown(service.dispose);
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(backend.calls.single.request.format, 'HLS');
      backend.calls.single.completeSuccess('correct.hls');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    },
  );

  test(
    'a batch cannot start after its account is replaced mid-commit',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      storage.blockNextWrite();
      final pending = controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
      ]);
      await _waitUntil(() => storage.blockedWriteKey != null);
      final replacement = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      storage.releaseBlockedWrite();
      await expectLater(pending, throwsA(isA<AccountException>()));
      await replacement;
      expect(backend.calls, isEmpty);
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), hasLength(2));
      expect(storage.tasksFor('account-b'), isEmpty);
    },
  );

  test(
    '200 new episodes need one durable enqueue, even if the resolver hangs',
    () async {
      final storage = _MemoryDownloadStorage();
      final service = MediaDownloadService(
        backend: _ControlledDownloadBackend(),
      );
      final gate = Completer<List<PlaybackLine>>();
      var calls = 0;
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) {
          calls++;
          return gate.future;
        },
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        gate.complete([]);
        service.dispose();
      });
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final episodes = List.generate(
        200,
        (i) => AnimeEpisode(
          id: i + 1,
          subjectId: _subject.id,
          number: i + 1,
          title: '',
          airdate: null,
          duration: '',
          description: '',
        ),
      );
      expect(await controller.queueOfflineBatch(_subject, episodes), 200);
      await _flushAsync();
      expect(calls, 2);
      expect(storage.writeKeys, hasLength(1));
      expect(storage.tasksFor('account-a'), hasLength(200));
    },
  );

  test(
    'storage keys keep drive, UNC, package and parent identity separate',
    () {
      for (final alias in [
        r'C:\media\.\S01.hls\index.m3u8',
        r'c:/media//s01.hls///video/segments/1.ts',
        r'\\?\C:\media\s01.hls\video.m3u8',
      ]) {
        expect(downloadStorageKey(alias), 'c:/media/s01.hls');
      }
      for (final alias in [
        r'\\box\share\.\Title.mp4',
        r'\\?\UNC\box\share\title.mp4',
        '//BOX/share//title.mp4',
      ]) {
        expect(downloadStorageKey(alias), '//box/share/title.mp4');
      }
      expect(downloadStorageKey('/Case/./dir//a.mp4'), '/Case/dir/a.mp4');
      expect(
        downloadStorageKey('/archive.hls/library/a.mp4'),
        '/archive.hls/library/a.mp4',
      );
      expect(
        downloadStorageKey('/archive.hls/library/b.hls/index.m3u8'),
        '/archive.hls/library/b.hls',
      );
      expect(
        downloadStorageKey('/abc/part.hls.part/audio/index.m3u8'),
        '/abc/part.hls.part',
      );
    },
  );

  test('a package alias cannot erase another account’s HLS files', () async {
    final root = await Directory.systemTemp.createTemp('zeluna-hls-owner-');
    addTearDown(() => root.delete(recursive: true));
    final bundle = await Directory('${root.path}/episode.hls').create();
    final master = File('${bundle.path}/index.m3u8');
    final track = File('${bundle.path}/video.m3u8');
    await master.writeAsString('#EXTM3U\nvideo.m3u8\n');
    await track.writeAsString('#EXTM3U\n#EXT-X-ENDLIST\n');
    final storage = _MemoryDownloadStorage()
      ..seed('a', [
        _task(
          'track',
          MediaDownloadTaskStatus.completed,
          localPath: track.path,
        ),
      ])
      ..seed('b', [
        _task(
          'master',
          MediaDownloadTaskStatus.completed,
          localPath: master.path,
        ),
      ]);
    final service = MediaDownloadService(
      backend: IoMediaDownloadBackend(directoryProvider: () async => root),
    );
    addTearDown(service.dispose);
    final controller = DownloadController(
      storage: storage,
      service: service,
      resolveLines: (_, _) => throw StateError('local files only'),
      publishSnapshot: (_) {},
    );
    addTearDown(controller.dispose);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.clearDownloads();
    expect(await master.exists(), isTrue);
    expect(await track.exists(), isTrue);
    await controller.loadForAccount(accountId: 'b', contextVersion: 2);
    expect(controller.snapshot.tasks.single.isPlayable, isTrue);
  });

  test(
    'cleanup accounts for whole HLS packages and all local owners',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      storage.seed('account-a', [
        _task(
          'active',
          MediaDownloadTaskStatus.completed,
          localPath: r'E:\media\show.hls\index.m3u8',
          totalBytes: 1024,
        ),
      ]);
      storage.seed('account-b', [
        _task(
          'other',
          MediaDownloadTaskStatus.paused,
          temporaryPath: 'other.hls.part',
          localPath: 'other.hls/index.m3u8',
        ).copyWith(
          legacyLocalPaths: [
            'legacy.mp4',
            'legacy.hls/audio/track.m3u8',
            'paused.hls.part/video/0.ts',
          ],
        ),
      ]);
      storage.values['offlineTasks'] = [
        _task(
          'guest',
          MediaDownloadTaskStatus.completed,
          localPath: 'guest.mp4',
        ).toJson(),
      ];
      backend.existingPaths.add(r'E:\media\show.hls\index.m3u8');
      for (final path in [
        r'E:\media\show.hls',
        'other.hls.part',
        'other.hls',
        'legacy.hls',
        'paused.hls.part',
        'legacy.mp4',
        'guest.mp4',
        'old.part',
        'unowned.mp4',
      ]) {
        backend.storageEntries.add(
          MediaDownloadStorageEntry(
            path: path,
            bytes: 1024,
            modifiedAt: DateTime.utc(2000),
          ),
        );
      }
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final report = await controller.storageSnapshot();
      expect(report.accountBytes, 1024);
      expect(report.byWorkBytes[_subject.identityKey], 1024);
      expect(report.orphanedPaths, ['old.part', 'unowned.mp4']);
      expect(report.expiredTemporaryPaths, ['old.part']);
      expect(backend.deletedPaths, isEmpty);
    },
  );

  test(
    'cleanup rechecks ownership and managed entries after confirmation',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      final selected = [
        'taken.mp4',
        'E:/media/legacy',
        'E:/media/guest',
        'E:/media/season.hls',
        'E:/media/season.hls.zeluna-replace',
        'E:/media/legacy2',
        'old.part',
      ];
      for (final path in [...selected, 'not-selected.mp4']) {
        backend.storageEntries.add(
          MediaDownloadStorageEntry(
            path: path,
            bytes: 20,
            modifiedAt: DateTime.utc(2000),
          ),
        );
      }
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final reviewed = (await controller.storageSnapshot()).orphanedPaths.take(
        selected.length,
      );
      storage.values['offlineTasks'] = [
        {'note': '已下载\r\nE:/media/guest/video.mp4\r\n'},
      ];
      storage.seed('account-b', [
        _task(
          'claimed',
          MediaDownloadTaskStatus.completed,
          localPath: 'taken.mp4',
        ).copyWith(
          legacyLocalPaths: [
            r'e:\MEDIA\legacy\episode.mp4',
            'E:/media/season.hls/subtitles/en/1.vtt',
          ],
        ),
      ]);
      expect((await controller.storageSnapshot()).orphanedPaths, [
        'E:/media/legacy2',
        'old.part',
        'not-selected.mp4',
      ]);
      await controller.deleteConfirmedStorageEntries([
        ...reviewed,
        'unknown.mp4',
      ]);
      expect(backend.deletedPaths, ['E:/media/legacy2', 'old.part']);
    },
  );

  test(
    'fresh controllers never reuse another account’s default output id',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      for (final account in ['account-a', 'account-b']) {
        final controller = makeController(storage, backend);
        await controller.loadForAccount(accountId: account, contextVersion: 1);
        await controller.queueOffline(_subject, _episode);
        await _waitUntil(
          () => backend.calls.length == (account == 'account-a' ? 1 : 2),
        );
        backend.calls.last.completeSuccess('$account.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        controller.dispose();
      }
      expect(
        backend.calls.first.request.taskId,
        isNot(backend.calls.last.request.taskId),
      );
    },
  );

  test(
    'removing and requeueing the same episode ignores the old run',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(_MemoryDownloadStorage(), backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.removeDownload(controller.snapshot.tasks.single.id);
      await controller.queueOffline(_subject, _episode);
      backend.calls.first.completeSuccess('retired.mp4');
      await _flushAsync();
      expect(backend.deletedPaths, contains('retired.mp4'));
      expect(backend.calls, hasLength(2));
      backend.calls.last.completeSuccess('replacement.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      expect(controller.snapshot.tasks.single.localPath, 'replacement.mp4');
    },
  );

  for (final mode in ['replacement', 'resume', 'cancel', 'missing', 'nested']) {
    test('shared file stays with the other account on $mode', () async {
      const target = r'E:\media\shared.hls\index.m3u8';
      const part = r'E:\media\shared.hls.part';
      final otherPath = mode == 'nested'
          ? 'e:/MEDIA/SHARED.hls/subtitles/en/1.vtt'
          : 'e:/MEDIA/SHARED.hls/index.m3u8';
      final storage = _MemoryDownloadStorage()
        ..seed('a', [
          _task(
            'local',
            mode == 'missing'
                ? MediaDownloadTaskStatus.missing
                : MediaDownloadTaskStatus.paused,
            temporaryPath: part,
            localPath: target,
          ).copyWith(lineId: mode == 'replacement' ? 'old' : _line.id),
        ])
        ..seed('b', [
          _task(
            'done',
            MediaDownloadTaskStatus.completed,
            localPath: otherPath,
          ),
          _task(
            'pending',
            MediaDownloadTaskStatus.paused,
            temporaryPath: mode == 'nested'
                ? 'e:/MEDIA/SHARED.hls.part/subtitles/en/1.vtt'
                : 'e:/MEDIA/SHARED.hls.part',
          ),
        ]);
      final backend = _ControlledDownloadBackend(existingPaths: {part, target});
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      if (mode == 'cancel') {
        await controller.cancelDownload('local');
      } else {
        await controller.resumeDownload('local');
        await _waitUntil(() => backend.calls.isNotEmpty);
        final call = backend.calls.single;
        call.completeSuccess('new.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        expect(call.request.temporaryPath, isNull);
        expect(call.request.targetPath, isNull);
      }
      expect(backend.deletedPaths, isEmpty);
      expect(backend.existingPaths, containsAll([part, target]));
      expect(storage.tasksFor('b').first['localPath'], otherPath);
    });
  }

  test('a late paused result cannot erase a shared final path', () async {
    final storage = _MemoryDownloadStorage()
      ..seed('b', [
        _task(
          'done',
          MediaDownloadTaskStatus.completed,
          localPath: 'shared.mp4',
        ),
      ]);
    final backend = _ControlledDownloadBackend();
    final controller = makeController(storage, backend);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.isNotEmpty);
    await controller.pauseDownload(controller.snapshot.tasks.single.id);
    backend.calls.single.completeSuccess('shared.mp4');
    await _flushAsync();
    expect(backend.deletedPaths, isEmpty);
    expect(backend.existingPaths, contains('shared.mp4'));
  });

  test(
    'removing a duplicate task preserves the other account’s HLS package',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      const manifest = r'E:\media\shared.hls\index.m3u8';
      backend.existingPaths.add(manifest);
      storage.seed('account-a', [
        _task('one', MediaDownloadTaskStatus.completed, localPath: manifest),
      ]);
      storage.seed('account-b', [
        _task(
          'two',
          MediaDownloadTaskStatus.completed,
          localPath: 'e:/media/SHARED.hls/index.m3u8',
        ),
      ]);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.removeDownload(controller.snapshot.tasks.single.id);
      expect(controller.snapshot.tasks, isEmpty);
      expect(backend.deletedPaths, isEmpty);
    },
  );

  test(
    'the same stable episode with a changed numeric id queues only once',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(_MemoryDownloadStorage(), backend);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.queueOffline(
        _subject,
        AnimeEpisode.fromJson({
          ..._episode.toJson(subjectKey: _subject.identityKey),
          'id': 999,
        }),
      );
      backend.calls.first.completeSuccess('only.mp4');
      await _flushAsync();
      expect(controller.snapshot.tasks, hasLength(1));
    },
  );

  test('cancel wins over a resume waiting for the paused transfer', () async {
    final storage = _MemoryDownloadStorage();
    final backend = _ControlledDownloadBackend();
    final controller = makeController(storage, backend);
    await controller.loadForAccount(accountId: 'a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.isNotEmpty);
    final id = controller.snapshot.tasks.single.id;
    await controller.pauseDownload(id);
    final resuming = controller.resumeDownload(id);
    await controller.cancelDownload(id);
    backend.calls.single.completeFailure();
    await resuming;
    await _flushAsync();
    await controller.settleWrites();
    expect(backend.calls, hasLength(1));
    expect(
      controller.snapshot.tasks.single.status,
      MediaDownloadTaskStatus.cancelled,
    );
    expect(storage.tasksFor('a').single['status'], 'cancelled');
  });

  test(
    'a deferred batch resume cannot override a newer cancellation',
    () async {
      final storage = _MemoryDownloadStorage()
        ..seed('a', [_task('previous', MediaDownloadTaskStatus.paused)]);
      final backend = _ControlledDownloadBackend();
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final previous = controller.snapshot.tasks.single.id;
      storage.blockNextWrite();
      final enqueue = controller.queueOfflineBatch(_subject, [
        _episode,
        _episode2,
      ]);
      await _waitUntil(() => storage.blockedWriteKey != null);
      final cancelling = controller.cancelDownload(previous);
      storage.releaseBlockedWrite();
      await cancelling;
      expect(await enqueue, 1);
      await _waitUntil(() => backend.calls.isNotEmpty);
      expect(backend.calls, hasLength(1));
      backend.calls.single.completeSuccess('new.mp4');
      await _flushAsync();
      expect(
        controller.snapshot.tasks.last.status,
        MediaDownloadTaskStatus.cancelled,
      );
    },
  );

  for (final scenario in [
    '503',
    'incomplete',
    'header only',
    'new revision',
    'new revision after incomplete',
  ]) {
    test(
      'an HLS playlist $scenario after restart retains verified segments only for the same revision',
      () async {
        final root = await Directory.systemTemp.createTemp('zeluna-hls-retry-');
        addTearDown(() => root.delete(recursive: true));
        var playlists = 0;
        var firstSegments = 0;
        final line = _lineFor(_episode, hls: true);
        final service = MediaDownloadService(
          backend: IoMediaDownloadBackend(
            directoryProvider: () async => root,
            availableBytesProvider: (_) async => 1000000000,
            clientFactory: () => MockClient((request) async {
              if (request.url.path.endsWith('.m3u8')) {
                playlists++;
                if (playlists == 2) {
                  if (scenario == '503') return http.Response('busy', 503);
                  return http.Response(
                    scenario == 'header only'
                        ? '#EXTM3U\n'
                        : '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n#EXTINF:4,\nb.ts\n',
                    200,
                    headers: {
                      if (scenario == 'incomplete') 'etag': '"playlist"',
                      if (scenario == 'new revision') 'etag': '"replacement"',
                    },
                  );
                }
                return http.Response(
                  '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4,\na.ts\n'
                  '#EXTINF:4,\nb.ts\n#EXT-X-ENDLIST\n',
                  200,
                  headers: {
                    'etag': playlists > 1 && scenario.startsWith('new revision')
                        ? '"replacement"'
                        : '"playlist"',
                  },
                );
              }
              if (request.url.path == '/a.ts') {
                firstSegments++;
              } else if (playlists == 1) {
                return http.Response('busy', 503);
              }
              return http.Response.bytes(
                List.filled(1024, 1),
                200,
                headers: {'content-type': 'video/mp2t', 'etag': '"segment"'},
              );
            }),
          ),
        );
        addTearDown(service.dispose);
        final partial = await service.download(
          taskId: 'original',
          url: line.url!,
          title: 'original',
          headers: const {},
          format: 'HLS',
        );
        expect(partial.completedUnits, 1);
        final storage = _MemoryDownloadStorage()
          ..seed('a', [
            _task(
              'partial',
              MediaDownloadTaskStatus.paused,
              downloadedBytes: partial.bytes,
              temporaryPath: partial.temporaryPath,
              localPath: partial.path,
            ).copyWith(
              lineId: line.id,
              format: 'HLS',
              requestIdentity: downloadRequestIdentity(line.url!, const {}),
              completedUnits: partial.completedUnits,
              totalUnits: partial.totalUnits,
              etag: partial.etag,
            ),
          ]);
        final controller = DownloadController(
          storage: storage,
          service: service,
          resolveLines: (_, _) async => [line],
          publishSnapshot: (_) {},
          retryAttemptsPerLine: scenario == '503' ? 2 : 1,
          retryBaseDelay: const Duration(milliseconds: 1),
        );
        addTearDown(controller.dispose);
        await controller.loadForAccount(accountId: 'a', contextVersion: 1);
        await controller.resumeDownload(controller.snapshot.tasks.single.id);
        if (scenario != '503') {
          await _waitUntil(() => !controller.snapshot.tasks.single.isActive);
          final checkpoint = controller.snapshot.tasks.single;
          expect(checkpoint.isPlayable, isFalse);
          if (scenario != 'new revision') {
            expect(await Directory(partial.temporaryPath!).exists(), isTrue);
            expect(checkpoint.completedUnits, 1);
            expect(checkpoint.etag, partial.etag);
            expect(checkpoint.downloadedBytes, partial.bytes);
          }
          await controller.resumeDownload(checkpoint.id);
        }
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
        await controller.settleWrites();
        expect(playlists, 3);
        expect(firstSegments, scenario.startsWith('new revision') ? 2 : 1);
      },
    );
  }

  test(
    'a paused slot waiter can resume before the current transfer ends',
    () async {
      final backend = _ControlledDownloadBackend();
      final controller = makeController(
        _MemoryDownloadStorage(),
        backend,
        slots: 1,
      );
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      await controller.queueOffline(_subject, _episode2);
      final waiting = controller.snapshot.tasks.first.id;
      await controller.pauseDownload(waiting);
      var resumed = false;
      final resume = controller
          .resumeDownload(waiting)
          .then((_) => resumed = true);
      await _flushAsync();
      expect(resumed, isTrue);
      expect(backend.calls, hasLength(1));
      backend.calls.first.completeSuccess('one.mp4');
      await resume;
      await _waitUntil(() => backend.calls.length == 2);
      backend.calls.last.completeSuccess('two.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every((task) => task.isPlayable),
      );
    },
  );

  test(
    'late old-account result cannot control, publish, or persist over the same task in a new account',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final published = <DownloadSnapshot>[];
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: published.add,
        progressPersistInterval: Duration.zero,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final oldCall = backend.calls.single;

      await controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 2);
      final newCall = backend.calls.last;

      expect(oldCall.request.taskId, isNot(newCall.request.taskId));
      controller.cancelOwnedDownload('account-a', taskId);
      expect(oldCall.control.reason, MediaDownloadStopReason.cancel);
      expect(newCall.control.reason, isNull);

      oldCall.completeSuccess('old-account-final.mp4');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await _waitUntil(
        () => backend.deletedPaths.contains('old-account-final.mp4'),
      );
      expect(controller.accountId, 'account-b');
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.downloading,
      );

      newCall.completeSuccess('new-account-final.mp4');
      await _waitUntil(
        () =>
            controller.snapshot.tasks.single.status ==
            MediaDownloadTaskStatus.completed,
      );
      expect(
        controller.snapshot.tasks.single.localPath,
        'new-account-final.mp4',
      );

      final accountA = storage.tasksFor('account-a');
      final accountB = storage.tasksFor('account-b');
      expect(accountA.single['status'], isNot('completed'));
      expect(accountB.single['localPath'], 'new-account-final.mp4');
      expect(
        published.where(
          (snapshot) => snapshot.tasks.any(
            (task) => task.localPath == 'old-account-final.mp4',
          ),
        ),
        isEmpty,
      );
    },
  );

  test(
    'removing while resolving stays removed after the resolver returns',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final resolver = Completer<List<PlaybackLine>>();
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) => resolver.future,
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        if (!resolver.isCompleted) resolver.complete(const []);
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      final taskId = controller.snapshot.tasks.single.id;
      await controller.removeDownload(taskId);
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), isEmpty);

      resolver.complete(const [_line]);
      await _flushAsync();
      expect(controller.snapshot.tasks, isEmpty);
      expect(storage.tasksFor('account-a'), isEmpty);
      expect(backend.calls, isEmpty);
    },
  );

  test(
    'late completion after pause remains paused and removes orphan output',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final call = backend.calls.single;

      await controller.pauseDownload(taskId);
      expect(call.control.reason, MediaDownloadStopReason.pause);
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );

      call.completeSuccess('late-paused-final.mp4');
      await _waitUntil(
        () => backend.deletedPaths.contains('late-paused-final.mp4'),
      );
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.paused,
      );
      expect(controller.snapshot.tasks.single.localPath, isNull);
    },
  );

  test(
    'late completion after cancel remains cancelled and is cleaned up',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      final taskId = controller.snapshot.tasks.single.id;
      final call = backend.calls.single;

      await controller.cancelDownload(taskId);
      expect(call.control.reason, MediaDownloadStopReason.cancel);
      call.completeSuccess('late-cancelled-final.mp4');
      await _waitUntil(
        () => backend.deletedPaths.contains('late-cancelled-final.mp4'),
      );
      expect(
        controller.snapshot.tasks.single.status,
        MediaDownloadTaskStatus.cancelled,
      );
      expect(controller.snapshot.tasks.single.localPath, isNull);
    },
  );

  test(
    'an in-flight progress write remains bound to its original account',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
        progressPersistInterval: Duration.zero,
      );
      addTearDown(() {
        storage.releaseBlockedWrite();
        for (final call in backend.calls) {
          if (!call.result.isCompleted) {
            call.result.complete(
              const MediaDownloadResult(
                outcome: MediaDownloadOutcome.cancelled,
                message: 'test teardown',
              ),
            );
          }
        }
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      storage.blockNextWrite();
      backend.calls.single.onProgress(
        const MediaDownloadProgress(
          downloadedBytes: 256,
          totalBytes: 1024,
          temporaryPath: 'account-a.part',
          targetPath: '',
        ),
      );
      await _waitUntil(() => storage.blockedWriteKey != null);
      expect(storage.blockedWriteKey, 'account.account-a.offlineTasks');

      final switchFuture = controller.loadForAccount(
        accountId: 'account-b',
        contextVersion: 2,
      );
      await _flushAsync();
      storage.releaseBlockedWrite();
      await switchFuture;

      expect(storage.tasksFor('account-a').single['downloadedBytes'], 256);
      expect(storage.tasksFor('account-b'), isEmpty);
      expect(controller.accountId, 'account-b');
      expect(controller.snapshot.tasks, isEmpty);
      backend.calls.single.completeFailure();
      await _flushAsync();
      expect(backend.deletedPaths, isNot(contains('account-a.part')));
    },
  );

  test(
    'startup recovery normalizes interrupted and missing-file tasks in the account scope',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend(existingPaths: {'partial-ok'});
      final service = MediaDownloadService(backend: backend);
      final now = DateTime.utc(2026, 8, 2, 12);
      storage.seed('account-a', [
        _task('active', MediaDownloadTaskStatus.downloading),
        _task(
          'missing-complete',
          MediaDownloadTaskStatus.completed,
          localPath: 'missing-final.mp4',
        ),
        _task(
          'partial',
          MediaDownloadTaskStatus.paused,
          temporaryPath: 'partial-ok',
          downloadedBytes: 128,
          totalBytes: 1024,
        ),
      ]);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
        now: () => now,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      final snapshot = await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 7,
      );
      final byId = {for (final task in snapshot.tasks) task.id: task};
      expect(byId['active']!.status, MediaDownloadTaskStatus.paused);
      expect(byId['active']!.message, contains('上次下载已中断'));
      expect(byId['missing-complete']!.status, MediaDownloadTaskStatus.missing);
      expect(byId['missing-complete']!.localPath, 'missing-final.mp4');
      expect(byId['partial']!.status, MediaDownloadTaskStatus.paused);
      expect(byId['partial']!.temporaryPath, 'partial-ok');
      expect(byId['partial']!.downloadedBytes, 128);
      expect(storage.writeKeys, everyElement('account.account-a.offlineTasks'));
    },
  );

  group('deferred restore', () {
    MediaDownloadTask complete(String path) => _task(
      path,
      MediaDownloadTaskStatus.completed,
      localPath: path,
      downloadedBytes: 123,
      totalBytes: 123,
    );

    Future<DownloadSnapshot> restore(DownloadController controller) =>
        controller.loadForAccount(
          accountId: 'account-a',
          contextVersion: 1,
          deferVerification: true,
        );

    test(
      'reads no files before publication and never requeues pending media',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [
            complete('ready'),
            _task(
              'partial',
              MediaDownloadTaskStatus.downloading,
              temporaryPath: 'episode.part',
              downloadedBytes: 30,
              totalBytes: 123,
            ),
          ]);
        final backend = _ControlledDownloadBackend(existingPaths: {'ready'});
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        final pending = snapshot.tasks.first;
        expect(pending.statusLabel, '待校验');
        expect(pending.isPlayable, isFalse);
        expect(pending.localPlaybackLine, isNull);
        expect(pending.isActive, isFalse);
        expect(snapshot.tasks.last.status, MediaDownloadTaskStatus.paused);
        expect(storage.tasksFor('account-a').first, complete('ready').toJson());
        expect(
          await controller.queueOffline(_subject, _episode),
          contains('校验'),
        );
        await controller.resumeDownload('ready');
        expect(backend.verified, isEmpty);
        expect(backend.existsChecks, isEmpty);
        expect(backend.calls, isEmpty);
        expect(backend.deletedPaths, isEmpty);
        await controller.verifyRestoredDownloads();
        expect(backend.verified, ['ready']);
        expect(backend.existsChecks, ['episode.part']);
        expect(controller.snapshot.tasks.first.localPlaybackLine, isNotNull);
        expect(controller.snapshot.tasks.last.downloadedBytes, 0);
        expect(controller.snapshot.tasks.last.message, contains('临时文件已不存在'));
      },
    );

    for (final cancel in [false, true]) {
      test(
        'partial resume waits for its own check and honors cancellation=$cancel',
        () async {
          final storage = _MemoryDownloadStorage()
            ..seed('account-a', [
              _task(
                'part',
                MediaDownloadTaskStatus.paused,
                temporaryPath: 'saved.part',
                downloadedBytes: 11,
                totalBytes: 77,
              ).copyWith(etag: '"v1"'),
            ]);
          final exists = Completer<bool>();
          final backend = _ControlledDownloadBackend()
            ..exists = (_) => exists.future;
          final controller = makeController(storage, backend);
          await restore(controller);
          final sweep = controller.verifyRestoredDownloads();
          final userIntent = controller.resumeDownload('part');
          await _waitUntil(() => backend.existsChecks.isNotEmpty);
          expect(backend.calls, isEmpty);
          if (cancel) await controller.cancelDownload('part');
          exists.complete(true);
          await Future.wait([sweep, userIntent]);
          expect(backend.existsChecks, ['saved.part']);
          if (cancel) {
            expect(
              controller.snapshot.tasks.single.status,
              MediaDownloadTaskStatus.cancelled,
            );
            expect(backend.calls, isEmpty);
          } else {
            await _waitUntil(() => backend.calls.isNotEmpty);
            expect(backend.calls.single.request.temporaryPath, 'saved.part');
            expect(backend.calls.single.request.etag, '"v1"');
            expect(backend.deletedPaths, isEmpty);
            backend.calls.single.completeSuccess('episode.mp4');
            await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
          }
        },
      );
    }

    test(
      'foreground playback skips the queue and shares in-flight checks',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [
            complete('one'),
            complete('two'),
            complete('three'),
          ]);
        final gate = Completer<MediaDownloadVerification>();
        const valid = MediaDownloadVerification(
          status: MediaDownloadFileStatus.valid,
        );
        final backend = _ControlledDownloadBackend()
          ..verify = (path) =>
              path == 'one' ? gate.future : Future.value(valid);
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        expect(await controller.queueOfflineBatch(_subject, [_episode]), 0);
        final first = controller.verifyRestoredDownloads();
        final another = controller.verifyRestoredDownloads();
        await _waitUntil(() => backend.verified.isNotEmpty);
        expect(backend.verified, ['one']);
        final clicks = await Future.wait([
          controller.verifyForPlayback(snapshot.tasks.last),
          controller.verifyForPlayback(snapshot.tasks.last),
        ]).timeout(const Duration(seconds: 2));
        expect(clicks.first, same(clicks.last));
        expect(clicks.first?.localPlaybackLine, isNotNull);
        expect(backend.verified, ['one', 'three']);
        final playing = controller.verifyForPlayback(snapshot.tasks.first);
        gate.complete(valid);
        expect((await playing)?.isPlayable, isTrue);
        await Future.wait([first, another]);
        expect(backend.verified, ['one', 'three', 'two']);
        expect(storage.writeKeys, isEmpty);
        expect(backend.calls, isEmpty);
      },
    );

    test(
      'a click just before repaint reuses the exact result but never a new generation',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('one')]);
        final backend = _ControlledDownloadBackend(existingPaths: {'one'});
        final controller = makeController(storage, backend);
        final oldTile = (await restore(controller)).tasks.single;
        await controller.verifyRestoredDownloads();
        expect(
          await controller.verifyForPlayback(oldTile),
          same(controller.snapshot.tasks.single),
        );
        expect(backend.verified, ['one']);
        await restore(controller);
        await controller.verifyRestoredDownloads();
        expect(await controller.verifyForPlayback(oldTile), isNull);
        expect(backend.verified, ['one', 'one']);
      },
    );

    test(
      'a failed status write cannot expose missing files or trigger automatic downloads',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('gone')]);
        final backend = _ControlledDownloadBackend();
        final controller = makeController(storage, backend);
        await restore(controller);
        storage.failNextWrite = true;
        await controller.verifyRestoredDownloads();
        expect(
          controller.snapshot.tasks.single.status,
          MediaDownloadTaskStatus.missing,
        );
        expect(storage.tasksFor('account-a').single['status'], 'completed');
        expect((await restore(controller)).tasks.single.isPlayable, isFalse);
        await controller.verifyRestoredDownloads();
        expect(storage.tasksFor('account-a').single['status'], 'missing');
        expect(backend.calls, isEmpty);
      },
    );

    test('batches status updates and persists only durable changes', () async {
      final storage = _MemoryDownloadStorage()
        ..seed('account-a', [
          complete('missing'),
          complete('corrupt'),
          for (var n = 0; n < 100; n++) complete('healthy-$n'),
        ]);
      final backend = _ControlledDownloadBackend()
        ..verify = (path) async => MediaDownloadVerification(
          status: switch (path) {
            'missing' => MediaDownloadFileStatus.missing,
            'corrupt' => MediaDownloadFileStatus.corrupt,
            _ => MediaDownloadFileStatus.valid,
          },
        );
      final updates = <DownloadSnapshot>[];
      final controller = makeController(storage, backend, publish: updates.add);
      await restore(controller);
      expect(updates, isEmpty);
      await controller.verifyRestoredDownloads();
      expect(updates.length, inInclusiveRange(1, 10));
      expect(storage.writeKeys, ['account.account-a.offlineTasks']);
      final tasks = controller.snapshot.tasks;
      expect(tasks.first.status, MediaDownloadTaskStatus.missing);
      expect(tasks[1].status, MediaDownloadTaskStatus.corrupt);
      expect(tasks.first.downloadedBytes, 0);
      expect(tasks[1].totalBytes, 0);
      expect(tasks.where((task) => task.isPlayable), hasLength(100));
      final restarted = await restore(controller);
      expect(restarted.tasks.first.status, MediaDownloadTaskStatus.missing);
      expect(restarted.tasks[1].status, MediaDownloadTaskStatus.corrupt);
      expect(restarted.tasks.last.statusLabel, '待校验');
    });

    for (final action in ['remove', 'reload', 'switch', 'dispose']) {
      test(
        'ignores delayed results after $action even with reused ids',
        () async {
          final storage = _MemoryDownloadStorage()
            ..seed('account-a', [complete('same')])
            ..seed('account-b', [complete('same')]);
          final gate = Completer<MediaDownloadVerification>();
          final backend = _ControlledDownloadBackend()
            ..verify = (_) => gate.future;
          final updates = <DownloadSnapshot>[];
          final controller = makeController(
            storage,
            backend,
            publish: updates.add,
          );
          final pending = (await restore(controller)).tasks.single;
          final sweep = controller.verifyRestoredDownloads();
          final click = controller.verifyForPlayback(pending);
          await _waitUntil(() => backend.verified.isNotEmpty);
          switch (action) {
            case 'remove':
              await controller.removeDownload(pending.id);
            case 'reload':
              await restore(controller);
            case 'switch':
              await controller.loadForAccount(
                accountId: 'account-b',
                contextVersion: 2,
                deferVerification: true,
              );
            case 'dispose':
              controller.dispose();
          }
          final current = controller.snapshot;
          final writes = storage.writeKeys.length;
          final publications = updates.length;
          gate.complete(
            const MediaDownloadVerification(
              status: MediaDownloadFileStatus.corrupt,
            ),
          );
          await sweep;
          expect(await click, isNull);
          expect(controller.snapshot, same(current));
          expect(storage.writeKeys, hasLength(writes));
          expect(updates, hasLength(publications));
          expect(backend.verified, ['same']);
        },
      );
    }

    test(
      'transient I/O failures preserve files, allow retry and do not stop later checks',
      () async {
        final storage = _MemoryDownloadStorage()
          ..seed('account-a', [complete('busy'), complete('ok')]);
        const valid = MediaDownloadVerification(
          status: MediaDownloadFileStatus.valid,
        );
        final backend = _ControlledDownloadBackend()
          ..verify = (path) async {
            if (path == 'busy') throw const FileSystemException('busy');
            return valid;
          };
        final controller = makeController(storage, backend);
        final snapshot = await restore(controller);
        await controller.verifyRestoredDownloads();
        expect(controller.snapshot.tasks.first.isPlayable, isFalse);
        expect(controller.snapshot.tasks.last.isPlayable, isTrue);
        backend.verify = (_) async => valid;
        expect(
          (await controller.verifyForPlayback(
            snapshot.tasks.first,
          ))?.isPlayable,
          isTrue,
        );
        expect(backend.verified, ['busy', 'ok', 'busy']);
        expect(storage.writeKeys, isEmpty);
        expect(backend.deletedPaths, isEmpty);
      },
    );
  });

  test(
    'limits concurrent downloads and releases the slot after verification',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, episode) async => [_lineFor(episode)],
        publishSnapshot: (_) {},
        maxConcurrentDownloads: 1,
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await controller.queueOffline(_subject, _episode2);
      await _waitUntil(() => backend.calls.length == 1);
      backend.calls.first.completeSuccess('first.mp4');
      await _waitUntil(() => backend.calls.length == 2);
      expect(backend.calls[1].request.url, _line.url);
      backend.calls[1].completeSuccess('second.mp4');
      await _waitUntil(
        () => controller.snapshot.tasks.every(
          (task) => task.status == MediaDownloadTaskStatus.completed,
        ),
      );
    },
  );

  for (final change in ['none', 'origin', 'query', 'header', 'order']) {
    test('restored checkpoint binds the original request ($change)', () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend(existingPaths: {'x.part'});
      final service = MediaDownloadService(backend: backend);
      addTearDown(service.dispose);
      const url = 'https://one.example/video.mp4?variant=first';
      const headers = {'Accept-Language': 'en', 'X-Session': 'sample'};
      var line = _lineFor(_episode, url: url, headers: headers);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => [line],
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      backend.calls.single.result.complete(
        const MediaDownloadResult(
          outcome: MediaDownloadOutcome.paused,
          message: 'paused',
          bytes: 16,
          totalBytes: 64,
          etag: '"same-at-both-origins"',
          temporaryPath: 'x.part',
        ),
      );
      await _waitUntil(
        () =>
            controller.snapshot.tasks.single.status ==
            MediaDownloadTaskStatus.paused,
      );
      await controller.settleWrites();
      final row = storage.tasksFor('a').single;
      expect(row.toString(), isNot(contains('one.example')));
      expect(row.toString(), isNot(contains('sample')));
      line = _lineFor(
        _episode,
        url: switch (change) {
          'origin' => url.replaceFirst('one.example', 'two.example'),
          'query' => url.replaceFirst('first', 'second'),
          _ => url,
        },
        headers: switch (change) {
          'order' => {'X-Session': 'sample', 'Accept-Language': 'en'},
          'header' => {...headers, 'X-Session': 'different'},
          _ => headers,
        },
      );
      final restored = await controller.loadForAccount(
        accountId: 'a',
        contextVersion: 2,
      );
      await controller.resumeDownload(restored.tasks.single.id);
      await _waitUntil(() => backend.calls.length == 2);
      final retry = backend.calls.last.request;
      if (change == 'none' || change == 'order') {
        expect(retry.temporaryPath, 'x.part');
        expect(retry.etag, '"same-at-both-origins"');
        expect(retry.unboundCheckpoint, isFalse);
        expect(backend.deletedPaths, isEmpty);
      } else {
        expect(retry.temporaryPath, isNull);
        expect(retry.etag, isNull);
        expect(backend.deletedPaths, contains('x.part'));
      }
      expect(row['requestIdentity'], matches(RegExp(r'^[a-f0-9]{64}$')));
      backend.calls.last.completeSuccess('ready.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    });
  }

  for (final legacy in ['unknown', 'exact', 'wrong', 'malformed']) {
    test('legacy checkpoint needs proof before resuming ($legacy)', () async {
      final row = _task(
        'x',
        MediaDownloadTaskStatus.paused,
        temporaryPath: 'legacy.part',
        downloadedBytes: 12,
        totalBytes: 64,
      ).copyWith(lineId: _line.id, etag: '"v1"').toJson();
      if (legacy != 'unknown') {
        row['version'] = 2;
        row['url'] = legacy == 'wrong'
            ? 'https://different.example/video.mp4'
            : _line.url;
        if (legacy == 'malformed') row['headers'] = {'broken': 4};
      }
      final storage = _MemoryDownloadStorage()
        ..values[AccountController.libraryKeyFor('a', 'offlineTasks')] = [row];
      final backend = _ControlledDownloadBackend(
        existingPaths: {'legacy.part'},
      );
      final controller = makeController(storage, backend);
      await controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.resumeDownload('x');
      await _waitUntil(() => backend.calls.isNotEmpty);
      final attempt = backend.calls.single;
      final request = attempt.request;
      if (legacy == 'exact' || legacy == 'wrong') {
        expect(request.unboundCheckpoint, isFalse);
        expect(request.temporaryPath, legacy == 'wrong' ? null : 'legacy.part');
        expect(request.etag, legacy == 'wrong' ? null : '"v1"');
        expect(storage.tasksFor('a').single['url'], isNull);
        if (legacy == 'exact') {
          expect(storage.tasksFor('a').single['requestIdentity'], isNotNull);
        }
        attempt.completeSuccess('done.mp4');
      } else {
        expect(request.unboundCheckpoint, isTrue);
        expect(request.temporaryPath, 'legacy.part');
        expect(backend.deletedPaths, isEmpty);
        attempt.onProgress(
          const MediaDownloadProgress(
            downloadedBytes: 12,
            totalBytes: 64,
            temporaryPath: 'legacy.part',
            targetPath: 'x.mp4',
            etag: '"v2"',
          ),
        );
        expect(controller.snapshot.tasks.single.etag, '"v1"');
        attempt.result.complete(
          const MediaDownloadResult(
            outcome: MediaDownloadOutcome.failed,
            message: 'network',
          ),
        );
        await _waitUntil(() => backend.calls.length == 2);
        final retry = backend.calls.last;
        expect(retry.request.temporaryPath, 'legacy.part');
        expect(retry.request.unboundCheckpoint, isTrue);
        expect(backend.deletedPaths, isEmpty);
        retry.onProgress(
          const MediaDownloadProgress(
            downloadedBytes: 20,
            totalBytes: 64,
            temporaryPath: 'fresh.part',
            targetPath: 'x.mp4',
            etag: '"v2"',
          ),
        );
        final fresh = controller.snapshot.tasks.single;
        expect(fresh.toJson()['requestIdentity'], isNotNull);
        expect(fresh.temporaryPath, 'fresh.part');
        expect(fresh.etag, '"v2"');
        retry.completeSuccess('ready.mp4');
      }
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    });
  }

  for (final segmented in [false, true]) {
    test(
      'same-line retry preserves a verifiable checkpoint HLS=$segmented',
      () async {
        final backend = _ControlledDownloadBackend();
        final service = MediaDownloadService(backend: backend);
        final controller = DownloadController(
          storage: _MemoryDownloadStorage(),
          service: service,
          resolveLines: (_, episode) async => [
            _lineFor(episode, hls: segmented),
          ],
          publishSnapshot: (_) {},
          retryBaseDelay: const Duration(milliseconds: 1),
        );
        addTearDown(service.dispose);
        addTearDown(controller.dispose);
        await controller.loadForAccount(
          accountId: 'account-a',
          contextVersion: 1,
        );
        await controller.queueOffline(_subject, _episode);
        await _waitUntil(() => backend.calls.length == 1);
        final etag = segmented ? null : '"verified"';
        backend.calls.single.result.complete(
          MediaDownloadResult(
            outcome: MediaDownloadOutcome.failed,
            message: 'interrupted',
            bytes: 20,
            totalBytes: 100,
            temporaryPath: 'verified.part',
            etag: etag,
            completedUnits: segmented ? 1 : 0,
            totalUnits: segmented ? 5 : 0,
          ),
        );
        await _waitUntil(() => backend.calls.length == 2);
        final retry = backend.calls.last;
        expect(retry.request.temporaryPath, 'verified.part');
        expect(retry.request.etag, etag);
        expect(backend.deletedPaths, isEmpty);
        retry.completeSuccess('retried.mp4');
        await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
      },
    );
  }

  test('TV keeps legal fallbacks below clean lines and honors ad reports', () {
    final ranker = LocalRouteRanker.instance;
    addTearDown(ranker.resetForTesting);
    final tv = _subject.copyWith(source: 'tmdb:series:1');
    final hls = _lineFor(_episode, hls: true);
    final fallback = _lineFor(_episode, captionAdRisk: true);
    List<PlaybackLine> candidates(List<PlaybackLine> lines) =>
        automaticDownloadCandidates(
          lines,
          subject: tv,
          episode: _episode,
          now: DateTime.utc(2026),
        );
    expect(candidates([fallback, hls]), [hls, fallback]);
    expect(candidates([hls, _line]), [_line, hls]);
    ranker.markLineAsAd(fallback);
    expect(candidates([fallback]), isEmpty);
  });

  test('a new user ad report revokes automatic retries', () async {
    addTearDown(LocalRouteRanker.instance.resetForTesting);
    final backend = _ControlledDownloadBackend();
    final controller = makeController(_MemoryDownloadStorage(), backend);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    LocalRouteRanker.instance.markLineAsAd(_line);
    backend.calls.single.completeFailure();
    await _waitUntil(
      () =>
          controller.snapshot.tasks.single.status ==
          MediaDownloadTaskStatus.failed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(backend.calls, hasLength(1));
  });

  test(
    'a request header change cannot attach old bytes to a new representation',
    () async {
      final headers = {'Accept-Language': 'en'};
      final backend = _ControlledDownloadBackend();
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: _MemoryDownloadStorage(),
        service: service,
        resolveLines: (_, episode) async => [
          _lineFor(episode, headers: headers),
        ],
        publishSnapshot: (_) {},
        retryBaseDelay: const Duration(milliseconds: 1),
      );
      addTearDown(service.dispose);
      addTearDown(controller.dispose);
      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      await controller.queueOffline(_subject, _episode);
      await _waitUntil(() => backend.calls.length == 1);
      headers['Accept-Language'] = 'zh';
      backend.calls.single.result.complete(
        const MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: 'interrupted',
          bytes: 20,
          totalBytes: 100,
          temporaryPath: 'en.part',
          etag: '"revision1"',
        ),
      );
      await _waitUntil(() => backend.calls.length == 2);
      expect(backend.calls.first.request.headers['Accept-Language'], 'en');
      final retry = backend.calls.last;
      expect(retry.request.headers['Accept-Language'], 'zh');
      expect(retry.request.temporaryPath, isNull);
      expect(retry.request.etag, isNull);
      expect(backend.deletedPaths, contains('en.part'));
      retry.completeSuccess('zh.mp4');
      await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
    },
  );

  test('retry cannot restore discarded paths and validators', () async {
    final backend = _ControlledDownloadBackend();
    final controller = makeController(_MemoryDownloadStorage(), backend);
    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    backend.calls.single.onProgress(
      const MediaDownloadProgress(
        downloadedBytes: 20,
        totalBytes: 100,
        temporaryPath: 'old.part',
        targetPath: 'old.mp4',
        etag: 'old',
      ),
    );
    backend.calls.single.result.complete(
      const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: 'retry',
        bytes: 20,
        totalBytes: 100,
        temporaryPath: 'old.part',
        etag: 'old',
      ),
    );
    await _waitUntil(() => backend.calls.length == 2);
    final retry = backend.calls.last;
    expect(backend.deletedPaths, contains('old.part'));
    expect(retry.request.temporaryPath, isNull);
    expect(retry.request.targetPath, isNull);
    expect(retry.request.etag, isNull);
    expect(controller.snapshot.tasks.single.downloadedBytes, 0);
    retry.completeSuccess('fresh.mp4');
    await _waitUntil(() => controller.snapshot.tasks.single.isPlayable);
  });

  test('retries a failed line with bounded exponential backoff', () async {
    final storage = _MemoryDownloadStorage();
    final backend = _ControlledDownloadBackend();
    final service = MediaDownloadService(backend: backend);
    final controller = DownloadController(
      storage: storage,
      service: service,
      resolveLines: (_, _) async => const [_line],
      publishSnapshot: (_) {},
      retryBaseDelay: const Duration(milliseconds: 1),
    );
    addTearDown(() {
      controller.dispose();
      service.dispose();
    });

    await controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.queueOffline(_subject, _episode);
    await _waitUntil(() => backend.calls.length == 1);
    backend.calls.first.completeFailure();
    await _waitUntil(() => backend.calls.length == 2);
    backend.calls[1].completeSuccess('retried.mp4');
    await _waitUntil(
      () =>
          controller.snapshot.tasks.single.status ==
          MediaDownloadTaskStatus.completed,
    );
  });

  test(
    'reports account/work usage and leaves orphan deletion explicit',
    () async {
      final storage = _MemoryDownloadStorage();
      final backend = _ControlledDownloadBackend(existingPaths: {'owned.mp4'});
      backend.storageEntries.addAll([
        MediaDownloadStorageEntry(
          path: 'owned.mp4',
          bytes: 4,
          modifiedAt: DateTime.utc(2000, 1, 1),
        ),
        MediaDownloadStorageEntry(
          path: 'orphan.part',
          bytes: 3,
          modifiedAt: DateTime.utc(2000, 1, 1),
        ),
      ]);
      storage.seed('account-a', [
        _task(
          'owned',
          MediaDownloadTaskStatus.completed,
          localPath: 'owned.mp4',
          downloadedBytes: 4,
          totalBytes: 4,
        ),
      ]);
      final service = MediaDownloadService(backend: backend);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) async => const [_line],
        publishSnapshot: (_) {},
      );
      addTearDown(() {
        controller.dispose();
        service.dispose();
      });

      await controller.loadForAccount(
        accountId: 'account-a',
        contextVersion: 1,
      );
      final report = await controller.storageSnapshot();
      expect(report.totalBytes, 7);
      expect(report.accountBytes, 4);
      expect(report.byWorkBytes[_subject.identityKey], 4);
      expect(report.orphanedPaths, ['orphan.part']);
      expect(report.failedPaths, isEmpty);
      expect(report.expiredTemporaryPaths, ['orphan.part']);
      expect(backend.deletedPaths, isEmpty);
    },
  );
}

/// This measures the download domain with the Hive box open. The fixtures
/// exercise the real filesystem verifier, not decoding or network playback.
Future<void> _benchmarkRestore() async {
  const episodes = 100;
  const segments = 300;
  final directory = await Directory.systemTemp.createTemp('zeluna-restore-');
  Hive.init(directory.path);
  addTearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });
  final rows = <Map<String, dynamic>>[];
  final playlist = [
    '#EXTM3U',
    for (var i = 0; i < segments; i++) '#EXTINF:5,\n$i.ts',
    '#EXT-X-ENDLIST',
  ].join('\n');
  final segment = List<int>.filled(188, 0)..first = 0x47;
  for (var n = 0; n < episodes; n++) {
    final package = Directory('${directory.path}/$n.hls')..createSync();
    final manifest = File('${package.path}/index.m3u8')
      ..writeAsStringSync(playlist);
    for (var i = 0; i < segments; i++) {
      File('${package.path}/$i.ts').writeAsBytesSync(segment);
    }
    final size = manifest.lengthSync() + segments * segment.length;
    final task =
        _task(
          'episode-$n',
          MediaDownloadTaskStatus.completed,
          localPath: manifest.path,
          downloadedBytes: size,
          totalBytes: size,
        ).copyWith(
          episode: AnimeEpisode(
            id: n + 1,
            subjectId: _subject.id,
            number: n + 1,
            title: '',
            airdate: null,
            duration: '',
            description: '',
          ),
        );
    rows.add(task.toJson());
  }
  final seed = await Hive.openBox<dynamic>('restore');
  await seed.put('offlineTasks', rows);
  await seed.close();
  final box = await Hive.openBox<dynamic>('restore');
  final service = MediaDownloadService(
    backend: IoMediaDownloadBackend(directoryProvider: () async => directory),
  );
  addTearDown(service.dispose);
  const modes = ['eager', 'on-demand', 'background+priority'];
  final starts = {for (final mode in modes) mode: <int>[]};
  final clicks = {for (final mode in modes) mode: <int>[]};
  final total = {for (final mode in modes) mode: <int>[]};
  final publishes = {for (final mode in modes) mode: <int>[]};
  for (var round = 0; round <= 5; round++) {
    for (var i = 0; i < modes.length; i++) {
      final mode = modes[(round + i) % modes.length];
      var publications = 0;
      final controller = DownloadController(
        storage: HiveStore(box),
        service: service,
        resolveLines: (_, _) => throw StateError('Unexpected download'),
        publishSnapshot: (_) => publications++,
      );
      try {
        final watch = Stopwatch()..start();
        final snapshot = await controller.loadForAccount(
          accountId: null,
          contextVersion: 1,
          deferVerification: mode != 'eager',
        );
        final start = watch.elapsedMicroseconds;
        final scan = mode == 'background+priority'
            ? controller.verifyRestoredDownloads()
            : null;
        final target = await controller.verifyForPlayback(snapshot.tasks.last);
        final click = watch.elapsedMicroseconds;
        await scan;
        watch.stop();
        expect(target?.isPlayable, isTrue);
        expect(
          controller.snapshot.tasks.where((task) => task.isPlayable),
          hasLength(mode == 'on-demand' ? 1 : episodes),
        );
        if (round == 0) continue;
        starts[mode]!.add(start);
        clicks[mode]!.add(click);
        total[mode]!.add(watch.elapsedMicroseconds);
        publishes[mode]!.add(publications);
      } finally {
        controller.dispose();
      }
    }
  }
  for (final mode in modes) {
    // ignore: avoid_print
    print(
      'download restore Hive ${episodes}x$segments mode=$mode '
      'startUs=${starts[mode]!..sort()} lastEpisodeReadyUs=${clicks[mode]!..sort()} '
      'doneUs=${total[mode]!..sort()} publishes=${publishes[mode]!..sort()}',
    );
  }
}

final class _MemoryDownloadStorage implements EnumerableStore {
  final Map<String, Object?> values = {};
  @override
  Iterable<String> get keys => values.keys;
  final List<String> writeKeys = [];
  bool failNextWrite = false;
  bool failBlockedWrite = false;
  bool writeUnavailable = false;
  Completer<void>? _nextWriteGate;
  Completer<void>? _blockedWriteGate;
  String? blockedWriteKey;

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    writeKeys.add(key);
    if (writeUnavailable || failNextWrite) {
      failNextWrite = false;
      throw const FileSystemException('storage busy');
    }
    final gate = _nextWriteGate;
    if (gate != null) {
      _nextWriteGate = null;
      _blockedWriteGate = gate;
      blockedWriteKey = key;
      await gate.future;
      _blockedWriteGate = null;
      blockedWriteKey = null;
      if (failBlockedWrite) {
        throw const FileSystemException('write interrupted');
      }
    }
    values[key] = value;
  }

  void blockNextWrite() {
    _nextWriteGate = Completer<void>();
  }

  void releaseBlockedWrite() {
    final gate = _blockedWriteGate ?? _nextWriteGate;
    if (gate != null && !gate.isCompleted) gate.complete();
    _nextWriteGate = null;
  }

  void seed(String accountId, List<MediaDownloadTask> tasks) {
    values[AccountController.libraryKeyFor(accountId, 'offlineTasks')] = tasks
        .map((task) => task.toJson())
        .toList(growable: false);
  }

  List<Map<String, dynamic>> tasksFor(String accountId) {
    final value =
        values[AccountController.libraryKeyFor(accountId, 'offlineTasks')];
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((item) => item.cast<String, dynamic>())
        .toList(growable: false);
  }
}

final class _DownloadInventory extends PlaybackSourceRepository {
  _DownloadInventory(this.lookup);
  final Future<List<PlaybackLine>> Function(RulePlaybackCancellationToken)
  lookup;

  @override
  Future<List<PlaybackLine>> linesForEpisodeMode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool expandAll = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) => lookup(cancellationToken!);
}

final class _ControlledDownloadBackend implements MediaDownloadBackend {
  _ControlledDownloadBackend({Set<String>? existingPaths})
    : existingPaths = existingPaths ?? <String>{};

  final Set<String> existingPaths;
  final verified = <String>[];
  final existsChecks = <String>[];
  Future<bool> Function(String)? exists;
  Future<MediaDownloadVerification> Function(String)? verify;
  Future<void> Function(String path)? beforeDelete;
  final List<String> deletedPaths = [];
  bool failOnStart = false;
  final List<_DownloadCall> calls = [];
  final List<MediaDownloadStorageEntry> storageEntries = [];

  @override
  Future<MediaDownloadResult> download({
    required MediaDownloadRequest request,
    required MediaDownloadControl control,
    required void Function(MediaDownloadProgress progress) onProgress,
  }) {
    if (failOnStart) throw StateError('start failed');
    final call = _DownloadCall(this, request, control, onProgress);
    calls.add(call);
    return call.result.future;
  }

  @override
  Future<bool> fileExists(String path) async {
    existsChecks.add(path);
    if (exists != null) return exists!(path);
    return existingPaths.contains(path);
  }

  @override
  Future<MediaDownloadVerification> verifyFile(
    String path, {
    int? expectedBytes,
  }) async {
    verified.add(path);
    if (verify != null) return verify!(path);
    return existingPaths.contains(path)
        ? MediaDownloadVerification(
            status: MediaDownloadFileStatus.valid,
            bytes: expectedBytes ?? 1024,
          )
        : const MediaDownloadVerification(
            status: MediaDownloadFileStatus.missing,
          );
  }

  @override
  Future<List<MediaDownloadStorageEntry>> listStorageEntries() async =>
      List.unmodifiable(storageEntries);

  @override
  Future<void> deleteFile(String path) async {
    await beforeDelete?.call(path);
    deletedPaths.add(path);
    existingPaths.remove(path);
  }
}

final class _DownloadCall {
  _DownloadCall(this.backend, this.request, this.control, this.onProgress);

  final _ControlledDownloadBackend backend;
  final MediaDownloadRequest request;
  final MediaDownloadControl control;
  final void Function(MediaDownloadProgress progress) onProgress;
  final Completer<MediaDownloadResult> result =
      Completer<MediaDownloadResult>();

  void completeSuccess(String path) {
    backend.existingPaths.add(path);
    result.complete(
      MediaDownloadResult(
        outcome: MediaDownloadOutcome.completed,
        message: 'done',
        path: path,
        bytes: 1024,
        totalBytes: 1024,
      ),
    );
  }

  void completeFailure() {
    result.complete(
      const MediaDownloadResult(
        outcome: MediaDownloadOutcome.failed,
        message: 'temporary failure',
      ),
    );
  }
}

MediaDownloadTask _task(
  String id,
  MediaDownloadTaskStatus status, {
  String? temporaryPath,
  String? localPath,
  int downloadedBytes = 0,
  int totalBytes = 0,
}) {
  final timestamp = DateTime.utc(2026, 8, 1);
  return MediaDownloadTask(
    id: id,
    subject: _subject,
    episode: _episode,
    createdAt: timestamp,
    updatedAt: timestamp,
    status: status,
    temporaryPath: temporaryPath,
    localPath: localPath,
    downloadedBytes: downloadedBytes,
    totalBytes: totalBytes,
  );
}

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('condition was not reached');
}

Future<void> _flushAsync() async {
  for (var attempt = 0; attempt < 10; attempt++) {
    await Future<void>.delayed(Duration.zero);
  }
}

const _subject = AnimeSubject(
  id: 1,
  title: '测试动画',
  originalTitle: 'Test Anime',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '第一集',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '',
);

const _episode2 = AnimeEpisode(
  id: 102,
  subjectId: 1,
  number: 2,
  title: '第二集',
  airdate: '2026-01-08',
  duration: '24:00',
  description: '',
);

PlaybackLine _lineFor(
  AnimeEpisode episode, {
  bool hls = false,
  bool captionAdRisk = false,
  Map<String, String> headers = const {},
  String? url,
}) => PlaybackLine(
  id: _line.id,
  episodeId: episode.id,
  providerId: _line.providerId,
  providerName: _line.providerName,
  title: _line.title,
  quality: _line.quality,
  format: hls ? 'HLS' : _line.format,
  url: url ?? (hls ? 'https://media.example/video.m3u8' : _line.url),
  available: true,
  captionAdRisk: captionAdRisk,
  headers: headers,
);

const _line = PlaybackLine(
  id: 'line-1',
  episodeId: 101,
  providerId: 'provider-1',
  providerName: 'Test Provider',
  title: 'Direct',
  quality: '1080p',
  format: 'MP4',
  url: 'https://media.example/video.mp4',
  available: true,
);

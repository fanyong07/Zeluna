import 'dart:async';

import 'package:anime/src/player/video/native_android_surface_controller.dart';
import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.anime.anime/native-video-surface');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late _Player engine;
  late Player player;
  late NativeAndroidSurfaceController surface;
  late List<String> order;
  late Map<String, Object?> active;
  late int count;
  late String? failMethod;
  late Completer<Map<String, Object?>>? heldProbe;
  late Completer<void>? heldPlayerWait;
  late List<Map<String, Object?>> resizeRequests;
  NativeVideoController? video;

  setUp(() {
    engine = _Player();
    player = Player(platformPlayer: engine);
    order = [];
    active = {};
    count = 0;
    failMethod = null;
    heldProbe = null;
    heldPlayerWait = null;
    resizeRequests = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      order.add(call.method);
      if (call.method == failMethod) {
        throw PlatformException(code: 'fixture_failure');
      }
      final args = Map<String, Object?>.from(call.arguments as Map);
      if (call.method == 'create') {
        active = {
          'open_serial': args['open_serial'],
          'epoch': args['epoch'],
          'frame_count': 0,
          'width': args['width'],
          'height': args['height'],
          'reason': 'awaiting_image',
        };
        return {'texture_id': ++count, 'wid': count * 100};
      }
      if (call.method == 'resize') {
        resizeRequests.add(args);
        if (args['open_serial'] != active['open_serial'] ||
            args['epoch'] != active['epoch']) {
          throw PlatformException(code: 'stale_surface');
        }
        // This mock deliberately does not turn metadata into a real consumed
        // buffer. Only an explicit frame fixture below changes frame evidence.
        return true;
      }
      if (call.method == 'probe') {
        return heldProbe?.future ?? Map<String, Object?>.from(active);
      }
      return null;
    });
    surface = NativeAndroidSurfaceController.forTesting(
      player: player,
      setProperty: (key, value) async => order.add('$key=$value'),
      waitForPlayer: () async {
        await heldPlayerWait?.future;
      },
    );
  });
  tearDown(() async {
    failMethod = null;
    if (video == null) {
      await surface.dispose();
      await player.dispose();
    } else {
      await video!.dispose();
      video = null;
    }
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> useGpu() async {
    await surface.dispose();
    surface = NativeAndroidSurfaceController.forTesting(
      player: player,
      gpu: true,
      setProperty: (key, value) async => order.add('$key=$value'),
      waitForPlayer: () async {},
    );
  }

  test(
    'unacknowledged wid must be detached before releasing the owner',
    () async {
      await surface.dispose();
      surface = NativeAndroidSurfaceController.forTesting(
        player: player,
        waitForPlayer: () async {},
        setProperty: (name, value) async {
          order.add('$name=$value');
          if (name == 'wid' && value != '0') {
            throw StateError('unknown bind outcome');
          }
        },
      );
      await expectLater(surface.beginOpen(5), throwsStateError);
      order.clear();
      await surface.dispose();
      expect(order, ['vid=no', 'vo=null', 'wid=0', 'dispose']);
    },
  );

  test('decoder teardown runs even when detaching the output fails', () async {
    await surface.dispose();
    surface = NativeAndroidSurfaceController.forTesting(
      player: player,
      waitForPlayer: () async {},
      setProperty: (name, value) async {
        if (name == 'wid' && value == '0') {
          throw StateError('missing acknowledgement');
        }
      },
    );
    await surface.beginOpen(7);
    video = NativeVideoController.forTesting(
      player: player,
      surfaceController: surface,
      readOpenSerial: () => 7,
    );
    order.clear();
    try {
      await video!.dispose();
    } on StateError {
      /* observe owner below */
    }
    expect(engine.disposals, 1);
    expect(order, isNot(contains('dispose')));
  });

  test(
    'resume retries an unconfirmed detach before reusing a surface',
    () async {
      await surface.dispose();
      var reject = true;
      surface = NativeAndroidSurfaceController.forTesting(
        player: player,
        waitForPlayer: () async {},
        setProperty: (key, value) async {
          order.add('$key=$value');
          if (reject && key == 'vo' && value == 'null') {
            reject = false;
            throw StateError('missing detach acknowledgement');
          }
        },
      );
      await surface.beginOpen(3, softwareRetry: true);
      order.clear();
      surface.didChangeAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['vid=no', 'vo=null']);
      surface.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(
        order.skip(2),
        containsAllInOrder([
          'vid=no',
          'vo=null',
          'wid=0',
          'create',
          'hwdec=no',
          'vo=gpu',
          'vid=auto',
        ]),
      );
      expect(order, isNot(contains('dispose')));
    },
  );

  test(
    'a failed resume of the direct renderer reaches the current page',
    () async {
      final failures = <int>[];
      video = NativeVideoController.forTesting(
        player: player,
        surfaceController: surface,
        readOpenSerial: () => 4,
      )..onSurfaceUnavailable = failures.add;
      video!.events.beginOpen(openSerial: 4, mediaUri: 'file:///fixture.mp4');
      await surface.beginOpen(4, softwareRetry: true);
      surface.didChangeAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      failMethod = 'create';
      surface.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(failures, [4]);
      expect(await surface.readFrame(serial: 4), isFalse);
    },
  );

  test('dispose during create never binds a retired Android surface', () async {
    final entered = Completer<void>();
    final release = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      order.add(call.method);
      if (call.method == 'create') {
        entered.complete();
        await release.future;
        return {'texture_id': 1, 'wid': 10};
      }
      return null;
    });
    final opening = surface.beginOpen(4);
    await entered.future;
    final closing = surface.dispose();
    release.complete();
    await Future.wait([opening, closing]);
    expect(order.where((c) => c == 'dispose'), hasLength(1));
    expect(order, isNot(contains('wid=10')));
    expect(order, isNot(contains('vid=auto')));
  });

  test(
    'an outstanding GPU image cannot arrive after the window hides',
    () async {
      await useGpu();
      await surface.beginOpen(7);
      final old = Map<String, Object?>.from(active)
        ..addAll({
          'frame_count': 1,
          'width': 320,
          'height': 180,
          'reason': 'texture_frame_consumed',
        });
      heldProbe = Completer<Map<String, Object?>>();
      final pending = surface.readFrame(serial: 7);
      await Future<void>.delayed(Duration.zero);
      surface.didChangeAppLifecycleState(AppLifecycleState.hidden);
      await Future<void>.delayed(Duration.zero);
      heldProbe!.complete(old);
      expect(await pending, isFalse);
      expect(surface.lastFrame, isNull);
    },
  );

  for (final output in ['gpu', 'direct', 'software']) {
    test(
      '$output resumes in a visible but unfocused window exactly once',
      () async {
        if (output == 'gpu') await useGpu();
        await surface.beginOpen(7, softwareRetry: output == 'software');
        order.clear();
        surface.didChangeAppLifecycleState(AppLifecycleState.inactive);
        await Future<void>.delayed(Duration.zero);
        expect(order, isEmpty);
        surface.didChangeAppLifecycleState(AppLifecycleState.hidden);
        surface.didChangeAppLifecycleState(AppLifecycleState.paused);
        await Future<void>.delayed(Duration.zero);
        expect(order.where((e) => e == 'dispose'), hasLength(1));
        surface.didChangeAppLifecycleState(AppLifecycleState.hidden);
        surface.didChangeAppLifecycleState(AppLifecycleState.inactive);
        await Future<void>.delayed(Duration.zero);
        expect(order.where((e) => e == 'create'), hasLength(1));
        order.clear();
        surface.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await Future<void>.delayed(Duration.zero);
        expect(order, isEmpty);
        expect(active['open_serial'], 7);
        expect(active['frame_count'], 0);
        expect(surface.directOutput, output == 'direct');
        expect(surface.softwareOutput, output == 'software');
      },
    );
  }

  Future<bool> open(int serial) => video!.openRequest(
    NativePlaybackRequest(
      url: 'https://media.example/film.mp4',
      headers: const {},
      format: 'MP4',
      publicHttpOnly: false,
      resumePosition: const Duration(minutes: 6),
    ),
    serial: serial,
    isCurrent: () => true,
    canPlay: () => true,
    onDispatched: () => order.add('dispatch'),
  );

  test(
    'a direct surface failure never dispatches or blames the media',
    () async {
      failMethod = 'create';
      final unavailable = <int>[];
      video = NativeVideoController.forTesting(
        player: player,
        surfaceController: surface,
        readOpenSerial: () => 7,
      )..onSurfaceUnavailable = unavailable.add;
      expect(await open(7), isFalse);
      expect(unavailable, [7]);
      expect(order, isNot(contains('dispatch')));
      expect(engine.opened, isEmpty);
    },
  );

  for (final fails in [false, true]) {
    test(
      'GPU attach fails, plugin failure=$fails stays local to output',
      () async {
        await useGpu();
        failMethod = 'create';
        video =
            NativeVideoController.forTesting(
                player: player,
                surfaceController: surface,
                readOpenSerial: () => 1,
                createFallback: (configuration) {
                  order.add('plugin=${configuration.hwdec}');
                  if (fails) throw StateError('no video output');
                  return NativeAndroidSurfaceController.forTesting(
                    player: player,
                    setProperty: (_, _) async {},
                    waitForPlayer: () async {},
                  );
                },
              )
              ..onSurfaceChanged = () {
                order.add('rebuild');
              }
              ..onSurfaceUnavailable = (serial) =>
                  order.add('unavailable=$serial');
        expect(await open(1), !fails);
        expect(order.where((s) => s.startsWith('plugin=')), [
          'plugin=auto-safe',
        ]);
        if (fails) {
          expect(order, contains('unavailable=1'));
          expect(await open(2), isFalse);
          expect(order.where((s) => s.startsWith('plugin=')), hasLength(1));
          expect(order, isNot(contains('dispatch')));
          expect(engine.opened, isEmpty);
        } else {
          expect(
            order,
            containsAllInOrder([
              'create',
              'plugin=auto-safe',
              'rebuild',
              'dispatch',
            ]),
          );
          expect(engine.opened.single.start, const Duration(minutes: 6));
          expect(engine.playCalls, 1);
        }
      },
    );
  }

  test('resize failure after startup reaches the owner of the open', () async {
    await useGpu();
    await surface.beginOpen(3);
    final failures = <int>[];
    surface.onOutputFailure = failures.add;
    failMethod = 'resize';
    engine.emitVideoParams(const VideoParams(w: 640, h: 480, dw: 640, dh: 480));
    await Future<void>.delayed(Duration.zero);
    expect(failures, [3]);
  });

  test(
    'physical GPU resizes in place without a seek or a decoder restart',
    () async {
      await useGpu();
      await surface.beginOpen(7);
      final texture = surface.id.value;
      expect(
        order,
        containsAllInOrder([
          'vo=null',
          'hwdec=auto-safe',
          'wid=100',
          'vo=gpu',
          'vid=auto',
        ]),
      );
      expect((await surface.platform.future).configuration.vo, 'gpu');
      order.clear();
      engine.emitVideoParams(
        const VideoParams(w: 1920, h: 818, dw: 1920, dh: 818),
      );
      await Future<void>.delayed(Duration.zero);
      expect(order, ['resize', 'android-surface-size=1920x818']);
      expect(resizeRequests.single['resize_buffers'], isTrue);
      expect(surface.id.value, texture);
      expect(await surface.readFrame(serial: 7), isFalse);
      order.clear();
      surface.didChangeAppLifecycleState(AppLifecycleState.inactive);
      surface.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(order, isEmpty);
      await surface.beginOpen(8);
      expect(surface.id.value, isNot(texture));
      expect(await surface.readFrame(serial: 7), isFalse);
      await surface.beginOpen(9, softwareRetry: true);
      expect(order, contains('hwdec=no'));
    },
  );

  test('dimensions and a created texture are not frame evidence', () async {
    await surface.beginOpen(7);
    active['width'] = 1280;
    active['height'] = 720;
    var rendered = false;
    unawaited(surface.waitUntilFirstFrameRendered.then((_) => rendered = true));
    expect(await surface.readFrame(serial: 7), isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(rendered, isFalse);
    expect(surface.lastFrame?.frames, 0);
    active.addAll({'frame_count': 1, 'reason': 'texture_frame_consumed'});
    expect(await surface.readFrame(serial: 7), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(rendered, isTrue);
  });

  test(
    '1080p video params resize metadata without reopening the codec',
    () async {
      await surface.beginOpen(7);
      final texture = surface.id.value;
      final epoch = active['epoch'];
      order.clear();
      const params = VideoParams(w: 1920, h: 1080, dw: 1920, dh: 1080);
      engine.emitVideoParams(params);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['resize']);
      expect(resizeRequests.single, containsPair('resize_buffers', false));
      expect(surface.id.value, texture);
      expect(active['epoch'], epoch);
      expect(surface.rect.value?.size, const Size(1920, 1080));
      expect(active['frame_count'], 0);
      expect(await surface.readFrame(serial: 7), isFalse);
      active.addAll({
        'frame_count': 1,
        'width': 1920,
        'height': 1080,
        'reason': 'texture_frame_consumed',
      });
      expect(await surface.readFrame(serial: 7), isTrue);
      expect(surface.lastFrame?.epoch, epoch);
    },
  );

  test(
    'metadata resize preserves actual frame evidence and its surface epoch',
    () async {
      await surface.beginOpen(1);
      active.addAll({
        'frame_count': 6,
        'width': 640,
        'height': 360,
        'reason': 'texture_frame_consumed',
      });
      expect(await surface.readFrame(serial: 1), isTrue);
      final before = surface.lastFrame;
      final texture = surface.id.value;
      order.clear();
      const params = VideoParams(w: 1920, h: 1080, dw: 1920, dh: 1080);
      engine.emitVideoParams(params);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['resize']);
      expect(surface.id.value, texture);
      expect(surface.lastFrame, same(before));
      expect(await surface.readFrame(serial: 1), isTrue);
      expect(surface.lastFrame?.frames, 6);
      expect(surface.lastFrame?.width, 640);
    },
  );

  test(
    'queued old-open resize never targets the replacement surface',
    () async {
      await surface.beginOpen(1);
      heldPlayerWait = Completer<void>();
      final nextOpen = surface.beginOpen(2);
      const params = VideoParams(w: 1920, h: 1080, dw: 1920, dh: 1080);
      engine.emitVideoParams(params);
      await Future<void>.delayed(Duration.zero);
      heldPlayerWait!.complete();
      await nextOpen;
      await Future<void>.delayed(Duration.zero);
      expect(active['open_serial'], 2);
      expect(active['frame_count'], 0);
      expect(resizeRequests, isEmpty);
      expect(surface.rect.value?.size, const Size(1, 1));
      expect(surface.lastFrame, isNull);
    },
  );

  test(
    'native resize failure keeps ownership and does not claim a new image',
    () async {
      await surface.beginOpen(1);
      final texture = surface.id.value;
      final epoch = active['epoch'];
      order.clear();
      failMethod = 'resize';
      const params = VideoParams(w: 1920, h: 1080, dw: 1920, dh: 1080);
      engine.emitVideoParams(params);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['resize']);
      expect(surface.id.value, texture);
      expect(active['epoch'], epoch);
      expect(active['frame_count'], 0);
      expect(surface.probeReason, 'surface_resize_failed');
      expect(surface.rect.value?.size, const Size(1, 1));
    },
  );

  test(
    'software output resizes its existing queue instead of recreating it',
    () async {
      await surface.beginOpen(1, softwareRetry: true);
      final texture = surface.id.value;
      final epoch = active['epoch'];
      order.clear();
      const params = VideoParams(w: 1280, h: 720, dw: 1280, dh: 720);
      engine.emitVideoParams(params);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['resize', 'android-surface-size=1280x720']);
      expect(resizeRequests.single, containsPair('resize_buffers', true));
      expect(surface.id.value, texture);
      expect(active['epoch'], epoch);
      expect(active['frame_count'], 0);
    },
  );

  test(
    'replacement open has fresh texture and rejects the old image epoch',
    () async {
      await surface.beginOpen(7);
      final old = Map<String, Object?>.from(active)
        ..addAll({
          'frame_count': 20,
          'width': 1280,
          'height': 720,
          'reason': 'texture_frame_consumed',
        });
      await surface.beginOpen(8);
      final current = Map<String, Object?>.from(active);
      expect(active['frame_count'], 0);
      expect(surface.lastFrame, isNull);
      active = old;
      expect(await surface.readFrame(serial: 8), isFalse);
      expect(await surface.readFrame(serial: 7), isFalse);
      active = current
        ..addAll({
          'frame_count': 1,
          'width': 1280,
          'height': 720,
          'reason': 'texture_frame_consumed',
        });
      expect(await surface.readFrame(serial: 8), isTrue);
    },
  );

  test(
    'in-flight image from an old texture is rejected after reopen',
    () async {
      await surface.beginOpen(1);
      final old = Map<String, Object?>.from(active)
        ..addAll({
          'frame_count': 1,
          'width': 320,
          'height': 180,
          'reason': 'texture_frame_consumed',
        });
      heldProbe = Completer<Map<String, Object?>>();
      final oldRead = surface.readFrame(serial: 1);
      await Future<void>.delayed(Duration.zero);
      await surface.beginOpen(2);
      heldProbe!.complete(old);
      expect(await oldRead, isFalse);
      expect(surface.lastFrame, isNull);
    },
  );

  test(
    'detach completes before replacing or releasing Surface resources',
    () async {
      await surface.beginOpen(1);
      order.clear();
      await surface.beginOpen(2);
      expect(order.take(4), ['vid=no', 'vo=null', 'wid=0', 'create']);
      order.clear();
      await surface.dispose();
      expect(order, ['vid=no', 'vo=null', 'wid=0', 'dispose']);
    },
  );

  test(
    'software fallback really switches output and resets consumed frames',
    () async {
      await surface.beginOpen(1);
      active.addAll({
        'frame_count': 6,
        'width': 320,
        'height': 180,
        'reason': 'texture_frame_consumed',
      });
      expect(await surface.readFrame(serial: 1), isTrue);
      order.clear();
      await surface.beginOpen(2, softwareRetry: true);
      expect(surface.directOutput, isFalse);
      expect(surface.lastFrame, isNull);
      expect(active['frame_count'], 0);
      expect(
        order,
        containsAllInOrder([
          'vo=null',
          'create',
          'hwdec=no',
          'vo=gpu',
          'vid=auto',
        ]),
      );
    },
  );

  test('a failed software retry cannot change the next episode', () async {
    await surface.beginOpen(1, softwareRetry: true);
    expect(surface.softwareOutput, isTrue);
    order.clear();
    await surface.beginOpen(2);
    expect(surface.directOutput, isTrue);
    expect(
      order,
      containsAllInOrder([
        'vid=no',
        'vo=null',
        'wid=0',
        'create',
        'hwdec=mediacodec',
        'vo=mediacodec_embed',
        'vid=auto',
      ]),
    );
    expect(await surface.readFrame(serial: 1), isFalse);
  });

  test(
    'background teardown and resume preserve the user pause intent',
    () async {
      await surface.beginOpen(3);
      order.clear();
      surface.didChangeAppLifecycleState(AppLifecycleState.paused);
      await Future<void>.delayed(Duration.zero);
      expect(order.last, 'dispose');
      expect(await surface.readFrame(serial: 3), isFalse);
      surface.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await Future<void>.delayed(Duration.zero);
      expect(order, contains('create'));
      expect(
        order.any((value) => value == 'pause=no' || value == 'play'),
        isFalse,
      );
      expect(active['frame_count'], 0);
    },
  );

  test(
    'unsupported native Surface fails explicitly instead of passing startup',
    () async {
      failMethod = 'create';
      await expectLater(
        surface.beginOpen(1),
        throwsA(isA<PlatformException>()),
      );
      expect(surface.lastFrame, isNull);
      expect(surface.id.value, isNull);
    },
  );

  test('failed surface consume is not rescued by earlier positive frames', () {
    final frame = NativeSurfaceFrame.fromMap({
      'open_serial': 4,
      'epoch': 2,
      'frame_count': 12,
      'width': 1920,
      'height': 1080,
      'reason': 'texture_consume_failed',
    });
    expect(frame.reason, 'texture_consume_failed');
    expect(frame.hasImage, isFalse);
  });

  test(
    'frame reason uses a strict vocabulary and carries no native message',
    () {
      final frame = NativeSurfaceFrame.fromMap({
        'open_serial': 4,
        'epoch': 2,
        'frame_count': 0,
        'width': 1920,
        'height': 1080,
        'reason': 'https://private.test/?token=secret',
      });
      expect(frame.reason, 'awaiting_image');
      expect(frame.hasImage, isFalse);
    },
  );
}

class _Player extends PlatformPlayer {
  int disposals = 0;
  @override
  Future<void> dispose() async {
    disposals++;
    await super.dispose();
  }

  _Player() : super(configuration: const PlayerConfiguration());
  final opened = <Media>[];
  int playCalls = 0;

  @override
  Future<void> stop() async {}

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    opened.add(playable as Media);
  }

  @override
  Future<void> play() async => playCalls++;

  void emitVideoParams(VideoParams params) {
    state = state.copyWith(videoParams: params);
    videoParamsController.add(params);
  }
}

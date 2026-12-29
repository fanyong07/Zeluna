// Overrides use the names generated from libmpv's C API.
// ignore_for_file: non_constant_identifier_names

import 'dart:async';
import 'dart:ffi';

import 'package:anime/src/player/video/native_video_controller.dart' as app;
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/src/player/native/player/real.dart';
import 'package:media_kit/src/player/player.dart';
import 'package:media_kit/src/player/platform_player.dart';
import 'package:media_kit_video/media_kit_video.dart' show VideoController;

// Run NativePlayer._create, with only the C boundary replaced. Do not hand
// any synthetic address to native code. The event structures are real memory.
class _Starter implements mpv.MPV {
  bool missing = false;
  bool initializeFails = false;
  bool idleRejected = false;
  int touchedNull = 0;
  int created = 0;
  int attached = 0;
  int destroyed = 0;
  int terminated = 0;

  @override
  Pointer<mpv.mpv_handle> mpv_create() {
    created++;
    return missing ? nullptr : Pointer.fromAddress(200 + created);
  }

  @override
  int mpv_set_option_string(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
    Pointer<Int8> data,
  ) {
    if (ctx == nullptr) {
      touchedNull++;
      throw StateError('Attempted to set an option on a missing handle');
    }
    return 0;
  }

  @override
  int mpv_initialize(Pointer<mpv.mpv_handle> ctx) => initializeFails ? -1 : 0;

  @override
  void mpv_set_wakeup_callback(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<NativeFunction<Void Function(Pointer<Void>)>> cb,
    Pointer<Void> data,
  ) {
    if (cb != nullptr) attached++;
  }

  @override
  int mpv_set_property(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
    int format,
    Pointer<Void> data,
  ) => 0;

  @override
  int mpv_observe_property(
    Pointer<mpv.mpv_handle> ctx,
    int id,
    Pointer<Int8> name,
    int format,
  ) {
    return idleRejected && name.cast<Utf8>().toDartString() == 'idle-active'
        ? -1
        : 0;
  }

  @override
  int mpv_request_log_messages(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> level,
  ) => 0;

  @override
  int mpv_hook_add(
    Pointer<mpv.mpv_handle> ctx,
    int id,
    Pointer<Int8> name,
    int priority,
  ) => 0;

  @override
  int mpv_command(Pointer<mpv.mpv_handle> ctx, Pointer<Pointer<Int8>> args) =>
      0;

  @override
  void mpv_destroy(Pointer<mpv.mpv_handle> ctx) {
    destroyed++;
  }

  @override
  void mpv_terminate_destroy(Pointer<mpv.mpv_handle> ctx) {
    terminated++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _idle(NativePlayer player) async {
  final memory = Arena();
  try {
    final event = memory<mpv.mpv_event>();
    final property = memory<mpv.mpv_event_property>();
    property.ref.name = 'idle-active'.toNativeUtf8(allocator: memory).cast();
    property.ref.format = mpv.mpv_format.MPV_FORMAT_FLAG;
    property.ref.data = (memory<Int32>()..value = 1).cast();
    event.ref.event_id = mpv.mpv_event_id.MPV_EVENT_PROPERTY_CHANGE;
    event.ref.data = property.cast();
    await player.dispatchEventForTesting(event);
  } finally {
    memory.releaseAll();
  }
}

// No injected test address may reach the platform channel, even on regression.
class _GuardedPlayer extends Player {
  _GuardedPlayer(PlatformPlayer platform) : super(platformPlayer: platform);

  bool obtainedHandle = false;

  @override
  Future<int> get handle async {
    await super.handle;
    obtainedHandle = true;
    throw StateError('Fake handles cannot create a real texture');
  }
}

void main() {
  // InitializerNativeCallable shares a single backend within the isolate.
  final backend = _Starter();

  NativePlayer create() => NativePlayer.forTesting(
    configuration: const PlayerConfiguration(async: false),
    mpv: backend,
    ctx: nullptr,
    initialize: true,
  );

  Future<void> retire(WidgetTester tester, NativePlayer player) async {
    if (!player.isQuarantined) await _idle(player);
    await player.dispose();
    await tester.pump(const Duration(seconds: 6));
  }

  testWidgets(
    'video initialization reports engine failure without a second uncaught error',
    (tester) async {
      final uncaught = <Object>[];
      final notices = <String>[];
      late _GuardedPlayer player;
      late VideoController surface;
      late app.NativeVideoController controller;
      backend.missing = true;
      try {
        runZonedGuarded(() {
          player = _GuardedPlayer(create());
          player.stream.error.listen(notices.add);
          surface = VideoController(player);
          controller = app.NativeVideoController.forTesting(
            player: player,
            surfaceController: surface,
            readOpenSerial: () => 1,
          );
        }, (error, stack) => uncaught.add(error));
        tester.binding.scheduleFrame();
        await tester.pump();
        await tester.pump(const Duration(seconds: 17));
        await controller.dispose();
        await tester.pump(const Duration(seconds: 6));
        expect(player.obtainedHandle, isFalse);
        expect(surface.platform.isCompleted, isTrue);
        expect(notices, contains('Native player initialization failed'));
        expect(uncaught, isEmpty);
      } finally {
        backend.missing = false;
      }
    },
  );

  testWidgets('null mpv_create is rejected before calling any option setter', (
    tester,
  ) async {
    backend.missing = true;
    final player = create();
    await tester.pump();
    backend.missing = false;
    await retire(tester, player);
    expect(backend.touchedNull, 0);
    expect(player.isQuarantined, isTrue);
  });

  testWidgets('failed mpv_initialize never registers a callback', (
    tester,
  ) async {
    backend.initializeFails = true;
    final attached = backend.attached;
    final destroyed = backend.destroyed;
    final player = create();
    await tester.pump();
    backend.initializeFails = false;
    await retire(tester, player);
    expect(backend.attached, attached);
    expect(backend.destroyed, destroyed + 1);
    expect(player.isQuarantined, isTrue);
  });

  testWidgets('a rejected idle observer releases startup immediately', (
    tester,
  ) async {
    backend.idleRejected = true;
    final player = create();
    await tester.pump();
    backend.idleRejected = false;
    final failed = player.isQuarantined;
    await retire(tester, player);
    expect(failed, isTrue);
  });

  testWidgets('an absent initial idle event cannot pin the command lock', (
    tester,
  ) async {
    final player = create();
    await tester.pump();
    final open = player.pause().then<Object?>(
      (_) => null,
      onError: (Object e) => e,
    );
    await tester.pump();
    var acquired = false;
    final next = NativePlayer.lock.synchronized(() {
      acquired = true;
    });
    await tester.pump(const Duration(seconds: 60));
    final unlocked = acquired;
    await _idle(player);
    await tester.pump();
    final error = await open;
    await next;
    await retire(tester, player);
    expect(unlocked, isTrue);
    expect(player.isQuarantined, isTrue);
    expect(error, isA<StateError>());
  });

  testWidgets('time queued before creation does not count against readiness', (
    tester,
  ) async {
    final queued = Completer<void>();
    final gate = NativePlayer.lock.synchronized(() => queued.future);
    final before = backend.created;
    final player = create();
    final ready = player.waitForPlayerInitialization;
    await tester.pump(const Duration(minutes: 1));
    expect(backend.created, before);
    expect(player.isQuarantined, isFalse);
    queued.complete();
    await tester.pump();
    await gate;
    expect(backend.created, before + 1);
    await _idle(player);
    await ready;
    await tester.pump(const Duration(minutes: 1));
    expect(player.isQuarantined, isFalse);
    await retire(tester, player);
  });

  NativePlayer limited(int limit) => NativePlayer.forTesting(
    configuration: PlayerConfiguration(async: false, nativeHandleLimit: limit),
    mpv: backend,
    ctx: nullptr,
    initialize: true,
  );

  testWidgets(
    'native capacity reserves before 100 concurrent starts and recovers after real release',
    (tester) async {
      final start = backend.created;
      final destroyed = backend.terminated;
      final gate = Completer<void>();
      final players = List.generate(100, (_) => limited(16));
      final notices = <String>[];
      players.last.stream.error.listen(notices.add);
      await tester.pump();
      final admitted = backend.created - start;
      final denied = players.where((p) => p.isCapacityExceeded).toList();
      final closing = <Future<void>>[];
      for (final player in players) {
        if (!player.isQuarantined) {
          await _idle(player);
          player.isVideoControllerAttached = true;
          player.videoControllerCompleter.complete();
          player.release.add(() => gate.future);
        }
        closing.add(player.dispose());
      }
      await tester.pump(const Duration(minutes: 5));
      final beforeReply = backend.terminated - destroyed;
      final full = limited(16);
      await tester.pump();
      final stillFull = full.isCapacityExceeded;
      await retire(tester, full);
      gate.complete();
      await tester.pump();
      await Future.wait(closing);
      await tester.pump(const Duration(seconds: 4));
      final beforeGrace = backend.terminated - destroyed;
      await tester.pump(const Duration(seconds: 2));
      final afterGrace = backend.terminated - destroyed;
      final next = limited(16);
      await tester.pump();
      final available = !next.isQuarantined;
      await retire(tester, next);
      expect(admitted, 16);
      expect(denied, hasLength(84));
      expect(denied.every((p) => p.isQuarantined), isTrue);
      expect(notices, ['Native player capacity reached']);
      expect(beforeReply, 0);
      expect(stillFull, isTrue);
      expect(beforeGrace, 0);
      expect(afterGrace, 16);
      expect(available, isTrue);
    },
  );

  testWidgets(
    'native capacity counts real handles and ignores default players',
    (tester) async {
      backend.missing = true;
      final missing = limited(1);
      await tester.pump();
      backend.missing = false;
      backend.initializeFails = true;
      final failed = limited(1);
      await tester.pump();
      backend.initializeFails = false;
      backend.idleRejected = true;
      final allocated = limited(1);
      await tester.pump();
      backend.idleRejected = false;
      final gate = Completer<void>();
      final held = NativePlayer.lock.synchronized(() => gate.future);
      final denied = limited(1);
      var exited = false;
      final closing = denied.dispose().then((_) {
        exited = true;
      });
      await tester.pump();
      final exitedWhileBusy = exited;
      gate.complete();
      await Future.wait([held, closing]);
      final independent = create();
      await tester.pump();
      final allowed = !independent.isQuarantined;
      await retire(tester, independent);
      await retire(tester, missing);
      await retire(tester, failed);

      final second = limited(1);
      await tester.pump();
      await retire(tester, second);
      await retire(tester, allocated);
      final next = limited(1);
      await tester.pump();
      await retire(tester, next);
      expect(
        [missing, failed, allocated].any((p) => p.isCapacityExceeded),
        isFalse,
      );
      expect(allowed, isTrue);
      expect(denied.isCapacityExceeded, isTrue);
      expect(exitedWhileBusy, isTrue);
      expect(second.isCapacityExceeded, isTrue);
      expect(next.isCapacityExceeded, isFalse);
    },
  );
}

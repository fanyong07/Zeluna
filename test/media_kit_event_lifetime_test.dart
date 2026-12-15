// Overrides match the generated C binding names.
// ignore_for_file: non_constant_identifier_names

import 'dart:async';
import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/src/player/native/core/initializer_native_callable.dart';

void main() {
  test(
    'disposed native event pump never polls again after a suspended callback',
    () async {
      final backend = _EventBackend();
      addTearDown(() => calloc.free(backend.event));
      final pump = InitializerNativeCallable(backend);
      final started = Completer<void>();
      final resume = Completer<void>();
      final handle = await pump.create((event) async {
        started.complete();
        await resume.future;
      });
      backend.notify!();
      await started.future.timeout(const Duration(seconds: 2));
      // A second wakeup is already queued behind the suspended event handler.
      backend.notify!();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      var drained = false;
      final retiring = pump.dispose(handle).then((_) => drained = true);
      await Future<void>.delayed(Duration.zero);
      expect(drained, isFalse);
      expect(backend.notify, isNull);
      resume.complete();
      await retiring.timeout(const Duration(seconds: 2));
      expect(drained, isTrue);
      expect(backend.polls, 1, reason: 'No native access after retirement');
    },
  );
}

// Never dereference a native player: only the event allocation is real.
class _EventBackend implements mpv.MPV {
  final event = calloc<mpv.mpv_event>();
  int polls = 0;
  void Function()? notify;

  @override
  Pointer<mpv.mpv_handle> mpv_create() => Pointer.fromAddress(42);
  @override
  int mpv_initialize(Pointer<mpv.mpv_handle> ctx) => 0;
  @override
  void mpv_set_wakeup_callback(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<NativeFunction<Void Function(Pointer<Void>)>> cb,
    Pointer<Void> data,
  ) {
    notify = cb == nullptr
        ? null
        : () => cb.asFunction<void Function(Pointer<Void>)>()(data);
  }

  @override
  Pointer<mpv.mpv_event> mpv_wait_event(
    Pointer<mpv.mpv_handle> ctx,
    double timeout,
  ) {
    event.ref.event_id = ++polls == 1
        ? mpv.mpv_event_id.MPV_EVENT_START_FILE
        : mpv.mpv_event_id.MPV_EVENT_NONE;
    return event;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

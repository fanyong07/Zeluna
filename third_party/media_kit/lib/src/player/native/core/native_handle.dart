// Shared libmpv startup for the callable and restricted-execmem backends.
import 'dart:ffi';

import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;

/// Startup ended with no allocation or a confirmed mpv_destroy. Other
/// failures may still own a native handle and cannot return a reservation.
class NativeHandleUnavailable extends StateError {
  NativeHandleUnavailable() : super('Native player initialization failed');
}

Pointer<mpv.mpv_handle> createNativeHandle(
  mpv.MPV backend,
  Map<String, String> options,
) {
  final ctx = backend.mpv_create();
  if (ctx == nullptr) throw NativeHandleUnavailable();
  final arena = Arena();
  try {
    for (final entry in options.entries) {
      backend.mpv_set_option_string(
        ctx,
        entry.key.toNativeUtf8(allocator: arena).cast(),
        entry.value.toNativeUtf8(allocator: arena).cast(),
      );
    }
    if (backend.mpv_initialize(ctx) < 0) {
      throw StateError('Native player initialization failed');
    }
    return ctx;
  } catch (_) {
    // No callback or worker has received this handle yet.
    backend.mpv_destroy(ctx);
    throw NativeHandleUnavailable();
  } finally {
    arena.releaseAll();
  }
}

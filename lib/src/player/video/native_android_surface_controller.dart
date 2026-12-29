import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/serial_queue.dart';

/// A new timestamped decoder buffer consumed by Flutter's SurfaceTexture raster
/// output. Dimensions, clocks and media-kit's Android first-frame future are
/// deliberately not accepted as substitutes for this evidence.
final class NativeSurfaceFrame {
  const NativeSurfaceFrame({
    required this.openSerial,
    required this.epoch,
    required this.frames,
    required this.width,
    required this.height,
    this.reason = 'awaiting_image',
  });

  final int openSerial;
  final int epoch;
  final int frames;
  final int width;
  final int height;
  final String reason;

  bool belongsTo({required int serial, required int surfaceEpoch}) =>
      openSerial == serial && epoch == surfaceEpoch;
  bool get hasImage =>
      frames > 0 &&
      width > 1 &&
      height > 1 &&
      reason == 'texture_frame_consumed';

  factory NativeSurfaceFrame.fromMap(Map<Object?, Object?> data) =>
      NativeSurfaceFrame(
        openSerial: (data['open_serial'] as num?)?.toInt() ?? -1,
        epoch: (data['epoch'] as num?)?.toInt() ?? -1,
        frames: (data['frame_count'] as num?)?.toInt() ?? 0,
        width: (data['width'] as num?)?.toInt() ?? 0,
        height: (data['height'] as num?)?.toInt() ?? 0,
        // Native code returns only these fixed reason codes, never exceptions.
        reason: switch (data['reason']) {
          'texture_frame_consumed' => 'texture_frame_consumed',
          'texture_consume_failed' => 'texture_consume_failed',
          'suspended' => 'suspended',
          _ => 'awaiting_image',
        },
      );
}

// A failed attach or detach can leave mpv holding the native reference
// without a usable video output. Retry detaching before reuse or release.
enum _Attachment { detached, pending, ready }

/// Keep one SurfaceTexture for the current open. The GPU can resize its buffer
/// queue without recreating the video output or seeking the network stream.
/// The emulator workaround renders directly from MediaCodec instead.
final class NativeAndroidSurfaceController
    with WidgetsBindingObserver
    implements VideoController {
  // The public NativePlayer.setProperty wraps a synchronous mpv FFI call, even
  // though it returns Future<void>. command uses mpv_command_async with the
  // player's default async configuration, so codec reconfiguration never blocks
  // Dart's timers or frame scheduling. Await replies to preserve detach order.
  // NativeVideoController creates this output only on native Android. The web
  // NativePlayer stub lacks command, so keep this native-only dispatch dynamic
  // like the other mpv property calls; no native method runs on the web path.
  NativeAndroidSurfaceController({required this.player, this.gpu = false})
    : _setProperty = ((key, value) => (player.platform as dynamic).command([
        'set',
        key,
        value,
      ], waitForInitialization: false)),
      _waitForPlayer = (() =>
          (player.platform as NativePlayer).waitForPlayerInitialization) {
    _attach();
  }

  @visibleForTesting
  NativeAndroidSurfaceController.forTesting({
    required this.player,
    this.gpu = false,
    required Future<void> Function(String, String) setProperty,
    required Future<void> Function() waitForPlayer,
  }) : _setProperty = setProperty,
       _waitForPlayer = waitForPlayer {
    _attach();
  }

  static const _channel = MethodChannel('app.anime.anime/native-video-surface');
  final Future<void> Function(String, String) _setProperty;
  final Future<void> Function() _waitForPlayer;
  @override
  final Player player;
  @override
  final platform = Completer<PlatformVideoController>();
  @override
  final notifier = ValueNotifier<PlatformVideoController?>(null);
  @override
  final id = ValueNotifier<int?>(null);
  @override
  final rect = ValueNotifier<Rect?>(null);
  late final _ImageSurfacePlatform _view;
  StreamSubscription<VideoParams>? _params;
  final _surfaces = SerialQueue();
  var _disposed = false;
  var _suspended = false;
  var _openSerial = -1;
  var _epoch = 0;
  var _width = 1;
  var _height = 1;
  final bool gpu;
  var _software = false;
  var _attachment = _Attachment.detached;
  var _failure = 'awaiting_image';
  NativeSurfaceFrame? _lastFrame;
  ValueChanged<int>? onOutputFailure;
  ValueChanged<bool>? onSuspensionChanged;
  bool get suspended => _suspended;

  bool get directOutput => !gpu && !_software;
  bool get softwareOutput => _software;
  String get probeReason => _failure;
  NativeSurfaceFrame? get lastFrame => _lastFrame;

  void _attach() {
    // Complete immediately: there is no native surface until beginOpen, and
    // initializing a video controller while waiting for itself deadlocks mpv.
    player.platform?.isVideoControllerAttached = true;
    _view = _ImageSurfacePlatform(player, gpu);
    platform.complete(_view);
    notifier.value = _view;
    final ready = player.platform?.videoControllerCompleter;
    if (ready != null && !ready.isCompleted) ready.complete();
    _params = player.stream.videoParams.listen((params) {
      final serial = _openSerial;
      if (serial < 0 || params != player.state.videoParams) return;
      final rotated = params.rotate == 90 || params.rotate == 270;
      final width = (rotated ? params.dh : params.dw) ?? 0;
      final height = (rotated ? params.dw : params.dh) ?? 0;
      if (width <= 0 || height <= 0) return;
      unawaited(
        _resizeSurface(serial: serial, width: width, height: height).catchError(
          (Object _) {
            if (_disposed || _suspended || serial != _openSerial) return;
            _failure = 'surface_resize_failed';
            onOutputFailure?.call(serial);
          },
        ),
      );
    });
    final binding = WidgetsBinding.instance;
    final state = binding.lifecycleState;
    _suspended =
        state == AppLifecycleState.hidden || state == AppLifecycleState.paused;
    binding.addObserver(this);
  }

  Future<void> _resizeSurface({
    required int serial,
    required int width,
    required int height,
  }) => _surfaces.run(() async {
    if (_disposed ||
        _suspended ||
        serial != _openSerial ||
        _attachment != _Attachment.ready) {
      return;
    }
    if (_width == width && _height == height) return;
    // MediaCodec sets the producer buffer size itself. A video-params event
    // must not tear down the active codec/Surface or synchronously block Dart
    // inside mpv. Update only layout/diagnostic metadata on the direct path.
    final resized = await _channel.invokeMethod<bool>('resize', {
      'owner': identityHashCode(this),
      'open_serial': serial,
      'epoch': _epoch,
      'width': width,
      'height': height,
      'resize_buffers': !directOutput,
    });
    if (resized != true) throw PlatformException(code: 'surface_resize_failed');
    if (_disposed || _suspended || serial != _openSerial) return;
    _width = width;
    _height = height;
    _view.rect.value = rect.value = Rect.fromLTWH(
      0,
      0,
      width.toDouble(),
      height.toDouble(),
    );
    if (!directOutput) {
      // Software/GPU output owns its viewport. Resize the existing buffer queue
      // in place, without changing vo/wid/vid or its ownership epoch.
      await _setProperty('android-surface-size', '${width}x$height');
    }
  });

  Future<void> beginOpen(int serial, {bool softwareRetry = false}) =>
      _surfaces.run(() async {
        if (_disposed) return;
        await _waitForPlayer();
        if (_disposed) return;
        _openSerial = serial;
        // Retain this choice across background/resume, never across opens.
        _software = softwareRetry;
        _width = 1;
        _height = 1;
        _lastFrame = null;
        _failure = 'awaiting_image';
        if (!_suspended) await _replaceSurface();
      });

  Future<void> _detach() async {
    if (_attachment == _Attachment.detached) return;
    _attachment = _Attachment.pending;
    // Finish detaching mpv before deleting the Surface global reference or
    // releasing its Flutter-owned SurfaceTexture and BufferQueue.
    await _setProperty('vid', 'no');
    await _setProperty('vo', 'null');
    await _setProperty('wid', '0');
    _attachment = _Attachment.detached;
  }

  Future<void> _replaceSurface() async {
    await _detach();
    if (_disposed || _suspended) return;
    final epoch = ++_epoch;
    _lastFrame = null;
    final raw = await _channel.invokeMapMethod<Object?, Object?>('create', {
      'owner': identityHashCode(this),
      'open_serial': _openSerial,
      'epoch': epoch,
      'width': _width,
      'height': _height,
    });
    final texture = raw?['texture_id'];
    final wid = raw?['wid'];
    if (texture is! int || wid is! int || wid == 0) {
      _failure = 'surface_create_failed';
      throw PlatformException(code: 'surface_create_failed');
    }
    // Keep the late handle for the queued dispose, never bind it to a
    // retiring player or present it as the next visible surface.
    id.value = texture;
    if (_disposed || _suspended) return;
    _view.id.value = texture;
    _view.rect.value = rect.value = Rect.fromLTWH(
      0,
      0,
      _width.toDouble(),
      _height.toDouble(),
    );
    try {
      if (gpu) await _setProperty('vo', 'null');
      await _setProperty(
        'hwdec',
        _software ? 'no' : _view.configuration.hwdec!,
      );
      if (gpu) {
        // Preserve the codec and subtitle defaults of the Android plugin.
        await _setProperty(
          'hwdec-codecs',
          'h264,hevc,mpeg4,mpeg2video,vp8,vp9,av1',
        );
        await _setProperty('sub-use-margins', 'no');
        await _setProperty('sub-font-provider', 'none');
        await _setProperty('sub-scale-with-window', 'yes');
      }
      await _setProperty('opengl-es', 'yes');
      await _setProperty('gpu-context', 'android');
      await _setProperty('force-window', 'yes');
      await _setProperty('android-surface-size', '${_width}x$_height');
      if (_disposed || _suspended) return;
      // An interrupted reply does not prove the native side rejected the wid.
      // From this point the decoder may be using its JNI global reference.
      _attachment = _Attachment.pending;
      await _setProperty('wid', '$wid');
      if (_disposed || _suspended) return;
      await _setProperty('vo', directOutput ? 'mediacodec_embed' : 'gpu');
      if (_disposed || _suspended) return;
      await _setProperty('vid', 'auto');
      _attachment = _Attachment.ready;
    } catch (_) {
      _failure = 'surface_attach_failed';
      rethrow;
    }
  }

  Future<bool> readFrame({required int serial}) async {
    if (_disposed ||
        _suspended ||
        serial != _openSerial ||
        _attachment != _Attachment.ready) {
      return false;
    }
    // A resize/open may be queued. Do not attribute an image from its previous
    // texture to a replacement surface, even if the asynchronous call finishes.
    final epoch = _epoch;
    final raw = await _channel.invokeMapMethod<Object?, Object?>('probe', {
      'owner': identityHashCode(this),
      'open_serial': serial,
      'epoch': epoch,
    });
    if (_disposed ||
        _suspended ||
        _attachment != _Attachment.ready ||
        serial != _openSerial ||
        epoch != _epoch ||
        raw == null) {
      return false;
    }
    final frame = NativeSurfaceFrame.fromMap(raw);
    if (!frame.belongsTo(serial: serial, surfaceEpoch: epoch)) return false;
    _lastFrame = frame;
    _failure = frame.reason;
    if (!frame.hasImage) return false;
    _view.confirmImage();
    return true;
  }

  @override
  Future<void> get waitUntilFirstFrameRendered =>
      _view.waitUntilFirstFrameRendered;

  @override
  Future<void> setSize({int? width, int? height}) async {
    // Output dimensions come from the decoder, not the screen's layout.
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A visible PiP or split-screen window can resume without taking focus.
    final suspend =
        state != AppLifecycleState.resumed &&
        state != AppLifecycleState.inactive;
    if (_disposed || suspend == _suspended) return;
    _suspended = suspend;
    onSuspensionChanged?.call(suspend);
    final serial = _openSerial;
    unawaited(
      _surfaces
          .run(() async {
            if (_disposed || suspend != _suspended || _openSerial < 0) return;
            if (!suspend) {
              if (_attachment != _Attachment.ready) await _replaceSurface();
              return;
            }
            await _detach();
            await _channel.invokeMethod<void>('dispose', {
              'owner': identityHashCode(this),
            });
            _view.id.value = id.value = null;
            _lastFrame = null;
          })
          .catchError((Object _) {
            if (_disposed || suspend != _suspended || serial != _openSerial) {
              return;
            }
            _failure = suspend
                ? 'surface_suspend_failed'
                : 'surface_resume_failed';
            if (!suspend) onOutputFailure?.call(serial);
          }),
    );
  }

  Future<void> dispose({bool replacing = false}) async {
    if (_disposed) return;
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    try {
      await _params?.cancel();
    } finally {
      // beginOpen already waits for initialization on this same queue. With
      // no open there is no reason to wait for an unavailable decoder.
      await _surfaces.run(() async {
        final owner = identityHashCode(this);
        Future<void> release() =>
            _channel.invokeMethod<void>('dispose', {'owner': owner});
        try {
          await _detach();
          if (id.value != null) await release();
        } catch (_) {
          // Only an acknowledged detach or actual destruction makes freeing
          // a borrowed Surface safe, even if the player has timed out.
          final native = player.platform;
          if (native is! NativePlayer) rethrow;
          native.afterNativeDestroy(release);
          // Do not attach another output to a decoder still using this one.
          if (replacing) rethrow;
        } finally {
          _view.dispose();
          id.dispose();
          rect.dispose();
          notifier.dispose();
        }
      });
    }
  }
}

final class _ImageSurfacePlatform extends PlatformVideoController {
  _ImageSurfacePlatform(Player player, bool gpu)
    : super(
        player,
        gpu
            ? const VideoControllerConfiguration(vo: 'gpu', hwdec: 'auto-safe')
            : const VideoControllerConfiguration(
                vo: 'mediacodec_embed',
                hwdec: 'mediacodec',
              ),
      );

  void confirmImage() {
    if (!waitUntilFirstFrameRenderedCompleter.isCompleted) {
      waitUntilFirstFrameRenderedCompleter.complete();
    }
  }

  @override
  Future<void> setSize({int? width, int? height}) async {}
}

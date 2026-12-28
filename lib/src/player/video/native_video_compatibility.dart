import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit_video/media_kit_video.dart';

/// Reads local video capabilities during app startup. No device
/// identifiers leave Android. Keep the media-kit decoder policy on phones.
final class NativeVideoCompatibility {
  static final instance = NativeVideoCompatibility();
  static const _channel = MethodChannel('app.anime.anime/video-compatibility');
  int _generation = 0;
  // Use the same emulator predicate as media_kit_video's Android GPU output.
  static const _video = MethodChannel('com.alexmercerind/media_kit_video');
  bool? _softwareDecode;
  bool? _directSurface;
  bool _physical = false;
  // Reproducible A/B control, not an unscoped way to enable emulator behavior
  // on a phone. Both auto/embed still require the native capability predicate.
  static const _outputOverride = String.fromEnvironment(
    'ZELUNA_ANDROID_VIDEO_OUTPUT',
    defaultValue: 'auto',
  );
  bool get usesDirectSurface => _directSurface == true;
  bool get usesGpuSurface =>
      _outputOverride == 'auto' &&
      _physical &&
      _directSurface == false &&
      _softwareDecode == false;

  VideoControllerConfiguration get configuration => usesDirectSurface
      ? const VideoControllerConfiguration(
          vo: 'mediacodec_embed',
          hwdec: 'mediacodec',
        )
      : VideoControllerConfiguration(
          hwdec: _softwareDecode == true ? 'no' : null,
        );

  /// Called only when the user copies diagnostics; never queried or uploaded
  /// as an identifier. Explicit allowlist prevents additional native fields.
  Future<Map<String, Object?>> diagnosticEnvironment() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const {};
    }
    try {
      final raw = await _channel
          .invokeMapMethod<String, dynamic>('playbackDiagnostics')
          .timeout(const Duration(seconds: 1), onTimeout: () => null);
      final reason = raw?['recent_exit_reason'];
      final age = raw?['recent_exit_age_min'];
      const reasons = {'crash', 'native_crash', 'anr', 'low_memory', 'signal'};
      const abis = {'arm64-v8a', 'armeabi-v7a', 'x86', 'x86_64', 'riscv64'};
      return {
        if (reasons.contains(reason) &&
            age is int &&
            age >= 0 &&
            age < 2880) ...{
          'recent_exit_reason': reason,
          'recent_exit_age_min': age,
        },
        if (raw?['android_api'] is int) 'android_api': raw!['android_api'],
        if (abis.contains(raw?['primary_abi']))
          'primary_abi': raw!['primary_abi'],
        'software_decoder': _softwareDecode == true && !usesDirectSurface,
        'video_output': usesDirectSurface ? 'mediacodec_embed' : 'gpu',
      };
    } on MissingPluginException {
      return const {};
    } on PlatformException {
      return const {};
    }
  }

  Future<void> initialize() async {
    final generation = ++_generation;
    _softwareDecode = null;
    _directSurface = null;
    _physical = false;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;

    Future<void> readFlag(
      String name,
      void Function(bool) apply, {
      MethodChannel channel = _channel,
    }) async {
      try {
        final value = await channel.invokeMethod<bool>(name);
        if (generation == _generation && value != null) apply(value);
      } on MissingPluginException {
        // Older hosts retain the default for this particular capability.
      } on PlatformException {
        // A failed query is not evidence for enabling a workaround.
      }
    }

    // Limit how long startup waits, not how long a native answer is valid.
    // A busy Android host can reply after the first second. Future players
    // should see that answer without changing an already attached surface.
    await Future.wait<void>([
      if (_outputOverride != 'gpu')
        readFlag('requiresDirectVideoSurface', (v) => _directSurface = v),
      readFlag('requiresSoftwareVideoDecode', (v) => _softwareDecode = v),
      if (_outputOverride == 'auto')
        readFlag('Utils.IsEmulator', (v) => _physical = !v, channel: _video),
    ]).timeout(const Duration(seconds: 1), onTimeout: () => const []);
  }
}

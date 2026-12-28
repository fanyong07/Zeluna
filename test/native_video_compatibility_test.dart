import 'dart:async';

import 'package:anime/src/player/video/native_video_compatibility.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('app.anime.anime/video-compatibility');
  const video = MethodChannel('com.alexmercerind/media_kit_video');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(video, (_) async => false);
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(video, null);
  });

  test('in-place GPU requires a physical host and both host checks', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    var emulated = false;
    var software = false;
    messenger.setMockMethodCallHandler(video, (call) async {
      expect(call.method, 'Utils.IsEmulator');
      return emulated;
    });
    final compatibility = NativeVideoCompatibility();
    await compatibility.initialize();
    expect(compatibility.usesGpuSurface, isFalse);
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'requiresSoftwareVideoDecode' && software;
    });
    await compatibility.initialize();
    expect(compatibility.usesGpuSurface, isTrue);
    expect(compatibility.usesDirectSurface, isFalse);
    emulated = true;
    await compatibility.initialize();
    expect(compatibility.usesGpuSurface, isFalse);
    emulated = false;
    software = true;
    await compatibility.initialize();
    expect(compatibility.usesGpuSurface, isFalse);
    software = false;
    messenger.setMockMethodCallHandler(video, null);
    await compatibility.initialize();
    expect(compatibility.usesGpuSurface, isFalse);
  });

  test(
    'user-requested diagnostic environment excludes device identifiers',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'playbackDiagnostics');
        return {
          'android_api': 34,
          'primary_abi': 'arm64-v8a',
          'serial': 'private-identifier',
          'recent_exit_reason': 'native_crash',
          'recent_exit_age_min': 12,
          'process_name': 'private-process',
          'description': 'private-description',
        };
      });
      final data = await NativeVideoCompatibility().diagnosticEnvironment();
      expect(data['android_api'], 34);
      expect(data['primary_abi'], 'arm64-v8a');
      expect(data['recent_exit_reason'], 'native_crash');
      expect(data['recent_exit_age_min'], 12);
      expect(data.toString(), isNot(contains('private')));
    },
  );

  test('unknown exit labels and out-of-window ages are not exported', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => {
        'recent_exit_reason': 'not-an-allowlisted-code',
        'recent_exit_age_min': 6,
        'primary_abi': 'private-data',
      },
    );
    final result = await NativeVideoCompatibility().diagnosticEnvironment();
    expect(result, isNot(contains('recent_exit_reason')));
    expect(result, isNot(contains('recent_exit_age_min')));
    expect(result, isNot(contains('primary_abi')));
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => {
        'recent_exit_reason': 'low_memory',
        'recent_exit_age_min': 99999,
      },
    );
    final stale = await NativeVideoCompatibility().diagnosticEnvironment();
    expect(stale, isNot(contains('recent_exit_reason')));
    expect(stale, isNot(contains('recent_exit_age_min')));
  });

  test(
    'affected Android runtime selects software decoding before video open',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.arguments, isNull);
        if (call.method == 'requiresDirectVideoSurface') return false;
        expect(call.method, 'requiresSoftwareVideoDecode');
        return true;
      });
      final compatibility = NativeVideoCompatibility();
      await compatibility.initialize();
      expect(compatibility.configuration.hwdec, 'no');
      // Keep GPU rendering; only the MediaCodec decoder is bypassed.
      expect(compatibility.configuration.enableHardwareAcceleration, isTrue);
    },
  );

  test(
    'only a positive native capability chooses the direct Surface output',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'requiresDirectVideoSurface') return true;
        if (call.method == 'requiresSoftwareVideoDecode') return true;
        return null;
      });
      final compatibility = NativeVideoCompatibility();
      await compatibility.initialize();
      expect(compatibility.usesDirectSurface, isTrue);
      expect(compatibility.configuration.vo, 'mediacodec_embed');
      expect(compatibility.configuration.hwdec, 'mediacodec');
    },
  );

  testWidgets(
    'late Surface confirmation survives the startup deadline',
    (tester) async {
      final direct = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'requiresDirectVideoSurface') return direct.future;
        return true;
      });
      final compatibility = NativeVideoCompatibility();
      var ready = false;
      final init = compatibility.initialize().then((_) => ready = true);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(ready, isTrue);
      expect(compatibility.usesDirectSurface, isFalse);
      expect(compatibility.configuration.hwdec, 'no');
      direct.complete(true);
      await tester.pump();
      await init;
      expect(compatibility.usesDirectSurface, isTrue);
      expect(compatibility.configuration.vo, 'mediacodec_embed');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'two slow flags share one startup budget and stay independent',
    (tester) async {
      final direct = Completer<bool>();
      final software = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        return call.method == 'requiresDirectVideoSurface'
            ? direct.future
            : software.future;
      });
      final compatibility = NativeVideoCompatibility();
      var ready = false;
      compatibility.initialize().then((_) => ready = true);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(ready, isTrue);
      expect(compatibility.configuration.hwdec, isNull);
      software.complete(true);
      direct.complete(false);
      await tester.pump();
      expect(compatibility.usesDirectSurface, isFalse);
      expect(compatibility.configuration.hwdec, 'no');
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'late flags cannot override a newer initialization',
    (tester) async {
      final stale = Completer<bool>();
      messenger.setMockMethodCallHandler(channel, (_) => stale.future);
      final compatibility = NativeVideoCompatibility();
      final old = compatibility.initialize();
      await tester.pump(const Duration(seconds: 2));
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      await compatibility.initialize();
      stale.complete(true);
      await tester.pump();
      await old;
      expect(compatibility.usesDirectSurface, isFalse);
      expect(compatibility.configuration.hwdec, isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  test('unaffected Android retains media-kit automatic decoding', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, (_) async => false);
    final compatibility = NativeVideoCompatibility();
    await compatibility.initialize();
    expect(compatibility.configuration.hwdec, isNull);
  });

  test(
    'desktop does not query the Android channel or change decoding',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (_) async {
        calls++;
        return true;
      });
      final compatibility = NativeVideoCompatibility();
      await compatibility.initialize();
      expect(calls, 0);
      expect(compatibility.configuration.hwdec, isNull);
    },
  );

  test('missing native channel does not prevent startup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final compatibility = NativeVideoCompatibility();
    await compatibility.initialize();
    expect(compatibility.configuration.hwdec, isNull);
  });

  test('platform failure does not prevent startup', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(
      channel,
      (_) async => throw PlatformException(code: 'unavailable'),
    );
    final compatibility = NativeVideoCompatibility();
    await compatibility.initialize();
    expect(compatibility.configuration.hwdec, isNull);
  });
}

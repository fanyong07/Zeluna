import 'package:anime/src/player/video/native_startup_audio_sync.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late NativeStartupAudioSync sync;
  setUp(() => sync = NativeStartupAudioSync()..begin());
  String? point(int position, int? audio, [int? correction = 0]) => sync.sample(
    positionMs: position,
    audioMs: audio,
    correctionMs: correction,
  );

  void startGap() {
    expect(sync.needsSample(200), isFalse);
    expect(sync.needsSample(600), isTrue);
    expect(point(600, null), isNull);
    expect(sync.needsSample(630), isFalse);
    expect(point(880, null), 'desync');
  }

  test('only the measured delivery labels enable clock sampling', () {
    for (final name in ['ryplay3', 'RYPLAY9']) {
      expect(
        NativeStartupAudioSync.mayHaveDelayedAudio(
          'https://v.$name.example/hls.m3u8',
        ),
        isTrue,
      );
    }
    for (final url in [
      'http://ryplay3.example/a',
      'https://v.ryplay39.example/a',
      'https://ryplay3.shared.example/ryplay9',
      'https://v.example/ryplay3',
      'file:///a',
    ]) {
      expect(NativeStartupAudioSync.mayHaveDelayedAudio(url), isFalse);
    }
  });

  test('a 4360 ms lead-in stays smooth until the clock has settled', () {
    startGap();
    expect(point(4120, null), isNull);
    expect(point(4360, 4380), isNull);
    expect(point(6160, 6190, 736), isNull);
    expect(point(14080, 14091, 3888), isNull);
    expect(point(16160, 16173, 4216), isNull);
    expect(point(18000, 18001, 4334), isNull);
    expect(point(18250, 18245, 4334), isNull);
    expect(point(18500, 18508, 4335), isNull);
    expect(point(18750, 18753, 4335), 'audio');
    expect(sync.observing, isFalse);
  });

  test('a delayed audio clock returns to audio only after convergence', () {
    startGap();
    expect(point(4850, null), isNull);
    expect(point(5300, 5310, 32), isNull);
    expect(point(6350, 6360, 450), isNull);
    expect(point(9100, 9120, 1500), isNull);
    expect(point(17300, 17315, 4848), isNull);
    expect(point(20250, 20260, 5195), isNull);
    expect(point(21200, 21207, 5213), isNull);
    expect(point(21450, 21456, 5215), isNull);
    expect(point(21700, 21714, 5216), isNull);
    expect(point(21940, 21950, 5217), 'audio');
    expect(sync.usingVideoClock, isFalse);
    expect(sync.observing, isFalse);
    expect(sync.end(), isNull);
  });

  test('normal audio, unknown correction and late events stay untouched', () {
    for (final input in [(700, 704, 0), (850, null, null), (2150, null, 0)]) {
      sync.begin();
      expect(point(input.$1, input.$2, input.$3), isNull);
      expect(sync.observing, isFalse);
      expect(sync.activated, isFalse);
    }
    sync.begin();
    expect(point(600, null), isNull);
    expect(point(880, 895), isNull);
    expect(sync.observing, isFalse);
    expect(sync.activated, isFalse);
  });

  test('seek, disposal, drift and missing audio restore the original mode', () {
    startGap();
    expect(sync.end(), 'audio');
    expect(sync.end(), isNull);
    expect(point(900, null), isNull);
    for (final input in [
      (7550, null, 0),
      (5100, 5520, 30),
      (5500, 5501, null),
      (30000, 30000, 0),
    ]) {
      sync.begin();
      startGap();
      expect(point(input.$1, input.$2, input.$3), 'audio');
      expect(sync.usingVideoClock, isFalse);
      expect(sync.end(), isNull);
    }
  });
}

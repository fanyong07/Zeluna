import 'package:anime/src/playback/anime_version_window.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only thirty real seconds of advancing playback count, once', () {
    final watch = AnimeVersionWindow();
    for (final rate in [0.5, 1.0, 2.0]) {
      watch.start(Duration.zero, Duration.zero);
      for (var i = 1; i <= 36; i++) {
        expect(
          watch.progress(
            Duration(milliseconds: (1000 * i * rate).round()),
            Duration(seconds: i),
            rate: rate,
          ),
          i == 30,
          reason: '$rate × at $i',
        );
      }
    }
  });
  test(
    'seeking, pauses, missing progress and changes of route reset a run',
    () {
      final watch = AnimeVersionWindow();
      bool add(int position, int time) =>
          watch.progress(Duration(seconds: position), Duration(seconds: time));
      expect(add(200, 100), isFalse);
      watch.start(Duration.zero, Duration.zero);
      for (var i = 0; i < 27; i++) {
        expect(add(i, i), isFalse);
      }
      expect(add(400, 27), isFalse);
      for (var i = 1; i < 8; i++) {
        expect(add(400 + i, 27 + i), isFalse);
      }
      watch.interrupt();
      for (var i = 0; i < 28; i++) {
        expect(add(407 + i, 75 + i), isFalse);
      }
      expect(add(435, 135), isFalse);
      for (var i = 1; i < 6; i++) {
        expect(add(435 + i, 135 + i), isFalse);
      }
      watch.start(const Duration(seconds: 40), const Duration(seconds: 141));
      for (var i = 1; i <= 35; i++) {
        expect(add(40 + i, 141 + i), i == 30);
      }
      watch.interrupt();
      for (var i = 0; i < 40; i++) {
        expect(add(100 + i, 200 + i), isFalse);
      }
    },
  );
  test('an open player showing a frozen frame is not a success', () {
    final watch = AnimeVersionWindow()..start(Duration.zero, Duration.zero);
    for (var i = 1; i <= 65; i++) {
      expect(
        watch.progress(const Duration(seconds: 1), Duration(seconds: i)),
        isFalse,
      );
    }
  });
}

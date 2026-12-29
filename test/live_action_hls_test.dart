import 'package:anime/src/player/video/native_video_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('manual seek on a verified Android HLS file', () {
    const target = Duration(minutes: 3);
    late NativeResumeSeekController control;
    late List<Duration> offsets;
    late List<Duration> seeks;
    late int serial;

    setUp(() {
      serial = 1;
      offsets = [];
      seeks = [];
      control = NativeResumeSeekController(
        readOpenSerial: () => serial,
        seek: (time) async => seeks.add(time),
        seekTimeout: const Duration(seconds: 8),
      );
    });
    tearDown(() => control.dispose());

    void drag() {
      control.arm(
        openSerial: serial,
        position: target,
        startRequested: true,
        segmented: true,
        scrubFrom: const Duration(minutes: 1),
        scrubPreroll: offsets.add,
      );
      control.handleProgress(target);
    }

    testWidgets('a truncated command echo is not the first decoded frame', (
      tester,
    ) async {
      const position = Duration(milliseconds: 4264159);
      final seconds = position.inMilliseconds / 1000;
      final echo = Duration(microseconds: (seconds * 1e6).truncate());
      expect(echo, position - const Duration(microseconds: 1));
      control.arm(
        openSerial: serial,
        position: position,
        startRequested: true,
        segmented: true,
        scrubFrom: const Duration(seconds: 11),
        scrubPreroll: offsets.add,
      );
      control.handleProgress(echo);
      expect(control.isPending, isTrue);
      control.handleProgress(position + const Duration(milliseconds: 3625));
      await tester.pump(const Duration(milliseconds: 20));
      expect(seeks, [position]);
      expect(offsets.single, const Duration(milliseconds: 10625));
      control.handleProgress(echo);
      expect(control.isPending, isTrue);
      control.handleProgress(position + const Duration(milliseconds: 42));
      expect(control.isPending, isFalse);
      expect(offsets.last, Duration.zero);
    });

    testWidgets('accepts small offsets without doing a second seek', (
      tester,
    ) async {
      drag();
      control.handleProgress(target + const Duration(milliseconds: 1800));
      await tester.pump(const Duration(milliseconds: 20));
      expect(control.isPending, isFalse);
      expect(seeks, isEmpty);
      expect(offsets, isEmpty);
    });

    testWidgets('repairs one late landing then releases the offset', (
      tester,
    ) async {
      drag();
      control.handleProgress(target + const Duration(milliseconds: 2900));
      await tester.pump(const Duration(milliseconds: 20));
      expect(control.setPreroll, isNull);
      expect(seeks, [target]);
      expect(offsets, [const Duration(milliseconds: 9900)]);
      control.handleProgress(target + const Duration(milliseconds: 60));
      await tester.pump(const Duration(seconds: 10));
      expect(offsets.last, Duration.zero);
      expect(offsets, hasLength(2));
      expect(seeks, [target]);
      expect(control.isPending, isFalse);
    });

    testWidgets('opening a new file cannot write through the old drag', (
      tester,
    ) async {
      drag();
      control.handleProgress(target + const Duration(seconds: 4));
      await tester.pump(const Duration(milliseconds: 20));
      expect(offsets, [const Duration(seconds: 11)]);
      serial++;
      control.arm(
        openSerial: serial,
        position: target,
        startRequested: true,
        segmented: true,
        publicVod: true,
      );
      control.handleProgress(target + const Duration(milliseconds: 1900));
      await tester.pump(const Duration(seconds: 10));
      expect(control.setPreroll, isNull);
      expect(control.isPending, isFalse);
      expect(seeks, [target]);
      expect(offsets, [const Duration(seconds: 11)]);
    });

    testWidgets('an abandoned seek resets only its own file', (tester) async {
      drag();
      control.handleProgress(target + const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(seconds: 10));
      expect(control.isPending, isFalse);
      expect(offsets, [const Duration(seconds: 10), Duration.zero]);
      expect(seeks, [target]);
    });
  });

  test('only checked live-action HLS can use the Android reader', () {
    bool admitted({
      String url = 'https://media.example.com/video/index.m3u8',
      String format = 'HLS',
      Map<String, String> headers = const {},
      bool verified = true,
      bool live = false,
      bool private = false,
    }) => NativePlaybackRequest(
      url: url,
      format: format,
      headers: headers,
      publicHttpOnly: true,
      verifiedLiveAction: verified,
      isLive: live,
      privateLibraryOrigin: private ? Uri.https('private.example.com') : null,
    ).useLiveActionHlsReader;
    expect(admitted(), isTrue);
    expect(
      admitted(
        headers: const {
          'Accept': '*/*',
          'Referer': 'https://site.example.com/',
        },
      ),
      isTrue,
    );
    for (final unsafe in [
      admitted(verified: false),
      admitted(live: true),
      admitted(private: true),
      admitted(format: 'MP4'),
      admitted(url: 'https://media.example.com/video.mp4'),
      admitted(url: 'https://media.example.com/index.m3u8?nonce=1'),
      admitted(url: 'https://media.example.com/api/v3/playlist/s.m3u8'),
      admitted(url: 'http://media.example.com/index.m3u8'),
      admitted(url: 'https://name@media.example.com/index.m3u8'),
      admitted(headers: const {'Authorization': 'example'}),
      admitted(headers: const {'Cookie': 'example'}),
      admitted(
        headers: const {'Referer': 'https://site.example.com/?q=example'},
      ),
      admitted(headers: const {'Origin': 'https://site.example.com'}),
    ]) {
      expect(unsafe, isFalse);
    }
  });
}

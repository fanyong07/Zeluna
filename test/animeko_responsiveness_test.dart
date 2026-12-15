import 'dart:async';

import 'package:anime/src/rules/animeko_webview_sniffer.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../integration_test/support/animeko_responsiveness_fixture.dart';

void main() {
  test(
    'an unnamed protocol or extension group cannot replace a media URL',
    () async {
      for (final pattern in [
        r'http(s?)://example[.]com/fixture[.](mp4|webm)',
        r'https?://(example[.]com)/fixture(\.mp4)',
        r'(?:http(s?)://)(example[.]com)/(fixture[.]mp4)',
      ]) {
        final paths = <String>[];
        final lines = await resolveFixturePage(
          page: fixtureVideoUrl,
          pattern: pattern,
          onRequest: paths.add,
        );
        expect(lines.single.url, fixtureVideoUrl);
        expect(lines.single.clientVerified, isTrue);
        expect(paths, isNot(contains('/s')));
        expect(paths, isNot(contains('/example.com')));
      }
    },
  );

  test(
    'URL capture still accepts a relative filename and protocol-relative path',
    () async {
      for (final url in [
        'fixture.mp4',
        '/fixture.mp4',
        '//example.com/fixture.mp4',
      ]) {
        final lines = await resolveFixturePage(
          page: 'movie="$url"',
          pattern: r'movie="([^"]+)"',
        );
        expect(lines.single.url, fixtureVideoUrl);
        expect(lines.single.clientVerified, isTrue);
      }
    },
  );

  test('a captured media URL outranks its entire player URL', () async {
    final paths = <String>[];
    final lines = await resolveFixturePage(
      page: 'https://example.com/watch?video=$fixtureVideoUrl',
      pattern: r'https://example.com/watch\?video=(https://[^ ]+)',
      onRequest: paths.add,
    );
    expect(lines.single.url, fixtureVideoUrl);
    expect(paths, isNot(contains('/watch')));
  });

  test(
    'a bare host match in a WebView URL preserves its path and query',
    () async {
      final lines = await resolveFixturePage(
        page: '$fixtureVideoUrl?quality=auto',
        pattern: r'(example[.]com)',
      );
      expect(lines.single.url, '$fixtureVideoUrl?quality=auto');
      expect(lines.single.clientVerified, isTrue);
    },
  );

  test('a host match in HTML is not itself an episode URL', () async {
    final lines = await resolveFixturePage(
      page:
          '<link href="https://example.com/style.css">'
          '{"url":"$fixtureVideoUrl"}',
      pattern: r'(example[.]com)',
    );
    expect(lines.single.url, fixtureVideoUrl);
    expect(lines.single.clientVerified, isTrue);
  });

  test(
    'greedy player branch still resolves a configured video when present',
    () async {
      final lines = await resolveFixturePage(
        page:
            '<a href="https://example.com/wrong.mp4"></a>'
            'https://example.com/player/?url=$fixtureVideoUrl',
      );
      expect(lines.single.url, fixtureVideoUrl);
      expect(lines.single.clientVerified, isTrue);
    },
  );

  test(
    'a bare asset extension group cannot replace a nested player path',
    () async {
      final paths = <String>[];
      final lines = await resolveFixturePage(
        page: '<iframe src="https://example.com/nested">',
        pattern: '',
        nestedPattern: r'http(s?)://example[.]com/nested',
        nestedPage: '{"url":"$fixtureVideoUrl"}',
        onRequest: paths.add,
      );
      expect(lines.single.url, fixtureVideoUrl);
      expect(paths, contains('/nested'));
      expect(paths, isNot(contains('/s')));
    },
  );

  test(
    'long playback page keeps the event loop responsive and finds the fallback',
    () async {
      final padding = 'x' * 54000;
      final body = '<script>$padding</script>{"url":"$fixtureVideoUrl"}';
      final watch = Stopwatch()..start();
      var last = 0;
      var longest = 0;
      void sample() {
        final now = watch.elapsedMilliseconds;
        if (now - last > longest) longest = now - last;
        last = now;
      }

      final pulse = Timer.periodic(
        const Duration(milliseconds: 20),
        (_) => sample(),
      );
      addTearDown(pulse.cancel);
      final lines = await resolveFixturePage(page: body);
      sample();
      expect(lines.single.url, fixtureVideoUrl);
      expect(lines.single.clientVerified, isTrue);
      expect(
        longest,
        lessThan(500),
        reason: 'main isolate blocked for $longest ms',
      );
    },
  );

  test('a slow selector does not mask a configured nested player', () async {
    final padding = 'x' * 54000;
    final paths = <String>[];
    final lines = await resolveFixturePage(
      page: '<div>$padding</div><iframe src="/nested">',
      pattern: r'.+embed/\?movie=(?<v>.+)',
      nestedPattern: r'iframe src="(?<url>[^"]+)"',
      nestedPage: '<script>$padding</script>{"url":"$fixtureVideoUrl"}',
      onRequest: paths.add,
    );
    expect(lines.single.clientVerified, isTrue);
    expect(lines.single.url, fixtureVideoUrl);
    expect(paths.where((s) => s == '/nested'), hasLength(1));
  });

  test(
    'configured capture outranks unrelated links and malformed rules fall back',
    () async {
      const page =
          '<a href="https://example.com/wrong.mp4"></a>'
          '<span>source="$fixtureVideoUrl"</span>';
      final selected = await resolveFixturePage(
        page: page,
        pattern: r'source="(?<v>[^"]+)"',
      );
      expect(selected.single.url, fixtureVideoUrl);
      expect(selected.single.clientVerified, isTrue);
      final invalid = await resolveFixturePage(
        page: '{"url":"$fixtureVideoUrl"}',
        pattern: '[',
      );
      expect(invalid.single.clientVerified, isTrue);
    },
  );

  test(
    'cancelling a batch retires queued/running matches without probing',
    () async {
      final token = RulePlaybackCancellationToken();
      final ready = Completer<void>();
      final padding = 'x' * 54000;
      final page = '<script>$padding</script>{"url":"$fixtureVideoUrl"}';
      final paths = <String>[];
      final work = Future.wait(
        List.generate(
          8,
          (_) => resolveFixturePage(
            page: page,
            pattern: r'.+embed/\?movie=(?<v>.+)',
            cancellation: token,
            onRequest: (path) {
              paths.add(path);
              if (path == '/play' && !ready.isCompleted) ready.complete();
            },
          ),
        ),
      );
      await ready.future.timeout(const Duration(seconds: 3));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      token.cancel();
      final results = await work.timeout(const Duration(seconds: 1));
      expect(
        results.expand((v) => v),
        isEmpty,
        reason: 'A cancellation must not create unavailable history',
      );
      expect(paths, isNot(contains('/fixture.mp4')));
      final next = await resolveFixturePage(
        page: 'source="$fixtureVideoUrl"',
        pattern: r'source="(?<v>[^"]+)"',
      );
      expect(next.single.clientVerified, isTrue);
    },
  );

  test(
    'WebView ignores script assets and parses a long response off the UI',
    () async {
      final fake = _Sniffer();
      final lines = await resolveFixturePage(
        page: '<html></html>',
        pattern: r'.+embed/\?movie=(?<v>.+)',
        sniffer: fake,
      );
      expect(fake.script, isNull);
      expect(fake.token?.isCancelled, isTrue);
      expect(lines.single.clientVerified, isTrue);
      expect(lines.single.url, fixtureVideoUrl);
    },
  );
}

class _Sniffer implements AnimekoWebViewSniffer {
  @override
  bool get supported => true;
  RulePlaybackCancellationToken? token;
  String? script;

  @override
  Future<AnimekoWebViewSniffResult?> sniff(
    AnimekoWebViewSniffRequest request,
  ) async {
    token = request.cancellationToken;
    final base = request.pageUrl.toString();
    script = await request.matchVideo('https://example.com/player.js', base);
    final padding = 'x' * 54000;
    final text = '<div>$padding</div>{"url":"$fixtureVideoUrl"}';
    return AnimekoWebViewSniffResult(
      videoUrl: await request.matchVideo(text, base),
    );
  }
}

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'recovery does not retry a failed request under another source label',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final primary = _line('primary', 'source-a');
      final alias = _line(
        'alias',
        'source-b',
        url: primary.url,
        clientVerified: true,
      );
      final backup = _line('backup', 'source-c');
      final inventory = [primary, alias, backup];
      expect(
        controller.nextPlayableLine(currentLine: primary, lines: inventory),
        same(backup),
      );
      controller.markFailure(primary, definitive: true);
      expect(
        controller.nextPlayableLine(currentLine: backup, lines: inventory),
        isNull,
      );
      expect(inventory, [primary, alias, backup]);
    },
  );

  test(
    'different request headers and signed URLs remain valid alternatives',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final primary = _line('primary', 'source-a');
      final referer = _line(
        'ref',
        'source-b',
        url: primary.url,
        headers: const {'Referer': 'https://example.invalid/alternate'},
      );
      final signed = _line('signed', 'source-c', url: '${primary.url}?v=2');
      for (final alternative in [referer, signed]) {
        expect(
          controller.nextPlayableLine(
            currentLine: primary,
            lines: [primary, alternative],
          ),
          same(alternative),
        );
      }
    },
  );

  test(
    'recovery prefers on-device verified backup before stale server order',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line('current', 'source-a');
      final stale = _line('stale', 'source-b', cacheState: 'stale');
      final checked = _line('checked', 'source-c', clientVerified: true);
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, checked],
        ),
        same(checked),
      );
    },
  );

  test(
    'recovery skips a stale route when a fresh backup can open immediately',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final current = _line('playing', 'source-a');
      final stale = _line('stale', 'source-b', cacheState: 'stale');
      final fresh = _line('fresh', 'source-c', cacheState: 'fresh');
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, fresh],
        ),
        same(fresh),
      );
      controller.markFailure(fresh, definitive: true);
      expect(
        controller.nextPlayableLine(
          currentLine: current,
          lines: [current, stale, fresh],
        ),
        same(stale),
      );
    },
  );

  test(
    'inventory replacement cannot revive a failed request under a new id',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final failed = _line('failed', 'source-a');
      final current = _line('current', 'source-b');
      final alias = _line('alias', 'source-c', url: failed.url);
      final fresh = _line('fresh', 'source-d');
      controller.markFailure(failed, definitive: true);
      PlaybackLine? next() => controller.nextPlayableLine(
        currentLine: current,
        lines: [current, alias, fresh],
      );
      expect(next(), same(fresh));
      controller.clearFailures();
      expect(next(), same(alias));
    },
  );

  test(
    'a resume seek alone cannot restore the retry budget, steady play can',
    () {
      final controller = PlaybackLineController();
      addTearDown(controller.dispose);
      final line = _line('line', 'provider');
      expect(controller.markFailure(line), isFalse);
      controller.onFirstFrame(line.id, Duration.zero);
      controller.onProgress(line.id, const Duration(seconds: 90));
      expect(controller.failureCounts[line.id], 1);
      for (var second = 91; second <= 100; second++) {
        controller.onProgress(line.id, Duration(seconds: second));
      }
      expect(controller.markFailure(line), isFalse);
    },
  );

  test('one runtime failure retries before the line is quarantined', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final line = _line('line-a', 'provider-a');

    expect(controller.markFailure(line), isFalse);
    expect(controller.failedLineIds, isEmpty);
    expect(controller.markFailure(line), isTrue);
    expect(controller.failedLineIds, contains(line.id));

    controller.clearFailure(line.id);
    expect(controller.failureCounts, isEmpty);
    expect(controller.failedLineIds, isEmpty);
  });

  test(
    'source priority chooses a healthy preferred provider before latency',
    () {
      final controller = PlaybackLineController()
        ..preferredProviderId = 'provider-b';
      addTearDown(controller.dispose);
      final first = _line('line-a', 'provider-a', latencyMs: 10);
      final preferred = _line('line-b', 'provider-b', latencyMs: 500);
      final third = _line('line-c', 'provider-c', latencyMs: 20);

      expect(
        controller.preferredPlayableLine([first, preferred, third]),
        same(preferred),
      );
      controller.failedLineIds.add(preferred.id);
      expect(
        controller.nextPlayableLine(
          currentLine: first,
          lines: [first, preferred, third],
        ),
        same(third),
      );
    },
  );

  test('a failed background probe cannot replace loaded healthy media', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final current = _line('line-a', 'provider-a');
    final rejected = _line(
      'line-a',
      'provider-a',
      available: false,
      serverVerified: false,
    );

    final preserved = controller.preserveLoadedLineIfProbeDisagrees(
      lines: [rejected],
      currentLine: current,
      loadedUrl: current.url,
      playbackFailed: false,
    );

    expect(preserved.single, same(current));
  });

  test('exhausted lines stay quarantined until an explicit refresh', () {
    final controller = PlaybackLineController();
    addTearDown(controller.dispose);
    final first = _line('line-a', 'provider-a');
    final second = _line('line-b', 'provider-b');

    expect(controller.markFailure(first, definitive: true), isTrue);
    expect(controller.markFailure(second, definitive: true), isTrue);
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [first, second]),
      isNull,
    );

    controller.clearFailures();
    expect(
      controller.nextPlayableLine(currentLine: first, lines: [first, second]),
      same(second),
    );
  });
}

PlaybackLine _line(
  String id,
  String providerId, {
  String? url,
  Map<String, String> headers = const {},
  int latencyMs = 30,
  bool available = true,
  bool serverVerified = true,
  bool clientVerified = false,
  String cacheState = 'unknown',
}) {
  return PlaybackLine(
    id: id,
    episodeId: 1,
    providerId: providerId,
    providerName: providerId,
    title: id,
    quality: '1080p',
    url: url ?? 'https://example.invalid/$id.m3u8',
    headers: headers,
    format: 'HLS',
    available: available,
    serverVerified: serverVerified,
    clientVerified: clientVerified,
    cacheState: cacheState,
    latency: Duration(milliseconds: latencyMs),
  );
}

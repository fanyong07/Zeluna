import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/lines/manual_line_switch.dart';
import 'package:flutter_test/flutter_test.dart';

PlaybackLine _row(
  String label, {
  int episode = 42,
  String? path,
  String header = 'test',
  DateTime? expiresAt,
}) => PlaybackLine(
  id: 'shared-row',
  providerId: 'shared-provider',
  providerName: label,
  sourceName: label,
  episodeId: episode,
  title: '',
  quality: '1080P',
  format: 'MP4',
  url: 'https://example.invalid/${path ?? label}.mp4',
  headers: {'X-Client': header},
  available: true,
  clientVerified: true,
  animeMirror: true,
  animeEpisodeMirror: true,
  expiresAt: expiresAt,
);

void main() {
  final a = _row('源A');
  final b = _row('源B-2');
  final c = _row('源C');
  const start = Duration(seconds: 60);
  late DateTime now;
  late ManualLineSwitch change;

  void open(PlaybackLine line, int serial, {bool decoded = true}) {
    change.opened(line: line, intent: 1, serial: serial, position: start);
    if (decoded) {
      change.firstFrame(line: line, intent: 1, serial: serial, position: start);
    }
  }

  ManualLineSwitchResult? tick(
    PlaybackLine line,
    int ms, {
    int serial = 5,
    int intent = 1,
    int delta = 500,
    double rate = 1,
    bool playing = true,
    bool buffering = false,
    bool seeking = false,
  }) {
    now = now.add(Duration(milliseconds: delta));
    return change.progress(
      line: line,
      serial: serial,
      intent: intent,
      position: start + Duration(milliseconds: ms),
      playing: playing,
      buffering: buffering,
      seeking: seeking,
      rate: rate,
    );
  }

  ManualLineSwitchResult? play(PlaybackLine line, int serial) {
    for (var i = 1; i < 4; i++) {
      expect(tick(line, 500 * i, serial: serial), isNull);
    }
    return tick(line, 2000, serial: serial);
  }

  setUp(() {
    now = DateTime.utc(2026);
    change = ManualLineSwitch(now: () => now)
      ..begin(previous: a, target: b, intent: 1, position: start);
  });

  test('a clock without a decoded frame cannot confirm the tapped row', () {
    open(b, 5, decoded: false);
    expect(play(b, 5), isNull);
    change.firstFrame(line: b, intent: 1, serial: 5, position: start);
    expect(tick(b, 0), isNull);
    expect(tick(b, 500), isNull);
    expect(tick(b, 1000), isNull);
    // Duplicate first-frame notifications and inventory metadata are harmless.
    change.firstFrame(line: b, intent: 1, serial: 5, position: start);
    final refreshed = b.withEvidence(quality: '4K');
    expect(tick(refreshed, 1500), isNull);
    final result = tick(refreshed, 2000)!;
    expect(result.targetPlayed, isTrue);
    expect(result.message, '已切换至 源B-2');
    expect(change.pending, isFalse);
    expect(change.previous, isNull);
    expect(change.target, isNull);
    expect(tick(b, 2500), isNull);
    change.begin(previous: a, target: b, intent: 1, position: start);
    expect(change.pending, isFalse);
  });

  test('recovery names the actual route, never the last tapped row', () {
    open(b, 5);
    expect(tick(b, 500), isNull);
    open(a, 6);
    change.firstFrame(line: b, intent: 1, serial: 5, position: start);
    expect(tick(b, 900, serial: 5, delta: 0), isNull);
    final result = play(a, 6)!;
    expect(result.targetPlayed, isFalse);
    expect(result.outcome, ManualLineSwitchOutcome.previous);
    expect(result.message, '源B-2 未能续播，已回到源A');
  });

  test('A to B to A to C reports only C after C advances', () {
    open(b, 5, decoded: false);
    open(a, 6);
    expect(tick(a, 500, serial: 6), isNull);
    open(c, 7);
    final result = play(c, 7)!;
    expect(result.targetPlayed, isFalse);
    expect(result.outcome, ManualLineSwitchOutcome.alternative);
    expect(result.message, '源B-2 未能续播，已改用源C');
  });

  test('different requests with the same label identify the backup', () {
    final sameName = _row('源B-2', path: 'other-edition');
    open(b, 5, decoded: false);
    open(sameName, 6);
    expect(play(sameName, 6)!.message, '源B-2 未能续播，已改用另一条源B-2');
  });

  test('source addresses cannot appear in either part of the message', () {
    final selected = _row('https://private.example/path?ticket=redacted');
    final replacement = _row('backup.example/path?ticket=hidden');
    change = ManualLineSwitch(now: () => now)
      ..begin(previous: a, target: selected, intent: 1, position: start);
    open(selected, 5, decoded: false);
    open(replacement, 6);
    expect(play(replacement, 6)!.message, '所选线路未能续播，已改用备线');
  });

  for (final other in [
    _row('源B-2', header: 'new'),
    _row('源B-2', path: 'other'),
    _row('源X', path: '源B-2'),
  ].indexed) {
    test('a different request or source slot is not B (${other.$1})', () {
      open(b, 5);
      open(other.$2, 6);
      expect(play(other.$2, 6)!.targetPlayed, isFalse);
    });
  }

  test('same-route decoder retry starts a fresh run of the target', () {
    open(b, 5);
    expect(tick(b, 500), isNull);
    open(b, 6);
    expect(play(b, 6)!.targetPlayed, isTrue);
  });

  test('an automatic return to B after abandoning B is still recovery', () {
    open(b, 5, decoded: false);
    open(c, 6, decoded: false);
    open(b, 7);
    expect(play(b, 7)!.targetPlayed, isFalse);
  });

  test('a newer intent retires the old media and ignores its late events', () {
    open(b, 5);
    change.begin(previous: a, target: c, intent: 2, position: start);
    change.opened(line: c, intent: 2, serial: 6, position: start);
    change.firstFrame(line: c, intent: 2, serial: 6, position: start);
    open(b, 5);
    expect(tick(b, 500, delta: 0), isNull);
    expect(change.target, same(c));
    for (var i = 1; i <= 4; i++) {
      final result = tick(c, i * 500, serial: 6, intent: 2);
      expect(result?.targetPlayed, i == 4 ? isTrue : isNull);
    }
  });

  test('a seek, buffering or pause cannot fake continuous playback', () {
    open(b, 5);
    expect(tick(b, 500), isNull);
    expect(tick(b, 1000, playing: false), isNull);
    expect(tick(b, 1500, buffering: true), isNull);
    expect(tick(b, 2000, seeking: true), isNull);
    for (var i = 0; i < 15; i++) {
      expect(tick(b, 60000 + 500 * i), isNull);
    }
    change.cancel();
    open(b, 6);
    expect(play(b, 6), isNull);
  });

  test(
    'buffering near the end of a valid landing restarts the evidence window',
    () {
      open(b, 5);
      expect(tick(b, 500), isNull);
      expect(tick(b, 1000), isNull);
      expect(tick(b, 1500), isNull);
      expect(tick(b, 1500, buffering: true), isNull);
      expect(tick(b, 2000), isNull);
      expect(tick(b, 2500), isNull);
      expect(tick(b, 3000), isNull);
      expect(tick(b, 3000, buffering: true), isNull);
      for (var ms = 3000; ms < 5000; ms += 500) {
        expect(tick(b, ms), isNull);
      }
      expect(tick(b, 5000)?.targetPlayed, isTrue);
    },
  );

  test('the initial seek must land within 2.5s before motion counts', () {
    open(b, 5, decoded: false);
    change.firstFrame(line: b, intent: 1, serial: 5, position: Duration.zero);
    for (var i = 0; i <= 4; i++) {
      expect(tick(b, 2500 + i * 500), isNull);
    }
    expect(tick(b, 0), isNull);
    expect(play(b, 5)!.targetPlayed, isTrue);
  });

  test('one clock jump or repeated frozen ticks do not prove motion', () {
    open(b, 5);
    expect(tick(b, 2000, delta: 20), isNull);
    for (var i = 0; i < 9; i++) {
      expect(tick(b, 2000), isNull);
    }
  });

  test('continuous media time is normalized for the playback speed', () {
    open(b, 5);
    for (var i = 1; i <= 4; i++) {
      final result = tick(b, i * 1000, rate: 2);
      expect(result?.targetPlayed, i == 4 ? isTrue : isNull);
    }
  });

  test(
    'another episode, a cancelled intent and expired retries cannot win',
    () {
      open(b, 5);
      open(_row('源B-2', episode: 43), 6);
      expect(change.pending, isFalse);
      expect(play(b, 5), isNull);
      change.begin(previous: a, target: b, intent: 2, position: start);
      now = now.add(const Duration(minutes: 5));
      expect(change.pending, isFalse);
      change.begin(previous: a, target: b, intent: 3, position: start);
      change.cancel();
      change.opened(line: b, intent: 3, serial: 8, position: start);
      expect(change.pending, isFalse);
    },
  );

  test('an expired target cannot receive credit from late progress', () {
    final expired = _row(
      '源B-2',
      expiresAt: now.add(const Duration(seconds: 1)),
    );
    open(expired, 5);
    expect(play(expired, 5), isNull);
    open(a, 6);
    expect(play(a, 6)!.targetPlayed, isFalse);
  });
}

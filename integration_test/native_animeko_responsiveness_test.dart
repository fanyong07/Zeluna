import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'support/animeko_responsiveness_fixture.dart';

// Opt-in .qa app: no account, real provider, WebView or external network.
// Exercise the same public resolver and media checks as playback while the
// Flutter UI continues to receive touch events and schedule frames.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('slow video rules cannot stall interaction or other routes', (
    tester,
  ) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: FilledButton(
              onPressed: () => taps++,
              child: const Text('Zeluna QA · 线路响应测试'),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final padding = 'x' * 54000;
    final page = '<script>$padding</script>{"url":"$fixtureVideoUrl"}';
    final watch = Stopwatch()..start();
    var last = 0;
    var longest = 0;
    var pulses = 0;
    void sample() {
      final now = watch.elapsedMilliseconds;
      if (now - last > longest) longest = now - last;
      last = now;
      pulses++;
    }

    final pulse = Timer.periodic(
      const Duration(milliseconds: 16),
      (_) => sample(),
    );
    addTearDown(pulse.cancel);
    final times = <int>[];
    // Alternate the optimized common rule and an arbitrary slow expression
    // to exercise both the fast path and worker cancellation on the device.
    const slowUnrecognized = r'.+embed/\?movie=(?<v>.+)';
    var verified = 0;
    for (var round = 0; round < 4; round++) {
      final start = watch.elapsedMilliseconds;
      final lookup =
          resolveFixturePage(
            page: page,
            pattern: round.isEven ? slowVideoPattern : slowUnrecognized,
          ).then((lines) {
            times.add(watch.elapsedMilliseconds - start);
            return lines;
          });
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tap(find.byType(FilledButton));
      await tester.pump(const Duration(milliseconds: 30));
      final lines = await lookup;
      sample();
      expect(lines.single.url, fixtureVideoUrl);
      if (lines.single.clientVerified) verified++;
    }
    final cancel = RulePlaybackCancellationToken();
    final inFlight = resolveFixturePage(
      page: page,
      pattern: slowUnrecognized,
      cancellation: cancel,
    );
    await tester.pump(const Duration(milliseconds: 50));
    final cancelledAt = watch.elapsedMilliseconds;
    cancel.cancel();
    expect(await inFlight, isEmpty);
    final cancelMs = watch.elapsedMilliseconds - cancelledAt;
    final next = await resolveFixturePage(
      page: 'src="$fixtureVideoUrl"',
      pattern: r'src="(?<v>[^"]+)"',
    );
    sample();
    pulse.cancel();
    final report = <String, Object?>{
      'platform': Platform.operatingSystem,
      'fixture_chars': page.length,
      'resolve_ms': times,
      'max_ui_gap_ms': longest,
      'pulses': pulses,
      'taps': taps,
      'verified': verified,
      'cancel_ms': cancelMs,
      'next_verified': next.single.clientVerified,
    };
    debugPrint('NATIVE_RULE_RESPONSE ${jsonEncode(report)}');
    binding.reportData = report;
    expect(longest, lessThan(500));
    expect(cancelMs, lessThan(500));
    expect(taps, 4);
    expect(verified, 4);
    expect(next.single.clientVerified, isTrue);
    expect(tester.takeException(), isNull);
  });
}

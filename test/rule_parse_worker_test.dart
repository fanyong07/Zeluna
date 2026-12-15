import 'dart:isolate';

import 'package:anime/src/rules/rule_parse_worker.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:flutter_test/flutter_test.dart';

int _identity(int n) => n;
int _broken(int n) => throw const FormatException('bad rule');

// Keep the worker busy long enough to force timeout/cancellation. The upper
// bound also makes this safe if the VM ignores an isolate termination request.
int _busy(SendPort port) {
  port.send(true);
  final clock = Stopwatch()..start();
  while (clock.elapsedMilliseconds < 4000) {
    // Synchronous parser work, with no event-loop turns.
  }
  return 1;
}

void main() {
  test('timeout and malformed pages do not poison later parses', () async {
    final port = ReceivePort();
    addTearDown(port.close);
    expect(await parseRulePage(_broken, 0, cancellation: null), isNull);
    expect(
      await parseRulePage(
        _busy,
        port.sendPort,
        cancellation: null,
        budget: const Duration(milliseconds: 150),
      ),
      isNull,
    );
    expect(await parseRulePage(_identity, 7, cancellation: null), 7);
  });

  test(
    'queued cancellations, overflow and retiring workers free capacity',
    () async {
      final port = ReceivePort();
      addTearDown(port.close);
      final token = RulePlaybackCancellationToken();
      addTearDown(token.cancel);
      final running = [
        for (var i = 0; i < 3; i++)
          parseRulePage(
            _busy,
            port.sendPort,
            cancellation: token,
            budget: const Duration(seconds: 6),
          ),
      ];
      await port.take(3).toList().timeout(const Duration(seconds: 3));
      final waitingToken = RulePlaybackCancellationToken();
      addTearDown(waitingToken.cancel);
      final waiting = [
        for (var i = 0; i < 48; i++)
          parseRulePage(_identity, i, cancellation: waitingToken),
      ];
      expect(await parseRulePage(_identity, 49, cancellation: null), isNull);
      waitingToken.cancel();
      expect(await Future.wait(waiting), everyElement(isNull));
      expect(
        await parseRulePage(_identity, 0, cancellation: waitingToken),
        isNull,
      );
      final survivors = [
        for (var i = 10; i <= 12; i++)
          parseRulePage(_identity, i, cancellation: null),
      ];
      token.cancel();
      expect(await Future.wait(running), everyElement(isNull));
      expect(await Future.wait(survivors), [10, 11, 12]);
    },
  );
}

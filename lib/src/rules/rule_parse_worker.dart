import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:flutter/foundation.dart';

import 'rule_playback_cancellation.dart';

// All resolvers share a small CPU budget. Starting one isolate per active
// network request (or every resource in a WebView) can starve the UI too.
const _parallelism = 3;
const _maxWaiting = 48;
int _running = 0;
final _waiting = Queue<void Function()>();

/// Only pass a top-level parser and plain data, never an HTTP client, a
/// controller or a closure over a lookup. A Future.timeout on the UI isolate
/// cannot interrupt a synchronous regexp. A timed-out worker is killed and
/// keeps its concurrency slot until the VM acknowledges its exit.
Future<R?> parseRulePage<I, R>(
  R? Function(I) parser,
  I input, {
  required RulePlaybackCancellationToken? cancellation,
  Duration budget = const Duration(milliseconds: 750),
}) {
  if (cancellation?.isCancelled == true || budget <= Duration.zero) {
    return Future.value(null);
  }
  // Dart isolates are unavailable on web. The web resolver limits rule
  // matching separately; never retry a failed native spawn on the UI isolate.
  if (kIsWeb) return Future.sync(() => parser(input));
  if (_waiting.length >= _maxWaiting) return Future.value(null);

  final result = Completer<R?>();
  Isolate? worker;
  Timer? timer;
  void Function()? unlink;
  late final void Function() start;

  void complete(R? value) {
    if (result.isCompleted) return;
    timer?.cancel();
    unlink?.call();
    result.complete(value);
  }

  void cancel() {
    _waiting.remove(start);
    complete(null);
    worker?.kill(priority: Isolate.immediate);
  }

  Future<void> execute() async {
    final replies = ReceivePort();
    try {
      worker = await Isolate.spawn(
        _parse<I, R>,
        (replies.sendPort, parser, input),
        onExit: replies.sendPort,
        onError: replies.sendPort,
        debugName: 'zeluna-rule-parse',
      );
      if (result.isCompleted) worker!.kill(priority: Isolate.immediate);
      final reply = await replies.first;
      if (reply is (R,)) complete(reply.$1);
    } catch (_) {
      // A malformed page, an unavailable worker or an unsendable result is
      // a local miss, not a reason to log the page or stop other providers.
    } finally {
      replies.close();
      complete(null);
      _running--;
      if (_waiting.isNotEmpty) _waiting.removeFirst()();
    }
  }

  start = () {
    _running++;
    timer?.cancel();
    timer = Timer(budget, cancel);
    unawaited(execute());
  };
  unlink = cancellation?.register(cancel);
  if (_running < _parallelism) {
    start();
  } else {
    _waiting.add(start);
    timer = Timer(const Duration(seconds: 1), cancel);
  }
  return result.future;
}

void _parse<I, R>((SendPort, R? Function(I), I) job) {
  final (port, parser, input) = job;
  try {
    final result = parser(input);
    Isolate.exit(port, (result,));
  } catch (_) {
    // Do not forward exceptions containing rule expressions or page contents.
    Isolate.exit();
  }
}

import 'dart:async';

/// A queued check can stop independently of other subscribers to its producer.
abstract interface class ProbeCancellation {
  bool get isCancelled;
  void Function() register(void Function() onCancel);
}

final class _WaitingProbe {
  _WaitingProbe(this.host);

  final String host;
  final ready = Completer<bool>();
}

/// One admission queue for a catalogue episode. Changing the panel's budget
/// never restarts an active request or releases its slot prematurely.
final class MediaProbeBudget {
  MediaProbeBudget({
    int limit = 4,
    this.panelOpen = false,
    this.schedulesTimings = false,
  }) : _limit = limit.clamp(1, 12);

  static int _nextGeneration = 0;
  int _generation = ++_nextGeneration;
  int _limit;
  bool panelOpen;
  bool schedulesTimings;
  bool _disposed = false;
  bool _scheduled = false;
  int _running = 0;
  final _hosts = <String, int>{};
  final _opens = <_WaitingProbe>[];
  final _checks = <_WaitingProbe>[];

  /// Unique even when a new player starts on the same network and episode.
  int get generation => _generation;
  bool get disposed => _disposed;
  bool get allowExtraAnimeSample => panelOpen && _limit >= 8 && !_disposed;
  int get limit => _limit;
  set limit(int value) {
    _limit = value.clamp(1, 12);
    _schedule();
  }

  Future<T?> run<T extends Object>(
    String host,
    ProbeCancellation token,
    Future<T> Function() work, {
    bool foreground = false,
  }) async {
    if (_disposed || token.isCancelled) return null;
    final epoch = _generation;
    final key = host.toLowerCase().replaceFirst(_trailingDot, '');
    final queue = foreground ? _opens : _checks;
    final entry = _WaitingProbe(key);
    queue.add(entry);
    final detach = token.register(() {
      if (queue.remove(entry)) entry.ready.complete(false);
    });
    _schedule();
    final admitted = await entry.ready.future;
    detach();
    if (!admitted) return null;
    try {
      if (epoch != _generation || token.isCancelled) return null;
      final result = await work();
      return epoch == _generation && !token.isCancelled ? result : null;
    } finally {
      _running--;
      final count = _hosts[key]! - 1;
      if (count == 0) {
        _hosts.remove(key);
      } else {
        _hosts[key] = count;
      }
      _schedule();
    }
  }

  static final _trailingDot = RegExp(r'\.$');

  // A busy host must not head-of-line block another origin. Give an
  // independent route a turn before a second request to an active host.
  _WaitingProbe? _next(List<_WaitingProbe> queue) {
    var fallback = -1;
    for (var i = 0; i < queue.length; i++) {
      final count = _hosts[queue[i].host] ?? 0;
      if (count == 0) return queue.removeAt(i);
      if (count < 2 && fallback < 0) fallback = i;
    }
    return fallback < 0 ? null : queue.removeAt(fallback);
  }

  // Collect the current batch before choosing hosts. Four adjacent entries
  // in a mirror list often describe only one or two independent origins.
  void _schedule() {
    if (_scheduled ||
        _disposed ||
        _running >= _limit ||
        _opens.isEmpty && _checks.isEmpty) {
      return;
    }
    _scheduled = true;
    scheduleMicrotask(_pump);
  }

  void _pump() {
    _scheduled = false;
    while (!_disposed && _running < _limit) {
      final next = _next(_opens) ?? _next(_checks);
      if (next == null) return;
      _hosts[next.host] = (_hosts[next.host] ?? 0) + 1;
      _running++;
      next.ready.complete(true);
    }
  }

  /// The old connection's results are no longer evidence. Running work
  /// still occupies its slot until the caller's cancellation has settled.
  void invalidate() {
    _generation = ++_nextGeneration;
    for (final queue in [_opens, _checks]) {
      for (final entry in queue) {
        entry.ready.complete(false);
      }
      queue.clear();
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    invalidate();
  }
}

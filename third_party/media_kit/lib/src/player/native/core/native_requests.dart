// Request ownership for the local media_kit native backend.
import 'dart:async';
import 'dart:ffi';

import 'package:media_kit/ffi/ffi.dart';

/// The command lock protects callers. This ledger protects the native handle
/// even when a caller leaves early or issues a lock-free surface command.
class NativeRequests {
  NativeRequests(this.abort,
      {required this.onTimeout, this.allocator = calloc});

  static const _limit = 128;
  static const deadline = Duration(seconds: 15);
  final void Function(int id) abort;
  final void Function() onTimeout;
  final Allocator allocator;
  int _next = 1;
  final _pending = <int, _Request>{};
  bool _quarantined = false;
  bool get isQuarantined => _quarantined;
  int _workers = 0;
  int get count => _pending.length + _workers;
  void Function()? _onDrained;

  void quarantine() {
    _quarantined = true;
  }

  void _checkCapacity() {
    if (_quarantined) throw StateError('Native player quarantined');
    if (count >= _limit) {
      throw StateError('Too many pending native requests');
    }
  }

  Future<T> _watch<T>(Future<T> task, {int? commandId}) {
    return task.timeout(deadline, onTimeout: () {
      final first = !_quarantined;
      quarantine();
      if (commandId != null) {
        // Aborting is best effort. Only the reply proves completion.
        try {
          abort(commandId);
        } catch (_) {
          // Older libmpv builds may not export this API.
        }
      }
      if (first) onTimeout();
      throw TimeoutException('Native player reply overdue', deadline);
    });
  }

  /// The worker borrows ctx in another isolate. Timeout releases its caller,
  /// but the underlying task alone can retire the borrow.
  Future<T> worker<T>(Future<T> Function() start) {
    _checkCapacity();
    _workers++;
    return _watch(Future<T>.sync(start).whenComplete(() {
      _workers--;
      _checkDrained();
    }));
  }

  Future<int> run({
    required bool command,
    required bool asynchronous,
    required int Function(Arena arena, int id) send,
  }) async {
    _checkCapacity();
    final arena = Arena(allocator);
    final id = _next++;
    var keepArguments = false;
    try {
      final result = send(arena, id);
      // A negative immediate result will never generate a reply. Synchronous
      // calls also have no reply. Native events are dispatched on this isolate
      // and cannot race this synchronous submission and registration.
      if (!asynchronous || result < 0) return result;
      // mpv_set_property_async copies data on entry. Keep argv for an
      // accepted command until its actual reply, even after caller timeout.
      final request = _Request(command ? arena : null);
      _pending[id] = request;
      keepArguments = command;
      return _watch(request.reply.future, commandId: command ? id : null);
    } finally {
      if (!keepArguments) arena.releaseAll();
    }
  }

  void reply(int id, int result, {required bool command}) {
    final request = _pending[id];
    if (request == null || (request.arguments != null) != command) return;
    _pending.remove(id);
    request.arguments?.releaseAll();
    request.reply.complete(result);
    _checkDrained();
  }

  void _checkDrained() {
    if (count == 0 && _onDrained != null) {
      final callback = _onDrained!;
      _onDrained = null;
      scheduleMicrotask(callback);
    }
  }

  /// At most one retirement per handle. No polling or suspended close operation.
  void whenDrained(void Function() close) {
    if (count == 0) {
      close();
    } else {
      _onDrained = close;
    }
  }
}

class _Request {
  _Request(this.arguments);
  final Arena? arguments;
  final reply = Completer<int>();
}

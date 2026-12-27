import 'dart:async';

/// FIFO within one owner. Only the submitting caller receives the result
/// or error. A failed operation must not block the next one.
final class SerialQueue {
  Future<void> _tail = Future<void>.value();

  /// Work submitted after this getter is read belongs to the next barrier.
  Future<void> get settled => _tail;

  Future<T> run<T>(FutureOr<T> Function() action) {
    final result = _tail.then<T>((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

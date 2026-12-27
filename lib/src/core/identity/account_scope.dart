/// An immutable snapshot of one controller's account and cache generation.
/// Every capture within a generation returns the same object. Neither matching
/// account details nor the same context version can resurrect an old snapshot.
final class AccountScope<Owner> {
  const AccountScope._(this.accountId, this.contextVersion, this.epoch);

  final String? accountId;
  final int contextVersion;
  final int epoch;
}

enum _Phase { loading, ready, disposed }

/// Distinguishes a pending account restore from a published snapshot. A pending
/// restore may finish only if its scope still owns this controller.
final class AccountScopeGate<Owner> {
  AccountScopeGate({
    required this.notLoaded,
    required this.closed,
    this.stale,
    this.interrupted,
    this.isContextCurrent,
  });

  final String notLoaded;
  final String closed;
  final Object Function()? stale;
  final Object Function()? interrupted;
  final bool Function(int)? isContextCurrent;

  var _current = AccountScope<Owner>._(null, 0, 0);
  var _phase = _Phase.loading;
  int _restore = 0;

  bool get loaded => _phase == _Phase.ready;
  bool get disposed => _phase == _Phase.disposed;
  String? get accountId => _current.accountId;
  int get contextVersion => _current.contextVersion;
  int get epoch => _current.epoch;

  void ensureOpen() {
    if (disposed) throw StateError(closed);
  }

  AccountScope<Owner> capture() {
    ensureOpen();
    if (!loaded) throw StateError(notLoaded);
    return _current;
  }

  AccountScope<Owner> begin(
    String? id,
    int version, {
    void Function()? retire,
  }) {
    ensureOpen();
    // Cache invalidation during teardown is allowed. A nested account load,
    // even for the same user/version, owns publication from this point on.
    final restore = ++_restore;
    _phase = _Phase.loading;
    if (retire != null) {
      invalidate();
      retire();
      ensureOpen();
      if (restore != _restore) throw interrupted?.call() ?? _stale();
    }
    if (retire != null && id == accountId && version == contextVersion) {
      return _current;
    }
    final next = retire == null ? epoch + 1 : epoch;
    return _current = AccountScope<Owner>._(id, version, next);
  }

  void ready(AccountScope<Owner> scope) {
    ensureConfigured(scope);
    _phase = _Phase.ready;
  }

  void invalidate() {
    _current = AccountScope<Owner>._(accountId, contextVersion, epoch + 1);
  }

  void dispose() {
    if (disposed) return;
    _phase = _Phase.disposed;
    invalidate();
  }

  bool isConfigured(AccountScope<Owner> scope) =>
      !disposed && identical(_current, scope);

  bool isCurrent(AccountScope<Owner> scope) {
    if (!loaded || !identical(_current, scope)) return false;
    final guard = isContextCurrent;
    // The owner may change the generation while checking external state.
    return guard == null ||
        (guard(scope.contextVersion) && identical(_current, scope));
  }

  void ensureConfigured(AccountScope<Owner> scope) {
    if (!isConfigured(scope)) throw interrupted?.call() ?? _stale();
  }

  void ensureCurrent(AccountScope<Owner> scope) {
    if (!isCurrent(scope)) throw _stale();
  }

  Object _stale() => stale?.call() ?? StateError('Account context changed.');
}

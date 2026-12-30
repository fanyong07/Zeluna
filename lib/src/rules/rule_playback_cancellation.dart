import 'dart:async';

import 'media_probe_budget.dart';

/// Cancellation shared by rule lookup, prefetch and source probing.
/// Callbacks are best-effort and run at most once; registration returns an
/// unregister function so completed requests do not remain retained.
class RulePlaybackCancellationToken implements ProbeCancellation {
  RulePlaybackCancellationToken({
    this.probeBudget,
    this.networkEpoch = 0,
    this.probeReserved = false,
    this.measureAnimeSize = false,
    this.refreshAnimeMeasurement = false,
  });

  final MediaProbeBudget? probeBudget;
  final int networkEpoch;

  /// A prefetch has no panel budget. After an observed network change it
  /// still needs a distinct cache scope for local validation evidence.
  String? get probeCacheScope {
    final budget = probeBudget;
    if (budget != null) return 'S${budget.generation}';
    return networkEpoch == 0 ? null : 'N$networkEpoch';
  }

  final bool probeReserved;
  final bool measureAnimeSize;
  final bool refreshAnimeMeasurement;
  bool get allowExtraAnimeSample =>
      measureAnimeSize &&
      !_cancelled &&
      probeBudget?.allowExtraAnimeSample == true;

  /// Inherit the media budget, not cancellation ownership. Callers still
  /// link and unlink cancellation explicitly for shared lookups.
  RulePlaybackCancellationToken fork({int? networkEpoch}) =>
      RulePlaybackCancellationToken(
        probeBudget: probeBudget,
        networkEpoch: networkEpoch ?? this.networkEpoch,
        probeReserved: probeReserved,
        measureAnimeSize: measureAnimeSize,
        refreshAnimeMeasurement: refreshAnimeMeasurement,
      );

  final Set<void Function()> _callbacks = <void Function()>{};
  bool _cancelled = false;

  @override
  bool get isCancelled => _cancelled;

  /// A resolver may ignore cancellation. Release the caller and discard its
  /// deadline as soon as this session ends. An abandoned result is never a hit.
  Future<T?> waitFor<T extends Object>(Future<T> task, Duration timeout) async {
    final stopped = Completer<T?>();
    final unlink = register(() => stopped.complete(null));
    try {
      return await Future.any<T?>([stopped.future, task]).timeout(timeout);
    } finally {
      unlink();
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = _callbacks.toList(growable: false);
    _callbacks.clear();
    for (final callback in callbacks) {
      try {
        callback();
      } catch (_) {
        // Cancellation is best-effort; one client must not prevent the rest
        // of the lookup session from being stopped.
      }
    }
  }

  @override
  void Function() register(void Function() callback) {
    if (_cancelled) {
      try {
        callback();
      } catch (_) {
        // Already cancelled: registering work must not revive or fail it.
      }
      return () {};
    }
    _callbacks.add(callback);
    return () => _callbacks.remove(callback);
  }
}

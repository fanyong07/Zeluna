import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../downloads/download_network.dart' show downloadNetworkChanges;

const _channel = MethodChannel('app.anime.anime/network-status');
const _kinds = {
  'wifi',
  'ethernet',
  'cellular',
  'metered',
  'unmetered',
  'unknown',
  'offline',
};
const _unrestricted = {'wifi', 'ethernet', 'unmetered'};
typedef _Status = ({String kind, int generation, bool constrained});
const _unknown = (kind: 'unknown', generation: -1, constrained: true);

/// One playback lifetime. The platform supplies a coarse cost class and an
/// in-process route counter only. No network identity enters the history.
final class PlaybackNetworkMonitor extends ChangeNotifier
    with WidgetsBindingObserver {
  PlaybackNetworkMonitor({
    Future<Object?> Function()? readStatus,
    Stream<void>? changes,
  }) : _read = readStatus ?? _readPlatform,
       _changes =
           changes ?? (readStatus == null ? downloadNetworkChanges : null);

  final Future<Object?> Function() _read;
  final Stream<void>? _changes;
  StreamSubscription<void>? _subscription;
  _Status _status = _unknown;
  Object _key = Object();
  int _serial = 0;
  bool _started = false;
  bool _watchLost = false;
  bool _disposed = false;

  Object get key => _key;
  String get kind => _status.kind;
  bool get unmetered => !constrained;
  bool get constrained => _status.constrained;

  static Future<Object?> _readPlatform() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.windows &&
            defaultTargetPlatform != TargetPlatform.android)) {
      return null;
    }
    return _channel.invokeMethod<Object?>('playbackNetwork');
  }

  static _Status _decode(Object? raw) {
    if (raw case [
      String kind,
      int generation,
      bool restricted,
    ] when _kinds.contains(kind) && generation >= 0) {
      return (
        kind: kind,
        generation: generation,
        constrained: restricted || !_unrestricted.contains(kind),
      );
    }
    return _unknown;
  }

  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    await refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(refresh());
  }

  Future<void> refresh() async {
    // A fresh cost alone cannot certify same-type changes after the OS
    // refused registration. Wait for a real event from the shared listener.
    if (_disposed || _watchLost) return;
    final serial = ++_serial;
    _Status status;
    try {
      status = _decode(await _read().timeout(const Duration(seconds: 2)));
    } catch (_) {
      status = _unknown;
    }
    if (_disposed || serial != _serial) return;
    // Older/unsupported runners have no event channel. Subscribe only after
    // a supported response. Share the broadcast subscription with downloads.
    if (_started && status != _unknown && _subscription == null) {
      _subscription = _changes?.listen(
        (_) {
          _watchLost = false;
          unawaited(refresh());
        },
        onError: (Object _) => _invalidate(),
        onDone: () {
          _subscription = null;
          _invalidate();
        },
      );
    }
    _publish(status);
  }

  void _invalidate() {
    if (_disposed) return;
    _watchLost = true;
    ++_serial;
    _publish(_unknown);
  }

  void _publish(_Status status) {
    if (_disposed || _status == status) return;
    // A weak signal changes the budget, not the route or its measurements.
    if (_status.kind != status.kind ||
        _status.generation != status.generation) {
      _key = Object();
    }
    _status = status;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    if (_started) WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription?.cancel());
    super.dispose();
  }
}

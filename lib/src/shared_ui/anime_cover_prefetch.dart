import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';

const _network = MethodChannel('app.anime.anime/network-status');

Future<bool> animeCoverNetworkAllows() async {
  try {
    return await _network
            .invokeMethod<bool>('canPrefetchArtwork')
            .timeout(const Duration(seconds: 2)) ==
        true;
  } on Exception {
    return false;
  }
}

/// A single budget for all catalogue grids. Loads already in progress can
/// still be shared with visible images, even after the viewport changes.
final class AnimeCoverPrefetch {
  AnimeCoverPrefetch({
    required this.load,
    required this.networkAllows,
    required this.busy,
  });

  final Future<void> Function(String url) load;
  final Future<bool> Function() networkAllows;
  final bool Function() busy;
  final _pending = ListQueue<String>();
  Object? _owner;
  bool Function()? _active;
  Timer? _delay;
  int _running = 0;
  int _revision = 0;
  int _deferrals = 0;
  bool _checking = false;

  void schedule(
    Object owner,
    Iterable<String> covers, {
    required bool Function() active,
  }) {
    final urls = covers.toSet().take(12);
    if (urls.isEmpty) {
      cancel(owner);
      return;
    }
    _reset();
    _owner = owner;
    _active = active;
    _pending.addAll(urls);
    _after(const Duration(milliseconds: 320));
  }

  void cancel(Object owner) {
    if (identical(_owner, owner)) _reset();
  }

  void _reset() {
    _revision++;
    _owner = null;
    _active = null;
    _delay?.cancel();
    _delay = null;
    _checking = false;
    _pending.clear();
    _deferrals = 0;
  }

  void _after(Duration delay) {
    _delay = Timer(delay, () {
      _delay = null;
      unawaited(_next());
    });
  }

  Future<void> _next() async {
    if (_checking || _delay != null || _running >= 2) return;
    if (_pending.isEmpty || _active?.call() != true) {
      _reset();
      return;
    }
    if (busy()) {
      if (++_deferrals > 25) {
        _reset();
      } else {
        _after(const Duration(milliseconds: 200));
      }
      return;
    }
    final revision = _revision;
    _checking = true;
    var allowed = false;
    try {
      allowed = await networkAllows();
    } on Exception {
      // Unknown network cost is not permission to prefetch.
    }
    if (revision != _revision) return;
    _checking = false;
    if (!allowed || _active?.call() != true) {
      _reset();
      return;
    }
    if (busy()) {
      _after(const Duration(milliseconds: 200));
      return;
    }
    while (_running < 2 && _pending.isNotEmpty) {
      _running++;
      unawaited(_run(_pending.removeFirst()));
    }
  }

  Future<void> _run(String url) async {
    try {
      await load(url);
    } on Exception {
      // A speculative failure must never replace the visible fallback chain.
    } finally {
      _running--;
      unawaited(_next());
    }
  }
}

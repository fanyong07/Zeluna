import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../accounts/account_controller.dart';
import '../core/identity/stable_identity.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';

const animePlaybackHistorySettingsKey = 'animePlaybackHistory.v1';
const _maxLatencyMs = 120000;

/// Only attributed media failures belong here. Cancel for an outage, revoked
/// inventory, an unconfirmed expiry, or abandonment before decoding.
enum AnimePlaybackFailure { transport, timeout, decoder, seek }

enum _Signal {
  attempts,
  transport,
  timeout,
  decoder,
  seekFailure,
  played,
  stalls,
  buffered,
  frames,
  firstFrame,
  decoded,
  recoveries,
  recoveryFrames,
  recovery,
  recoveryFailure,
  seeks,
  seekTime,
  seekError,
}

class _Totals {
  final _counts = <_Signal, int>{};
  ({int width, int height})? dimensions;
  int operator [](_Signal field) => _counts[field] ?? 0;

  static ({int width, int height})? _size(Object? width, Object? height) {
    if (width is! int ||
        height is! int ||
        width <= 0 ||
        width > 16384 ||
        height <= 0 ||
        height > 16384) {
      return null;
    }
    return (width: width, height: height);
  }

  void add(_Signal field, [int amount = 1]) {
    if (amount > 0) _counts[field] = this[field] + amount;
  }

  // Count an open once. Different sizes within a stream or across episodes
  // make its delivery variable, so reporting a single size would mislead.
  void observeSize(int? width, int? height) {
    final size = _size(width, height);
    if (size == null) return;
    if (this[_Signal.decoded] == 0) {
      dimensions = size;
      add(_Signal.decoded);
    } else if (dimensions != size) {
      dimensions = null;
    }
  }

  void merge(_Totals other) {
    if (this[_Signal.decoded] == 0) {
      dimensions = other.dimensions;
    } else if (other[_Signal.decoded] > 0 && dimensions != other.dimensions) {
      dimensions = null;
    }
    other._counts.forEach(add);
  }

  Map<String, int> encode() => {
    for (final e in _counts.entries) e.key.name: e.value,
    'decodedWidth': ?dimensions?.width,
    'decodedHeight': ?dimensions?.height,
  };

  static _Totals? parse(Object? value) {
    if (value is! Map) return null;
    final totals = _Totals();
    for (final field in _Signal.values) {
      final n = value[field.name];
      if (n == null) continue;
      if (n is! int || n < 0 || n > 1 << 45) return null;
      totals.add(field, n);
    }
    final attempts = totals[_Signal.attempts];
    if (attempts <= 0 ||
        attempts > 100000 ||
        totals.failures > attempts ||
        totals[_Signal.frames] > attempts ||
        totals[_Signal.decoded] > attempts ||
        totals[_Signal.recoveryFrames] > totals[_Signal.recoveries] ||
        totals[_Signal.recoveries] + totals[_Signal.recoveryFailure] >
            attempts) {
      return null;
    }
    if (totals[_Signal.decoded] > 0) {
      totals.dimensions = _size(value['decodedWidth'], value['decodedHeight']);
    }
    return totals;
  }

  int get failures =>
      this[_Signal.transport] +
      this[_Signal.timeout] +
      this[_Signal.decoder] +
      this[_Signal.seekFailure];
}

int _dayOf(DateTime t) =>
    t.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;

/// One rolling aggregate per local network class and delivery rendition.
/// The only instant kept across launches is an active five-minute cooldown.
class _RouteStats {
  final days = <int, _Totals>{};
  int failuresInRow = 0;
  int coolUntil = 0;
  int? _rankedDay;
  AnimePlaybackRank? _cached;

  bool prune(int day) {
    days.removeWhere(
      (key, _) => key > day || key <= day - AnimePlaybackHistory.retentionDays,
    );
    return days.isEmpty;
  }

  void record(DateTime now, _Totals attempt) {
    _rankedDay = null;
    final day = _dayOf(now);
    if (prune(day)) {
      failuresInRow = 0;
      coolUntil = 0;
    }
    (days[day] ??= _Totals()).merge(attempt);
    if (attempt.failures == 0) {
      failuresInRow = 0;
      coolUntil = 0;
    } else if (++failuresInRow >= 2) {
      coolUntil = now.add(AnimePlaybackHistory.cooldown).millisecondsSinceEpoch;
      failuresInRow = 0;
    }
  }

  Map<String, dynamic> encode(int now) => {
    'days': {for (final d in days.entries) d.key.toString(): d.value.encode()},
    if (failuresInRow > 0) 'run': failuresInRow,
    if (coolUntil > now) 'until': coolUntil,
  };

  static _RouteStats? parse(Object? value, DateTime now) {
    if (value is! Map) return null;
    final raw = value['days'];
    if (raw is! Map) return null;
    final stats = _RouteStats();
    final day = _dayOf(now);
    for (final e in raw.entries) {
      final when = int.tryParse(e.key.toString());
      if (when == null ||
          when > day ||
          when <= day - AnimePlaybackHistory.retentionDays) {
        continue;
      }
      final totals = _Totals.parse(e.value);
      if (totals != null) stats.days[when] = totals;
    }
    if (stats.days.isEmpty) return null;
    stats.failuresInRow = value['run'] == 1 ? 1 : 0;
    final until = value['until'];
    if (until is int &&
        until > now.millisecondsSinceEpoch &&
        until <=
            now.add(AnimePlaybackHistory.cooldown).millisecondsSinceEpoch) {
      stats.coolUntil = until;
    }
    return stats;
  }

  AnimePlaybackRank? rank(DateTime now) {
    final day = _dayOf(now);
    final cooling = coolUntil > now.millisecondsSinceEpoch;
    // Repeated comparisons in one sort need only one pass over the daily bins.
    if (_rankedDay == day && (_cached?.coolingDown ?? false) == cooling) {
      return _cached;
    }
    _rankedDay = day;
    _cached = null;
    if (prune(day)) return null;
    final total = _Totals();
    days.values.forEach(total.merge);
    if (!cooling && total[_Signal.attempts] < AnimePlaybackHistory.minSamples) {
      return null;
    }
    return _cached = AnimePlaybackRank._(total, cooling);
  }
}

/// Lower values win within the same safety, verification and preference tier.
/// Missing history has a neutral fixed tuple, including when learning is off.
final class AnimePlaybackRank {
  AnimePlaybackRank._(this._totals, this.coolingDown);
  final _Totals _totals;
  final bool coolingDown;
  int get samples => _totals[_Signal.attempts];
  int get failures => _totals.failures;
  int get stalls => _totals[_Signal.stalls];
  int get seeks => _totals[_Signal.seeks];
  int get decodedSamples => _totals[_Signal.decoded];
  int? get decodedWidth => _totals.dimensions?.width;
  int? get decodedHeight => _totals.dimensions?.height;
  bool get variableDimensions => decodedSamples > 0 && decodedHeight == null;
  Duration get played => Duration(milliseconds: _totals[_Signal.played]);
  Duration get buffered => Duration(milliseconds: _totals[_Signal.buffered]);
  Duration? get firstFrame => _mean(_Signal.firstFrame, _Signal.frames);
  Duration? get recovery => _mean(_Signal.recovery, _Signal.recoveryFrames);
  Duration? get seekTime => _mean(_Signal.seekTime, _Signal.seeks);
  Duration? get seekError => _mean(_Signal.seekError, _Signal.seeks);

  Duration? _mean(_Signal field, _Signal count) {
    final n = _totals[count];
    return n == 0 ? null : Duration(milliseconds: (_totals[field] / n).round());
  }

  static const _neutral = <int>[0, 0, 0, 0, 0, 0, 0, 0];

  double get interruptionsPerHour =>
      stalls *
      Duration.millisecondsPerHour /
      played.inMilliseconds.clamp(1, 1 << 45);

  double? get recoverySuccessRate {
    final completed = _totals[_Signal.recoveries];
    final attempted = completed + _totals[_Signal.recoveryFailure];
    return attempted == 0 ? null : completed / attempted;
  }

  double get bufferFraction {
    final elapsed = played.inMilliseconds + buffered.inMilliseconds;
    return elapsed == 0 ? 0 : buffered.inMilliseconds / elapsed;
  }

  late final List<int> order = List.unmodifiable(_order());

  List<int> _order() {
    final bufferRate = stalls == 0
        ? -1
        : (bufferFraction * 1000).round().clamp(1, 1000);
    // Success and buffer ratio always precede startup. A route with no
    // observations should be tried before one with a history of faults.
    return [
      coolingDown ? 1 : 0,
      (failures * 1000 / samples).round(),
      bufferRate,
      interruptionsPerHour.round(),
      // A missing observation is never evidence of an instant open.
      firstFrame?.inMilliseconds ?? _maxLatencyMs + 1,
      recovery?.inMilliseconds ?? 0,
      seekTime?.inMilliseconds ?? 0,
      seekError?.inMilliseconds ?? 0,
    ];
  }

  String get reason {
    if (coolingDown) return '近期连续失败，暂缓自动选择';
    if (failures > 0) return failures > 1 ? '近期多次播放失败' : '近期播放失败';
    if (stalls > 0) return stalls > 1 ? '近期多次缓冲' : '近期出现缓冲';
    if ((seekTime?.inSeconds ?? 0) >= 3) return '拖动恢复较慢';
    return '近期播放稳定';
  }
}

/// Account-scoped and device-local. Only call begin for online animation
/// chosen by the player. No subject or episode identity enters Hive.
final class AnimePlaybackHistory extends ChangeNotifier {
  AnimePlaybackHistory(Box<dynamic> settings, {DateTime Function()? now})
    : _settings = settings,
      _now = now ?? DateTime.now;
  @visibleForTesting
  AnimePlaybackHistory.inMemory({DateTime Function()? now})
    : _settings = null,
      _now = now ?? DateTime.now;

  static const maxEntries = 256;
  static const retentionDays = 30;
  static const minSamples = 3;
  static const cooldown = Duration(minutes: 5);
  static const _networks = {
    'ethernet',
    'cellular',
    'wifi',
    'metered',
    'unmetered',
    'unknown',
    'offline',
  };
  static final _digest = RegExp(r'^[a-f0-9]{64}$');
  static final _height = RegExp(
    r'(?:^|\D)(2160|1440|1080|720|540|480|360)(?:\D|$)',
  );
  static final _site = RegExp(r'^[A-Za-z0-9_\u3400-\u9fff.-]{1,64}$');
  final Box<dynamic>? _settings;
  final _memory = <String, Object>{};
  final DateTime Function() _now;
  final _writes = SerialQueue();
  final _entries = <String, _RouteStats>{};
  var _network = 'unknown';
  var _keys = Expando<String>();
  String? _accountKey;
  Object _accountScope = Object();
  int _version = 0;
  int _generation = 0;
  bool _enabled = true;
  bool _disposed = false;
  bool _saveQueued = false;
  int _pendingEdits = 0;

  int get contextVersion => _version;
  String get networkKind => _network;
  bool get enabled => _enabled;
  int get entryCount {
    _prune();
    return _entries.length;
  }

  bool get _active =>
      _enabled &&
      !_disposed &&
      _pendingEdits == 0 &&
      _accountKey != null &&
      _network != 'unknown' &&
      _network != 'offline';

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) {
    if (_disposed) return;
    _accountScope = Object();
    _generation++;
    _version = contextVersion;
    _saveQueued = false;
    _pendingEdits = 0;
    final key = AccountController.settingsKeyFor(
      accountId,
      animePlaybackHistorySettingsKey,
    );
    _accountKey = key;
    _entries.clear();
    _enabled = true;
    final value = _settings?.get(key) ?? _memory[key];
    if (value is Map && value['v'] == 1) {
      _enabled = value['enabled'] != false;
      final routes = value['routes'];
      if (routes is Map) {
        final now = _now();
        var trimmed = false;
        for (final e in routes.entries) {
          final id = e.key;
          if (id is! String || !_digest.hasMatch(id)) continue;
          final stats = _RouteStats.parse(e.value, now);
          if (stats == null) continue;
          _insert(id, stats);
          if (e.value case {'days': Map days}) {
            if (days.length != stats.days.length) trimmed = true;
          }
        }
        if (trimmed || _entries.length != routes.length) _queueSave();
      }
    }
    notifyListeners();
  }

  void setNetwork(String kind, {bool changed = false}) {
    if (_disposed) return;
    final next = _networks.contains(kind) ? kind : 'unknown';
    if (next == _network && !changed) return;
    _network = next;
    _keys = Expando<String>();
    _generation++;
    notifyListeners();
  }

  /// A provider and its stable public mirror label can recur on unrelated
  /// shows. Addresses, headers, arbitrary line names and titles are excluded.
  String? _key(PlaybackLine line) {
    if (!_active ||
        !line.acceptsPublicProbe ||
        !line.available ||
        line.isLive ||
        line.managedLiveAction ||
        line.clientResolver != null ||
        line.diagnosticStatus ==
            PlaybackDiscoveryStatus.clientResolverRequired ||
        line.animeMirror && !line.animePlaybackMirror ||
        line.expiresAt?.isAfter(_now()) == false) {
      return null;
    }
    final existing = _keys[line];
    if (existing != null) return existing;
    final provider = line.providerId.trim().toLowerCase();
    if (provider.isEmpty ||
        provider.length > 128 ||
        const {
          'direct',
          'local',
          'network',
          'offline',
        }.contains(provider.split(':').first) ||
        provider.startsWith('zeluna:tmdb:') ||
        provider.startsWith('zeluna:bangumi:') ||
        provider.contains(RegExp(r'[/\\?#@]'))) {
      return null;
    }
    final uri = Uri.tryParse(line.url ?? '');
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        !(uri.isScheme('http') || uri.isScheme('https'))) {
      return null;
    }
    final source = line.sourceName.trim();
    final label = line.providerName.trim();
    final tag = PlaybackLine.isPublicRouteTag(source)
        ? source
        : PlaybackLine.isPublicRouteTag(label)
        ? label
        : _site.hasMatch(source)
        ? source
        : '';
    final quality = line.quality.toLowerCase();
    final resolution = (line.videoHeight ?? 0) > 0
        ? line.videoHeight.toString()
        : _height.firstMatch(quality)?[1] ??
              (quality.contains('4k')
                  ? '2160'
                  : quality.contains('2k')
                  ? '1440'
                  : '');
    final key = stableDigest(
      jsonEncode([
        defaultTargetPlatform.name,
        _network,
        provider,
        tag.toLowerCase(),
        if (_site.hasMatch(line.sourceInventoryId)) line.sourceInventoryId,
        resolution,
        line.format.toLowerCase(),
        if (line.animeFeatureMirror) 'feature',
      ]),
    );
    _keys[line] = key;
    return key;
  }

  AnimePlaybackSample? begin(
    PlaybackLine line, {
    required int expectedContextVersion,
    bool recovery = false,
  }) {
    if (_version != expectedContextVersion) return null;
    final key = _key(line);
    return key == null
        ? null
        : AnimePlaybackSample._(
            this,
            _generation,
            key,
            line.expiresAt,
            recovery,
          );
  }

  AnimePlaybackRank? rankFor(PlaybackLine line) {
    if (_entries.isEmpty) return null;
    final key = _key(line);
    return key == null ? null : _entries[key]?.rank(_now());
  }

  String? reasonFor(PlaybackLine line) => rankFor(line)?.reason;
  List<int> orderFor(PlaybackLine line) =>
      rankFor(line)?.order ?? AnimePlaybackRank._neutral;
  int compare(PlaybackLine a, PlaybackLine b) {
    final left = orderFor(a);
    final right = orderFor(b);
    for (var i = 0; i < left.length; i++) {
      final result = left[i].compareTo(right[i]);
      if (result != 0) return result;
    }
    return 0;
  }

  void _prune() {
    final day = _dayOf(_now());
    _entries.removeWhere((key, stats) => stats.prune(day));
  }

  void _insert(String key, _RouteStats stats) {
    _entries.remove(key);
    _entries[key] = stats;
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void _commit(String key, _Totals totals) {
    final stats = _entries[key] ?? _RouteStats();
    stats.record(_now(), totals);
    _insert(key, stats);
    _queueSave();
    notifyListeners();
  }

  void _queueSave() {
    // Never write on progress ticks. Multiple attempts ending in the same
    // event loop turn share a single account-scoped aggregate snapshot.
    if (!_saveQueued) {
      _saveQueued = true;
      final scope = _accountScope;
      final owner = _accountKey!;
      unawaited(
        _writes
            .run(() async {
              if (!_current(scope)) return;
              _saveQueued = false;
              await _write(owner);
            })
            .onError((_, _) {}),
      );
    }
  }

  bool _current(Object scope) => !_disposed && identical(_accountScope, scope);

  Future<void> _write(String owner, {bool? enabled, bool reset = false}) async {
    _prune();
    final now = _now().millisecondsSinceEpoch;
    final snapshot = {
      'v': 1,
      'enabled': enabled ?? _enabled,
      'routes': {
        if (!reset)
          for (final e in _entries.entries) e.key: e.value.encode(now),
      },
    };
    if (_settings == null) {
      _memory[owner] = snapshot;
    } else {
      await _settings.put(owner, snapshot);
    }
  }

  Future<void> settleWrites() => _writes.settled;

  Future<void> setEnabled(bool value, {required int expectedContextVersion}) =>
      _edit(expectedContextVersion, enabled: value);
  Future<void> reset({required int expectedContextVersion}) =>
      _edit(expectedContextVersion, reset: true);

  /// Commit a setting only after Hive confirms it. Old callbacks cannot
  /// repopulate a reset, even if the previous account is selected again.
  Future<void> _edit(int version, {bool? enabled, bool reset = false}) {
    final owner = _accountKey;
    if (owner == null || _disposed || version != _version) {
      return Future.value();
    }
    final scope = _accountScope;
    _generation++;
    _pendingEdits++;
    return _writes.run(() async {
      if (!_current(scope)) return;
      try {
        await _write(owner, enabled: enabled, reset: reset);
        if (!_current(scope)) return;
        if (reset) _entries.clear();
        _enabled = enabled ?? _enabled;
      } finally {
        if (_current(scope)) {
          _pendingEdits--;
          notifyListeners();
        }
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }
}

/// The decoder can echo the requested timestamp before it has read any
/// media there. Keep this observation in memory until the new clock moves.
final class _SeekObservation {
  _SeekObservation(this.at, this.target, {required this.measurable});

  final DateTime at;
  final Duration target;
  final bool measurable;
  Duration? landed;

  bool advanced(Duration position, {required bool seekInProgress}) {
    final error = (position - target).abs();
    if (error >= const Duration(seconds: 5)) return false;
    final first = landed;
    if (first == null || error < (first - target).abs()) {
      landed = position;
      return false;
    }
    final advance = position - first;
    return !seekInProgress &&
        position >= target &&
        advance >= const Duration(milliseconds: 250) &&
        advance <= const Duration(seconds: 3);
  }
}

/// One media-open attempt. Positions and seek targets never leave this
/// object. A session may be finalized once, even after repeated error events.
final class AnimePlaybackSample {
  AnimePlaybackSample._(
    this._history,
    this._generation,
    this._key,
    this._expiry,
    this._recovery,
  ) : _opened = _history._now();
  final AnimePlaybackHistory _history;
  final int _generation;
  final String _key;
  final DateTime? _expiry;
  final bool _recovery;
  final DateTime _opened;
  final _totals = _Totals();
  bool _framed = false;
  bool _paused = false;
  bool _ended = false;
  bool _smooth = false;
  Duration _continuous = Duration.zero;
  DateTime? _bufferStart;
  Duration? _previous;
  _SeekObservation? _seek;

  bool get isActive =>
      !_ended && _history._active && _generation == _history._generation;
  int _elapsed(DateTime start) =>
      _history._now().difference(start).inMilliseconds.clamp(0, _maxLatencyMs);

  void firstFrame({Duration? elapsed}) {
    if (!isActive || _framed) return;
    _framed = true;
    final ms =
        elapsed?.inMilliseconds.clamp(0, _maxLatencyMs) ?? _elapsed(_opened);
    if (ms <= 0 || _paused || _seek != null) return;
    _totals.add(_Signal.frames);
    _totals.add(_Signal.firstFrame, ms);
  }

  /// Call only with dimensions confirmed by the current decoder. Keep the
  /// original route key so a mislabeled rendition remains recognizable.
  void decodedVideo({required int? width, required int? height}) {
    if (!isActive || !_framed) return;
    _totals.observeSize(width, height);
  }

  void _breakRun() {
    _previous = null;
    _continuous = Duration.zero;
  }

  void pause(bool value) {
    if (!isActive || _paused == value) return;
    if (value) buffering(false);
    _paused = value;
    _breakRun();
    final pending = _seek;
    if (!value && pending != null) {
      // A seek issued while paused may start reading only upon resuming.
      // Exclude the pause from timing and still suppress its startup buffer.
      _seek = _SeekObservation(
        _history._now(),
        pending.target,
        measurable: false,
      );
    }
  }

  void seek(Duration target) {
    if (!isActive) return;
    buffering(false);
    _breakRun();
    _seek = _SeekObservation(
      _history._now(),
      target,
      measurable: _framed && !_paused,
    );
  }

  void buffering(bool value) {
    if (!isActive || !_framed || _paused || _seek != null) return;
    if (value) {
      _bufferStart ??= _history._now();
      _breakRun();
    } else if (_bufferStart case final start?) {
      _bufferStart = null;
      final ms = _elapsed(start);
      if (ms >= 1000) {
        _totals.add(_Signal.stalls);
        _totals.add(_Signal.buffered, ms);
      }
    }
  }

  void progress(
    Duration position, {
    bool playing = true,
    bool buffering = false,
    bool seekInProgress = false,
  }) {
    if (!isActive || !_framed || _paused) return;
    this.buffering(buffering);
    if (!playing || buffering) {
      _breakRun();
      return;
    }
    final last = _previous;
    _previous = position;
    if (_seek case final pending?) {
      if (_history._now().difference(pending.at) >=
          const Duration(seconds: 15)) {
        // An unconfirmed request expires. A confirmed but frozen echo may
        // still be held by the native clock until a frame actually moves.
        if (!seekInProgress) _seek = null;
        return;
      }
      if (!pending.advanced(position, seekInProgress: seekInProgress)) return;
      _seek = null;
      if (pending.measurable) {
        _totals.add(_Signal.seeks);
        _totals.add(_Signal.seekTime, _elapsed(pending.at));
        final error = (pending.target - pending.landed!).abs();
        _totals.add(_Signal.seekError, error.inMilliseconds);
      }
    }
    if (last == null) return;
    final delta = position - last;
    if (delta > Duration.zero && delta <= const Duration(seconds: 3)) {
      _totals.add(_Signal.played, delta.inMilliseconds);
      _continuous += delta;
      if (_continuous >= const Duration(seconds: 10)) _smooth = true;
    } else if (delta != Duration.zero) {
      _continuous = Duration.zero;
    }
  }

  void cancel() => _ended = true;
  void finish({
    AnimePlaybackFailure? failure,
    bool stalled = false,
    Duration confirmedStall = Duration.zero,
  }) {
    if (!isActive) return;
    buffering(false);
    _ended = true;
    if (failure != null) {
      if (_paused ||
          _expiry?.isAfter(_history._now()) == false ||
          _seek != null && failure != AnimePlaybackFailure.seek) {
        return;
      }
      _totals.add(switch (failure) {
        AnimePlaybackFailure.transport => _Signal.transport,
        AnimePlaybackFailure.timeout => _Signal.timeout,
        AnimePlaybackFailure.decoder => _Signal.decoder,
        AnimePlaybackFailure.seek => _Signal.seekFailure,
      });
      if (_recovery) _totals.add(_Signal.recoveryFailure);
    } else if (stalled) {
      // A device-confirmed slow transfer is a measured stall, not a
      // transport failure and never a successful recovery.
      if (!_framed ||
          _paused ||
          _seek != null ||
          _expiry?.isAfter(_history._now()) == false) {
        return;
      }
      // Some engines miss the buffering edge. Use only the continuous
      // native observation, and never add it to an existing buffering event.
      if (_totals[_Signal.stalls] == 0) {
        final elapsed = _elapsed(_opened);
        final ms = confirmedStall.inMilliseconds.clamp(0, elapsed);
        if (ms < 1000) return;
        _totals.add(_Signal.stalls);
        _totals.add(_Signal.buffered, ms);
      }
      if (_recovery) _totals.add(_Signal.recoveryFailure);
    } else if (!_framed || !_smooth && _totals[_Signal.stalls] == 0) {
      return;
    } else if (_recovery) {
      // A late read error invalidates a recovery even after a decoded frame.
      _totals.add(_Signal.recoveries);
      _totals.add(_Signal.recoveryFrames, _totals[_Signal.frames]);
      _totals.add(_Signal.recovery, _totals[_Signal.firstFrame]);
    }
    _totals.add(_Signal.attempts);
    _history._commit(_key, _totals);
  }
}

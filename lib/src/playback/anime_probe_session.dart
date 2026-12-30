import 'dart:async';

import 'package:flutter/foundation.dart';

import '../domain/anime_models.dart';
import '../rules/media_probe_budget.dart';
import '../rules/rule_playback_cancellation.dart';
import 'playback_request_identity.dart';

typedef _Target = ({
  PlaybackRequestKey request,
  String quality,
  int? width,
  int? bitrate,
});
typedef AnimeProbeVerifier =
    Future<PlaybackLine> Function(PlaybackLine, RulePlaybackCancellationToken);

// A master playlist can be shared by several renditions. Account for
// explicit dimensions or selected bitrate without tying timings to a label
// such as 源A-2. The media identity already covers episode, headers and policy.
final _height = RegExp(r'(?:^|\D)(2160|1440|1080|720|540|480|360)(?:\D|$)');
final _targets = Expando<_Target>();
final _hosts = Expando<String>();

String _httpHost(PlaybackLine line) {
  final known = _hosts[line];
  if (known != null) return known;
  final uri = Uri.tryParse(line.url!.trim());
  return _hosts[line] =
      uri != null &&
          uri.userInfo.isEmpty &&
          (uri.isScheme('http') || uri.isScheme('https'))
      ? uri.host
      : '';
}

_Target _target(PlaybackLine line) => line.hasFrozenHeaders
    ? _targets[line] ??= _snapshot(line)
    : _snapshot(line);

_Target _snapshot(PlaybackLine line) {
  final label = line.quality.trim().toLowerCase();
  final quality =
      line.videoHeight?.toString() ??
      _height.firstMatch(label)?[1] ??
      (label.contains('4k') ? '2160' : label);
  return (
    request: playbackMediaRequestKey(line),
    quality: quality,
    width: line.videoWidth,
    bitrate: line.bitrate,
  );
}

/// Optional timings and metadata for one episode in one account/inventory.
/// Discovery, manual opens and supplementary measurements share [budget].
/// This session never opens media or decides which route should play.
final class AnimeProbeSession extends ChangeNotifier {
  AnimeProbeSession({
    required this.episodeId,
    required AnimeProbeVerifier verify,
    required void Function(PlaybackLine, PlaybackLine) onResult,
    void Function(PlaybackLine, PlaybackLine)? onRejection,
    bool Function(PlaybackLine)? needsPanelSample,
    DateTime Function()? now,
  }) : _verify = verify,
       _onResult = onResult,
       _onRejection = onRejection,
       _needsPanelSample = needsPanelSample,
       _now = now ?? DateTime.now;

  final int episodeId;
  final MediaProbeBudget budget = MediaProbeBudget(schedulesTimings: true);
  final AnimeProbeVerifier _verify;
  final void Function(PlaybackLine, PlaybackLine) _onResult;
  final void Function(PlaybackLine, PlaybackLine)? _onRejection;
  final bool Function(PlaybackLine)? _needsPanelSample;
  final DateTime Function() _now;
  // A snapshot may return after a source switch. It must not revive a
  // discarded result, even if the URL and the display copy are identical.
  final _usedReceipts = Expando<bool>();
  final _entries = <_Target, _Check>{};
  final _aliases = <_Target, _Target>{};
  final _reserves = <String, _Target>{};
  Object? _network;
  bool _unmetered = false;
  bool _constrained = false;
  bool _ready = false;
  bool _buffering = false;
  bool _stopped = false;
  bool _notifying = false;

  bool get stopped => _stopped;
  int get total => _entries.length;
  int get running => _entries.values.where((e) => e.running).length;
  int get completed => _entries.values.where((e) => e.finished).length;
  int get pending => total - completed;
  bool _active(_Check entry) =>
      (!_stopped || entry.manual) && !_buffering && _ready && !budget.disposed;

  // Changes can arrive in groups, including during rebuilds or in the same
  // event as a player inventory snapshot. Never ask the page to rebuild inline.
  void _changed() {
    if (_notifying || budget.disposed) return;
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      if (!budget.disposed) notifyListeners();
    });
  }

  void _limits() {
    budget.limit = _constrained || _buffering
        ? 2
        : !budget.panelOpen || !_ready
        ? 4
        : _unmetered
        ? 12
        : 8;
  }

  void setPanelOpen(bool value) {
    if (budget.disposed || value == budget.panelOpen) return;
    budget.panelOpen = value;
    _limits();
    _schedule();
  }

  void setNetwork({
    required Object key,
    required bool unmetered,
    required bool constrained,
    bool initial = false,
  }) {
    if (budget.disposed) return;
    final changed = !initial && _network != null && _network != key;
    _network = key;
    _unmetered = unmetered;
    _constrained = constrained;
    if (changed) {
      budget.invalidate();
      _reserves.clear();
      for (final entry in _entries.values) {
        if (!entry.terminal) entry.invalidate();
      }
      _changed();
    }
    _limits();
    _schedule();
  }

  void stop() {
    if (budget.disposed) return;
    _stopped = true;
    for (final entry in _entries.values) {
      entry.cancel();
    }
    _changed();
  }

  void resume() {
    if (budget.disposed || !_stopped) return;
    _stopped = false;
    _schedule();
    _changed();
  }

  bool _eligible(PlaybackLine line, DateTime now) =>
      line.expiresAt?.isAfter(now) != false && _candidate(line);

  bool _candidate(PlaybackLine line) {
    if (line.episodeId != episodeId ||
        !line.acceptsPublicProbe ||
        line.isChapterResolution ||
        line.isLive ||
        line.managedLiveAction ||
        !line.hasRouteUrl ||
        !line.available && !line.requiresClientProbe ||
        !line.clientVerified && line.sourceErrorCategory.isNotEmpty ||
        !const {
          '',
          PlaybackDiscoveryStatus.serverVerified,
          PlaybackDiscoveryStatus.matched,
          PlaybackDiscoveryStatus.clientProbeRequired,
        }.contains(line.diagnosticStatus)) {
      return false;
    }
    final provider = line.providerId.trim().toLowerCase().split(':').first;
    if (const {'direct', 'local', 'offline', 'network'}.contains(provider)) {
      return false;
    }
    return _httpHost(line).isNotEmpty;
  }

  /// Coalesce aliases by the complete request, including headers and access
  /// policy. A discovery-owned device check always wins this round.
  void sync(
    List<PlaybackLine> lines, {
    required bool scanning,
    Set<PlaybackRequestKey> panelChecks = const {},
    required bool ready,
    required bool buffering,
    PlaybackLine? current,
  }) {
    if (budget.disposed) return;
    _ready = ready;
    _buffering = buffering;
    _limits();
    // The first inventory can arrive while the decoder is still opening.
    // Until a frame or an explicit panel request, no queue needs its hashes,
    // aliases or notifications. Never skip cancellation of an existing queue.
    if (!ready && _entries.isEmpty && !budget.panelOpen) return;
    final at = _now();
    final next = <_Target, PlaybackLine>{};
    final owned = <PlaybackRequestKey>{};
    for (final line in lines) {
      if (!_eligible(line, at)) continue;
      final key = _target(line);
      if (scanning &&
          line.needsDeviceCheck &&
          !(_unmetered &&
              budget.allowExtraAnimeSample &&
              line.animePlaybackMirror &&
              panelChecks.contains(key.request))) {
        owned.add(key.request);
      }
      final previous = next[key];
      if (previous == null ||
          line.clientVerified && !previous.clientVerified ||
          samePlaybackRoute(current, line)) {
        next[key] = line;
      }
    }
    // The initial result can add a bitrate/height to an originally unknown
    // rendition. Preserve this exact measurement when the page publishes it.
    // Other aliases can still have the original, less specific dimensions.
    _aliases.removeWhere(
      (from, to) => !next.containsKey(from) || !next.containsKey(to),
    );
    for (final alias in _aliases.keys) {
      next.remove(alias);
    }
    final promoted = <_Target, _Check>{};
    _entries.removeWhere((key, entry) {
      if (entry.measured case final sample?) {
        final selected = _target(sample);
        if (selected != key && samePlaybackRoute(sample, next[selected])) {
          if (next.containsKey(key) &&
              key.quality == selected.quality &&
              (key.width == null || key.width == selected.width) &&
              (key.bitrate == null || key.bitrate == selected.bitrate)) {
            _aliases[key] = selected;
            next.remove(key);
          }
          if (!next.containsKey(key)) promoted[selected] = entry;
        }
      }
      if (next.containsKey(key)) return false;
      _discard(entry, at, inventory: lines);
      return true;
    });
    for (final row in next.entries) {
      final line = row.value;
      final entry = _entries.putIfAbsent(row.key, () {
        _changed();
        return promoted[row.key] ?? _Check(line);
      });
      entry.line = line;
      entry.discovery = owned.contains(row.key.request);
      if (!_active(entry) || entry.discovery) {
        if (entry.token != null) _changed();
        entry.cancel();
      }
      // The server's latency is not a measurement from this device. A fresh
      // local observation may satisfy a queued job; never reset its TTL just
      // because the same snapshot was published again.
      if (line.clientVerified &&
          line.available &&
          line.latency != null &&
          line.latency! >= Duration.zero &&
          line.cacheState != 'stale' &&
          !entry.terminal) {
        if (_usedReceipts[line.probeReceipt] == true) {
          if (entry.measured == null) entry.refresh = true;
        } else if (!entry.refresh || entry.failed) {
          _usedReceipts[line.probeReceipt] = true;
          if (entry.measured != null && !entry.discovery) continue;
          entry.cancel();
          entry.record(line, at);
          entry.enrich =
              line.sizeBytes == null &&
              _needsPanelSample?.call(line) != true &&
              (samePlaybackRoute(current, line) ||
                  const {'hls', 'm3u8'}.contains(line.format.toLowerCase()));
          _changed();
        }
      }
    }
    _schedule();
  }

  _Check? _checkFor(PlaybackLine line) {
    if (budget.disposed || _entries.isEmpty || !_eligible(line, _now())) {
      return null;
    }
    final key = _target(line);
    return _entries[_aliases[key] ?? key];
  }

  bool canRetest(PlaybackLine line) {
    final entry = _checkFor(line);
    return entry != null &&
        !entry.discovery &&
        !entry.terminal &&
        entry.token == null &&
        _ready &&
        !_buffering;
  }

  void retest(PlaybackLine line) {
    final entry = _checkFor(line);
    if (entry == null || !canRetest(line)) return;
    // A display alias must not replace the selected rendition of its job.
    if (!_aliases.containsKey(_target(line))) entry.line = line;
    entry.invalidate();
    entry.manual = true;
    _schedule();
    _changed();
  }

  /// Refresh completed requests, never issue a second copy of work in flight.
  void retestAll() {
    if (budget.disposed) return;
    _stopped = false;
    for (final entry in _entries.values) {
      if (entry.finished && !entry.terminal && !entry.discovery) {
        entry.invalidate();
      }
    }
    _schedule();
    _changed();
  }

  /// Share only metrics across aliases. Their provider, identity, and right
  /// to be opened stay with the original row. Never reuse a different track.
  PlaybackLine? measurementOf(PlaybackLine line) {
    final entry = _checkFor(line);
    final sample = entry?.measured;
    if (entry == null || sample == null || !entry.fresh(_now())) return null;
    if (line.adaptive || sample.adaptive) {
      if (line.videoHeight != null &&
              sample.videoHeight != null &&
              line.videoHeight != sample.videoHeight ||
          line.videoWidth != null &&
              sample.videoWidth != null &&
              line.videoWidth != sample.videoWidth ||
          line.bitrate != null &&
              sample.bitrate != null &&
              line.bitrate != sample.bitrate) {
        return null;
      }
    }
    return sample;
  }

  String? statusOf(PlaybackLine line) {
    if (!budget.disposed &&
        _entries.isEmpty &&
        !_ready &&
        !line.clientVerified &&
        _eligible(line, _now())) {
      return '未测';
    }
    if (!budget.disposed &&
        line.expiresAt?.isAfter(_now()) == false &&
        _candidate(line)) {
      return '已过期';
    }
    final entry = _checkFor(line);
    if (entry == null) return null;
    if (entry.running) return '测速中';
    if (entry.token != null) return '排队中';
    if (entry.failed) return '检测失败';
    return measurementOf(line) == null ? '未测' : null;
  }

  bool _canSupplement(_Check entry) =>
      !entry.panelAttempted &&
      budget.allowExtraAnimeSample &&
      entry.measured != null &&
      entry.measured!.sizeBytes == null &&
      _needsPanelSample?.call(entry.measured!) == true;

  void _schedule() {
    final now = _now();
    _entries.removeWhere((_, entry) {
      if (_eligible(entry.line, now)) return false;
      _discard(entry, now);
      return true;
    });
    for (final row in _entries.entries) {
      final entry = row.value;
      if (entry.measured != null && !entry.fresh(now)) {
        entry.invalidate();
        _changed();
      }
      if (!_active(entry) || entry.discovery || entry.failed) {
        continue;
      }
      // Only the estimator can distinguish high variation from a live,
      // damaged, short or otherwise unmeasurable playlist. Revisit that
      // single result once, and only while the larger panel budget applies.
      final supplement = entry.hasResult;
      if (supplement && !_canSupplement(entry)) {
        if (entry.token != null && !entry.running) {
          entry.cancel();
          _changed();
        }
        continue;
      }
      // A budget for concurrency alone would still walk a hundred addresses
      // over cellular. Keep at most two independent standby hosts per
      // network until the viewer explicitly opens the panel.
      if (_constrained && !budget.panelOpen && !entry.manual) {
        final host = entry.host;
        if (_reserves.length < 2) _reserves.putIfAbsent(host, () => row.key);
        if (_reserves[host] != row.key) {
          if (entry.token != null && !entry.running) {
            entry.cancel();
            _changed();
          }
          continue;
        }
      }
      if (entry.token != null) continue;
      final token = entry.token = RulePlaybackCancellationToken(
        probeBudget: budget,
        probeReserved: true,
        measureAnimeSize: true,
        refreshAnimeMeasurement: entry.refresh || supplement,
      );
      unawaited(_check(row.key, entry, token));
      _changed();
    }
  }

  Future<void> _check(
    _Target key,
    _Check entry,
    RulePlaybackCancellationToken token,
  ) async {
    bool current() =>
        _active(entry) &&
        !token.isCancelled &&
        entry.token == token &&
        _target(entry.line) == key;
    PlaybackLine? checked;
    PlaybackLine? submitted;
    try {
      checked = await budget.run(entry.host, token, () {
        final line = entry.line;
        if (!current() || !_eligible(line, _now())) {
          return Future.value(line);
        }
        entry.running = true;
        if (entry.hasResult) entry.panelAttempted = true;
        _changed();
        final request = line.hasFrozenHeaders
            ? line
            : line.withEvidence(freezeHeaders: true);
        submitted = request;
        return _verify(request, token).timeout(const Duration(seconds: 12));
      });
    } catch (_) {
      // A timing failure is local to the row and must not interrupt playback.
    }
    if (entry.token != token) return;
    final valid = current();
    entry.cancel();
    _changed();
    if (!valid) return;
    if (entry.line.expiresAt?.isAfter(_now()) == false) {
      _retireExpired(entry);
      return;
    }
    if (checked != null &&
        !checked.available &&
        !checked.requiresClientProbe &&
        !checked.hasRouteUrl &&
        playbackSourceSlot(checked) == playbackSourceSlot(entry.line) &&
        samePlaybackRoute(submitted, entry.line)) {
      _retire(entry, checked);
      return;
    }
    if (checked == null ||
        !checked.clientVerified ||
        !checked.available ||
        !samePlaybackRoute(checked, submitted) ||
        !_eligible(checked, _now())) {
      entry.invalidate();
      entry.failed = true;
      return;
    }
    _usedReceipts[checked.probeReceipt] = true;
    entry.record(checked, _now());
    if (samePlaybackRoute(submitted, entry.line)) {
      _onResult(entry.line, checked);
    }
    if (!budget.disposed && entry.hasResult && _canSupplement(entry)) {
      _schedule();
    }
  }

  void _discard(_Check entry, DateTime now, {List<PlaybackLine>? inventory}) {
    entry.cancel();
    _changed();
    if (entry.terminal ||
        _onRejection == null ||
        entry.line.expiresAt?.isAfter(now) != false ||
        inventory != null && !inventory.contains(entry.line)) {
      return;
    }
    // A page callback can immediately replace the inventory. Wait until
    // removeWhere is finished, and never retire a renewed or replaced row.
    final generation = budget.generation;
    scheduleMicrotask(() {
      if (!budget.disposed &&
          budget.generation == generation &&
          !_entries.containsKey(_target(entry.line))) {
        _retireExpired(entry);
      }
    });
  }

  void _retireExpired(_Check entry) => _retire(
    entry,
    entry.line.withEvidence(
      outcome: ClientProbeOutcome.rejected,
      sourceErrorCategory: 'expired',
      diagnosticStatus: PlaybackDiscoveryStatus.routeUnavailable,
    ),
  );

  void _retire(_Check entry, PlaybackLine rejected) {
    entry.invalidate();
    entry.terminal = entry.failed = true;
    rememberPlaybackRejection(entry.line, rejected);
    _onRejection?.call(entry.line, rejected);
  }

  @override
  void dispose() {
    budget.dispose();
    for (final entry in _entries.values) {
      entry.cancel();
    }
    _entries.clear();
    _aliases.clear();
    _reserves.clear();
    super.dispose();
  }
}

final class _Check {
  _Check(this.line) : host = _httpHost(line);
  PlaybackLine line;
  final String host;
  PlaybackLine? measured;
  RulePlaybackCancellationToken? token;
  DateTime? until;
  bool running = false;
  bool failed = false;
  bool terminal = false;
  bool manual = false;
  bool discovery = false;
  bool refresh = false;
  bool enrich = false;
  bool panelAttempted = false;

  bool get hasResult => measured != null && !enrich;
  bool get finished => failed || hasResult && token == null;
  bool fresh(DateTime at) => until?.isAfter(at) == true;

  void cancel() {
    final previous = token;
    token = null;
    running = false;
    manual = false;
    previous?.cancel();
  }

  void invalidate() {
    cancel();
    measured = null;
    until = null;
    failed = false;
    refresh = true;
    enrich = false;
  }

  void record(PlaybackLine line, DateTime at) {
    measured = line;
    until = at.add(const Duration(minutes: 5));
    final expiry = line.expiresAt;
    if (expiry != null && expiry.isBefore(until!)) until = expiry;
    failed = refresh = enrich = false;
  }
}

import 'dart:async';

import '../../data/playback_source_repository.dart';
import '../../domain/anime_models.dart';
import '../../playback/anime_route_order.dart';
import '../../playback/playback_request_identity.dart';
import '../../rules/rule_playback_resolver.dart';
import '../playback_line_display.dart';
import 'playback_route_selector.dart';

typedef QuickPlaybackLineLoader =
    Future<List<PlaybackLine>> Function(
      AnimeSubject subject,
      AnimeEpisode episode,
      RulePlaybackCancellationToken cancellationToken,
    );

typedef PlaybackInventoryReview =
    List<PlaybackLine> Function(List<PlaybackLine>);

typedef PlaybackLineVerifier =
    Future<PlaybackLine> Function(
      PlaybackLine line,
      RulePlaybackCancellationToken cancellationToken,
    );

typedef ExpandedPlaybackLineLoader =
    Stream<PlaybackLineLookupUpdate> Function(
      AnimeSubject subject,
      AnimeEpisode episode,
      RulePlaybackCancellationToken cancellationToken,
    );

typedef BackupPlaybackLineLoader =
    Future<List<PlaybackLine>> Function(
      AnimeSubject subject,
      AnimeEpisode episode,
      PlaybackLine currentLine,
      RulePlaybackCancellationToken cancellationToken,
    );

typedef PreserveLoadedPlaybackLine =
    List<PlaybackLine> Function(List<PlaybackLine> lines);

final class PlaybackLineInventory {
  const PlaybackLineInventory({
    required this.lines,
    required this.playableLines,
  });

  final List<PlaybackLine> lines;
  final List<PlaybackLine> playableLines;
}

final class PlaybackLineInventoryUpdate {
  const PlaybackLineInventoryUpdate({
    required this.source,
    required this.inventory,
  });

  final PlaybackLineLookupUpdate source;
  final PlaybackLineInventory inventory;
}

/// Owns playback-line discovery work and the resulting line inventory.
///
/// Selection and recovery policy intentionally remain in their dedicated
/// controllers. This repository owns the cancellation tokens and
/// the progressive lookup subscription so stale work cannot update the page.
final class PlaybackLineRepository {
  PlaybackLineRepository({
    required QuickPlaybackLineLoader loadQuickLines,
    required PlaybackLineVerifier verifyLine,
    required ExpandedPlaybackLineLoader loadExpandedLines,
    required BackupPlaybackLineLoader loadSingleBackup,
    required int initialEpisodeId,
    this.tokenFactory,
    this.animeOrder,
    PlaybackInventoryReview? review,
    Iterable<PlaybackLine> initialLines = const <PlaybackLine>[],
    bool lookupInProgress = false,
  }) : _loadQuickLines = loadQuickLines,
       _verifyLine = verifyLine,
       _loadExpandedLines = loadExpandedLines,
       _loadSingleBackup = loadSingleBackup,
       _review = review,
       _activeEpisodeId = initialEpisodeId,
       _lookupInProgress = lookupInProgress {
    replaceLines(initialLines);
  }

  final QuickPlaybackLineLoader _loadQuickLines;
  final PlaybackLineVerifier _verifyLine;
  final ExpandedPlaybackLineLoader _loadExpandedLines;
  final BackupPlaybackLineLoader _loadSingleBackup;

  final RulePlaybackCancellationToken Function()? tokenFactory;
  final AnimeRouteOrder? Function()? animeOrder;
  RulePlaybackCancellationToken _newToken() =>
      tokenFactory?.call() ?? RulePlaybackCancellationToken();

  final PlaybackInventoryReview? _review;
  late List<PlaybackLine> _lines;
  int _activeEpisodeId;
  StreamSubscription<PlaybackLineLookupUpdate>? _lookupSubscription;
  RulePlaybackCancellationToken? _lookupCancellationToken;
  RulePlaybackCancellationToken? _backupCancellationToken;
  var _lookupInProgress = false;
  var _scanInProgress = false;
  var _scanComplete = false;
  PlaybackRuleCoverage? _ruleCoverage;
  Set<PlaybackRequestKey> _panelChecks = const {};
  Set<PlaybackRequestKey> get panelChecks => _panelChecks;
  var _scanCompletedRules = 0;
  var _scanTotalRules = 0;
  var _disposed = false;

  List<PlaybackLine> get lines => _lines;
  bool get lookupInProgress => _lookupInProgress;
  bool get scanInProgress => _scanInProgress;
  bool get scanComplete => _scanComplete;
  PlaybackRuleCoverage? get ruleCoverage => _ruleCoverage;
  int get scanCompletedRules => _scanCompletedRules;
  int get scanTotalRules => _scanTotalRules;
  bool get backupInProgress => _backupCancellationToken != null;
  bool get hasExpandedLookup => _lookupSubscription != null;
  bool get isDisposed => _disposed;
  RulePlaybackCancellationToken? get activeCancellationToken =>
      _lookupCancellationToken;

  void replaceLines(Iterable<PlaybackLine> lines) =>
      _replaceForEpisode(lines, _activeEpisodeId);

  void _replaceForEpisode(Iterable<PlaybackLine> lines, int episodeId) {
    if (_disposed) return;
    // Review every row of this episode before applying readiness or ranking.
    final rows = List<PlaybackLine>.unmodifiable(
      lines.where((line) => line.episodeId == episodeId),
    );
    final view = _review?.call(rows) ?? rows;
    _lines = identical(view, rows) ? rows : List.unmodifiable(view);
  }

  void resetForEpisode({
    required int episodeId,
    Iterable<PlaybackLine> initialLines = const <PlaybackLine>[],
    required bool lookupInProgress,
  }) {
    if (_disposed) return;
    _replaceForEpisode(initialLines, episodeId);
    _resetLookup(episodeId, loading: lookupInProgress)?.ignore();
  }

  // Install the new owner before cancelling anything. Cancellation handlers
  // are synchronous and can immediately start another lookup for the same ID.
  Future<void>? _resetLookup(
    int episodeId, {
    required bool loading,
    bool complete = false,
    RulePlaybackCancellationToken? owner,
  }) {
    final previous = _lookupCancellationToken;
    final subscription = _lookupSubscription;
    _activeEpisodeId = episodeId;
    _lookupCancellationToken = owner;
    _lookupSubscription = null;
    _lookupInProgress = loading;
    _scanInProgress = false;
    _scanComplete = complete;
    _ruleCoverage = null;
    _panelChecks = const {};
    _scanCompletedRules = 0;
    _scanTotalRules = 0;
    cancelSingleBackupLookup();
    previous?.cancel();
    return subscription?.cancel();
  }

  bool _ownsLookup(RulePlaybackCancellationToken owner) =>
      identical(_lookupCancellationToken, owner) && !owner.isCancelled;

  Future<PlaybackLineInventory?> lookupQuick({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required bool progressive,
    bool hasActivePlayableLine = false,
    bool Function()? acceptResult,
    PreserveLoadedPlaybackLine? preserveLoadedLine,
  }) async {
    if (_disposed) return null;
    final token = _newToken();
    // The old subscription is detached synchronously. Its cleanup may wait
    // for a remote server and cannot own the new open or fail it.
    _resetLookup(
      episode.id,
      loading: true,
      complete: !progressive,
      owner: token,
    )?.ignore();
    // A parallel inventory may open the first verified route. It shares
    // the lookup token, so cancelling that token would also kill the scan.
    bool current() => _ownsLookup(token) && (acceptResult?.call() ?? true);
    try {
      if (!current()) return null;
      final discovered = await _loadQuickLines(subject, episode, token);
      if (!current()) return null;
      final order = animeOrder?.call();
      final verified = await selectFirstReadyPlaybackRoute(
        linesMatchingEpisode(discovered, episode.id),
        parent: token,
        verify: _verifyLine,
        animeOrder:
            order != null &&
                episode.id == order.episodeId &&
                episode.subjectId == subject.id &&
                subject.identityKey == order.catalogKey
            ? order
            : null,
      );
      if (!current()) return null;
      final published = hasActivePlayableLine && preserveLoadedLine != null
          ? preserveLoadedLine(verified)
          : verified;
      final parallel =
          acceptResult != null && (hasExpandedLookup || _scanComplete);
      replaceLines(
        parallel
            ? mergePlaybackLineSnapshot(
                currentLines: _lines,
                snapshotLines: published,
              )
            : published,
      );
      final inventory = _inventory();
      _lookupInProgress =
          inventory.playableLines.isEmpty && progressive && !_scanComplete;
      return inventory;
    } catch (_) {
      if (!current()) return null;
      if (acceptResult != null && (hasExpandedLookup || _scanComplete)) {
        final inventory = _inventory();
        _lookupInProgress = _scanInProgress && inventory.playableLines.isEmpty;
        return inventory;
      }
      if (!hasActivePlayableLine) {
        replaceLines(const <PlaybackLine>[]);
      }
      _lookupInProgress = false;
      rethrow;
    }
  }

  bool startExpandedLookup({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required bool hasActivePlayableLine,
    required PreserveLoadedPlaybackLine preserveLoadedLine,
    required void Function(PlaybackLineInventoryUpdate update) onUpdate,
    required void Function(Object error, StackTrace stackTrace) onError,
    required void Function() onDone,
    ExpandedPlaybackLineLoader? continueWith,
  }) {
    if (_disposed ||
        _activeEpisodeId != episode.id ||
        (continueWith == null
            ? _scanComplete
            : (_ruleCoverage?.remaining ?? 0) == 0) ||
        _scanInProgress ||
        _lookupSubscription != null) {
      return false;
    }
    final token = _lookupCancellationToken ??= _newToken();
    if (token.isCancelled) return false;
    _scanInProgress = true;
    _panelChecks = const {};
    cancelSingleBackupLookup();
    if (!_ownsLookup(token)) return false;
    _scanCompletedRules = 0;
    _scanTotalRules = 0;
    if (!hasActivePlayableLine) _lookupInProgress = true;

    // A slow rule republishes the exact same cached rows while reporting
    // its progress. That echo must not replace a newer panel measurement.
    // A fresh snapshot, withdrawal or network change still owns its verdict.
    var previous = const <PlaybackLine>{};
    var network = token.probeBudget?.generation;
    Iterable<PlaybackLine> snapshot(PlaybackLineLookupUpdate update) {
      final generation = token.probeBudget?.generation;
      final prior = network == generation ? previous : const <PlaybackLine>{};
      network = generation;
      if (update.panelChecks.isEmpty) {
        previous = const {};
        return update.lines;
      }
      final pending = Set<PlaybackLine>.identity();
      previous = pending;
      late final verified = {
        for (final row in _lines)
          if (row.animePlaybackMirror &&
              row.available &&
              row.clientVerified &&
              !row.isLive &&
              row.expiresAt?.isAfter(DateTime.now()) != false)
            playbackRouteKey(row): row,
      };
      return update.lines.map((row) {
        if (!row.animePlaybackMirror ||
            !row.needsDeviceCheck ||
            !update.panelChecks.contains(playbackMediaRequestKey(row))) {
          return row;
        }
        pending.add(row);
        if (!prior.contains(row) ||
            update.withdrawn.any((old) => samePlaybackRoute(old, row))) {
          return row;
        }
        return verified[playbackRouteKey(row)] ?? row;
      });
    }

    final load = continueWith ?? _loadExpandedLines;
    final subscription = load(subject, episode, token).listen(
      (update) {
        if (!_ownsLookup(token)) return;
        var merged = mergePlaybackLineSnapshot(
          currentLines: update.withdrawn.isEmpty
              ? _lines
              : _lines.where(
                  (l) =>
                      !update.withdrawn.any((old) => samePlaybackRoute(l, old)),
                ),
          snapshotLines: snapshot(update),
          replacedProviderId:
              update.phase == PlaybackLineLookupPhase.verification
              ? update.resolvedProviderId
              : null,
          // A continuation owns only the new providers, never previous batches.
          authoritative: update.isComplete && continueWith == null,
        );
        merged = preserveLoadedLine(merged);
        replaceLines(merged);
        final inventory = _inventory();
        _scanInProgress = !update.isComplete;
        _panelChecks = update.panelChecks;
        _scanComplete = update.isComplete && !update.timedOut;
        if (update.isComplete) _ruleCoverage = update.ruleCoverage;
        _scanCompletedRules = update.completedRules;
        _scanTotalRules = update.totalRules;
        _lookupInProgress =
            inventory.playableLines.isEmpty && !update.isComplete;
        onUpdate(
          PlaybackLineInventoryUpdate(source: update, inventory: inventory),
        );
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!_ownsLookup(token)) return;
        _scanInProgress = false;
        _lookupInProgress = false;
        onError(error, stackTrace);
      },
      onDone: () {
        if (!_ownsLookup(token)) return;
        _lookupSubscription = null;
        _scanInProgress = false;
        // Closing a partial/failed stream is not proof of a complete scan.
        // Keep it retryable when the user opens the inventory again.
        _lookupInProgress = false;
        onDone();
      },
    );
    if (!_ownsLookup(token)) {
      unawaited(subscription.cancel());
      return false;
    }
    _lookupSubscription = subscription;
    return true;
  }

  Future<PlaybackLineInventory?> prepareSingleBackup({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required PlaybackLine currentLine,
    required PreserveLoadedPlaybackLine preserveLoadedLine,
  }) async {
    if (_disposed ||
        backupInProgress ||
        _activeEpisodeId != episode.id ||
        currentLine.episodeId != episode.id) {
      return null;
    }
    final token = _backupCancellationToken = _newToken();
    try {
      final snapshot = await _loadSingleBackup(
        subject,
        episode,
        currentLine,
        token,
      );
      if (!identical(_backupCancellationToken, token) ||
          token.isCancelled ||
          snapshot.isEmpty) {
        return null;
      }
      var merged = mergePlaybackLineSnapshot(
        currentLines: _lines,
        snapshotLines: snapshot,
      );
      merged = preserveLoadedLine(merged);
      replaceLines(merged);
      return _inventory();
    } catch (_) {
      // Preparing a backup is best-effort and must not disturb current media.
      return null;
    } finally {
      if (identical(_backupCancellationToken, token)) {
        _backupCancellationToken = null;
      }
    }
  }

  void cancelSingleBackupLookup() {
    final old = _backupCancellationToken;
    _backupCancellationToken = null;
    old?.cancel();
  }

  Future<void> cancelLookup() async {
    await _resetLookup(_activeEpisodeId, loading: false);
  }

  PlaybackLineInventory _inventory() {
    return PlaybackLineInventory(
      lines: _lines,
      playableLines: playablePlaybackLinesInSourceOrder(_lines),
    );
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await cancelLookup();
  }
}

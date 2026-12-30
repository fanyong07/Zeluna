part of '../player_page.dart';

/// The player owns this work for one inventory. Optional observations can
/// annotate a row, but only an explicit choice or the recovery controller
/// may open media. A late result never becomes a command to switch routes.
extension _AnimePlaybackSession on _PlayerPageState {
  AnimeController? get _animeOwner {
    if (!mounted ||
        _leaving ||
        !_lineController.onlineCatalog ||
        _episodeAccount != _accountContextVersion ||
        !usesAnimePlaybackPolicy(widget.request.subject)) {
      return null;
    }
    final owner = ref.read(animeControllerProvider.notifier);
    if (!owner.supportsAnimeProbes ||
        owner.accountContextVersion != _accountContextVersion ||
        owner.playbackInventoryScope != _inventoryScope) {
      return null;
    }
    return owner;
  }

  AnimeRouteOrder? _animeOrder() {
    final owner = _animeOwner;
    if (owner == null || !owner.hasAnimeRouting) return null;
    return AnimeRouteOrder.forEpisode(
      subject: widget.request.subject,
      episode: _episode,
      preferences: owner.animeRoutePreferences,
      history: owner.animePlaybackHistory,
      rememberLine: _currentSettings.rememberLine,
    );
  }

  RulePlaybackCancellationToken _newPlayerProbe() =>
      RulePlaybackCancellationToken(probeBudget: _animeProbes?.budget);

  void _bindAnimeEpisode(AnimeController owner) {
    if (_animeProbes != null || !identical(owner, _animeOwner)) return;
    if (_animeNetwork == null) {
      final provided = widget.playbackNetworkFactory?.call();
      final shared = provided == null ? owner.watchAnimeNetwork() : null;
      _sharedAnimeNetwork = shared != null;
      final monitor = provided ?? shared ?? PlaybackNetworkMonitor();
      _animeNetwork = monitor;
      monitor.addListener(_animeNetworkChanged);
      if (monitor.kind != 'unknown') {
        _animeNetworkKey = monitor.key;
      }
    }
    final network = _animeNetwork!;
    late final AnimeProbeSession probes;
    bool valid() =>
        identical(probes, _animeProbes) &&
        identical(_animeOwner, owner) &&
        _episode.id == probes.episodeId;
    probes = AnimeProbeSession(
      episodeId: _episode.id,
      needsPanelSample: (line) => line.needsAnimeHlsPanelSample,
      verify: (line, token) {
        if (!valid()) {
          token.cancel();
          return Future.value(line);
        }
        return owner.verifyPlaybackLine(
          line,
          enrichMetadata: true,
          cancellationToken: token,
        );
      },
      onResult: (previous, checked) {
        if (valid()) _acceptAnimeObservation(previous, checked);
      },
      onRejection: (previous, rejected) {
        if (valid()) {
          _acceptAnimeObservation(previous, rejected, rejected: true);
        }
      },
    );
    _animeProbes = probes;
    if (owner.hasAnimeRouting &&
        owner.animePlaybackHistory.networkKind != network.kind) {
      scheduleMicrotask(() {
        if (valid()) owner.animePlaybackHistory.setNetwork(network.kind);
      });
    }
    probes.setNetwork(
      key: network.key,
      unmetered: network.unmetered,
      constrained: network.constrained,
    );
    probes.setPanelOpen(_animePanels.isNotEmpty);
    unawaited(network.start());
    _queueAnimeSync();
  }

  void _closeAnimeEpisode({required bool cancel, bool keepNetwork = false}) {
    _cancelAnimePreferenceRetry();
    _endAnimeSample(cancel: cancel);
    _animeProbes?.dispose();
    _animeProbes = null;
    _animePanelOrder.clear();
    if (!keepNetwork) {
      _animeNetwork?.removeListener(_animeNetworkChanged);
      if (!_sharedAnimeNetwork) _animeNetwork?.dispose();
      _sharedAnimeNetwork = false;
      _animeNetwork = null;
      _animeNetworkKey = null;
    }
  }

  void _animeNetworkChanged() {
    final network = _animeNetwork;
    final owner = _animeOwner;
    if (network == null || owner == null) return;
    final initial = _animeNetworkKey == null;
    final changed = !initial && _animeNetworkKey != network.key;
    _animeNetworkKey = network.key;
    if (changed) {
      _cancelAnimePreferenceRetry();
      _retireAnimeNetworkFeedback();
      _animeSample?.cancel();
      _animeSample = null;
      _animeVersion.interrupt();
      _recentRoutes.clear();
      _resetNextEpisodePrefetch();
      _cancelSingleBackupLookup();
      if (!_sharedAnimeNetwork) owner.invalidateAnimeWarmups();
    }
    if (!_sharedAnimeNetwork && owner.hasAnimeRouting) {
      owner.animePlaybackHistory.setNetwork(network.kind, changed: changed);
    }
    _animeProbes?.setNetwork(
      key: network.key,
      initial: initial,
      unmetered: network.unmetered,
      constrained: network.constrained,
    );
    final opened = _openedLine;
    // An old connection can fail after switching networks. Only the initial
    // reading may attach late. A new network needs a genuinely new open.
    if (initial &&
        owner.hasAnimeRouting &&
        opened != null &&
        _animeClock.isRunning &&
        _creditsCurrentEpisode &&
        !_retiredOpen &&
        !_attempt.failed &&
        _animeSample?.isActive != true) {
      _animeSample = owner.animePlaybackHistory.begin(
        opened,
        expectedContextVersion: _accountContextVersion,
      );
      if (_hasFrame) {
        _animeSample?.firstFrame(elapsed: _animeFirstFrame ?? Duration.zero);
        _recordAnimeDimensions();
      }
    }
    _queueAnimeSync();
  }

  void _panelDetection(Object panel, bool visible) {
    final wasOpen = _animePanels.isNotEmpty;
    if (visible) {
      _animePanels.add(panel);
    } else {
      _animePanels.remove(panel);
    }
    if (_animePanels.isNotEmpty == wasOpen) return;
    if (wasOpen) _animePanelOrder.clear();
    _animeProbes?.setPanelOpen(!wasOpen);
    if (!wasOpen) unawaited(_animeNetwork?.refresh());
    _queueAnimeSync();
  }

  void _queueAnimeSync() {
    if (_animeSyncPending || _animeProbes == null) return;
    _animeSyncPending = true;
    scheduleMicrotask(() {
      _animeSyncPending = false;
      final probes = _animeProbes;
      if (probes == null || _animeOwner == null) return;
      _syncAnimeActivity();
      final ready =
          _appInForeground &&
          !_attempt.pending &&
          !_loadingLine &&
          _animeNetwork?.kind != 'offline' &&
          ((_hasFrame && !_playbackFailed) ||
              (probes.budget.panelOpen && !_lineLookupInProgress));
      probes.sync(
        _lines,
        scanning: _lineScanInProgress,
        panelChecks: _hasFrame && !_playbackFailed
            ? _lineRepository.panelChecks
            : const {},
        ready: ready,
        buffering: _buffering && !_playbackFailed,
        current: _retiredOpen ? null : _line,
      );
    });
  }

  void _acceptAnimeObservation(
    PlaybackLine previous,
    PlaybackLine value, {
    bool rejected = false,
  }) {
    final inventory = _lines;
    final index = inventory.indexWhere((l) => identical(l, previous));
    if (index < 0 || value.episodeId != _episode.id) return;
    final active =
        samePlaybackRoute(_line, previous) ||
        samePlaybackRoute(_openedLine, previous);
    if (active && (rejected || _retiredOpen || _attempt.pending)) return;
    // A probe of an active stream only enriches metadata. Keep the decoder's
    // request, headers, eligibility and generation, including while paused.
    final next = active
        ? mergePlaybackLineMediaMetadata(
            current: previous,
            metadata: value,
            clearStaleEstimate: true,
          )
        : value;
    _refreshAnimeUi(() {
      if (active && samePlaybackRoute(_line, previous)) {
        _line = mergePlaybackLineMediaMetadata(
          current: _line!,
          metadata: value,
          clearStaleEstimate: true,
        );
      }
      _lines = [...inventory]..[index] = next;
    });
  }

  void _beginAnimeSample(PlaybackLine line) {
    if (_animeProbes == null || !_creditsCurrentEpisode || _retiredOpen) return;
    _animeClock
      ..reset()
      ..start();
    final owner = _animeOwner;
    if (owner == null || !owner.hasAnimeRouting) return;
    _animeSample = owner.animePlaybackHistory.begin(
      line,
      expectedContextVersion: _accountContextVersion,
      recovery: _pendingRecovery != null && _attempt.automatic,
    );
  }

  void _animePresented(PlaybackLine line) {
    if (_animeProbes == null ||
        !_animeClock.isRunning ||
        !samePlaybackRoute(line, _openedLine)) {
      return;
    }
    _animeFirstFrame = _animeClock.elapsed;
    _animeSample?.firstFrame(elapsed: _animeFirstFrame);
    // The initial buffering event can precede the first decoded picture.
    _syncAnimeActivity();
    _recordAnimeDimensions();
    _animeVersion.start(_position, _animeClock.elapsed);
    _queueAnimeSync();
  }

  void _recordAnimeDimensions() {
    final sample = _animeSample;
    if (sample == null ||
        !sample.isActive ||
        kIsWeb ||
        _usesWebPlayer ||
        !_hasFrame ||
        !_creditsCurrentEpisode ||
        _retiredOpen ||
        _attempt.failed) {
      return;
    }
    final state = _player.state;
    if (!_acceptsNativeMedia(state)) return;
    sample.decodedVideo(
      width: state.videoParams.w,
      height: state.videoParams.h,
    );
  }

  void _syncAnimeActivity() {
    if (_animeProbes == null) return;
    final paused = !_appInForeground || !_wantsPlay;
    _animeSample?.pause(paused);
    _animeSample?.buffering(_buffering);
    if (paused || _buffering) _animeVersion.interrupt();
  }

  void _trackAnimeProgress(Duration position) {
    if (_animeProbes == null ||
        _animeFirstFrame == null ||
        _retiredOpen ||
        !_creditsCurrentEpisode ||
        _attempt.failed) {
      return;
    }
    final playing = _playing && _wantsPlay && _appInForeground;
    _animeSample?.progress(
      position,
      playing: playing,
      buffering: _buffering,
      seekInProgress: !_usesWebPlayer && _recoveryController.seekInProgress,
    );
    if (!playing ||
        _buffering ||
        !_currentSettings.rememberLine ||
        _attempt.temporaryChoice) {
      _animeVersion.interrupt();
      return;
    }
    if (!_animeVersion.progress(
      position,
      _animeClock.elapsed,
      rate: _temporaryPlaybackRate ?? _currentSettings.speed,
    )) {
      return;
    }
    final owner = _animeOwner;
    final line = _openedLine;
    if (owner == null ||
        !owner.hasAnimeRouting ||
        line == null ||
        !_lineController.canRememberDecoded(line) ||
        _lineController.hasFailed(line) ||
        _isManualOnlyLine(line) ||
        !samePlaybackRoute(line, _line) ||
        line.expiresAt?.isAfter(DateTime.now()) == false) {
      return;
    }
    final version = _activeAnimeVersion(_line!);
    final choice = _animeOrder()?.choice;
    if (choice != null &&
        choice.hasPreference &&
        !choice.matchesPreferred(version)) {
      return;
    }
    final subject = widget.request.subject;
    _lineController.rememberDecodedLine(version);
    unawaited(
      owner.animeRoutePreferences
          .remember(
            subject: subject,
            episode: _episode,
            line: version,
            expectedContextVersion: _accountContextVersion,
          )
          .onError((_, _) {}),
    );
    unawaited(
      owner
          .rememberPlaybackProvider(
            subject: subject,
            line: line,
            expectedAccountContextVersion: _accountContextVersion,
          )
          .onError((_, _) {}),
    );
    _scheduleNextEpisodePrefetch();
  }

  void _finishAnimeFailure(
    PlaybackLine line,
    bool active,
    bool definitive, {
    AnimePlaybackFailure? confirmed,
  }) {
    if (_animeSample == null) return;
    if (!active ||
        _attempt.unattributedTransport ||
        _retiredOpen ||
        _animeOwner == null ||
        !_appInForeground ||
        !_wantsPlay ||
        !_creditsCurrentEpisode ||
        !samePlaybackRoute(_openedLine, line) ||
        _attempt.outputFailed) {
      _endAnimeSample(cancel: true);
      return;
    }
    if (_attempt.slowPackets) {
      _endAnimeSample(stalled: true);
      return;
    }
    final readFailed = _attempt.readError || _attempt.transportFailures > 0;
    final failure =
        confirmed ??
        (readFailed && _recoveryController.failedSeekTarget != null
            ? AnimePlaybackFailure.seek
            : readFailed
            ? AnimePlaybackFailure.transport
            : _attempt.timedOut && !_hasFrame
            ? AnimePlaybackFailure.timeout
            : definitive && !_hasFrame
            ? AnimePlaybackFailure.decoder
            : null);
    // Unknown failures must not become positive feedback after ten seconds
    // of good playback, or reset a recovery cooldown.
    _endAnimeSample(cancel: failure == null, failure: failure);
  }

  void _endAnimeSample({
    bool cancel = false,
    bool stalled = false,
    AnimePlaybackFailure? failure,
  }) {
    if (cancel) {
      _animeSample?.cancel();
    } else {
      _animeSample?.finish(
        failure: failure,
        stalled: stalled,
        confirmedStall: stalled ? _attempt.confirmedStall : Duration.zero,
      );
    }
    _animeSample = null;
    _animeClock.stop();
    _animeFirstFrame = null;
    _animeVersion.interrupt();
  }

  // Only use decoder evidence for the current open. A late probe, a
  // previous episode or the source's own "4K" label isn't decoder evidence.
  PlaybackLine _activeAnimeVersion(PlaybackLine row) {
    if (kIsWeb ||
        _usesWebPlayer ||
        !_hasFrame ||
        _loadingLine ||
        _playbackFailed ||
        _retiredOpen ||
        !samePlaybackRoute(row, _openedLine) ||
        !samePlaybackRoute(row, _line)) {
      return row;
    }
    final state = _player.state;
    final height = state.videoParams.h;
    final width = state.videoParams.w;
    if ((height ?? 0) <= 0 ||
        (width ?? 0) <= 0 ||
        !_acceptsNativeMedia(state) ||
        (height == row.videoHeight && width == row.videoWidth)) {
      return row;
    }
    return row.withEvidence(videoHeight: height, videoWidth: width);
  }

  void _cancelAnimePreferenceRetry() {
    final pending = _animePreferenceRetry;
    _animePreferenceRetry = null;
    pending?.cancel();
  }

  Future<void> _retryAnimePreference() async {
    final owner = _animeOwner;
    final probes = _animeProbes;
    final order = _animeOrder();
    if (owner == null ||
        probes == null ||
        order == null ||
        !order.choice.hasPreference ||
        _animePreferenceRetry != null ||
        !_canControlPlayer ||
        _loadingLine) {
      return;
    }
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    final token = _newPlayerProbe();
    _refreshAnimeUi(() => _animePreferenceRetry = token);
    bool active() =>
        _ownsOpen(serial) &&
        _appInForeground &&
        epoch == _automaticRecoveryEpoch &&
        !token.isCancelled &&
        identical(probes, _animeProbes) &&
        identical(owner, _animeOwner) &&
        identical(token, _animePreferenceRetry);
    final elapsed = Stopwatch()..start();
    Duration remaining() => const Duration(seconds: 8) - elapsed.elapsed;
    PlaybackLine? checkedRow;
    var refreshed = const <PlaybackLine>[];

    bool alternative(PlaybackLine row) =>
        !_isManualOnlyLine(row) &&
        !_lineController.differentWork(row) &&
        !samePlaybackRoute(_openedLine, row);
    Future<PlaybackLine?> choose(List<PlaybackLine> rows) async {
      final candidates = order
          .retryCandidates(rows, evidence: _lines)
          .where(alternative)
          .toList();
      final ready = order.preferReady(candidates);
      if (ready != null) return ready;
      final pending = order
          .prioritizeForProbe(candidates)
          .where(
            (row) =>
                row.requiresClientProbe &&
                (checkedRow == null || !samePlaybackRoute(checkedRow, row)),
          )
          .firstOrNull;
      final left = remaining();
      if (pending == null || left <= Duration.zero) return null;
      checkedRow = pending;
      final child = token.fork();
      final unlink = token.register(child.cancel);
      try {
        final verified = await _verifyForOpen(
          pending,
          child,
          timeout: left > const Duration(seconds: 3)
              ? const Duration(seconds: 3)
              : left,
        );
        if (!active() ||
            verified == null ||
            !samePlaybackRoute(pending, verified)) {
          return null;
        }
        return order.preferReady(
          order.retryCandidates([verified], evidence: [..._lines, ...rows]),
        );
      } on TimeoutException {
        return null;
      } finally {
        unlink();
        child.cancel();
      }
    }

    try {
      var found = await choose(
        _lines.where((row) => !_lineController.hasFailed(row)).toList(),
      );
      if (found == null && active() && remaining() > Duration.zero) {
        final result = await token.waitFor(
          owner.refreshAnimePreference(
            widget.request.subject,
            _episode,
            cancellationToken: token,
          ),
          remaining(),
        );
        if (!active() || result == null) return;
        refreshed = result;
        found = await choose(refreshed);
      }
      if (!active()) return;
      // A full scan can contribute new evidence while the retry is waiting.
      // Check the combined inventory again before taking the manual path.
      final live = _animeOrder();
      final target = found == null || live == null
          ? null
          : live
                .retryCandidates([found], evidence: [..._lines, ...refreshed])
                .firstOrNull;
      if (target == null ||
          live == null ||
          !live.isReady(target) ||
          !alternative(target)) {
        _showPlayerToast('本集暂时没有符合偏好的可用版本，保留当前线路');
        return;
      }
      _refreshAnimeUi(() => _lines = upsertPlaybackLine(_lines, target));
      final selected = _currentRow(target);
      if (selected != null &&
          alternative(selected) &&
          live.choice.matchesPreferred(selected) &&
          live.isReady(selected)) {
        _selectLine(selected);
      } else {
        _showPlayerToast('本集暂时没有符合偏好的可用版本，保留当前线路');
      }
    } catch (_) {
      if (active()) _showPlayerToast('重试未成功，已保留当前线路');
    } finally {
      if (identical(_animePreferenceRetry, token)) {
        _cancelAnimePreferenceRetry();
        _refreshAnimeUi();
      }
    }
  }

  Widget _withAnimeLines(Widget child) {
    final probes = _animeProbes;
    if (probes == null || _animeOwner == null) return child;
    final order = _animeOrder();
    final choice = order?.choice;
    final current = _line;
    final fallback =
        current != null &&
            _hasFrame &&
            !_attempt.temporaryChoice &&
            samePlaybackRoute(current, _openedLine) &&
            !_playbackFailed
        ? choice?.fallbackReason(_activeAnimeVersion(current))
        : null;
    final preferredReady =
        fallback != null &&
        order != null &&
        _animePreferenceRetry == null &&
        _lines.any(
          (row) =>
              !samePlaybackRoute(current, row) &&
              order.choice.matchesPreferred(row) &&
              order.isReady(row) &&
              !_lineController.hasFailed(row) &&
              !_isManualOnlyLine(row),
        );
    return AnimeLineScope(
      session: probes,
      order: _animePanelOrder,
      onVisibility: _panelDetection,
      options: _animeLineOptions,
      pinned: (row) =>
          choice?.hasPin == true &&
          choice!.matchesPin(_activeAnimeVersion(row)),
      preferredReady: preferredReady,
      reason: preferredReady
          ? '优先版本已可用，切换时保留当前进度。'
          : _animePreferenceRetry == null
          ? fallback
          : '正在查找本集的偏好版本…',
      retry: fallback == null || _animePreferenceRetry != null
          ? null
          : _retryAnimePreference,
      child: child,
    );
  }

  Future<void> _animeLineOptions(
    BuildContext context,
    PlaybackLine selected,
  ) async {
    final probes = _animeProbes;
    final owner = _animeOwner;
    final row = _currentRow(selected);
    if (probes == null ||
        owner == null ||
        row == null ||
        !_canControlPlayer ||
        _animeDialogOpen) {
      return;
    }
    final serial = _openLineSerial;
    final label = playbackLineProviderLabel(row);
    final measured = probes.measurementOf(row);
    final order = _animeOrder();
    final version = _activeAnimeVersion(row);
    final ranker = LocalRouteRanker.instance;
    bool active() =>
        _ownsOpen(serial) &&
        identical(probes, _animeProbes) &&
        identical(owner, _animeOwner);
    bool selectable(PlaybackLine line) =>
        order != null &&
        line.acceptsPublicProbe &&
        _canSelectPlaybackLine(line) &&
        !_lineController.differentWork(line) &&
        !AnimeRoutePreferences.sourceBlocked(line) &&
        (line.requiresClientProbe
            ? order.canProbe(line)
            : order.isSelectable(line));
    bool canPin(PlaybackLine line) =>
        selectable(line) &&
        !_isManualOnlyLine(line) &&
        !ranker.isAdDemoted(line) &&
        AnimeRoutePreferences.canPin(line);
    _animeDialogOpen = true;
    try {
      final action = await showAnimeLineOptions(
        context: context,
        name: label.contains('://') || label.contains('@') ? '线路选项' : label,
        canPin: canPin(version),
        hasPin: order?.choice.hasPin ?? false,
        pinned: order?.choice.matchesPin(version) ?? false,
        canSelect: selectable(row),
        canReset: order != null,
        reported: order != null && ranker.isAdDemoted(row),
        reason: order?.history?.reasonFor(row),
        canRetest: probes.canRetest(row),
        response: measured?.probeResponseTime,
        firstChunk: measured?.probeFirstChunkTime,
        firstFrame: samePlaybackRoute(_openedLine, row)
            ? _animeFirstFrame
            : null,
      );
      if (action == null || !active() || !context.mounted) return;
      final current = _currentRow(row);
      if (current == null) return;
      if (action == AnimeLineAction.retest) {
        probes.retest(current);
        return;
      }
      if (order == null || !owner.hasAnimeRouting) return;
      final subject = widget.request.subject;
      final preferences = owner.animeRoutePreferences;
      final account = _accountContextVersion;
      final String message;
      _cancelAnimePreferenceRetry();
      switch (action) {
        case AnimeLineAction.once:
          if (!selectable(current)) return;
          if (samePlaybackRoute(current, _openedLine) &&
              _hasFrame &&
              !_playbackFailed) {
            _refreshAnimeUi(() => _attempt.temporaryChoice = true);
            _animeVersion.interrupt();
            _showPlayerToast('仅本次使用，不更改线路记忆');
          } else {
            _selectLine(current, temporaryChoice: true);
          }
          return;
        case AnimeLineAction.pin:
          final target = _activeAnimeVersion(current);
          if (!canPin(target)) return;
          await preferences.pin(
            subject: subject,
            episode: _episode,
            line: target,
            expectedContextVersion: account,
          );
          if (!active() || _animeOrder()?.choice.matchesPin(target) != true) {
            return;
          }
          message = '已设为本番优先，下次播放时生效';
        case AnimeLineAction.unpin:
          await preferences.clearPin(
            subject: subject,
            episode: _episode,
            expectedContextVersion: account,
          );
          message = '已取消本番优先';
        case AnimeLineAction.reset:
          if (!await confirmAnimeRouteReset(context) || !active()) return;
          await owner.resetAnimeRouteFor(
            subject,
            _episode,
            expectedContextVersion: account,
          );
          if (!active()) return;
          _preferredProviderId = null;
          _attempt.temporaryChoice = true;
          _animeVersion.interrupt();
          message = '本番已恢复默认顺序';
        case AnimeLineAction.report:
          if (!selectable(current)) return;
          _lineController.reportAd(current);
          message = '已标记疑似广告，7 天内优先使用其他线路';
        case AnimeLineAction.undo:
          ranker.undoAdReport(current);
          _lineController.undoAdReport(current);
          message = '已撤销广告标记';
        case AnimeLineAction.retest:
          return;
      }
      if (!active()) return;
      owner.invalidateAnimeWarmups();
      _resetNextEpisodePrefetch();
      _clearWarmupTransitionState();
      _recentRoutes.clear();
      _refreshAnimeUi();
      _showPlayerToast(message);
    } catch (_) {
      if (active()) _showPlayerToast('未能保存线路设置，请重试');
    } finally {
      _animeDialogOpen = false;
    }
  }
}

import 'dart:async';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:screen_brightness/screen_brightness.dart';

import '../app/async_anime_gate.dart';
import '../app/app_theme.dart';
import '../accounts/local_account_repository.dart';
import '../data/anime_controller.dart';
import '../data/episode_schedule_provider.dart';
import '../data/danmaku_repository.dart' show ManualDanmakuCandidate;
import '../data/playback_prefetch_cache.dart';
import '../playback/anime_playback_history.dart';
import '../playback/anime_probe_session.dart';
import '../playback/anime_route_order.dart';
import '../playback/anime_route_preferences.dart';
import '../playback/anime_version_window.dart';
import '../playback/playback_network.dart';
import '../playback/catalog_short_clip.dart';
import '../playback/local_route_ranker.dart';
import '../playback/playback_discovery_controller.dart'
    show PlaybackDiscoveryController;
import '../playback/playback_request_identity.dart';
import '../data/playback_source_repository.dart';
import '../domain/anime_models.dart';
import '../domain/episode_matching.dart';
import '../domain/episode_schedule.dart';
import '../domain/subject_content_type.dart';
import '../downloads/batch_download_sheet.dart';
import '../library/bangumi_sync_service.dart';
import '../sources/media_library_adapter.dart';
import '../recommendations/recommendation_playback.dart';
import '../rules/rule_playback_resolver.dart';
import '../settings/settings_page.dart';
import '../shared_ui/app_chrome.dart';
import '../shared_ui/app_interactions.dart';
import '../shared_ui/danmaku_display_controls.dart';
import '../shared_ui/app_navigation.dart';
import '../shared_ui/poster_card.dart';
import 'anime4k/anime4k_controller.dart';
import 'app_fullscreen.dart';
import 'danmaku/danmaku_controller.dart';
import 'danmaku_overlay.dart';
import 'gestures/player_gesture_controller.dart';
import 'lines/manual_line_switch.dart';
import 'lines/playback_line_controller.dart';
import 'lines/playback_line_repository.dart';
import 'lines/playback_recovery_controller.dart';
import 'local_media.dart';
import 'external_player_launcher.dart';
import 'ui/external_playback_sheet.dart';
import 'playback_continuity.dart';
import 'playback_journal.dart';
import 'player_pip_controller.dart';
import 'sleep_timer_controller.dart';
import 'skip/episode_skip_controller.dart';
import 'skip/episode_skip_resolver.dart';
import 'skip/skip_segment.dart';
import 'playback_line_display.dart';
import 'ui/anime_probe_controls.dart';
import 'ui/playback_line_tile.dart';
import 'playback_performance_trace.dart';
import 'session/playback_session_controller.dart';
import 'session/playback_session_event.dart';
import 'session/playback_session_state.dart';
import 'video/native_video_controller.dart';
import 'video/media_transport_failure.dart';
import 'video/native_video_compatibility.dart';
import 'video/native_playback_gate_stub.dart'
    if (dart.library.io) 'video/native_playback_gate_io.dart';
import 'video/web_video_controller.dart';
import 'web_stream_player.dart';
import 'subtitles/subtitle_store.dart';
import 'subtitles/subtitle_repository.dart';
import 'subtitles/subtitle_overlay.dart';
import 'subtitles/subtitle_panel.dart';
import 'subtitles/supplemental_subtitle_controller.dart';

part 'lines/anime_playback_session.dart';
part 'ui/player_canvas.dart';
part 'ui/player_chrome.dart';
part 'ui/player_panels.dart';
part 'ui/player_mobile_layout.dart';
part 'ui/player_desktop_layout.dart';
part 'ui/player_windows_sidebar.dart';

const _episodeTransitionSafetyMargin = Duration(seconds: 30);

bool webPlaybackEventIsCurrent({
  required int eventGeneration,
  required int currentGeneration,
}) {
  return eventGeneration == currentGeneration;
}

final episodeSkipRepositoryProvider = Provider<EpisodeSkipRepository>((ref) {
  final repository = EpisodeSkipRepository();
  ref.onDispose(repository.dispose);
  return repository;
});

class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({
    super.key,
    required this.request,
    this.nativeVideoControllerFactory,
    this.recoveryClock,
    this.playbackNetworkFactory,
  });

  final PlaySessionRequest request;

  /// Test-only engine seam. The page owns and disposes the returned controller.
  @visibleForTesting
  final NativeVideoController Function(int Function() readOpenSerial)?
  nativeVideoControllerFactory;

  @visibleForTesting
  final DateTime Function()? recoveryClock;

  @visibleForTesting
  final PlaybackNetworkMonitor Function()? playbackNetworkFactory;

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

enum _PanelKind {
  episode('选集'),
  line('播放来源'),
  danmaku('弹幕设置'),
  settings(''),
  subtitle('字幕与音轨');

  const _PanelKind(this.title);
  final String title;
}

// An outgoing AnimatedSwitcher child may still dispatch a callback. Reopening
// the same kind of panel creates a distinct owner for its actions.
final class _PanelVisit {
  _PanelVisit(this.kind);
  final _PanelKind kind;
}

/// Evidence owned by one open, including retries of the same URL. The
/// session owns the generation. User intent and spare budgets span retries.
final class _OpenAttempt {
  _OpenAttempt({
    this.automatic = false,
    this.pending = false,
    this.tracksAnime = false,
    bool deferFallback = false,
  }) : _openingWarmupTransitionPrimary = deferFallback;

  final bool automatic;
  final bool tracksAnime;
  bool animeNetworkRetired = false;
  bool pending;
  bool _openingWarmupTransitionPrimary;
  bool failed = false;
  bool outputFailed = false;
  bool temporaryChoice = false;
  bool timedOut = false;
  bool readError = false;
  bool unattributedTransport = false;
  bool adBackupSearched = false;
  bool checkedAnimeReserve = false;
  bool stallHintShown = false;
  bool slowPackets = false;
  Duration confirmedStall = Duration.zero;
  bool manualRequest = false;
  bool tailReplayed = false;
  bool? interruptOnly;
  bool requireMatchingCut = false;
  int transportFailures = 0;
  Timer? nativeErrorGuard;
  RulePlaybackCancellationToken? metadataProbe;
  RulePlaybackCancellationToken? openProbe;

  void retire() {
    nativeErrorGuard?.cancel();
    metadataProbe?.cancel();
    openProbe?.cancel();
  }
}

class _PlayerPageState extends ConsumerState<PlayerPage>
    with WidgetsBindingObserver {
  late AnimeEpisode _episode;
  late String _currentEpisodeKey;
  late int _episodeAccount;

  String _episodeKeyFor(AnimeEpisode episode) =>
      episode.scopedKey(subjectKey: widget.request.subject.identityKey);

  void _setEpisode(AnimeEpisode episode) {
    _episode = episode;
    // Changing routes can renew inventory ownership, never the viewer who
    // selected this episode and supplied its resume position.
    _episodeAccount = _accountContextVersion;
    _catalogPositionBeforeExternal = null;
    _currentEpisodeKey = _episodeKeyFor(episode);
  }

  late final _sequence = EpisodeSequence(widget.request.episodes);
  final _episodeSelection = EpisodeSelectionGate();
  Future<bool>? _stoppingEpisode;
  late final NativeVideoController _nativeVideo;
  late final WebVideoController _webVideo;
  late final PlayerGestureController _gestureController;
  late final PlaybackSessionController _sessionController;
  late final PlaybackLineController _lineController;
  late final PlaybackLineRepository _lineRepository;
  AnimeProbeSession? _animeProbes;
  PlaybackNetworkMonitor? _animeNetwork;
  bool _sharedAnimeNetwork = false;
  Object? _animeNetworkKey;
  final _animePanels = <Object>{};
  final _animePanelOrder = AnimePanelOrder();
  bool _animeDialogOpen = false;
  RulePlaybackCancellationToken? _animePreferenceRetry;
  bool _animeSyncPending = false;
  final _animeClock = Stopwatch();
  final _animeVersion = AnimeVersionWindow();
  AnimePlaybackSample? _animeSample;
  Duration? _animeFirstFrame;

  void _refreshAnimeUi([VoidCallback? edit]) {
    if (mounted && !_leaving) setState(() => edit?.call());
  }

  late final PlaybackRecoveryController _recoveryController;
  late final NextEpisodeWarmupCoordinator _nextEpisodeWarmupCoordinator;
  final _recentRoutes = NextEpisodeWarmupCache(
    ttl: const Duration(seconds: 90),
    maxEntries: 4,
  );
  Object? _recentScope;
  Object? _openedScope;
  Object? _inventoryScope;
  Timer? _inventoryRetry;
  bool _retiredInventory = false;
  bool get _retiredOpen =>
      _retiredInventory ||
      (_opened != null && _opened!.account != _accountContextVersion);
  late DanmakuController _danmakuController;
  final _danmakuDrafts = <String, String>{};
  late final Anime4KController _anime4kController;
  late PlaybackPerformanceTrace _playbackTrace;
  NativeMediaEventGuard get _nativeMediaEvents => _nativeVideo.events;
  late final SleepTimerController _sleepTimerController;
  late final PlayerPipController _pipController;
  bool _pipSupported = false;
  bool _pipActive = false;
  bool get _inPipMode => _pipActive && !_pipController.isWindows;
  final _skipController = EpisodeSkipController();
  final _autoSkippedSegmentKeys = <(String, SkipSegmentType)>{};
  final _ignoredSegmentKeys = <(String, SkipSegmentType)>{};
  Duration _lineResumePosition = Duration.zero;
  Duration? _catalogPositionBeforeExternal;
  final _appFullscreen = AppFullscreenController();
  final _subscriptions = <StreamSubscription<dynamic>>[];
  PlaybackLine? _line;
  ({PlaybackLine line, int account, bool conflict})? _opened;
  PlaybackLine? get _openedLine => _opened?.line;
  String? get _loadedUrl => _openedLine?.url?.trim();
  String? _playerMessage;
  String? _lineLookupMessage;
  Timer? _expandedLineUiThrottle;
  bool _expandedLineUiPending = false;
  RulePlaybackCancellationToken? _reserveProbeToken;
  // One budget per viewer action, including every automatic reopen before
  // the first picture. Scope by request so aliases cannot restart a check.
  final _checkedSpares = <PlaybackRequestKey>{};
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Duration _buffer = Duration.zero;
  // Native timeline events keep recovery/watchdog state current without
  // rebuilding mobile metadata, episode grids or sorting every route again.
  final _timelineRevision = ValueNotifier<int>(0);
  double _volume = 100;
  double _lastNonZeroVolume = 100;
  double? _appliedRate;
  double? _appliedVolume;
  var _manualVolumeOverride = false;
  bool _controlsVisible = true;
  bool _controlMenuOpen = false;
  final _danmakuInputFocus = FocusNode(debugLabel: 'Player danmaku input');
  double? _temporaryPlaybackRate;
  bool _pointerInChromeHotZone = false;
  var _playing = false;
  var _buffering = false;
  var _loadingLine = false;
  var _playbackFailed = false;
  var _fullscreen = false;
  bool? _requestedWindowFullscreen;
  bool get _switchingWindowMode => _requestedWindowFullscreen != null;
  var _initialFullscreenChecked = false;
  var _muted = false;
  var _leaving = false;
  var _engineRetired = false;
  final _journalPage = PlaybackJournal.newPage();
  var _attempt = _OpenAttempt();
  int get _openLineSerial => _sessionController.state.generation;
  var _automaticRecoveryEpoch = 0;
  late final _manualSwitch = ManualLineSwitch(now: widget.recoveryClock);
  bool _expeditedRecovery = false;
  RulePlaybackCancellationToken? _manualCheck;

  ({int epoch, int openSerial})? _expandedRecoveryOwner;
  ({RulePlaybackCancellationToken token, int epoch, int open})?
  _pendingAnimeStartup;

  bool get _awaitingAnimeStartup {
    final pending = _pendingAnimeStartup;
    return pending != null &&
        identical(pending.token, _lineRepository.activeCancellationToken) &&
        !pending.token.isCancelled &&
        _canRecoverAutomatically(pending.epoch, open: pending.open);
  }

  bool get _hasFrame =>
      _sessionController.state.hasFrame &&
      (_usesWebPlayer || !_nativeVideo.awaitingRestoredFrame);
  bool get _wantsPlay =>
      _sessionController.state.userIntent == PlaybackIntent.playing;
  // EOF already stopped the previous episode. Until the switch settles,
  // the playback button controls the pending intent, not that old decoder.
  bool get _showPause => _playing || (_stoppingEpisode != null && _wantsPlay);
  bool get _ended =>
      _sessionController.state.mediaPhase == PlaybackSessionPhase.ended;
  bool get _canControlPlayer => mounted && !_leaving && !_engineRetired;
  bool get _acceptsMedia =>
      _canControlPlayer && _sessionController.state.acceptsMedia;
  ({PlaybackLine target, String strategy, String? from})? _pendingRecovery;
  var _finalFailureTraceRecorded = false;
  PlaybackSettings _currentSettings = const PlaybackSettings();
  bool get _appInForeground => _sessionController.state.appInForeground;
  Duration? _pendingInitialResumePosition;
  _PanelVisit? _panel;
  SupplementalSubtitleController? _supplementalSubtitles;
  int _subtitleStoreEpoch = 0;
  String? _subtitleStorageError;
  bool _theaterMode = false;
  ({RulePlaybackCancellationToken token, Stopwatch clock})? _warmup;
  PlaybackLine? _warmupTransitionPrimary;
  PlaybackLine? _warmupTransitionFallback;
  ({int serial, Timer timeout})? _pendingAdSwitch;
  var _accountContextVersion = 0;
  late Future<void> Function() _endPlayback;
  _EpisodeWatch? _watch;

  Player get _player => _nativeVideo.player;
  WebStreamPlayerController get _webPlayerController =>
      _webVideo.surfaceController;
  FocusNode get _shortcutFocusNode => _gestureController.shortcutFocusNode;
  List<PlaybackLine> get _lines =>
      _inventoryCurrent ? _lineRepository.lines : const [];
  set _lines(List<PlaybackLine> value) => _lineRepository.replaceLines(value);
  // A background inventory refresh must not mask an already presented frame.
  bool get _lineLookupInProgress =>
      !_hasFrame && _lineRepository.lookupInProgress;
  bool get _lineScanInProgress => _lineRepository.scanInProgress;
  bool get _lineScanComplete => _lineRepository.scanComplete;
  bool get _backupLookupInProgress => _lineRepository.backupInProgress;
  bool get _scanning =>
      _lineScanInProgress || _lineRepository.hasExpandedLookup;
  String? get _preferredProviderId => _lineController.preferredProviderId;
  set _preferredProviderId(String? value) =>
      _lineController.preferredProviderId = value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _nativeVideo =
        widget.nativeVideoControllerFactory?.call(() => _openLineSerial) ??
        NativeVideoController(readOpenSerial: () => _openLineSerial);
    _nativeVideo.onSurfaceChanged = () {
      if (mounted) setState(() {});
    };
    _nativeVideo.onSurfaceUnavailable = _handleVideoOutputFailure;
    _webVideo = WebVideoController();
    _sleepTimerController = SleepTimerController(
      onTriggered: () {
        unawaited(_pausePlayback());
        _showPlayerToast('定时关闭已触发，已暂停播放');
      },
    );
    _pipController = PlayerPipController(
      onChanged: (active) {
        if (!mounted) return;
        if (active && !_pipController.isWindows) {
          final messenger = ScaffoldMessenger.maybeOf(context);
          messenger?.clearSnackBars();
          messenger?.removeCurrentSnackBar();
        }
        setState(() {
          _pipActive = active;
          if (active && _pipController.isWindows) _fullscreen = false;
        });
      },
    );
    unawaited(_initializePip());
    _gestureController = PlayerGestureController();
    _nextEpisodeWarmupCoordinator = NextEpisodeWarmupCoordinator();
    final owner = ref.read(animeControllerProvider.notifier);
    _accountContextVersion = owner.accountContextVersion;
    _setEpisode(widget.request.episode);
    final onlineCatalog =
        !widget.request.offlineOnly &&
        _usesProgressiveRuleLookup(widget.request.subject);
    if (onlineCatalog) _inventoryScope = owner.playbackInventoryScope;
    _endPlayback = owner.beginPlaybackSession();
    _sessionController = PlaybackSessionController(episodeId: _episode.id);
    _lineController = PlaybackLineController(
      animeOrder: _animeOrder,
      allowBurnedInFallback: _allowBurnedInFallback,
      onlineCatalog: onlineCatalog,
      catalogKey: widget.request.subject.identityKey,
      catalogMovie:
          onlineCatalog &&
          subjectContentTypeOf(widget.request.subject) ==
              SubjectContentType.movie,
    );
    final initial = widget.request.initialLine;
    _line = initial != null && onlineCatalog && _isManualOnlyLine(initial)
        ? null
        : initial;
    unawaited(_initializeSupplementalSubtitles());
    _loadingLine = _isPlayableLine(_line);
    _lineRepository = PlaybackLineRepository(
      animeOrder: _animeOrder,
      tokenFactory: _newPlayerProbe,
      loadQuickLines: (subject, episode, cancellationToken) => ref
          .read(animeControllerProvider.notifier)
          .linesForEpisode(
            subject,
            episode,
            cancellationToken: cancellationToken,
          ),
      verifyLine: (line, cancellationToken) {
        if (!mounted || !_inventoryCurrent) {
          cancellationToken.cancel();
          return Future.value(line);
        }
        return ref
            .read(animeControllerProvider.notifier)
            .verifyPlaybackLine(
              line,
              enrichMetadata: false,
              cancellationToken: cancellationToken,
            );
      },
      loadExpandedLines: (subject, episode, cancellationToken) => ref
          .read(animeControllerProvider.notifier)
          .lineUpdatesForEpisode(
            subject,
            episode,
            cancellationToken: cancellationToken,
          ),
      loadSingleBackup:
          (subject, episode, currentLine, cancellationToken) async {
            final scope = _reserveScope;
            final lines = await ref
                .read(animeControllerProvider.notifier)
                .prepareSingleBackupForEpisode(
                  subject,
                  episode,
                  currentLine: currentLine,
                  cancellationToken: cancellationToken,
                );
            return mounted && scope == _reserveScope ? lines : const [];
          },
      review: _lineController.reviewedLines,
      initialLines: initialPlaybackLinesForDisplay(widget.request.initialLine),
      initialEpisodeId: _episode.id,
      lookupInProgress: !_loadingLine && !widget.request.offlineOnly,
    );
    _bindAnimeEpisode(owner);
    _recoveryController = PlaybackRecoveryController(now: widget.recoveryClock);
    _danmakuInputFocus.addListener(_handleDanmakuInputFocus);
    _danmakuController = _newDanmakuController();
    _anime4kController = Anime4KController(
      platform: defaultTargetPlatform,
      getProperty: _readMpvProperty,
      setProperty: _writeMpvProperty,
    )..addListener(_handleAnime4KChanged);
    _startPlaybackTrace();
    _nativeVideo.onTransportFailure = _handleMediaTransportFailure;
    _pendingInitialResumePosition = widget.request.resumePosition;
    // Expanded discovery and manual selection can supply an explicit recovery
    // position before any open has had a chance to initialize the timeline.
    _lineResumePosition = playbackRecoveryPosition(
      _pendingInitialResumePosition ?? Duration.zero,
    );
    _resetPlaybackStallWatchdog(
      position: widget.request.resumePosition,
      grace: const Duration(seconds: 5),
    );
    _recoveryController.startStallWatchdog(
      PlaybackRecoveryController.stallWatchdogInterval,
      _checkPlaybackStall,
    );
    _bindPlayer();
    _subscriptions.add(
      _appFullscreen.changes.listen((enabled) {
        if (!mounted || _fullscreen == enabled) return;
        setState(() => _fullscreen = enabled);
        if (!enabled) unawaited(_restoreSystemUi());
      }),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _requestPlayerFocus();
      _applyPlaybackSettings(_currentSettings);
      if (_isPlayableLine(_line)) {
        unawaited(_openLine(_line!, automatic: onlineCatalog));
        if (!widget.request.offlineOnly &&
            widget.request.subject.source != 'direct') {
          unawaited(_resolveLinesForCurrentEpisode(autoplay: false));
        }
      } else if (!widget.request.offlineOnly) {
        unawaited(_resolveLinesForCurrentEpisode());
      } else {
        _recordFinalPlaybackFailure(reason: 'offline_line_unavailable');
      }
    });
  }

  Future<void> _initializePip() async {
    final supported = await _pipController.initialize();
    if (mounted && supported) setState(() => _pipSupported = true);
  }

  Future<void> _togglePip() async {
    final params = _player.state.videoParams;
    final changed = await _pipController.toggle(
      active: _pipActive,
      width: params.dw ?? params.w,
      height: params.dh ?? params.h,
    );
    if (!changed) _showPlayerToast('未能切换小窗模式，请重试');
  }

  void _handleDanmakuChanged() {
    _skipController.updateDanmaku(_danmakuController.remoteComments);
    if (mounted) setState(() {});
  }

  void _handleAnime4KChanged() {
    if (mounted) setState(() {});
  }

  Future<String> _readMpvProperty(String property) async {
    final platform = _player.platform;
    if (platform is! NativePlayer) {
      throw UnsupportedError('The current player is not backed by libmpv.');
    }
    final nativePlayer = platform as dynamic;
    final value = await nativePlayer.getProperty(property);
    return value?.toString() ?? '';
  }

  Future<void> _writeMpvProperty(String property, String value) async {
    final platform = _player.platform;
    if (platform is! NativePlayer) {
      throw UnsupportedError('The current player is not backed by libmpv.');
    }
    final nativePlayer = platform as dynamic;
    await nativePlayer.setProperty(property, value);
  }

  void _note(PlaybackStep step) => PlaybackJournal.note(
    step,
    page: _journalPage,
    episode: _episode.number.toInt(),
    serial: _openLineSerial,
  );

  void _startPlaybackTrace() {
    _note(PlaybackStep.requested);
    _playbackTrace = PlaybackPerformanceTrace();
    _pendingRecovery = null;
    _finalFailureTraceRecorded = false;
    _playbackTrace.record(
      'play_requested',
      fields: <String, Object?>{
        'episode_number': _episode.number,
        'content_source': widget.request.subject.source,
        'offline': widget.request.offlineOnly,
      },
    );
  }

  Map<String, Object?> _lineTraceFields(PlaybackLine line) {
    return <String, Object?>{
      'provider': line.providerId,
      'format': line.format,
      'server_verified': line.serverVerified,
      'client_verified': line.clientVerified,
      'requires_client_probe': line.requiresClientProbe,
      'cache_state': line.cacheState,
      'source_error_category': line.sourceErrorCategory,
      if (line.latency != null)
        'source_latency_ms': line.latency!.inMilliseconds,
    };
  }

  void _recordFirstFrame(PlaybackLine line) {
    if (!_sessionController.dispatch(
      PlaybackSessionEvent.firstFrame(line.id),
    )) {
      return;
    }
    _note(PlaybackStep.firstFrame);
    _manualSwitch.firstFrame(
      line: line,
      intent: _automaticRecoveryEpoch,
      serial: _openLineSerial,
      position: _position,
    );
    _checkedSpares.clear();
    if (!_usesWebPlayer) _recoveryController.noteNativeFrame();
    final current =
        !_retiredOpen && _inventoryCurrent && _creditsCurrentEpisode;
    if (current) {
      _lineController.rememberDecodedLine(
        line,
        rememberProvider: _animeOrder() == null,
        duration: !_usesWebPlayer && line.animePlaybackMirror
            ? _player.state.duration
            : null,
      );
    }
    _lineController.onFirstFrame(
      line,
      _position,
      rememberFallback:
          current && _animeProbes == null && _currentSettings.rememberLine,
    );
    if (current) _animePresented(line);
    if (_creditsCurrentEpisode) {
      _catalogPositionBeforeExternal = null;
      _recordRecommendationFirstFrame();
    }
    _playbackTrace.record('first_frame', fields: _lineTraceFields(line));
    _syncSkipDuration();
    if (!_usesWebPlayer && _player.platform is NativePlayer) {
      unawaited(_loadSkipChapters(_openLineSerial));
    }
    _loadEnabledDanmakuAfterFirstFrame();
    final metadataOpenSerial = _openLineSerial;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_ownsOpen(metadataOpenSerial)) return;
      // Fill the visible route inventory only after the first frame; discovery
      // does not replace a healthy selection or block native startup.
      _startExpandedLineLookup(autoplay: false);
      if (!_retiredOpen && _inventoryCurrent && _animeProbes == null) {
        unawaited(_enrichSelectedLineMetadata(line, metadataOpenSerial));
      }
    });
    _playbackTrace.recordBufferingChanged(
      buffering: false,
      fields: <String, Object?>{
        ..._lineTraceFields(line),
        'outcome': 'resumed',
      },
    );
    if (_pendingRecovery case final pending?) {
      _playbackTrace.record(
        'playback_recovered',
        fields: <String, Object?>{
          ..._lineTraceFields(line),
          'recovery_strategy': samePlaybackRoute(pending.target, line)
              ? pending.strategy
              : 'manual_override',
          if (pending.from?.isNotEmpty == true) 'from_provider': pending.from,
          'to_provider': line.providerId,
        },
      );
      _pendingRecovery = null;
    }
    _finalFailureTraceRecorded = false;
    if (current &&
        _currentSettings.rememberLine &&
        !_lineController.hasEditionConflict(line)) {
      if (_animeProbes == null) {
        final controller = ref.read(animeControllerProvider.notifier);
        unawaited(
          controller
              .rememberPlaybackProvider(
                subject: widget.request.subject,
                line: line,
                expectedAccountContextVersion: _accountContextVersion,
              )
              .onError((_, _) {}),
        );
      }
      _scheduleNextEpisodePrefetch();
    }
    if (samePlaybackRoute(line, _warmupTransitionPrimary) ||
        samePlaybackRoute(line, _warmupTransitionFallback)) {
      _clearWarmupTransitionState();
    }
  }

  Future<PlaybackLine?> _verifyForOpen(
    PlaybackLine line,
    RulePlaybackCancellationToken token, {
    bool metadata = false,
    Duration timeout = const Duration(seconds: 12),
  }) => token.waitFor(
    ref
        .read(animeControllerProvider.notifier)
        .verifyPlaybackLine(
          line,
          enrichMetadata: metadata,
          forceRefresh: !metadata,
          cancellationToken: token,
        ),
    timeout,
  );

  Future<void> _enrichSelectedLineMetadata(
    PlaybackLine line,
    int openSerial,
  ) async {
    final uri = Uri.tryParse(line.url ?? '');
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        widget.request.offlineOnly ||
        (line.sizeBytes != null &&
            line.videoWidth != null &&
            line.videoHeight != null)) {
      return;
    }
    final attempt = _attempt;
    attempt.metadataProbe?.cancel();
    final token = attempt.metadataProbe = RulePlaybackCancellationToken();
    try {
      final metadata = await _verifyForOpen(line, token, metadata: true);
      if (metadata == null ||
          !_ownsOpen(openSerial) ||
          token.isCancelled ||
          !samePlaybackRoute(_line, line)) {
        return;
      }
      final current = _line!;
      final enriched = mergePlaybackLineMediaMetadata(
        current: current,
        metadata: metadata,
      );
      setState(() {
        _line = enriched;
        _lines = upsertPlaybackLine(_lines, enriched);
      });
    } catch (_) {
      // Optional information must never pause, reopen or fail active playback.
    } finally {
      token.cancel();
      if (identical(attempt.metadataProbe, token)) attempt.metadataProbe = null;
    }
  }

  void _clearWarmupTransitionState() {
    _warmupTransitionPrimary = null;
    _warmupTransitionFallback = null;
    _attempt._openingWarmupTransitionPrimary = false;
  }

  AnimeEpisode? get _nextEpisode =>
      widget.request.offlineOnly ? null : _sequence.next(_episode);
  AnimeEpisode? get _previousEpisode =>
      widget.request.offlineOnly ? null : _sequence.previous(_episode);

  static bool _isPrefetchableLine(PlaybackLine? line) {
    final provider = line?.providerId.trim().toLowerCase() ?? '';
    return provider.isNotEmpty &&
        provider != 'direct' &&
        provider != 'local' &&
        provider != 'network' &&
        provider != 'offline' &&
        !provider.startsWith('direct:') &&
        !provider.startsWith('local:') &&
        !provider.startsWith('network:') &&
        !provider.startsWith('offline:');
  }

  bool get _bufferedToEnd =>
      _duration > Duration.zero &&
      _buffer >= _duration &&
      _position < _duration;

  // A known terminal ending can trigger the next open well before EOF.
  Duration get _expectedTransition {
    if (!_currentSettings.autoNext) return _duration;
    for (final s in _skipController.segments) {
      if (s.type == SkipSegmentType.ed &&
          s.start >= _position &&
          (s.source == SkipSegmentSource.manual ||
              _currentSettings.autoSkipEd) &&
          s.isTerminalEnding(_duration) &&
          !_ignoredSegmentKeys.contains((_currentEpisodeKey, s.type)) &&
          !_autoSkippedSegmentKeys.contains((_currentEpisodeKey, s.type))) {
        return s.start;
      }
    }
    return _duration;
  }

  // A provider can reuse the episode id and even the complete media request
  // across seasons. Check the catalogue identity before warming native bytes.
  NextEpisodeWarmupBundle? _prefetchedFor(
    AnimeEpisode episode,
    Duration minValidity,
  ) {
    final bundle = ref
        .read(animeControllerProvider.notifier)
        .prefetchedWarmupBundleForEpisode(
          widget.request.subject,
          episode,
          minValidity: minValidity,
        );
    return bundle?.episodeIdentity == _episodeKeyFor(episode) ? bundle : null;
  }

  bool _hasUsableNextEpisodePrefetch() {
    final next = _nextEpisode;
    if (next == null) return false;
    final requiredValidity =
        calculateRequiredWarmupValidity(
          duration: _expectedTransition,
          position: _position,
          safetyMargin: _episodeTransitionSafetyMargin,
          rate: _currentSettings.speed,
        ) ??
        const Duration(seconds: 60);
    final bundle = _prefetchedFor(next, requiredValidity);
    if (bundle == null) return false;
    final now = DateTime.now();
    if (!bundle.cacheUntil.isAfter(now.add(requiredValidity))) return false;
    // Unmarked expiry is not proof that a route will work indefinitely.
    return bundle.primary.expiresAt != null ||
        now.difference(bundle.preparedAt) <
            NextEpisodeWarmupCoordinator.nearTransitionRefreshWindow;
  }

  void _scheduleNextEpisodePrefetch() {
    if (_nextEpisodeWarmupCoordinator.lookupStarted ||
        _nextEpisodeWarmupCoordinator.initialDelayScheduled ||
        !_mayWarmNext) {
      return;
    }
    if (_hasUsableNextEpisodePrefetch()) {
      _nextEpisodeWarmupCoordinator
        ..markLookupStarted()
        ..routeReady();
      return;
    }
    _nextEpisodeWarmupCoordinator.scheduleInitial(
      canStart: () => _readyToWarm && _canSpendOnNext,
      onStart: _startNextEpisodePrefetch,
    );
  }

  bool get _mayWarmNext =>
      mounted &&
      !_leaving &&
      _appInForeground &&
      _currentSettings.rememberLine &&
      _creditsCurrentEpisode &&
      _nextEpisode != null &&
      PlaybackDiscoveryController.isPrefetchableSubject(
        widget.request.subject,
      ) &&
      _isPrefetchableLine(_line);

  bool get _readyToWarm =>
      _mayWarmNext &&
      _playing &&
      !_buffering &&
      !_loadingLine &&
      !_playbackFailed &&
      _pendingRecovery == null &&
      !_nativeVideo.resumeSeek.isPending &&
      !_nativeVideo.resumeSeek.isSeeking;

  bool get _canSpendOnNext => canSpendBandwidthOnNextEpisode(
    position: _position,
    buffer: _buffer,
    rate: _currentSettings.speed,
    bufferedToEnd: _bufferedToEnd,
  );

  void _startNextEpisodePrefetch({bool forceRefresh = false}) {
    final next = _nextEpisode;
    if (!_readyToWarm || next == null) return;
    if (forceRefresh) {
      _cancelNextEpisodePrefetch();
    }
    if (!_nextEpisodeWarmupCoordinator.markLookupStarted(
      forceRefresh: forceRefresh,
    )) {
      return;
    }
    unawaited(_warmNext(next, forceRefresh));
  }

  Future<void> _warmNext(AnimeEpisode next, bool forceRefresh) async {
    final token = RulePlaybackCancellationToken();
    final clock = Stopwatch()..start();
    _warmup = (token: token, clock: clock);
    final controller = ref.read(animeControllerProvider.notifier);
    final preferredProviderId =
        _preferredProviderId ??
        controller.rememberedPlaybackProvider(widget.request.subject);
    _playbackTrace.recordContinuity(
      forceRefresh
          ? PlaybackContinuityTraceEvent.nextWarmupRefreshStarted
          : PlaybackContinuityTraceEvent.nextWarmupStarted,
      fields: <String, Object?>{
        if (preferredProviderId?.isNotEmpty == true)
          'preferred_provider': preferredProviderId,
      },
    );
    try {
      await controller.prefetchPlaybackForEpisode(
        widget.request.subject,
        next,
        preferredProviderId: preferredProviderId,
        forceRefresh: forceRefresh,
        cancellationToken: token,
      );
      if (token.isCancelled) return;
      final bundle = _prefetchedFor(next, Duration.zero);
      if (bundle == null) {
        _playbackTrace.recordContinuity(
          PlaybackContinuityTraceEvent.nextWarmupFailed,
          fields: const {'reason_code': 'no_fresh_bundle'},
        );
        return;
      }
      final elapsed = clock.elapsedMilliseconds;
      _nextEpisodeWarmupCoordinator.routeReady();
      _tryPrepareNextIndex();
      void ready(String event, PlaybackLine line) {
        _playbackTrace.recordContinuity(
          event,
          fields: {
            'provider': line.providerId,
            'preferred_provider': ?bundle.preferredProviderId,
            'line_count': bundle.allLines.length,
            'fallback_count': bundle.fallback == null ? 0 : 1,
            'elapsed_ms': elapsed,
          },
        );
      }

      ready(
        PlaybackContinuityTraceEvent.nextWarmupPrimaryReady,
        bundle.primary,
      );
      if (bundle.fallback case final fallback?) {
        ready(PlaybackContinuityTraceEvent.nextWarmupFallbackReady, fallback);
      }
      if (forceRefresh) {
        ready(
          PlaybackContinuityTraceEvent.nextWarmupRefreshCompleted,
          bundle.primary,
        );
      }
    } catch (_) {
      if (!token.isCancelled) {
        _playbackTrace.recordContinuity(
          PlaybackContinuityTraceEvent.nextWarmupFailed,
          fields: {
            'reason_code': 'lookup_error',
            'elapsed_ms': clock.elapsedMilliseconds,
          },
        );
      }
    } finally {
      if (_warmup?.token == token) _warmup = null;
    }
  }

  void _tryPrepareNextIndex() {
    final coordinator = _nextEpisodeWarmupCoordinator;
    final opening =
        !kIsWeb &&
        defaultTargetPlatform == TargetPlatform.windows &&
        coordinator.awaitingOpening &&
        _currentSettings.autoNext;
    if ((!coordinator.awaitingReserve && !opening) || !_readyToWarm) return;
    final ahead = _buffer - _position;
    final rate = _currentSettings.speed;
    final prepareOpening =
        opening &&
        coordinator.takeOpeningOpportunity(
          remaining: _expectedTransition - _position,
          untilEnd: _duration - _position,
          ahead: ahead,
          rate: rate,
        );
    if (!coordinator.takeIndexOpportunity(
          ahead: ahead,
          rate: rate,
          bufferedToEnd: _bufferedToEnd,
        ) &&
        !prepareOpening) {
      return;
    }
    // Read the current scope again when a reserve finally arrives. No signed
    // URL, stale account, or previous episode is retained in a callback.
    final next = _nextEpisode!;
    final primary = _prefetchedFor(
      next,
      _episodeTransitionSafetyMargin,
    )?.primary;
    if (primary != null &&
        primary is! MediaLibraryPlaybackLine &&
        primary.clientVerified &&
        primary.available &&
        primary.episodeId == next.id &&
        !primary.isLive &&
        _isPrefetchableLine(primary) &&
        !LocalRouteRanker.instance.avoidForAutoplay(primary) &&
        !_isManualOnlyLine(primary) &&
        primary.url != null) {
      final format = primary.format.trim().toLowerCase();
      if (prepareOpening) {
        final plan = format == 'hls'
            ? ref
                  .read(rulePlaybackResolverProvider)
                  .vodForNativeOpen(primary, openingOnly: true)
            : null;
        if (format != 'mp4' && plan?.supportsOpening != true) return;
        _nativeVideo.prepareNextOpening(
          primary,
          primary.url!,
          primary.headers,
          publicHttpOnly: primary.publicHttpOnly,
          verifiedVod: plan,
        );
      } else if (format == 'mp4' &&
          primary.startupProfile != PlaybackStartupProfile.mp4FastStart) {
        _nativeVideo.prepareNextIndex(primary.url!, primary.headers);
      }
    }
  }

  void _maybeRefreshNextEpisodePrefetch() {
    if (!_nextEpisodeWarmupCoordinator.lookupStarted) return;
    _tryPrepareNextIndex();
    if (_nextEpisodeWarmupCoordinator.refreshRequested ||
        _duration <= Duration.zero ||
        !_readyToWarm ||
        !_canSpendOnNext) {
      return;
    }
    if (!_nextEpisodeWarmupCoordinator.requestNearTransitionRefresh(
      duration: _expectedTransition,
      position: _position,
      rate: _currentSettings.speed,
      busy: _warmup != null,
      isReady: _hasUsableNextEpisodePrefetch,
    )) {
      return;
    }
    _startNextEpisodePrefetch(forceRefresh: true);
  }

  void _cancelNextEpisodePrefetch({bool keepOpening = false}) {
    if (!keepOpening) _nativeVideo.cancelNextOpening();
    _nativeVideo.cancelNextIndex();
    _nextEpisodeWarmupCoordinator.cancelInitialDelay();
    final warmup = _warmup;
    _warmup = null;
    if (warmup != null && !warmup.token.isCancelled) {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.nextWarmupCancelled,
        fields: {'elapsed_ms': warmup.clock.elapsedMilliseconds},
      );
      warmup.token.cancel();
    }
  }

  void _resetNextEpisodePrefetch({bool keepOpening = false}) {
    _cancelNextEpisodePrefetch(keepOpening: keepOpening);
    _nextEpisodeWarmupCoordinator.reset();
  }

  void _beginPlaybackRecovery(
    PlaybackLine target, {
    required String strategy,
    PlaybackLine? previous,
    Duration position = Duration.zero,
  }) {
    _resetNextEpisodePrefetch();
    if (strategy == 'auto_switch' &&
        samePlaybackRoute(previous, _warmupTransitionPrimary) &&
        samePlaybackRoute(target, _warmupTransitionFallback)) {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionFallbackHit,
        fields: <String, Object?>{'provider': target.providerId},
      );
    }
    _pendingRecovery = (
      target: target,
      strategy: strategy,
      from: previous?.providerId,
    );
    _playbackTrace.record(
      strategy == 'auto_switch' ? 'auto_switch_started' : 'recovery_started',
      fields: <String, Object?>{
        if (previous != null) 'from_provider': previous.providerId,
        'to_provider': target.providerId,
        'recovery_strategy': strategy,
        'position_ms': position.inMilliseconds,
      },
    );
  }

  void _recordFinalPlaybackFailure({required String reason}) {
    if (_manualSwitch.target case final target?) {
      final label = ManualLineSwitchResult.publicLabel(target) ?? '所选线路';
      _showPlayerToast('$label 未能续播，请重试或手动选择其他线路');
      _clearManualSwitch();
    }
    if (_finalFailureTraceRecorded) return;
    _finalFailureTraceRecorded = true;
    _sessionController.dispatch(
      PlaybackSessionEvent.mediaError(reason, hasAlternative: false),
    );
    final current = _line;
    _playbackTrace.recordBufferingChanged(
      buffering: false,
      fields: const <String, Object?>{'outcome': 'failed'},
    );
    _playbackTrace.record(
      'playback_failed',
      fields: <String, Object?>{
        if (current != null) ..._lineTraceFields(current),
        'reason': reason,
        'position_ms': _currentRecoveryPosition.inMilliseconds,
        'line_count': _lines.length,
        'failed_line_count': _lineController.failedCount,
      },
    );
    _pendingRecovery = null;
  }

  @override
  void dispose() {
    _note(PlaybackStep.disposed);
    _clearManualSwitch();
    _closeAnimeEpisode(cancel: _retiredOpen);
    _inventoryRetry?.cancel();
    _episodeSelection.dispose();
    _attempt.retire();
    _cancelAdSwitch();
    _recentRoutes.clear();
    _expandedLineUiThrottle?.cancel();
    _expandedLineUiThrottle = null;
    _reserveProbeToken?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _subtitleStoreEpoch++;
    _supplementalSubtitles?.dispose();
    unawaited(
      _persistPlaybackProgress(
        force: true,
      ).whenComplete(_endPlayback).onError((_, _) {}),
    );
    _nativeMediaEvents.invalidate();
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    _anime4kController.dispose();
    unawaited(_restoreSystemUi());
    if (_fullscreen) unawaited(_appFullscreen.setEnabled(false));
    _appFullscreen.dispose();
    _cancelNextEpisodePrefetch();
    unawaited(_releaseNativeOnce());
    _webVideo.dispose();
    _recoveryController.dispose();
    unawaited(_lineRepository.dispose());
    _lineController.dispose();
    _danmakuInputFocus.dispose();
    _danmakuController.dispose();
    _skipController.dispose();
    _gestureController.dispose();
    _sessionController.dispose();
    _timelineRevision.dispose();
    _sleepTimerController.dispose();
    if (!_leaving) unawaited(_pipController.exitIfActive());
    _pipController.dispose();
    super.dispose();
  }

  // A quarantined player can finish disposal before its native handle drains.
  // Only record the controller's result; never retain the page or an error.
  Future<void>? _nativeRelease;
  Future<void> _releaseNativeOnce() => _nativeRelease ??= _recordRelease(
    Future<void>.sync(_nativeVideo.dispose),
    _player.platform,
    _journalPage,
    _episode.number.toInt(),
    _openLineSerial,
  );

  static Future<void> _recordRelease(
    Future<void> release,
    Object? platform,
    int page,
    int episode,
    int serial,
  ) async {
    PlaybackStep result;
    try {
      await release;
      result = platform is NativePlayer && platform.isQuarantined
          ? PlaybackStep.controllerQuarantined
          : PlaybackStep.controllerReturned;
    } catch (_) {
      result = PlaybackStep.releaseFailed;
    }
    PlaybackJournal.note(result, page: page, episode: episode, serial: serial);
  }

  bool get _handlesAndroidPause =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void didChangeMetrics() {
    // On Windows the new size can arrive before the native call returns.
    // Keep the old sidebar in the old bounds until that first resize.
    final requested = _requestedWindowFullscreen;
    if (!mounted || requested == null || _fullscreen == requested) return;
    setState(() {
      _fullscreen = requested;
      if (requested) _pipActive = false;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // The video widget used to pause just the decoder. The pending startup
    // could still penalize this line or start a different one on return.
    if (_handlesAndroidPause &&
        (state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) &&
        !_inPipMode &&
        !_usesWebPlayer &&
        _wantsPlay &&
        !_ended) {
      unawaited(_pausePlayback());
    }
    final inForeground = playbackWindowIsVisible(
      state,
      nativeWindows: !kIsWeb && defaultTargetPlatform == TargetPlatform.windows,
    );
    if (state == AppLifecycleState.inactive &&
        inForeground &&
        _appInForeground) {
      // Keep the existing checkpoint on focus loss without cancelling work.
      unawaited(_persistPlaybackProgress(force: true));
    }
    if (_appInForeground == inForeground) return;
    _recoveryController.clearNativeUnderrun();
    _nativeVideo.clearSlowStart();
    if (!inForeground) {
      _clearManualSwitch();
      _cancelAdSwitch();
    }
    _sessionController.dispatch(
      inForeground
          ? PlaybackSessionEvent.applicationResumed()
          : PlaybackSessionEvent.applicationPaused(),
    );
    if (!inForeground) unawaited(_persistPlaybackProgress(force: true));
    _syncAnimeActivity();
    _queueAnimeSync();
    _resetPlaybackStallWatchdog(
      grace: inForeground ? const Duration(seconds: 3) : Duration.zero,
    );
    if (inForeground && _playing && _wantsPlay) {
      _scheduleSingleBackupLookup();
      _scheduleNextEpisodePrefetch();
    } else {
      if (!inForeground) {
        _resetNextEpisodePrefetch();
      }
      _recoveryController.cancelBackupLookup();
    }
  }

  PlaybackLine? get _decodedHlsLine {
    final opened = _openedLine;
    if (opened == null ||
        !opened.adaptive ||
        !opened.acceptsPublicProbe ||
        !_hasFrame ||
        _loadingLine ||
        _playbackFailed ||
        _retiredOpen ||
        !_inventoryCurrent ||
        kIsWeb ||
        !samePlaybackRoute(_line, opened)) {
      return null;
    }
    final state = _player.state;
    return _acceptsNativeMedia(state) &&
            state.videoParams.w == opened.videoWidth &&
            state.videoParams.h == opened.videoHeight
        ? opened
        : null;
  }

  @override
  Widget build(BuildContext context) {
    final schedule = widget.request.offlineOnly
        ? EpisodeSchedule.empty
        : ref.watch(
            episodeScheduleProvider((
              widget.request.subject,
              widget.request.episodes,
            )),
          );
    ref.listen<bool>(
      animeControllerProvider.select(
        (state) => state.value?.danmaku.enabled ?? false,
      ),
      (_, enabled) {
        if (enabled) _loadEnabledDanmakuAfterFirstFrame();
      },
    );
    return AsyncAnimeGate(
      select: (state) => (
        state.settings,
        state.danmaku,
        state.services,
        state.accountSession,
        state.rulePlugins,
      ),
      builder: (context, state) {
        final effectiveSettings = _temporaryPlaybackRate == null
            ? state.settings
            : state.settings.copyWith(speed: _temporaryPlaybackRate);
        _applyPlaybackSettings(effectiveSettings);
        _queueAnimeSync();
        if (!_initialFullscreenChecked) {
          _initialFullscreenChecked = true;
          if (effectiveSettings.autoFullscreen) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted && !_leaving && !_fullscreen && !_pipActive) {
                unawaited(_setFullscreen(true));
              }
            });
          }
        }
        _requestOnlineSkips(state.services);
        final controlAccount = _accountContextVersion;
        final danmakuOwner = _danmakuController;
        final localComments = danmakuOwner.localComments;
        final superResolutionStatus = _anime4kController.displayStatus;
        final superResolutionPanelStatus = _buildSuperResolutionPanelStatus(
          superResolutionStatus,
        );
        final size = MediaQuery.sizeOf(context);
        final windows = AppLayout.isWindows(context);
        // Keep the Windows video subtree and sidebar state mounted through
        // fullscreen. Only their visible bounds change with the native window.
        final desktopSplit = usesDesktopTheaterSplitLayoutForSize(
          size,
          defaultTargetPlatform,
          fullscreen: (!windows && _fullscreen) || _pipActive,
          theaterExpanded: !windows && _theaterMode,
        );
        final portraitPlayerLayout = usesPortraitPlayerPageLayoutForSize(
          size,
          defaultTargetPlatform,
          fullscreen: _fullscreen,
        );
        // Bind commands once per page build. The playback clock updates
        // the timeline, subtitles and comments without recreating the header
        // or changing the account and open generation captured here.
        final controlsSerial = _openLineSerial;
        final integrated = windows && !_fullscreen;
        final windowsStage = windows && desktopSplit;
        final windowsSplit = windowsStage && !_fullscreen;
        final separateCaption = integrated && !windowsSplit;
        final miniWindow = _pipActive && _pipController.isWindows;
        final denseCaption = integrated && (miniWindow || size.width < 640);
        final header = _PlayerHeader((
          integrated: integrated,
          windowsSplit: windowsSplit,
          dense: separateCaption,
          subject: widget.request.subject,
          episode: _episode,
          line: _line,
          theaterMode: _theaterMode,
          miniWindowActive: miniWindow,
          sleepTimer: _sleepTimerController,
          onPip: _pipSupported ? _togglePip : null,
          onBack: _handleBack,
          onReload: _reloadCurrentLine,
          onScreenshot: () => _captureScreenshot(controlsSerial),
          onTheaterMode: _toggleTheaterMode,
          onCast: _showExternalPlayback,
          onSubtitlePanel: () => _togglePanel(_PanelKind.subtitle),
          onSettingsPanel: () => _togglePanel(_PanelKind.settings),
        ));
        final ticks = Listenable.merge([_timelineRevision, _skipController]);
        // A tap can reach a still-painted bar after EOF selected the next
        // episode. Only that bar's episode may handle its navigation actions.
        final bar = PlayerBottomBar(
          timeActions: separateCaption ? header : null,
          line: _line,
          settings: effectiveSettings,
          services: state.services,
          danmaku: state.danmaku,
          position: _position,
          duration: _duration,
          buffer: _buffer,
          liveTimeline: (
            changes: ticks,
            position: () => _position,
            buffer: () => _buffer,
            segments: () => _skipController.segments,
          ),
          volume: _volume,
          muted: _muted,
          playing: _showPause,
          buffering: _buffering,
          loadingLine: _loadingLine || _lineLookupInProgress,
          fullscreen: _fullscreen,
          danmakuInput: danmakuOwner.input,
          danmakuInputFocus: _danmakuInputFocus,
          onPlayPause: _showPause
              ? _pausePlayback
              : () async {
                  if (_ownsOpen(controlsSerial)) await _resumePlayback();
                },
          onPreviousEpisode: _canPlayPreviousEpisode
              ? () async {
                  if (_ownsOpen(controlsSerial)) await _playPreviousEpisode();
                }
              : null,
          onNextEpisode: _canPlayNextEpisode
              ? () async {
                  if (_ownsOpen(controlsSerial)) await _playNextEpisode();
                }
              : null,
          seekGeneration: controlsSerial,
          onSeek: (position) async {
            if (_ownsOpen(controlsSerial)) {
              await _seekTo(position, userScrub: true);
            }
          },
          onMute: _toggleMute,
          onVolumeChanged: _setVolume,
          onSpeedSelected: (value) {
            if (_ownsSettings(controlAccount)) unawaited(_selectSpeed(value));
          },
          onFullscreen: () => _setFullscreen(!_fullscreen),
          onEpisodePanel: () => _togglePanel(_PanelKind.episode),
          onLinePanel: () => _togglePanel(_PanelKind.line),
          onDanmakuPanel: () => _togglePanel(_PanelKind.danmaku),
          onDanmakuEnabledChanged: (value) {
            if (_ownsSettings(controlAccount)) {
              unawaited(_setDanmakuEnabled(value));
            }
          },
          onSendDanmaku: (text) => unawaited(
            _sendDanmaku(
              danmakuOwner,
              text,
              settings: state.danmaku,
              loggedIn:
                  state.accountSession.current?.cloudAuthenticated == true,
            ),
          ),
          onControlMenuChanged: _handleControlMenuChanged,
        );
        // Keep gesture recognizers and the native surface mounted across
        // clock ticks. A new drag reads its anchor from the live timeline.
        final video = PlayerGestureSurface(
          videoOnly: _inPipMode,
          volume: _muted ? 0 : _volume,
          readPosition: () => _position,
          duration: _duration,
          onSeek: bar.onSeek,
          onVolumeChanged: _applyVolume,
          onTap: _togglePlayerControls,
          onDesktopClick: () async {
            _revealPlayerControls();
            await bar.onPlayPause();
          },
          onDesktopDoubleClick: bar.onFullscreen,
          onDoubleTapLeft: () =>
              _seekBy(Duration(seconds: -state.settings.rewindSeconds)),
          onDoubleTapCenter: bar.onPlayPause,
          onDoubleTapRight: () =>
              _seekBy(Duration(seconds: state.settings.forwardSeconds)),
          onLongPressStart: _startTemporaryDoubleSpeed,
          onLongPressEnd: _endTemporaryDoubleSpeed,
          child: _buildMedia(effectiveSettings),
        );
        final _CanvasActions actions = (
          onSkip: (segment) {
            if (_ownsOpen(controlsSerial)) _skipManually(segment);
          },
          onIgnoreSkip: (segment) {
            if (!_ownsOpen(controlsSerial)) return;
            setState(
              () => _ignoredSegmentKeys.add((_currentEpisodeKey, segment.type)),
            );
          },
          onPointerActivity: _revealPlayerControls,
          onVideoViewportSize: _anime4kController.updateViewport,
          onChromeHotZoneChanged: _handlePlayerChromeHotZoneChanged,
        );
        final page = PopScope<Object?>(
          canPop: false,
          onPopInvokedWithResult: (didPop, result) {
            if (!didPop) unawaited(_handleBack());
          },
          child: AnnotatedRegion<SystemUiOverlayStyle>(
            value: SystemUiOverlayStyle.light,
            child: Theme(
              data: _buildPlayerTheaterTheme(Theme.of(context)),
              child: Scaffold(
                backgroundColor: AppColors.theaterBg,
                body: Focus(
                  focusNode: _shortcutFocusNode,
                  autofocus: true,
                  onKeyEvent: (node, event) =>
                      _handleShortcut(event, state.settings),
                  child: buildPlayerSafeArea(
                    fullscreen: _fullscreen || _pipActive,
                    windowsTitleBar: windows
                        ? Visibility(
                            visible: separateCaption,
                            child: _WindowsPlayerCaption(
                              title: widget.request.subject.title,
                              episode: _episode.displayTitle,
                              onBack: _handleBack,
                              dense: denseCaption,
                            ),
                          )
                        : null,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        _ResponsivePlayerLayout(
                          portrait: portraitPlayerLayout && !_pipActive,
                          desktopSplit: desktopSplit,
                          offline: widget.request.offlineOnly,
                          windowsSidebar: windowsStage
                              ? (
                                  collapsed: _fullscreen || _theaterMode,
                                  onDownload: _canDownloadEpisodes
                                      ? () => _openEpisodeDownloads(
                                          controlAccount,
                                        )
                                      : null,
                                  onDanmaku: bar.onDanmakuPanel,
                                  danmakuEnabled: state.danmaku.enabled,
                                  remoteCount: _isExternalLine(_openedLine)
                                      ? 0
                                      : danmakuOwner.remoteComments.length,
                                  localCount: _isExternalLine(_openedLine)
                                      ? 0
                                      : localComments.length,
                                )
                              : null,
                          onToggleTheaterMode: _toggleTheaterMode,
                          subject: widget.request.subject,
                          episodes: widget.request.episodes,
                          schedule: schedule,
                          episode: _episode,
                          line: _line,
                          lines: _lines,
                          failedRequests: _lineController.failedRequestKeys,
                          loadingLines:
                              _lineRepository.lookupInProgress ||
                              _lineScanInProgress,
                          onEpisodePanel: bar.onEpisodePanel,
                          onEpisodeSelected: _selectEpisode,
                          onLinePanel: bar.onLinePanel,
                          onLineSelected: (line) {
                            if (_ownsOpen(controlsSerial)) _selectLine(line);
                          },
                          onReportAd: (line) {
                            if (_ownsOpen(controlsSerial)) {
                              _reportAdAndSwitchLine(line);
                            }
                          },
                          player: AnimatedBuilder(
                            animation: ticks,
                            builder: (context, _) => _PlayerCanvas(
                              bar: bar,
                              header: separateCaption ? null : header,
                              video: video,
                              actions: actions,
                              remoteDanmaku: _isExternalLine(_openedLine)
                                  ? const []
                                  : danmakuOwner.remoteComments,
                              localDanmaku: _isExternalLine(_openedLine)
                                  ? const []
                                  : localComments,
                              loadingLine: _loadingLine,
                              lineLookupInProgress: _lineLookupInProgress,
                              playbackFailed:
                                  _playbackFailed && !_holdingPausedFrame,
                              inPipMode: _inPipMode,
                              miniWindowActive: miniWindow,
                              sidebar: windowsSplit
                                  ? (
                                      collapsed: _theaterMode,
                                      toggle: _toggleTheaterMode,
                                    )
                                  : null,
                              activeSkip: _visibleSkip,
                              controlsVisible: _controlsVisible,
                              autoHideChrome: _shouldAutoHidePlayerControls,
                              playerMessage: _surfaceMessage,
                              supplementalSubtitles: _supplementalSubtitles,
                            ),
                          ),
                        ),
                        if (!_inPipMode)
                          Positioned.fill(
                            // Keep the sidebar tabs and window buttons accessible
                            // when a player drawer is open.
                            top: windowsSplit && !_theaterMode
                                ? _windowsSidebarHeaderHeight
                                : 0,
                            child: AnimatedSwitcher(
                              duration: MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : const Duration(milliseconds: 220),
                              reverseDuration:
                                  MediaQuery.disableAnimationsOf(context)
                                  ? Duration.zero
                                  : const Duration(milliseconds: 180),
                              switchInCurve: Curves.easeOutCubic,
                              switchOutCurve: Curves.easeInCubic,
                              layoutBuilder: (currentChild, previousChildren) =>
                                  Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      ...previousChildren,
                                      ?currentChild,
                                    ],
                                  ),
                              transitionBuilder: (child, animation) =>
                                  _PlayerDrawerTransitionScope(
                                    animation: animation,
                                    child: child,
                                  ),
                              child: _buildActivePlayerPanel(
                                state,
                                schedule,
                                superResolutionPanelStatus,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        return _withAnimeLines(
          PlaybackMetricScope(decoded: _decodedHlsLine, child: page),
        );
      },
    );
  }

  // The native texture and poster are independent of the clock. Browser
  // video also consumes the current position for seek reconciliation.
  Widget _buildMedia(PlaybackSettings settings) {
    final line = _line;
    if (!_isPlayableLine(line) || (_playbackFailed && !_holdingPausedFrame)) {
      final subject = widget.request.subject;
      return _inPipMode
          ? const SizedBox.shrink()
          : PosterArt(
              coverUrl: subject.bannerUrl,
              fallbackCoverUrl: subject.coverUrl,
              title: subject.title,
            );
    } else if (shouldUseWebStreamPlayer(line!.url!.trim())) {
      final generation = _openLineSerial;
      return ListenableBuilder(
        listenable: _timelineRevision,
        builder: (context, _) => WebStreamPlayer(
          key: ValueKey<int>(generation),
          url: line.url!.trim(),
          controller: _webPlayerController,
          playing: _playing,
          volume: _muted ? 0.0 : (_volume / 100).clamp(0.0, 1.0),
          position: _position,
          rate: settings.speed,
          headers: line.headers,
          forceHls: _isHlsLine(line),
          onReady: () => _handleWebReady(generation),
          onError: () => _handleWebError(generation),
          onPosition: (value) => _handleWebPosition(generation, value),
          onDuration: (value) => _handleWebDuration(generation, value),
          onPlaying: (value) => _handleWebPlaying(generation, value),
          onEnded: () => _handleWebEnded(generation),
        ),
      );
    }
    return Video(
      key: ObjectKey(_nativeVideo.surfaceController),
      controller: _nativeVideo.surfaceController,
      controls: null,
      // One owner applies the user's screen and pause preferences.
      wakelock: false,
      pauseUponEnteringBackgroundMode: !_handlesAndroidPause && !_inPipMode,
      fit: _fitForVideoScale(settings.videoScale),
      filterQuality: _anime4kController.isActive
          ? FilterQuality.high
          : FilterQuality.low,
    );
  }

  Widget _buildActivePlayerPanel(
    AnimeState state,
    EpisodeSchedule schedule,
    Widget? superResolutionPanelStatus,
  ) {
    final owner = _panel;
    if (owner == null) {
      return const SizedBox.shrink(key: ValueKey('player-panel-empty'));
    }
    final visit = _panelVisit;
    bool active() => mounted && !_leaving && visit == _panelVisit;
    ValueChanged<T> select<T>(ValueChanged<T> action, {int? open}) => (value) {
      if (active() && (open == null || _ownsOpen(open))) action(value);
    };
    Future<void> Function() run(Future<void> Function() action) => () async {
      if (active()) await action();
    };
    void close() {
      if (active()) _closePanels();
    }

    Widget page(Widget child) => _PlayerFunctionPage(
      key: ValueKey('player-panel-${owner.kind.name}'),
      title: owner.kind.title,
      onClose: close,
      child: child,
    );

    switch (owner.kind) {
      case _PanelKind.episode:
        return page(
          _EpisodePanel(
            subject: widget.request.subject,
            episodes: widget.request.episodes,
            schedule: schedule,
            selected: _episode,
            onSelected: select(_selectEpisode),
          ),
        );
      case _PanelKind.line:
        return page(
          PlaybackSourcePanel(
            key: ValueKey((_accountContextVersion, _currentEpisodeKey)),
            selected: _line,
            lines: _lines,
            failedRequests: _lineController.failedRequestKeys,
            scanning: _lineScanInProgress,
            completedRules: _lineRepository.scanCompletedRules,
            totalRules: _lineRepository.scanTotalRules,
            ruleCoverage: _inventoryCurrent
                ? _lineRepository.ruleCoverage
                : null,
            onContinue: select<PlaybackRuleCoverage>(
              (coverage) => _startExpandedLineLookup(continueFrom: coverage),
            ),
            onSelected: select(_selectLine),
            onPickLocal: run(_pickLocalPlaybackFile),
            onOpenNetwork: (url, headers) async {
              if (active()) await _openNetworkPlayback(url, headers);
            },
            onSearch: run(
              () =>
                  _resolveLinesForCurrentEpisode(autoplay: false, expand: true),
            ),
            onCopyDiagnostics: run(_copyPlaybackDiagnostics),
            onReportAd: select(_reportAdAndSwitchLine),
          ),
        );
      case _PanelKind.danmaku:
        final danmakuOwner = _danmakuController;
        return page(
          _DanmakuPanel(
            key: ValueKey((_accountContextVersion, _currentEpisodeKey)),
            subject: widget.request.subject,
            episode: _episode,
            onMatched: (id, timeline) {
              if (_ownsDanmaku(danmakuOwner) && id == _episode.id) {
                danmakuOwner.applyManualTimeline(id, timeline);
              }
            },
            comments: _danmakuController.remoteComments,
            onDelete: (comment) => _deleteDanmaku(danmakuOwner, comment),
            onReload: () async {
              if (_ownsDanmaku(danmakuOwner)) {
                await _loadDanmakuForCurrentEpisode(forceRefresh: true);
              }
            },
          ),
        );
      case _PanelKind.subtitle:
        final serial = _openLineSerial;
        final engine = kIsWeb || _usesWebPlayer ? null : _player.state;
        final embeddedTracks = engine == null || !_acceptsNativeMedia(engine)
            ? null
            : EmbeddedTrackControls(
                tracks: engine.tracks,
                selected: engine.track,
                onAudioTrack: select(_player.setAudioTrack, open: serial),
                onSubtitleTrack: select(_player.setSubtitleTrack, open: serial),
              );
        return page(
          _supplementalSubtitles == null
              ? ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    ?embeddedTracks,
                    Text(_subtitleStorageError ?? '正在读取本地字幕设置…'),
                    if (_subtitleStorageError != null)
                      TextButton(
                        onPressed: run(_initializeSupplementalSubtitles),
                        child: const Text('重试'),
                      ),
                  ],
                )
              : SupplementalSubtitlePanel(
                  key: ValueKey((
                    _subtitleStoreEpoch,
                    _currentEpisodeKey,
                    _line?.id,
                  )),
                  controller: _supplementalSubtitles!,
                  subject: widget.request.subject,
                  episode: _episode,
                  episodes: widget.request.episodes,
                  createRepository: () => SubtitleRepository(state.services),
                  embeddedTracks: embeddedTracks,
                ),
        );
      case _PanelKind.settings:
        return page(
          ListenableBuilder(
            listenable: _skipController,
            builder: (context, _) => PlaybackSettingsView(
              detectedSkipSegments: _skipController.segments,
              compact: true,
              subject: widget.request.subject,
              episode: _episode,
              line: _line,
              playbackMessage: _surfaceMessage,
              superResolutionStatus: superResolutionPanelStatus,
              currentPosition: _position,
              totalDuration: _duration,
              readPosition: () => _position,
              sleepTimer: _sleepTimerController,
              settings: state.settings,
              onChanged: select((settings) {
                if (!_ownsSettings(visit.$2)) return;
                unawaited(
                  ref
                      .read(animeControllerProvider.notifier)
                      .updateSettings(settings),
                );
              }),
              onBack: close,
            ),
          ),
        );
    }
  }

  // Transport failures require a reopen on play. Keep any decoded,
  // paused picture visible until the viewer asks to resume.
  bool get _holdingPausedFrame =>
      !_engineRetired &&
      !_usesWebPlayer &&
      !_wantsPlay &&
      _hasFrame &&
      _attempt.failed &&
      !_attempt.outputFailed &&
      !_player.state.playing;

  String? get _surfaceMessage {
    if (_engineRetired) {
      if (_attempt.outputFailed) {
        return '视频画面暂时无法显示，请退出播放页后重新打开。';
      }
      if (_player.platform case NativePlayer(isCapacityExceeded: true)) {
        return '播放器正在释放资源，请退出播放页，稍后再试。若仍无法播放，请重启应用。';
      }
      if (_player.platform case NativePlayer(isQuarantined: true)) {
        return '播放器响应超时，请退出播放页后重新打开。';
      }
      return '播放控制失败，请退出播放页后重新打开。';
    }
    if (_holdingPausedFrame) return null;
    if (_lineLookupInProgress ||
        (_awaitingAnimeStartup && !_isPlayableLine(_line))) {
      return '正在查找可播放线路…';
    }
    if (_loadingLine) {
      return '正在连接 ${_line == null ? '播放线路' : playbackLineProviderLabel(_line!)}…';
    }
    if (_playbackFailed) return _playerMessage ?? '当前线路无法播放，请切换线路。';
    if (!_isPlayableLine(_line)) {
      return _lineLookupMessage ?? '当前集还没有选中可播放线路。';
    }
    if (_buffering) return '缓冲中…';
    return _playerMessage;
  }

  Widget? _buildSuperResolutionPanelStatus(Anime4KDisplayStatus? status) {
    final notice = _anime4kController.statusMessage?.trim();
    if (status == null && (notice == null || notice.isEmpty)) return null;

    final children = <Widget>[
      if (status != null)
        _SuperResolutionPanelStatus(
          status: status,
          onCompareStart: () => _anime4kController.setOriginalPreview(true),
          onCompareEnd: () => _anime4kController.setOriginalPreview(false),
        ),
      if (status != null && notice != null && notice.isNotEmpty)
        const SizedBox(height: 8),
      if (notice != null && notice.isNotEmpty)
        _SuperResolutionPanelNotice(message: notice),
    ];
    return children.length == 1
        ? children.single
        : Column(mainAxisSize: MainAxisSize.min, children: children);
  }

  bool get _usesWebPlayer {
    final loadedUrl = _loadedUrl?.trim() ?? '';
    final url = loadedUrl.isNotEmpty ? loadedUrl : _line?.url?.trim() ?? '';
    return supportsWebStreamPlayer && shouldUseWebStreamPlayer(url);
  }

  bool get _shouldAutoHidePlayerControls {
    return !_controlMenuOpen &&
        !_danmakuInputFocus.hasFocus &&
        _playing &&
        !_buffering &&
        !_loadingLine &&
        !_lineLookupInProgress &&
        !_playbackFailed &&
        !_hasOpenPanel;
  }

  void _revealPlayerControls() {
    if (!mounted) return;
    _gestureController.cancelControlsHideTimer();
    if (!_controlsVisible) {
      setState(() => _controlsVisible = true);
    }
    if (!_shouldAutoHidePlayerControls || _pointerInChromeHotZone) return;
    _scheduleControlsHide();
  }

  void _togglePlayerControls() {
    if (!mounted || _hasOpenPanel) return;
    _gestureController.cancelControlsHideTimer();
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) _scheduleControlsHide();
  }

  void _startTemporaryDoubleSpeed() {
    if (!mounted || _temporaryPlaybackRate != null) return;
    HapticFeedback.selectionClick();
    setState(() => _temporaryPlaybackRate = 2.0);
  }

  void _endTemporaryDoubleSpeed() {
    if (!mounted || _temporaryPlaybackRate == null) return;
    setState(() => _temporaryPlaybackRate = null);
  }

  void _handlePlayerChromeHotZoneChanged(bool inHotZone) {
    if (!mounted || _pointerInChromeHotZone == inHotZone) return;
    _pointerInChromeHotZone = inHotZone;
    if (inHotZone) {
      _gestureController.cancelControlsHideTimer();
      if (!_controlsVisible) setState(() => _controlsVisible = true);
      return;
    }
    _scheduleControlsHide();
  }

  void _handleDanmakuInputFocus() {
    if (_danmakuInputFocus.hasFocus) {
      _revealPlayerControls();
    } else {
      _scheduleControlsHide();
    }
  }

  void _handleControlMenuChanged(bool open) {
    _controlMenuOpen = open;
    if (!mounted) return;
    if (open) {
      _gestureController.cancelControlsHideTimer();
    } else {
      _scheduleControlsHide();
    }
  }

  void _scheduleControlsHide() {
    _gestureController.cancelControlsHideTimer();
    if (!_shouldAutoHidePlayerControls) return;
    _gestureController.replaceControlsHideTimer(
      Timer(const Duration(seconds: 3), () {
        if (!mounted ||
            !_shouldAutoHidePlayerControls ||
            _pointerInChromeHotZone) {
          return;
        }
        setState(() => _controlsVisible = false);
      }),
    );
  }

  void _requestPlayerFocus() {
    if (!mounted) return;
    FocusScope.of(context).requestFocus(_shortcutFocusNode);
  }

  KeyEventResult _handleShortcut(KeyEvent event, PlaybackSettings settings) {
    if (!settings.keyboardShortcutsEnabled || _danmakuInputFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (_hasOpenPanel) {
        _closePanels();
      } else if (_fullscreen) {
        unawaited(_setFullscreen(false));
      } else {
        return KeyEventResult.ignored;
      }
      _requestPlayerFocus();
      return KeyEventResult.handled;
    }
    if (_hasOpenPanel) return KeyEventResult.ignored;
    _revealPlayerControls();
    if (settings.shortcutPlayPause &&
        (key == LogicalKeyboardKey.space || key == LogicalKeyboardKey.keyK)) {
      unawaited(_togglePlayPause());
      return KeyEventResult.handled;
    }
    if (settings.shortcutSeek && key == LogicalKeyboardKey.arrowLeft) {
      unawaited(_seekBy(Duration(seconds: -settings.rewindSeconds)));
      return KeyEventResult.handled;
    }
    if (settings.shortcutSeek && key == LogicalKeyboardKey.arrowRight) {
      unawaited(_seekBy(Duration(seconds: settings.forwardSeconds)));
      return KeyEventResult.handled;
    }
    if (settings.shortcutVolume && key == LogicalKeyboardKey.arrowUp) {
      unawaited(_adjustVolume(8));
      return KeyEventResult.handled;
    }
    if (settings.shortcutVolume && key == LogicalKeyboardKey.arrowDown) {
      unawaited(_adjustVolume(-8));
      return KeyEventResult.handled;
    }
    if (settings.shortcutFullscreen && key == LogicalKeyboardKey.keyF) {
      unawaited(_setFullscreen(!_fullscreen));
      return KeyEventResult.handled;
    }
    if (settings.shortcutMute && key == LogicalKeyboardKey.keyM) {
      unawaited(_toggleMute());
      return KeyEventResult.handled;
    }
    if (settings.shortcutReload && key == LogicalKeyboardKey.keyR) {
      unawaited(_reloadCurrentLine());
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _confirmNativeFirstFrame({NativePlaybackStartupSnapshot? snapshot}) {
    if (!_acceptsMedia) return;
    final current = _openedLine ?? _line;
    if (current == null) return;
    // Some servers know only a playlist or a range sample. At the decoded
    // frame we have the current player's actual clock, not a prior open's
    // retained timeline. Reject a clear mismatch before crediting a watch.
    if (!current.isLive &&
        !widget.request.offlineOnly &&
        current is! MediaLibraryPlaybackLine &&
        current.catalogRuntime.isNotEmpty &&
        incompleteCatalogEpisode(
          current.catalogRuntime,
          _player.state.duration.inMilliseconds / 1000,
        ) &&
        const {
          'http',
          'https',
        }.contains(Uri.tryParse(current.url ?? '')?.scheme)) {
      _handleRuntimeLineFailure(
        current,
        message: incompleteEpisodeMessage,
        definitive: true,
      );
      return;
    }
    // Keep a user-selected cut playing, but never promote it on a return.
    if (!_hasFrame &&
        _lineController.rememberDecodedConflict(
          current,
          _player.state.duration,
        ) &&
        _attempt.automatic &&
        !_attempt.manualRequest) {
      _nativeMediaEvents.invalidate();
      _nativeVideo.cancelFirstFrameWatchdog();
      unawaited(
        _skipManualRoute(
          current,
          _openLineSerial,
          _automaticRecoveryEpoch,
          _lineResumePosition,
        ),
      );
      return;
    }
    _attempt.nativeErrorGuard?.cancel();
    if (snapshot != null) {
      _notePlaybackProgress(snapshot.position);
      _nativeVideo.resumeSeek.handleProgress(snapshot.position);
      _playing = snapshot.playing && _wantsPlay;
      _position = snapshot.position;
      _buffer = snapshot.buffer;
      _buffering = snapshot.buffering;
      _duration = _player.state.duration;
    }
    _completeFirstFrame(current);
  }

  void _completeFirstFrame(PlaybackLine current) {
    setState(() {
      _loadingLine = false;
      _playbackFailed = false;
      _playerMessage = null;
    });
    _recordFirstFrame(current);
    _scheduleSingleBackupLookup();
    _scheduleNextEpisodePrefetch();
  }

  void _applyNativePosition(Duration value) {
    if (_nativeVideo.awaitingRestoredFrame) {
      // Audio can advance on a detached surface. Keep the last confirmed
      // position for pause, exit and any user-requested route change.
      if (value != _position) _checkRestoredFrame();
      return;
    }
    // Keep the programme timestamp through a mid-stream PTS reset.
    // A real seek, initial resume, live stream or new open owns its
    // own timeline and must be able to move backwards.
    if (_hasFrame &&
        _line?.isLive == false &&
        !_nativeVideo.resumeSeek.isPending &&
        !_nativeVideo.resumeSeek.isSeeking &&
        !_recoveryController.acceptNativePosition(
          previous: _position,
          incoming: value,
        )) {
      return;
    }
    _nativeVideo.resumeSeek.handleProgress(value);
    if (_nativeVideo.resumeSeek.correctingOvershoot) return;
    if (_position != value && _buffering) {
      _recoveryController.clearNativeUnderrun(preserveSlowPackets: true);
    }
    _notePlaybackProgress(value);
    final previousPosition = _position;
    final reachedFirstFrame = _nativeVideo.handlePlaybackProgress(
      previousPosition: previousPosition,
      currentPosition: value,
    );
    _position = value;
    _timelineRevision.value++;
    if (reachedFirstFrame) _confirmNativeFirstFrame();
    _applyEpisodeSkips();
    _maybeRefreshNextEpisodePrefetch();
  }

  void _checkResumedTail() {
    if (!_usesWebPlayer &&
        _wantsPlay &&
        _nativeVideo.awaitingRestoredFrame &&
        !_player.state.buffering &&
        PlaybackRecoveryController.atTerminalFrames(_position, _duration)) {
      _checkRestoredFrame();
    }
  }

  void _checkRestoredFrame() {
    final epoch = _automaticRecoveryEpoch;
    _nativeVideo.checkRestoredFrame((serial) {
      if (!_canRecoverAutomatically(epoch, open: serial) ||
          !_appInForeground ||
          !_hasFrame ||
          _recoveryController.awaitingUserSeek(_duration)) {
        return;
      }
      // The sole position or EOF notification can arrive before the new
      // picture. Re-read only the engine bound to this still-current open.
      final state = _player.state;
      if (!_acceptsNativeMedia(state)) return;
      if (state.position != _position) _applyNativePosition(state.position);
      if (state.completed &&
          _canRecoverAutomatically(epoch, open: serial) &&
          !_recoveryController.awaitingUserSeek(_duration) &&
          _player.state.completed) {
        _handleMediaEnd();
      }
    });
  }

  void _bindPlayer() {
    // Media-kit shares streams across opens. Compare each delayed event
    // with the same engine snapshot that establishes ownership of the URI.
    void listen<T>(
      Stream<T> stream,
      T Function(PlayerState) read,
      void Function(T) apply,
    ) {
      _nativeVideo.track(
        stream.listen((value) {
          if (!_acceptsMedia || _usesWebPlayer) return;
          final state = _player.state;
          if (_nativeMediaEvents.acceptsValue(
            currentOpenSerial: _openLineSerial,
            playerMediaUri: NativeMediaEventGuard.currentUri(state),
            eventValue: value,
            playerStateValue: read(state),
          )) {
            apply(value);
          }
        }),
      );
    }

    // Track lists already live on the engine. Only the visible chooser
    // needs a notification; opening it always samples the current media.
    void tracksChanged(Object _) {
      if (_panel?.kind == _PanelKind.subtitle) setState(() {});
    }

    listen(_player.stream.tracks, (s) => s.tracks, tracksChanged);
    listen(_player.stream.track, (s) => s.track, tracksChanged);
    listen(_player.stream.playing, (s) => s.playing, _applyPlaying);
    listen(_player.stream.position, (s) => s.position, _applyNativePosition);
    listen(_player.stream.duration, (s) => s.duration, (value) {
      setState(() => _duration = value);
      _syncSkipDuration();
      if (value > Duration.zero) {
        if (_line?.isLive != true) {
          _nativeVideo.resumeSeek.clampToDuration(value);
        }
        _nativeVideo.resumeSeek.nudge(mediaReady: true);
      }
    });
    listen(_player.stream.buffer, (s) => s.buffer, (value) {
      if (_buffer == value) return;
      if (_buffering) {
        _recoveryController.clearNativeUnderrun(preserveSlowPackets: true);
      }
      _buffer = value;
      _tryPrepareNextIndex();
      _timelineRevision.value++;
    });
    listen(_player.stream.videoParams, (s) => s.videoParams, (value) {
      _recordAnimeDimensions();
      _anime4kController.updateVideoDimensions(
        width: value.w ?? 0,
        height: value.h ?? 0,
      );
    });
    listen(_player.stream.buffering, (s) => s.buffering, (value) {
      _sessionController.dispatch(
        value
            ? PlaybackSessionEvent.bufferingStarted()
            : PlaybackSessionEvent.bufferingEnded(),
      );
      final changed = _buffering != value;
      if (changed) _recoveryController.clearNativeUnderrun();
      final current = _line;
      if (changed) {
        _playbackTrace.recordBufferingChanged(
          buffering: value,
          fields: <String, Object?>{
            if (current != null) ..._lineTraceFields(current),
            'position_ms': _position.inMilliseconds,
            'buffer_ahead_ms': playbackBufferedAhead(
              position: _position,
              buffer: _buffer,
            ).inMilliseconds,
          },
        );
      }
      setState(() => _buffering = value);
      if (changed) _syncAnimeActivity();
      if (changed && value && _mediaStarved && _canInterruptUnderrun) {
        unawaited(
          _sampleUnderrun(
            onDeadline: () => _checkPlaybackStall(deadline: true),
          ),
        );
      }
      if (value) {
        _resetNextEpisodePrefetch(
          keepOpening:
              _hasFrame &&
              retainOpeningAtBufferBoundary(
                position: _position,
                duration: _duration,
                buffer: _buffer,
                rate: _currentSettings.speed,
              ),
        );
        _recoveryController.cancelBackupLookup();
      } else if (_playing) {
        _checkResumedTail();
        _scheduleSingleBackupLookup();
        _scheduleNextEpisodePrefetch();
      }
    });
    _nativeVideo.track(
      _player.stream.volume.listen((value) {
        if (mounted) {
          setState(() {
            _volume = value;
            if (!_muted && value > 0) _lastNonZeroVolume = value;
          });
        }
      }),
    );
    listen(_player.stream.completed, (s) => s.completed, (completed) {
      if (!completed ||
          (_recoveryController.awaitingUserSeek(_duration) &&
              _recoveryController.failedSeekTarget == null)) {
        return;
      }
      if (_nativeVideo.awaitingRestoredFrame) {
        _checkRestoredFrame();
        return;
      }
      if (_hasFrame) _handleMediaEnd();
    });
    _nativeVideo.track(
      _player.stream.error.listen((error) {
        if (!_acceptsNativeMedia(_player.state)) return;
        _handlePlayerError(error);
      }),
    );
  }

  bool _acceptsNativeMedia(PlayerState state) =>
      _acceptsMedia &&
      !_usesWebPlayer &&
      _nativeMediaEvents.isCurrent(
        currentOpenSerial: _openLineSerial,
        playerMediaUri: NativeMediaEventGuard.currentUri(state),
      );

  // A rule refresh can complete while the page is open. Keep the decoder
  // running, but never let a request from its old inventory open new media.
  bool get _inventoryCurrent =>
      _inventoryScope == null ||
      _inventoryScope ==
          ref.read(animeControllerProvider.notifier).playbackInventoryScope;

  void _bindInventory(AnimeController owner) {
    if (_inventoryScope == null ||
        _inventoryScope == owner.playbackInventoryScope) {
      return;
    }
    final retain =
        !_playbackFailed &&
        !_attempt.pending &&
        samePlaybackRoute(_openedLine, _line);
    // A pending stop owns its next lookup. A retired manual check must
    // never turn into permission to start a different automatic line.
    final restart =
        !retain &&
        (!_attempt.pending || _attempt.automatic) &&
        _canRecoverAutomatically(_automaticRecoveryEpoch) &&
        (!_playbackFailed || _currentSettings.autoSwitchLine) &&
        (_inventoryRetry != null ||
            _lineRepository.activeCancellationToken != null ||
            _loadingLine);

    _inventoryScope = owner.playbackInventoryScope;
    _closeAnimeEpisode(cancel: true);
    _lineController.clearReserveRejections();
    _inventoryRetry?.cancel();
    _inventoryRetry = null;
    _cancelSingleBackupLookup();
    _attempt.metadataProbe?.cancel();
    _cancelAdSwitch();
    _lineController.cancelRiskyStartup();
    _preferredProviderId = null;
    _resetNextEpisodePrefetch();
    _clearWarmupTransitionState();
    _expandedRecoveryOwner = null;
    _attempt.adBackupSearched = false;
    _lineRepository.resetForEpisode(
      episodeId: _episode.id,
      lookupInProgress: restart,
    );
    if (retain) {
      _retiredInventory = true;
      _scheduleSingleBackupLookup();
      return;
    }

    _cancelAutomaticRecovery();
    _cancelStartupWatchdogs();
    _attempt.pending = false;
    _retiredInventory = false;
    if (owner.accountContextVersion != _accountContextVersion) {
      _lineResumePosition = Duration.zero;
    }
    _pendingInitialResumePosition = _currentRecoveryPosition;
    _line = null;
    _opened = null;
    _loadingLine = false;
    _playerMessage = null;
    _lineLookupMessage = restart ? null : '线路配置已更新，请重新选择线路。';
    if (!restart) return;
    final epoch = _automaticRecoveryEpoch;
    _inventoryRetry = Timer(const Duration(milliseconds: 200), () {
      _inventoryRetry = null;
      if (_canRecoverAutomatically(epoch) && _inventoryCurrent) {
        unawaited(_resolveLinesForCurrentEpisode());
      }
    });
  }

  void _applyPlaybackSettings(PlaybackSettings settings) {
    if (!_canControlPlayer) return;
    final controller = ref.read(animeControllerProvider.notifier);
    _bindInventory(controller);
    final accountContextVersion = controller.accountContextVersion;
    final scope = settings.rememberLine ? controller.playbackCacheScope : null;
    if (scope != _recentScope ||
        accountContextVersion != _accountContextVersion) {
      _nativeVideo.cancelNextOpening();
      _recentScope = scope;
      _lineController.forgetFallback();
      _recentRoutes.clear();
      _openedScope = null;
    }
    if (accountContextVersion != _accountContextVersion) {
      _clearManualSwitch();
      _cancelAdSwitch();
      unawaited(_endPlayback().onError((_, _) {}));
      _endPlayback = controller.beginPlaybackSession();
      _accountContextVersion = accountContextVersion;
      _danmakuDrafts.clear();
      _resetDanmaku(reload: true);
      unawaited(_initializeSupplementalSubtitles());
      _watch = null;
      _catalogPositionBeforeExternal = null;
      _lineController.clearFailures();
      _resetNextEpisodePrefetch();
      _preferredProviderId = null;
      _clearWarmupTransitionState();
    }
    if (!settings.autoNext) _nativeVideo.cancelNextOpening();
    _bindAnimeEpisode(controller);
    final volumeSettingChanged =
        _currentSettings.volumeBoost != settings.volumeBoost;
    final previousTiming = _skipTiming;
    _currentSettings = settings;
    if (!settings.autoSwitchLine) {
      _recoveryController.clearNativeUnderrun();
      _nativeVideo.clearSlowStart();
    }
    if (_skipTiming != previousTiming) {
      _skipController.updateManual(
        _skipTiming.toManualSegments(duration: _duration),
      );
    }
    if (settings.rememberLine) {
      if (_preferredProviderId == null) {
        final saved = controller.rememberedPlaybackProvider(
          widget.request.subject,
        );
        if (saved != null) _preferredProviderId = saved;
      }
      _scheduleNextEpisodePrefetch();
    } else {
      _preferredProviderId = null;
      _resetNextEpisodePrefetch();
      _clearWarmupTransitionState();
    }
    if (volumeSettingChanged) _manualVolumeOverride = false;
    final targetRate = settings.speed <= 0 ? 1.0 : settings.speed;
    if (_appliedRate != targetRate) {
      _appliedRate = targetRate;
      unawaited(
        _guardNativeCommand(
          _nativeVideo.setPlaybackRate(
            targetRate,
            temporary: _temporaryPlaybackRate != null,
          ),
        ),
      );
    }
    final targetVolume = _muted
        ? 0.0
        : (_manualVolumeOverride ? _volume : _volumeFromSettings(settings));
    if (_appliedVolume != targetVolume) {
      _appliedVolume = targetVolume;
      unawaited(_guardNativeCommand(_player.setVolume(targetVolume)));
    }
    _anime4kController.applySettings(settings);
  }

  // HTMLMediaElement cannot amplify above 100%; native libmpv still can.
  double get _maximumVolume => kIsWeb ? 100 : 200;

  double _volumeFromSettings(PlaybackSettings settings) {
    return (100 + settings.volumeBoost * 100)
        .clamp(0, _maximumVolume)
        .toDouble();
  }

  Future<void> _resolveLinesForCurrentEpisode({
    bool autoplay = true,
    bool expand = false,
  }) async {
    if (!_canControlPlayer) return;
    if (expand) _lineController.clearFailures();
    _inventoryRetry?.cancel();
    _inventoryRetry = null;
    _lineController.cancelRiskyStartup();
    final recoveryEpoch = _automaticRecoveryEpoch;
    final preserveActivePlayback = _isPlayableLine(_line) && !_playbackFailed;
    if (!preserveActivePlayback) {
      _sessionController.dispatch(PlaybackSessionEvent.lookupStarted());
    }
    _cancelSingleBackupLookup();
    final usesProgressiveLookup = _lineController.onlineCatalog;
    final startup =
        autoplay &&
        _animeProbes != null &&
        !preserveActivePlayback &&
        !_loadingLine;
    final serial = _openLineSerial;
    final lookup = _lineRepository.lookupQuick(
      acceptResult: startup ? () => _ownsOpen(serial) : null,
      subject: widget.request.subject,
      episode: _episode,
      progressive: usesProgressiveLookup,
      hasActivePlayableLine: preserveActivePlayback,
      preserveLoadedLine: _preserveLoadedLineIfProbeDisagrees,
    );
    final owner = _lineRepository.activeCancellationToken;
    if (startup && owner != null) {
      _pendingAnimeStartup = (token: owner, epoch: recoveryEpoch, open: serial);
    }
    bool current() =>
        mounted &&
        !_leaving &&
        (!startup || _ownsOpen(serial)) &&
        owner?.isCancelled == false &&
        _inventoryCurrent;
    setState(() {
      _lineLookupMessage = null;
      _playerMessage = null;
      _playbackFailed = false;
    });
    _playbackTrace.record('line_lookup_started');
    try {
      if (startup && _panel?.kind == _PanelKind.line) {
        _startExpandedLineLookup(autoplay: true);
      }
      final inventory = await lookup;
      if (!current() || inventory == null) return;
      if (startup) _pendingAnimeStartup = null;
      final lines = inventory.lines;
      final available = inventory.playableLines;
      PlaybackLine? nextLine = _line;
      var resumeVerifiedStartup = false;
      if (_loadingLine &&
          _attempt.openProbe != null &&
          _sessionController.state.presentedGeneration == null &&
          _canRecoverAutomatically(recoveryEpoch)) {
        // Detail prefetch can still be checking an old request while the quick
        // lookup has already qualified one on this device. Let that result
        // finish startup, instead of waiting for the old request's timeout.
        // A manual selection/pause invalidates recoveryEpoch; decoded playback
        // and the user's auto-switch setting keep their existing ownership.
        final ready = available.where(
          (line) =>
              line.clientVerified &&
              playbackLineCanStartImmediately(line) &&
              !_isManualOnlyLine(line) &&
              !_lineController.hasFailed(line) &&
              (samePlaybackRoute(line, nextLine) ||
                  _currentSettings.autoSwitchLine),
        );
        final order = _animeOrder();
        final verified = order == null
            ? ready.firstOrNull
            : _lineController.preferredPlayableLine(
                ready.where(order.isReady).toList(),
              );
        if (verified != null) {
          nextLine = verified;
          resumeVerifiedStartup = true;
        }
      }
      if (!_isPlayableLine(nextLine) && available.isNotEmpty) {
        nextLine = _lineController.preferredPlayableLine(available);
      }
      final waitingForAlternative =
          !_isPlayableLine(nextLine) &&
          available.isNotEmpty &&
          available.every(_isManualOnlyLine);
      setState(() {
        _line = nextLine;
        _lineLookupMessage = waitingForAlternative
            ? _manualRouteHint
            : available.isEmpty
            ? '暂时还没找到可用线路，仍在继续查找…'
            : null;
      });
      _playbackTrace.record(
        'line_lookup_completed',
        fields: <String, Object?>{
          'line_count': lines.length,
          'playable_count': available.length,
        },
      );
      if ((autoplay || resumeVerifiedStartup) &&
          _canRecoverAutomatically(recoveryEpoch) &&
          _isPlayableLine(nextLine)) {
        await _openLine(nextLine!, automatic: true);
      } else if ((available.isEmpty || waitingForAlternative) &&
          usesProgressiveLookup) {
        if (startup && _lineScanComplete) {
          _finishExpandedScan();
          if (available.isEmpty) {
            setState(
              () => _lineLookupMessage = _emptyLineMessage(
                lines,
                subject: widget.request.subject,
              ),
            );
          }
        } else {
          _startExpandedLineLookup(autoplay: autoplay);
        }
      } else if (available.isEmpty) {
        _nativeMediaEvents.invalidate();
        _recordFinalPlaybackFailure(reason: 'no_playable_line');
        await _stopNativePlaybackSafely();
      }
    } catch (error) {
      if (!current()) return;
      if (preserveActivePlayback && _isPlayableLine(_line)) {
        _playbackTrace.record(
          'line_lookup_degraded',
          fields: <String, Object?>{'error_type': error.runtimeType.toString()},
        );
        setState(() {
          _lineLookupMessage = '备用线路加载失败，当前线路继续播放';
          _playbackFailed = false;
        });
        return;
      }
      _playbackTrace.record(
        'line_lookup_failed',
        fields: <String, Object?>{'error_type': error.runtimeType.toString()},
      );
      setState(() {
        _lineLookupMessage = '查找线路失败：${_friendlyPlaybackError(error)}';
        _playbackFailed = true;
      });
      _recordFinalPlaybackFailure(reason: 'line_lookup_failed');
    } finally {
      if (identical(_pendingAnimeStartup?.token, owner)) {
        _pendingAnimeStartup = null;
      }
      if (expand && current()) _startExpandedLineLookup();
    }
  }

  void _resetPlaybackStallWatchdog({
    Duration? position,
    Duration grace = Duration.zero,
  }) {
    _recoveryController.resetStallWatchdog(
      position: position ?? _position,
      grace: grace,
    );
  }

  void _notePlaybackProgress(Duration value) {
    _recoveryController.notePlaybackProgress(value);
    if (!_hasFrame) return;
    if (_expeditedRecovery &&
        _playing &&
        !_buffering &&
        value - _lineResumePosition >= const Duration(seconds: 10) &&
        _animeClock.elapsed >= const Duration(seconds: 10)) {
      _expeditedRecovery = false;
    }
    final current = _line;
    if (current != null && (!_attempt.tracksAnime || _canObserveAnimeRoute)) {
      _lineController.onProgress(current, value);
    }
    final landing = _manualSwitch.progress(
      line: _openedLine,
      intent: _automaticRecoveryEpoch,
      serial: _openLineSerial,
      position: value,
      playing:
          _playing &&
          _wantsPlay &&
          _appInForeground &&
          !_loadingLine &&
          !_playbackFailed &&
          !_retiredOpen &&
          _inventoryCurrent,
      buffering: _buffering,
      rate: _temporaryPlaybackRate ?? _currentSettings.speed,
      seeking:
          !_usesWebPlayer &&
          (_nativeVideo.resumeSeek.isPending ||
              _nativeVideo.resumeSeek.isSeeking ||
              _recoveryController.seekInProgress),
    );
    if (landing != null) {
      _showPlayerToast(landing.message);
      _playbackTrace.record(
        'manual_switch_settled',
        fields: {
          'outcome': landing.outcome.name,
          'position_ms': value.inMilliseconds,
        },
      );
    }
    _trackAnimeProgress(value);
    _trackRecommendationWatchTime(value);
    _scheduleNextEpisodePrefetch();
    unawaited(_persistPlaybackProgress(position: value));
  }

  // Keep history and auto-completion attached to the actual open, even
  // while discovery replaces the displayed row or a manual switch is pending.
  // A sibling's probe can expire during a long manual playback. That
  // should release the next choice without crediting this one.
  bool get _differentWork => _opened?.conflict == true;

  // Only the source panel creates these routes. Their numeric episode ID
  // keeps them selectable in this inventory, without associating the media
  // with the catalogue's watch history, completion or skip markers.
  static bool _isExternalLine(PlaybackLine? line) =>
      line?.providerId == 'local' || line?.providerId == 'network';

  // A rule refresh can retire the inventory while the same person watches.
  // An account switch keeps the decoder, never ownership of its side effects.
  bool get _creditsCurrentEpisode =>
      !_attempt.outputFailed &&
      !_differentWork &&
      !_isExternalLine(_openedLine) &&
      _episodeAccount == _accountContextVersion &&
      _opened?.account == _accountContextVersion;

  void _recordRecommendationFirstFrame() {
    if (_watch != null) {
      _watch!.previous = _position;
      return;
    }
    _watch = _EpisodeWatch(_position);
    final controller = ref.read(animeControllerProvider.notifier);
    unawaited(
      controller.recordRecommendationFirstFrame(
        widget.request.subject,
        _episode,
        expectedAccountContextVersion: _accountContextVersion,
      ),
    );
  }

  void _trackRecommendationWatchTime(Duration value) {
    final watch = _watch;
    if (watch == null || !_creditsCurrentEpisode) return;
    final previous = watch.previous;
    watch.previous = value;
    if (previous != null && _playing) {
      final delta = value - previous;
      if (delta > Duration.zero && delta <= const Duration(seconds: 5)) {
        watch.watched += delta;
      }
    }
    final duration = _duration;
    if (duration <= Duration.zero) return;
    final effectiveThreshold = recommendationEffectiveWatchThreshold(duration);
    if (!watch.effective && watch.watched >= effectiveThreshold) {
      watch.effective = true;
      unawaited(
        ref
            .read(animeControllerProvider.notifier)
            .recordRecommendationEffectiveWatch(
              widget.request.subject,
              _episode,
              expectedAccountContextVersion: _accountContextVersion,
            ),
      );
    }
    final reachedEnd = recommendationPlaybackReachedCompletion(
      position: value,
      duration: duration,
    );
    if (reachedEnd) _recordRecommendationCompletion();
  }

  void _recordRecommendationCompletion() {
    final watch = _watch;
    if (watch == null || watch.completed) return;
    watch.completed = true;
    unawaited(
      ref
          .read(animeControllerProvider.notifier)
          .recordRecommendationCompleted(
            widget.request.subject,
            _episode,
            expectedAccountContextVersion: _accountContextVersion,
          ),
    );
  }

  SkipTiming get _skipTiming =>
      _currentSettings.effectiveSkipFor(widget.request.subject.identityKey);

  void _replaceAttempt(_OpenAttempt next) {
    _manualCheck?.cancel();
    _manualCheck = null;
    _cancelAnimePreferenceRetry();
    _endAnimeSample();
    final previous = _attempt;
    _attempt = next;
    _nativeMediaEvents.invalidate();
    previous.retire();
    _nativeVideo.resumeSeek.cancel();
    _cancelStartupWatchdogs();
    _cancelSingleBackupLookup();
    _resetPlaybackStallWatchdog(
      position: Duration.zero,
      grace: const Duration(seconds: 5),
    );
  }

  void _resetLinePlaybackState(Duration resumePosition) {
    _cancelAdSwitch();
    _recoveryController.resetNativeTimeline();
    _recoveryController.cancelNativeErrorObservation();
    _skipController.resetForLine();
    _lineResumePosition = resumePosition;
  }

  void _syncSkipDuration() {
    _skipController.updateDuration(_duration);
    _skipController.updateManual(
      _skipTiming.toManualSegments(duration: _duration),
    );
    _requestOnlineSkips(ref.read(animeControllerProvider).value?.services);
  }

  void _requestOnlineSkips(ExternalServiceSettings? services) {
    if (_isExternalLine(_openedLine) ||
        _openedLine?.isLive == true ||
        services == null ||
        _duration <= Duration.zero ||
        widget.request.offlineOnly ||
        widget.request.subject.source == 'direct' ||
        !_hasFrame) {
      return;
    }
    unawaited(
      _skipController.loadOnline(
        ref.read(episodeSkipRepositoryProvider),
        widget.request.subject,
        _episode.number,
        services,
        catalogue: widget.request.episodes,
      ),
    );
  }

  Future<void> _loadSkipChapters(int serial) async {
    final String json;
    try {
      json = await _readMpvProperty('chapter-list');
    } on Exception {
      return;
    }
    if (_ownsOpen(serial)) {
      _skipController.updateChapters(json);
    }
  }

  SkipSegment? get _visibleSkip {
    if (_isExternalLine(_openedLine) ||
        _pipActive ||
        _controlMenuOpen ||
        _hasOpenPanel ||
        _loadingLine ||
        _playbackFailed ||
        !_hasFrame) {
      return null;
    }
    final active = _skipController.activeSegmentAt(_position);
    if (active == null ||
        active.end - _position < const Duration(milliseconds: 1500) ||
        _ignoredSegmentKeys.contains((_currentEpisodeKey, active.type))) {
      return null;
    }
    return active;
  }

  void _skipManually(SkipSegment segment) {
    if (!_acceptsMedia || segment != _visibleSkip) return;
    _autoSkippedSegmentKeys.add((_currentEpisodeKey, segment.type));
    if (segment.isTerminalEnding(_duration) && _canPlayNextEpisode) {
      _handlePlaybackEnded(explicitNext: true);
    } else {
      unawaited(_seekTo(segment.end));
    }
  }

  void _applyEpisodeSkips() {
    if (_isExternalLine(_openedLine) ||
        !_playing ||
        _duration <= Duration.zero ||
        !_hasFrame ||
        _nativeVideo.resumeSeek.isPending ||
        _nativeVideo.resumeSeek.isSeeking) {
      return;
    }
    for (final s in _skipController.segments) {
      final key = (_currentEpisodeKey, s.type);
      if (!s.contains(_position) ||
          s.end - _position < const Duration(seconds: 2) ||
          _ignoredSegmentKeys.contains(key) ||
          _autoSkippedSegmentKeys.contains(key)) {
        continue;
      }
      final manual = s.source == SkipSegmentSource.manual;
      if (s.type == SkipSegmentType.op &&
          (manual || _currentSettings.autoSkipOp) &&
          _lineResumePosition < s.end) {
        _autoSkippedSegmentKeys.add(key);
        unawaited(_seekTo(s.end));
        _showPlayerToast('已自动跳过片头');
        return;
      }
      if (s.type == SkipSegmentType.ed &&
          (manual || _currentSettings.autoSkipEd)) {
        final tail = s.isTerminalEnding(_duration);
        if (tail &&
            !_currentSettings.autoNext &&
            !_currentSettings.autoSkipEd) {
          continue;
        }
        _autoSkippedSegmentKeys.add(key);
        if (tail && _canPlayNextEpisode && _currentSettings.autoNext) {
          _handlePlaybackEnded(automaticCredits: true);
        } else {
          unawaited(_seekTo(s.end));
        }
        return;
      }
    }
  }

  // A decoder may continue and even signal EOF on a retired connection.
  // Do not let those events repopulate the new network's short-term hints.
  void _retireAnimeNetworkFeedback() {
    _clearManualSwitch();
    _nativeVideo.clearSlowStart();
    _lineController.clearAnimeHostFailures();
    _recoveryController.clearMediaLoss();
    if (!_attempt.pending) _attempt.animeNetworkRetired = true;
    LocalRouteRanker.instance.invalidateAnimeNetwork();
  }

  bool get _canObserveAnimeRoute =>
      !_attempt.animeNetworkRetired &&
      !_retiredOpen &&
      _creditsCurrentEpisode &&
      _animeProbes != null &&
      _animeNetwork?.kind != 'offline' &&
      _appInForeground &&
      _wantsPlay;

  bool get _canPenalizeAnimeRoute =>
      _canObserveAnimeRoute &&
      !_attempt.unattributedTransport &&
      _openedLine?.expiresAt?.isAfter(DateTime.now()) != false;

  void _recordRouteInterruption(PlaybackLine line) {
    if (_attempt.tracksAnime &&
        (!_canPenalizeAnimeRoute || !samePlaybackRoute(_openedLine, line))) {
      return;
    }
    if (_attempt.tracksAnime) _lineController.noteAnimeHostFailure(line);
    LocalRouteRanker.instance.recordInterruption(
      line,
      anime: _attempt.tracksAnime,
    );
  }

  // A connection can end without a transport error on either player.
  // An explicit skip of a confirmed terminal ED uses _handlePlaybackEnded
  // directly, while an EOF needs independent evidence from the timeline.
  void _handleMediaEnd() {
    final line = _line;
    if (line == null || !_sessionController.state.canComplete) return;
    final failedSeek = _recoveryController.failedSeekTarget;
    if (failedSeek != null) {
      _playbackTrace.record(
        'seek_media_end',
        fields: {'position_ms': failedSeek.inMilliseconds},
      );
      _recordRouteInterruption(line);
      _handleRuntimeLineFailure(
        line,
        message: '跳转时线路读取失败，请重试或切换线路。',
        evidence: AnimePlaybackFailure.seek,
        definitive: true,
      );
      return;
    }
    if (!line.isLive &&
        prematurePlaybackEnd(
          duration: _duration,
          position: _position,
          buffer: _buffer,
          readError: _attempt.readError,
          timelineReset: _recoveryController.hasTimelineReset,
        )) {
      _playbackTrace.record(
        'premature_media_end',
        fields: {'position_ms': _position.inMilliseconds},
      );
      _recordRouteInterruption(line);
      _handleRuntimeLineFailure(
        line,
        message: '视频提前中断，正在从原进度恢复。',
        evidence: AnimePlaybackFailure.transport,
      );
      return;
    }
    _handlePlaybackEnded();
  }

  void _handlePlaybackEnded({
    bool explicitNext = false,
    bool automaticCredits = false,
  }) {
    if (!_acceptsMedia || !_hasFrame) return;
    // A manual skip to the next episode is allowed even from a paused frame.
    if (explicitNext && !_wantsPlay) _requestManualPlayback();
    if (!_sessionController.dispatch(PlaybackSessionEvent.playbackEnded())) {
      return;
    }
    _note(
      explicitNext
          ? PlaybackStep.skippedCredits
          : automaticCredits
          ? PlaybackStep.automaticCredits
          : PlaybackStep.ended,
    );
    setState(() {
      _playing = false;
      _buffering = false;
      if (_duration > Duration.zero) _position = _duration;
    });
    _recoveryController.cancelNativeErrorObservation();
    final stopAfterEpisode = _sleepTimerController.consumeEndOfEpisode();
    _recoveryController.cancelBackupLookup();
    _resetPlaybackStallWatchdog();
    final credit =
        _creditsCurrentEpisode &&
        ref
            .read(animeControllerProvider.notifier)
            .isAccountContextCurrent(_accountContextVersion);
    if (credit) {
      _recordRecommendationCompletion();
      _syncBangumiIfEnabled();
      unawaited(_persistPlaybackProgress(force: true));
    }
    if (stopAfterEpisode) {
      _note(PlaybackStep.endPause);
      unawaited(_pausePlayback());
      _showPlayerToast('本集播完已定时暂停');
    } else if (credit &&
        _canPlayNextEpisode &&
        (explicitNext || _currentSettings.autoNext)) {
      _note(PlaybackStep.nextRequested);
      unawaited(_playNextEpisode());
    }
  }

  void _syncBangumiIfEnabled() {
    final enabled =
        ref.read(animeControllerProvider).value?.misc.bangumiAutoSyncProgress ==
        true;
    if (!enabled ||
        !ref
            .read(animeControllerProvider.notifier)
            .isAccountContextCurrent(_accountContextVersion)) {
      return;
    }
    unawaited(
      ref
          .read(bangumiSyncServiceProvider)
          .syncEpisodeWatchedIfEnabled(
            enabled: enabled,
            subject: widget.request.subject,
            episode: _episode,
          ),
    );
  }

  Future<void> _persistPlaybackProgress({
    bool force = false,
    Duration? position,
  }) async {
    final current = _ended ? _duration : position ?? _position;
    final watch = _watch;
    if (watch == null ||
        !_hasFrame ||
        !_creditsCurrentEpisode ||
        current <= Duration.zero ||
        _duration <= Duration.zero) {
      return;
    }
    final now = DateTime.now();
    final last = watch.persistedAt;
    final watched =
        current.inMicroseconds / _duration.inMicroseconds >=
        episodeWatchedThreshold;
    // Persist the crossing immediately, even inside the usual 15-second window.
    if (!force &&
        !(watched && !watch.persistedAsWatched) &&
        last != null &&
        now.difference(last) < const Duration(seconds: 15)) {
      return;
    }
    watch.persistedAsWatched = watched;
    watch.persistedAt = now;
    try {
      if (watched) {
        _syncBangumiIfEnabled();
      }
      await ref
          .read(animeControllerProvider.notifier)
          .updatePlaybackProgress(
            widget.request.subject,
            _episode,
            position: current,
            duration: _duration,
            expectedAccountContextVersion: _accountContextVersion,
          );
    } catch (_) {
      // Playback must remain responsive when optional progress persistence fails.
    }
  }

  bool get _mediaStarved =>
      _buffering &&
      _canPrepareReserve &&
      !_nativeVideo.receivingMedia &&
      _position > Duration.zero &&
      (_duration == Duration.zero ||
          _duration - _position > const Duration(seconds: 3)) &&
      playbackBufferedAhead(position: _position, buffer: _buffer) <
          const Duration(milliseconds: 500);

  bool get _observingAnimeMirror =>
      _attempt.tracksAnime &&
      _openedLine?.animeMirror == true &&
      _openedLine?.animePlaybackMirror == true &&
      _canPenalizeAnimeRoute;

  bool get _canCheckAnimePackets =>
      _observingAnimeMirror && _openedLine?.format.toLowerCase() == 'mp4';

  bool get _lowAnimeBuffer =>
      _canCheckAnimePackets &&
      _canPrepareReserve &&
      _manualCheck == null &&
      !_recoveryController.seekInProgress &&
      !_recoveryController.hasTimelineReset &&
      (_attempt.automatic || _manualSwitch.pending) &&
      _position >= Duration.zero &&
      _duration - _position > const Duration(seconds: 3) &&
      playbackBufferedAhead(position: _position, buffer: _buffer) <
          const Duration(seconds: 2);

  // The legacy recovery path also supports older verified entries that
  // lack duration metadata. New early or slow switches require a timed match.
  bool get _strictCut =>
      _canCheckAnimePackets &&
      (_lineController.catalogMovie ||
          _manualSwitch.pending ||
          playbackRecoveryPosition(_position) == Duration.zero);

  bool get _matchedReserveReady =>
      _reserveCandidate(
        checkedOnlyFrom: _lines,
        interruptOnly: true,
        matchCut: true,
      ) !=
      null;

  bool get _canInterruptUnderrun {
    final line = _openedLine;
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.windows &&
            !(defaultTargetPlatform == TargetPlatform.android &&
                _canCheckAnimePackets)) ||
        (!_attempt.automatic && !_manualSwitch.pending) ||
        _manualCheck != null ||
        !_canPrepareReserve ||
        !_playing ||
        _duration <= Duration.zero ||
        (!_canCheckAnimePackets &&
            playbackRecoveryPosition(_position) == Duration.zero) ||
        _retiredOpen ||
        !_inventoryCurrent ||
        line == null ||
        !line.clientVerified ||
        line.episodeId != _episode.id ||
        !_isPrefetchableLine(line) ||
        !samePlaybackRoute(line, _line) ||
        _player.platform is! NativePlayer ||
        (!_player.state.buffering && !_lowAnimeBuffer) ||
        _player.state.completed ||
        !_acceptsNativeMedia(_player.state)) {
      return false;
    }
    final uri = Uri.tryParse(line.url ?? '');
    return uri != null &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        _reserveCandidate(
              checkedOnlyFrom: _lines,
              interruptOnly: true,
              matchCut: _strictCut,
            ) !=
            null;
  }

  Future<NativeStallEvidence?> _sampleUnderrun({
    void Function()? onDeadline,
  }) async {
    final checkPackets = _canCheckAnimePackets;
    final result = await _recoveryController.observeNativeStall(
      position: _position,
      buffer: _buffer,
      starved: _mediaStarved,
      allowFrozenPackets: checkPackets,
      allowSlowPackets: _lowAnimeBuffer && _matchedReserveReady,
      readCache: () => _readMpvProperty('demuxer-cache-state'),
      onDeadline: onDeadline,
    );
    return !checkPackets || _canCheckAnimePackets ? result : null;
  }

  // A slow transfer is not necessarily a network error. Keep its observed
  // buffering and a local host hint, without reporting a transport outage.
  void _recoverConfirmedStall(String event) {
    final current = _openedLine!;
    _attempt.interruptOnly = true;
    _attempt.requireMatchingCut =
        _strictCut || event != 'native_underrun_confirmed';
    if (_canCheckAnimePackets) {
      _lineController.onAnimeStall(current);
      _lineController.noteAnimeHostFailure(current);
      _attempt.slowPackets =
          !_attempt.readError && _attempt.transportFailures == 0;
      _attempt.confirmedStall = switch (event) {
        'native_slow_packets' => NativeSlowPacketWindow.confirmationWindow,
        'native_underrun_confirmed' => playbackStallDetectionWindow,
        _ => Duration.zero,
      };
    }
    _playbackTrace.record(
      event,
      fields: {'position_ms': _position.inMilliseconds},
    );
    _handleRuntimeLineFailure(
      current,
      message: '线路长时间没有推进，正在从原进度恢复。',
      evidence: _attempt.slowPackets ? null : AnimePlaybackFailure.transport,
      definitive: true,
    );
  }

  bool get _canReplayTail =>
      _appInForeground &&
      _wantsPlay &&
      _playing &&
      !_buffering &&
      !_loadingLine &&
      !_playbackFailed &&
      !_attempt.failed &&
      !_attempt.readError &&
      _attempt.transportFailures == 0 &&
      _line?.isLive == false &&
      _hasFrame &&
      _sessionController.state.canComplete &&
      !_recoveryController.seekInProgress &&
      !_nativeVideo.resumeSeek.blocksStallRecovery &&
      _nativeVideo.usesDirectAndroidOutput &&
      _acceptsNativeMedia(_player.state) &&
      _player.state.playing &&
      !_player.state.completed &&
      _player.state.position == _position;

  Future<void> _replayStuckTail() async {
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    final original = _position;
    final duration = _duration;
    final target = original - const Duration(seconds: 2);
    _attempt.tailReplayed = true;
    // A stuck decoder is not proof of completion. Re-feed the final seconds
    // once on this open, then wait for a real end or a manual choice.
    await _guardNativeCommand(
      _nativeVideo.replayTail(
        target,
        stillCurrent: () {
          if (!_canRecoverAutomatically(epoch, open: serial) ||
              !_canReplayTail ||
              _position != original ||
              _duration != duration) {
            return false;
          }
          _watch?.previous = null;
          _recoveryController.expectNativeSeek(target, automatic: true);
          _playbackTrace.record(
            'replay_frozen_tail',
            fields: {'position_ms': original.inMilliseconds},
          );
          return true;
        },
      ),
    );
  }

  Future<void> _checkPlaybackStall({bool deadline = false}) async {
    if (!deadline &&
        _handlesAndroidPause &&
        !_attempt.tailReplayed &&
        _recoveryController.terminalFrameStalled(
          eligible: _canReplayTail,
          position: _position,
          duration: _duration,
        )) {
      await _replayStuckTail();
      return;
    }
    final starved = _mediaStarved;
    final lost =
        !deadline &&
        _recoveryController.mediaUnavailable(
          starved: starved,
          position: _position,
          singleFile: _line?.format.toLowerCase() == 'mp4',
        );
    final low = _lowAnimeBuffer;
    final checked = (starved || low) && _canInterruptUnderrun;
    if (!lost && checked) {
      final serial = _openLineSerial;
      final epoch = _automaticRecoveryEpoch;
      final evidence = await _sampleUnderrun();
      if (!_canRecoverAutomatically(epoch, open: serial)) return;
      if (evidence != null &&
          _canInterruptUnderrun &&
          (evidence == NativeStallEvidence.underrun
              ? _mediaStarved
              : _lowAnimeBuffer && _matchedReserveReady)) {
        _recoverConfirmedStall(
          evidence == NativeStallEvidence.underrun
              ? 'native_underrun_confirmed'
              : 'native_slow_packets',
        );
        return;
      }
    } else {
      _recoveryController.clearNativeUnderrun();
    }
    if (lost &&
        _manualCheck == null &&
        _canPrepareReserve &&
        _reserveCandidate(checkedOnlyFrom: _lines) != null) {
      _attempt.interruptOnly = false;
      _recordRouteInterruption(_line!);
      _handleRuntimeLineFailure(
        _line!,
        message: '当前线路无法继续读取，正在从原进度恢复。',
        evidence: _recoveryController.failedSeekTarget == null
            ? AnimePlaybackFailure.transport
            : AnimePlaybackFailure.seek,
        definitive: true,
      );
      return;
    }
    if (deadline) return;
    _prepareFastAnimeReserve(
      urgent:
          !checked &&
          low &&
          (_buffering || _player.state.buffering) &&
          _playing,
    );
    _prepareForBufferDrain(mediaLost: lost);
    final nativeStarved =
        checked &&
        low &&
        _recoveryController.hasNativePacketShortage &&
        _lowAnimeBuffer &&
        _matchedReserveReady;
    if (!_recoveryController.shouldRecoverFromStall(
      receivingMedia: !_usesWebPlayer && _nativeVideo.receivingMedia,
      hasVerifiedBackup: nativeStarved,
      recoveryBlocked:
          !mounted ||
          _leaving ||
          !_wantsPlay ||
          !_isPlayableLine(_line) ||
          _nativeVideo.resumeSeek.blocksStallRecovery,
      appInForeground: _appInForeground,
      playing: _playing,
      buffering: _buffering,
      loading: _loadingLine,
      playbackFailed: _playbackFailed,
      position: _position,
      duration: _duration,
      buffer: _buffer,
    )) {
      return;
    }
    if (nativeStarved &&
        _recoveryController.lastRecoveryWasRepeatedBuffering &&
        _canInterruptUnderrun) {
      _recoverConfirmedStall('native_repeated_buffering');
      return;
    }
    if (_recoveryController.confirmingNativeUnderrun) return;
    final current = _line;
    if (!_isPlayableLine(current)) return;
    if (starved &&
        (!_attempt.tracksAnime || _canPenalizeAnimeRoute) &&
        !_recoveryController.hasTimelineReset &&
        !_recoveryController.seekInProgress &&
        _hasFrame &&
        !_retiredOpen &&
        _inventoryCurrent &&
        samePlaybackRoute(_openedLine, current)) {
      _lineController.onAnimeStall(_openedLine!);
    }
    _playbackTrace.record(
      'stall_detected',
      fields: <String, Object?>{
        ..._lineTraceFields(current!),
        'position_ms': _position.inMilliseconds,
        if (_recoveryController.hasTimelineReset) 'timeline_reset': true,
        'buffer_ahead_ms': playbackBufferedAhead(
          position: _position,
          buffer: _buffer,
        ).inMilliseconds,
      },
    );
    // A buffering flag or a slow clock alone must never change routes.
    // Keep decoding/buffering on the current line and offer a single
    // non-blocking hint per open so the viewer stays in control without spam.
    final timelineReset = _recoveryController.hasTimelineReset;
    _resetPlaybackStallWatchdog(
      position: _position,
      grace: const Duration(seconds: 20),
    );
    final hasOtherLine =
        _nextPlayableLine() != null ||
        _lines.any(
          (candidate) =>
              !samePlaybackRoute(candidate, current) &&
              _canSelectPlaybackLine(candidate),
        );
    if (hasOtherLine && !_attempt.stallHintShown) {
      _attempt.stallHintShown = true;
      _showPlayerToast(
        timelineReset ? '当前线路画面停滞，可手动切换其他线路' : '当前线路缓冲较慢，可手动切换其他线路',
      );
    }
  }

  // Qualify at most one additional seek-friendly copy after playback settles.
  // Use only the current inventory and the existing cancellable device check.
  void _prepareFastAnimeReserve({required bool urgent}) {
    final current = _line;
    if (current == null ||
        !current.animePlaybackMirror ||
        _attempt.checkedAnimeReserve ||
        _attempt.readError ||
        _duration < const Duration(minutes: 10) ||
        !_canPrepareReserve ||
        _reserveProbeToken != null ||
        _backupLookupInProgress ||
        _recoveryController.seekInProgress ||
        !urgent &&
            !playbackShouldPrepareSingleBackup(
              appInForeground: _appInForeground,
              playing: _playing,
              buffering: _buffering,
              loading: _loadingLine,
              playbackFailed: _playbackFailed,
              hasAlternative: false,
              position: _position,
              buffer: _buffer,
            )) {
      return;
    }
    final ranker = LocalRouteRanker.instance;
    final seconds = _duration.inMilliseconds / 1000;
    final candidate = _lineController.nextPlayableLine(
      currentLine: current,
      currentDuration: _duration,
      automaticReserve: true,
      lines: [
        for (final line in _lines)
          if (line.episodeId == _episode.id &&
              line.clientResolver == null &&
              _isPrefetchableLine(line) &&
              ranker.isFastAnimeMirror(line) &&
              (line.vodSeconds! - seconds).abs() <= 2 &&
              !_lineController.differentPlaybackEdit(_duration, line))
            line,
      ],
    );
    if (candidate == null && !_lineScanComplete) return;
    _attempt.checkedAnimeReserve = true;
    if (candidate != null && !candidate.clientVerified) {
      unawaited(_refreshReserve(candidate));
    }
  }

  void _prepareForBufferDrain({required bool mediaLost}) {
    late final backup = _reserveCandidate();
    if (!_attempt.readError ||
        !_canPrepareReserve ||
        _reserveProbeToken != null ||
        _backupLookupInProgress ||
        !_recoveryController.claimBackupRefresh(
          needsLookup: () => backup == null,
          readyAfterLookup: () =>
              mediaLost &&
              backup != null &&
              backup.serverVerified &&
              !backup.clientVerified &&
              (backup.latency != null || _lineScanComplete) &&
              playbackLineCanStartImmediately(backup) &&
              !_lineController.differentPlaybackEdit(_duration, backup),
          position: _position,
          buffer: _buffer,
          duration: _duration,
          rate: _player.state.rate,
          receivingMedia: _nativeVideo.receivingMedia,
        )) {
      return;
    }
    if (backup != null) {
      unawaited(_refreshReserve(backup));
    } else if (!_lineScanInProgress) {
      _startExpandedLineLookup();
    }
  }

  Duration get _recoveryCut => _manualSwitch.previousDuration ?? _duration;

  PlaybackLine? _reserveCandidate({
    Set<PlaybackRequestKey>? tried,
    List<PlaybackLine>? checkedOnlyFrom,
    bool interruptOnly = false,
    bool matchCut = false,
  }) => _lineController.nextPlayableLine(
    currentLine: _line,
    currentDuration: _recoveryCut,
    starting: tried != null,
    automaticReserve: true,
    lines: [
      for (final candidate in checkedOnlyFrom ?? _lines)
        if (candidate.episodeId == _episode.id &&
            candidate is! MediaLibraryPlaybackLine &&
            !candidate.isLive &&
            candidate.clientResolver == null &&
            _isPrefetchableLine(candidate) &&
            (!interruptOnly ||
                (_lineController.canInterruptFor(candidate) &&
                    (!matchCut ||
                        _lineController.sameAnimeCut(
                          _recoveryCut,
                          candidate,
                        )))) &&
            (checkedOnlyFrom == null ||
                (candidate.clientVerified &&
                    playbackLineCanStartImmediately(candidate) &&
                    !_lineController.differentPlaybackEdit(
                      _recoveryCut,
                      candidate,
                    ))) &&
            (tried == null ||
                (!candidate.clientVerified &&
                    LocalRouteRanker.canRace(candidate) &&
                    !LocalRouteRanker.instance.avoidForAutoplay(candidate) &&
                    !tried.contains(playbackMediaRequestKey(candidate)))))
          candidate,
    ],
  );

  Object get _reserveScope {
    final owner = ref.read(animeControllerProvider.notifier);
    return (owner.accountContextVersion, owner.playbackCacheScope);
  }

  bool get _canPrepareReserve => _canRefreshReserve(starting: false);

  bool _canRefreshReserve({required bool starting}) =>
      mounted &&
      !_leaving &&
      _appInForeground &&
      _currentSettings.autoSwitchLine &&
      !widget.request.offlineOnly &&
      !_usesWebPlayer &&
      _canRecoverAutomatically(_automaticRecoveryEpoch) &&
      (starting || (_hasFrame && !_loadingLine)) &&
      !_attempt.failed &&
      !_playbackFailed &&
      _line != null &&
      _line is! MediaLibraryPlaybackLine &&
      !_line!.isLive &&
      !_nativeVideo.resumeSeek.blocksStallRecovery;

  Future<void> _refreshReserve(
    PlaybackLine candidate, {
    bool starting = false,
  }) async {
    final serial = _openLineSerial;
    final scope = _reserveScope;
    final request = playbackRouteKey(candidate);
    final token = _reserveProbeToken = _newPlayerProbe();
    try {
      final checked = await _verifyForOpen(
        candidate,
        token,
        // The normal soft timeout is already ticking when we start this
        // check. Leave time for a second route before an unverified retry.
        timeout: starting
            ? NativeFirstFrameWatchdog.silentOpenGrace
            : PlaybackRecoveryController.backupVerificationTimeout,
      );
      if (checked == null ||
          token.isCancelled ||
          !_canRefreshReserve(starting: starting) ||
          serial != _openLineSerial ||
          scope != _reserveScope ||
          !_inventoryCurrent ||
          playbackRouteKey(candidate) != request ||
          !_lines.any(
            (line) => _lineController.acceptsReserveCheck(
              candidate,
              line,
              duration: starting ? Duration.zero : _duration,
            ),
          ) ||
          checked.episodeId != _episode.id) {
        return;
      }
      // Terminal checks omit the URL. Never hand the old server claim to
      // the decoder, nor retire a different request or a newer device check.
      if (checked.url == null) {
        if (candidate.clientVerified ||
            (starting && _hasFrame) ||
            checked.publicHttpOnly != candidate.publicHttpOnly ||
            !samePlaybackLineHeaders(checked.headers, candidate.headers) ||
            rejectedPlaybackProbeKey(checked) != playbackProbeKey(candidate)) {
          return;
        }
        _lineController.rejectReserve(candidate);
        setState(() {
          _lines = mergePlaybackLineSnapshot(
            currentLines: _lines,
            snapshotLines: [checked],
          );
        });
        return;
      }
      if (playbackRouteKey(checked) != request ||
          !checked.clientVerified ||
          !playbackLineCanStartImmediately(checked) ||
          LocalRouteRanker.instance.hasAdRisk(checked)) {
        return;
      }
      setState(() => _lines = upsertPlaybackLine(_lines, checked));
      _playbackTrace.record(
        'backup_rechecked',
        fields: _lineTraceFields(checked),
      );
    } catch (_) {
      // The running player and the normal failure path retain ownership.
    } finally {
      token.cancel();
      if (identical(_reserveProbeToken, token)) {
        _reserveProbeToken = null;
        // A new request may have arrived while the previous check was in
        // flight. Only the watchdog of a still silent open can use it.
        if (starting && _ownsOpen(serial)) {
          _nativeVideo.reserveReady();
        }
      }
    }
  }

  // Search for a lower-risk spare once per open when the only backups
  // carry promotions. Keep the current video running during discovery.
  bool get _needsSingleBackup {
    final backup = _nextPlayableLine();
    if (backup == null && !_lines.any(_isManualOnlyLine)) {
      return true;
    }
    return !_attempt.adBackupSearched &&
        (backup == null || LocalRouteRanker.instance.hasAdRisk(backup));
  }

  void _scheduleSingleBackupLookup({
    Duration delay = playbackBackupProbeDelay,
  }) {
    if (!mounted ||
        !_lineController.onlineCatalog ||
        !_wantsPlay ||
        _line == null ||
        !_needsSingleBackup ||
        _recoveryController.backupLookupTimer != null ||
        _backupLookupInProgress ||
        _scanning) {
      return;
    }
    _recoveryController.replaceBackupLookupTimer(
      Timer(delay, () {
        _recoveryController.cancelBackupLookup();
        if (!mounted) return;
        final canProbe = playbackShouldPrepareSingleBackup(
          appInForeground: _appInForeground,
          playing: _playing,
          buffering: _buffering,
          loading: _loadingLine,
          playbackFailed: _playbackFailed,
          hasAlternative: !_needsSingleBackup,
          position: _position,
          buffer: _buffer,
        );
        if (!canProbe) {
          if (_playing && _appInForeground && _needsSingleBackup) {
            _scheduleSingleBackupLookup(delay: const Duration(seconds: 4));
          }
          return;
        }
        unawaited(_prepareSingleBackupLine());
      }),
    );
  }

  Future<void> _prepareSingleBackupLine() async {
    final current = _line;
    if (!mounted ||
        current == null ||
        _backupLookupInProgress ||
        !_needsSingleBackup) {
      return;
    }
    _attempt.adBackupSearched = true;
    final inventory = await _lineRepository.prepareSingleBackup(
      subject: widget.request.subject,
      episode: _episode,
      currentLine: current,
      preserveLoadedLine: _preserveLoadedLineIfProbeDisagrees,
    );
    if (!mounted || inventory == null) return;
    setState(() {});
    final backup = _nextPlayableLine();
    if (backup != null) {
      _playbackTrace.record('backup_ready', fields: _lineTraceFields(backup));
      if (_loadingLine) _nativeVideo.reserveReady();
    }
  }

  void _cancelSingleBackupLookup() {
    _reserveProbeToken?.cancel();
    _reserveProbeToken = null;
    _recoveryController.cancelBackupLookup();
    _lineRepository.cancelSingleBackupLookup();
  }

  // An inventory may contain only aliases of the failed request. A completed
  // scan cannot promise a switch when there is no eligible target left.
  bool get _isRecoveryExhausted {
    final owner = _expandedRecoveryOwner;
    return _playbackFailed &&
        !_loadingLine &&
        _currentSettings.autoSwitchLine &&
        owner != null &&
        _canRecoverAutomatically(owner.epoch, open: owner.openSerial) &&
        (_lineController.hasFailed(_line) ||
            rejectedPlaybackProbeKey(_line) != null) &&
        _nextPlayableLine() == null;
  }

  void _finishExpandedScan() {
    if (_awaitingAnimeStartup) return;
    _cancelAdSwitch(notify: true);
    if (!_playbackFailed &&
        !_isPlayableLine(_line) &&
        _availableLines(_lines).any(_isManualOnlyLine)) {
      setState(() => _lineLookupMessage = _manualRouteHint);
      return;
    }
    if (_isRecoveryExhausted) {
      setState(() => _playerMessage = _noBackupMessage);
    } else if (_availableLines(_lines).isNotEmpty ||
        (!_playbackFailed && _isPlayableLine(_line))) {
      return;
    }
    _recordFinalPlaybackFailure(reason: 'source_scan_exhausted');
  }

  String get _manualRouteHint => _lines.any(_lineController.hasEditionConflict)
      ? '已跳过可能与当前作品不符的线路。可在线路列表手动选择，或重新搜索。'
      : '已跳过可能含广告的线路。可打开线路列表手动选择，或重新搜索。';

  bool get _allowBurnedInFallback =>
      LocalRouteRanker.allowsBurnedInFallbackFor(widget.request.subject);

  bool _isManualOnlyLine(PlaybackLine line) => _lineController.manualOnly(line);

  String get _noBackupMessage {
    if (_availableLines(_lines).any(_isManualOnlyLine)) {
      return _manualRouteHint;
    }
    return _lineController.failedCount > 0
        ? '当前没有其他可用线路，请重试或重新搜索线路。'
        : _emptyLineMessage(_lines, subject: widget.request.subject);
  }

  void _startExpandedLineLookup({
    bool autoplay = false,
    PlaybackRuleCoverage? continueFrom,
  }) {
    final recoveryEpoch = _automaticRecoveryEpoch;
    if (!mounted || !_lineController.onlineCatalog || !_inventoryCurrent) {
      return;
    }
    // Opening the drawer during a cold start joins that initial Play.
    // A later quick miss cannot change the callback on an existing scan.
    if (continueFrom == null && _awaitingAnimeStartup) autoplay = true;
    if (continueFrom != null) {
      if (_scanning ||
          continueFrom.remaining == 0 ||
          !identical(continueFrom, _lineRepository.ruleCoverage)) {
        return;
      }
      // Browsing more sources grants no permission to open or switch media.
      // A subsequent playback failure may still adopt the scan normally.
      _expandedRecoveryOwner = null;
    } else if (_lineScanComplete) {
      return;
    } else if (autoplay || !_scanning) {
      _expandedRecoveryOwner = (
        epoch: recoveryEpoch,
        openSerial: _openLineSerial,
      );
    }
    if (_scanning) return;
    _cancelSingleBackupLookup();
    // Only a check launched by this scan's own deadline may yield. A
    // manual choice, a new open or an unrelated scan cannot inherit it.
    int? deferredSerial;
    final started = _lineRepository.startExpandedLookup(
      subject: widget.request.subject,
      episode: _episode,
      hasActivePlayableLine: _isPlayableLine(_line),
      continueWith: continueFrom == null
          ? null
          : (subject, episode, token) => ref
                .read(animeControllerProvider.notifier)
                .playbackDiscovery
                .lineUpdatesForEpisode(
                  subject,
                  episode,
                  cancellationToken: token,
                  continueFrom: continueFrom,
                ),
      preserveLoadedLine: _preserveLoadedLineIfProbeDisagrees,
      onUpdate: (repositoryUpdate) {
        if (!mounted || !_inventoryCurrent) return;
        final update = repositoryUpdate.source;
        final merged = repositoryUpdate.inventory.lines;
        final available = repositoryUpdate.inventory.playableLines;
        final previous = _line;
        final recoveryPosition = _currentRecoveryPosition;
        PlaybackLine? selected = _line;
        if (selected != null) {
          final refreshed = merged
              .where((l) => samePlaybackRoute(l, previous))
              .firstOrNull;
          if (refreshed != null && (refreshed.available || _playbackFailed)) {
            selected = refreshed;
          }
        }
        final currentFailed =
            _playbackFailed || _lineController.hasFailed(selected);
        final verified =
            deferredSerial == _openLineSerial &&
                _attempt.openProbe?.isCancelled == false &&
                _attempt.automatic &&
                !currentFailed &&
                !_hasFrame &&
                _lineResumePosition == Duration.zero &&
                _currentSettings.autoSwitchLine &&
                _canRecoverAutomatically(recoveryEpoch) &&
                previous != null
            ? _lineController.verifiedStartupAlternative(previous, merged)
            : null;
        final initial = !currentFailed && !_isPlayableLine(selected)
            ? _lineController.expandedStartup(
                available,
                episodeId: _episode.id,
                compareLengths:
                    autoplay &&
                    _currentSettings.autoSwitchLine &&
                    recoveryPosition == Duration.zero &&
                    !_hasFrame,
              )
            : null;
        final target =
            verified ??
            (currentFailed
                ? _nextPlayableLine(refreshed: selected, expanded: available)
                : !_isPlayableLine(selected)
                ? initial?.line
                : selected);
        final owner = _expandedRecoveryOwner;
        final eligible =
            owner != null &&
            _canRecoverAutomatically(owner.epoch, open: owner.openSerial) &&
            !_loadingLine &&
            target != null &&
            // Preempt a pending quick lookup only for a locally checked,
            // ready anime mirror. Keep other rows for the normal fallback.
            (!_awaitingAnimeStartup ||
                target.animePlaybackMirror &&
                    target.clientVerified &&
                    playbackLineCanStartImmediately(target) &&
                    LocalRouteRanker.instance.isAnimationPrimary(target)) &&
            // Discovery can echo the failed current route before a backup is
            // verified. Only the retry controller may reopen that same route.
            (!currentFailed || !samePlaybackRoute(target, selected)) &&
            !_lineController.hasFailed(target) &&
            // Autoplay starts the first route. After a failure, only the
            // auto-switch setting can authorize a different route, even if
            // verification failed before a URL was loaded.
            (currentFailed
                ? _currentSettings.autoSwitchLine
                : autoplay && (!_isPlayableLine(_line) || _loadedUrl == null));
        final shouldOpen =
            _manualCheck == null &&
            (verified != null ||
                eligible &&
                    (currentFailed ||
                        update.isComplete ||
                        !_lineController.deferRiskyStartup(
                          target,
                          () => deferredSerial = _openDeferredStartup(
                            owner.epoch,
                            owner.openSerial,
                          ),
                          hold: initial?.hold ?? false,
                        )));
        final nextLine = shouldOpen ? target : selected;
        final nextLookupMessage =
            available.isNotEmpty &&
                !_isPlayableLine(nextLine) &&
                available.every(_isManualOnlyLine)
            ? update.isComplete
                  ? _manualRouteHint
                  : '已跳过可能含广告的线路，正在查找其他线路…'
            : available.isEmpty
            ? update.isComplete
                  ? _emptyLineMessage(merged, subject: widget.request.subject)
                  : _progressiveLookupMessage(update)
            : null;
        final mustRefreshImmediately =
            shouldOpen ||
            update.isComplete ||
            (_line != nextLine && !samePlaybackRoute(_line, nextLine)) ||
            _expandedLineUiThrottle == null;
        _line = nextLine;
        _lineLookupMessage = nextLookupMessage;
        if (mustRefreshImmediately) {
          _expandedLineUiPending = false;
          _expandedLineUiThrottle?.cancel();
          if (update.isComplete) {
            _expandedLineUiThrottle = null;
          } else {
            _expandedLineUiThrottle = Timer(
              const Duration(milliseconds: 180),
              () {
                _expandedLineUiThrottle = null;
                if (mounted && _expandedLineUiPending) {
                  _expandedLineUiPending = false;
                  setState(() {});
                }
              },
            );
          }
          setState(() {});
        } else {
          _expandedLineUiPending = true;
        }
        if (!currentFailed && _pendingAdSwitch != null && _tryAdSwitch()) {
          return;
        }
        if (shouldOpen && target != null) {
          if (currentFailed) {
            _beginPlaybackRecovery(
              target,
              strategy: 'auto_switch',
              previous: previous,
              position: recoveryPosition,
            );
          }
          unawaited(
            _openLine(
              target,
              resumePosition: recoveryPosition,
              automatic: true,
            ),
          );
        } else {
          if (update.isComplete && continueFrom == null) _finishExpandedScan();
          if (_loadingLine) _nativeVideo.reserveReady();
        }
      },
      onError: (error, stackTrace) {
        _lineController.finishRiskyStartup();
        _expandedLineUiThrottle?.cancel();
        _expandedLineUiThrottle = null;
        _expandedLineUiPending = false;
        if (!mounted) return;
        setState(() {
          _lineLookupMessage = '查找线路失败：${_friendlyPlaybackError(error)}';
          if (_isRecoveryExhausted) {
            _playerMessage = '备用线路查找失败，请重试或重新搜索线路。';
          }
        });
        if ((continueFrom == null || _expandedRecoveryOwner != null) &&
            (_playbackFailed || !_isPlayableLine(_line))) {
          _recordFinalPlaybackFailure(reason: 'source_scan_failed');
        }
      },
      onDone: () {
        _lineController.finishRiskyStartup();
        _expandedLineUiThrottle?.cancel();
        _expandedLineUiThrottle = null;
        _expandedLineUiPending = false;
        if (!mounted) return;
        setState(() {});
        if (continueFrom == null || _expandedRecoveryOwner != null) {
          _finishExpandedScan();
        }
      },
    );
    if (started) setState(() {});
  }

  int? _openDeferredStartup(int epoch, int serial) {
    if (!_canRecoverAutomatically(epoch, open: serial) ||
        _playbackFailed ||
        _loadingLine ||
        _isPlayableLine(_line) && _loadedUrl != null) {
      return null;
    }
    final best = _lineController.preferredPlayableLine(_availableLines(_lines));
    if (best == null || best.episodeId != _episode.id) return null;
    setState(() => _line = best);
    unawaited(
      _openLine(
        best,
        resumePosition: _currentRecoveryPosition,
        automatic: true,
      ),
    );
    return _openLineSerial;
  }

  List<PlaybackLine> _preserveLoadedLineIfProbeDisagrees(
    List<PlaybackLine> lines,
  ) {
    if (_retiredOpen) return lines;
    final published = _lineController.preserveLoadedLineIfProbeDisagrees(
      lines: lines,
      currentLine: _line,
      loadedUrl: _loadedUrl,
      playbackFailed: _playbackFailed,
    );
    // Quick lookup may return just the primary (or nothing). A missing entry
    // in that shortlist must not erase the prepared backup during startup.
    final fallback = _warmupTransitionFallback;
    if (fallback == null ||
        !samePlaybackRoute(_line, _warmupTransitionPrimary) ||
        _lineController.hasFailed(fallback) ||
        _playbackFailed ||
        fallback.episodeId != _episode.id ||
        !playbackLineCanStartImmediately(fallback) ||
        !_lines.any((line) => samePlaybackRoute(line, fallback)) ||
        published.any((line) => playbackRepeatsMediaRequest(line, fallback))) {
      return published;
    }
    return [...published, fallback];
  }

  // Both a late manifest verification and the decoder can refine a
  // catalogue candidate after selection. Neither should count as a
  // failed request or remove a playable alternate edition from the list.
  Future<void> _skipManualRoute(
    PlaybackLine line,
    int serial,
    int recoveryEpoch,
    Duration requestedResumePosition,
  ) async {
    final stopNative = !_usesWebPlayer;
    // Keep this open busy until stop completes. An older stop must not
    // clear the next video, or resume after a tap, pause or episode change.
    setState(() {
      _line = null;
      _opened = null;
      _playing = _buffering = false;
      _playerMessage = null;
      _lineLookupMessage = _manualRouteHint;
    });
    if (stopNative) await _stopNativePlaybackSafely();
    if (!_canRecoverAutomatically(recoveryEpoch, open: serial)) {
      return;
    }
    setState(() => _loadingLine = false);
    if (!_currentSettings.autoSwitchLine) {
      _recordFinalPlaybackFailure(reason: 'auto_switch_disabled');
      return;
    }
    final replacement = _lineController.nextPlayableLine(
      currentLine: line,
      currentDuration: _duration,
      lines: _availableLines(_lines),
    );
    if (replacement != null) {
      await _openLine(
        replacement,
        resumePosition: requestedResumePosition,
        automatic: true,
      );
    } else {
      _startExpandedLineLookup(autoplay: true);
    }
  }

  Future<void> _openLine(
    PlaybackLine requestedLine, {
    bool temporaryChoice = false,
    Duration? resumePosition,
    bool automatic = false,
    bool deferWarmupFallback = false,
    bool softwareRetry = false,
  }) async {
    final recoveryEpoch = _automaticRecoveryEpoch;
    if (!_canControlPlayer ||
        !_inventoryCurrent ||
        (automatic && !_canRecoverAutomatically(recoveryEpoch))) {
      return;
    }
    final switchStop = _stoppingEpisode;
    if (switchStop != null && automatic) return;
    var line = requestedLine;
    if (_retiredInventory && samePlaybackRoute(line, _openedLine)) {
      final fresh = _currentRow(line);
      if (fresh == null) {
        if (!_playbackFailed) {
          _startExpandedLineLookup();
          return;
        }
        _pendingInitialResumePosition = _currentRecoveryPosition;
        _line = null;
        return _resolveLinesForCurrentEpisode();
      }
      line = fresh;
    }
    _retiredInventory = false;
    _lineController.cancelRiskyStartup();
    final useOpening =
        automatic && identical(requestedLine, _warmupTransitionPrimary);
    _resetNextEpisodePrefetch(keepOpening: useOpening);
    _recoveryController.cancelCurrentLineRetry();
    final canOpen =
        _isPlayableLine(line) ||
        (!automatic && line.requiresClientProbe && line.hasRouteUrl);
    final external = _isExternalLine(line);
    if (external && !_isExternalLine(_openedLine)) {
      if (_creditsCurrentEpisode) {
        unawaited(_persistPlaybackProgress(force: true));
        _catalogPositionBeforeExternal = _currentRecoveryPosition;
      } else {
        _catalogPositionBeforeExternal ??=
            _pendingInitialResumePosition ?? Duration.zero;
      }
    }
    final requestedResumePosition = playbackRecoveryPosition(
      external
          ? (samePlaybackRoute(line, _openedLine) ? resumePosition : null) ??
                Duration.zero
          : _catalogPositionBeforeExternal ??
                resumePosition ??
                _pendingInitialResumePosition ??
                Duration.zero,
    );
    final serial = _sessionController.beginOpen(
      line.id,
      position: canOpen ? requestedResumePosition : Duration.zero,
    );
    _manualSwitch.opened(
      line: line,
      intent: recoveryEpoch,
      serial: serial,
      position: requestedResumePosition,
    );
    if (!automatic || _pendingRecovery == null) _expeditedRecovery = false;
    final attempt = canOpen
        ? _OpenAttempt(
            automatic: automatic,
            pending: true,
            tracksAnime: _animeProbes != null,
            deferFallback: deferWarmupFallback,
          )
        : _OpenAttempt();
    // A same-request retry retains the user's selection. It must not
    // turn into an automatic switch to another route when that is disabled.
    attempt.manualRequest =
        !automatic ||
        (_attempt.manualRequest && samePlaybackRoute(_openedLine, line));
    attempt.temporaryChoice =
        temporaryChoice ||
        ((softwareRetry || automatic && samePlaybackRoute(_openedLine, line)) &&
            _attempt.temporaryChoice);
    _replaceAttempt(attempt);
    // A manual route (including an external file) may replace the queued
    // episode lookup. Claim the generation now but wait for the same stop.
    if (switchStop != null) {
      final inventory = _inventoryScope;
      final account = _accountContextVersion;
      unawaited(_lineRepository.cancelLookup());
      if (!_finishEpisodeStop(serial, await switchStop) ||
          !_inventoryCurrent ||
          inventory != _inventoryScope ||
          account !=
              ref
                  .read(animeControllerProvider.notifier)
                  .accountContextVersion) {
        return;
      }
    }

    bool ownsRequest() =>
        _ownsOpen(serial) &&
        (!automatic || _canRecoverAutomatically(recoveryEpoch));

    if (!canOpen) {
      await _stopNativePlaybackSafely();
      if (!ownsRequest()) return;
      _sessionController.dispatch(
        PlaybackSessionEvent.lineFailed(line.id, hasAlternative: false),
        generation: serial,
      );
      setState(() {
        _opened = null;
        _loadingLine = false;
        _playbackFailed = true;
        // line.message is resolver-internal text (HLS 子清单、DASH 媒体分片、
        // CDN 状态码...). Sanitize it before it reaches the error banner.
        _playerMessage = playbackLineFailureLabel(line);
      });
      return;
    }
    _resetLinePlaybackState(requestedResumePosition);
    _openedScope = _currentSettings.rememberLine
        ? ref.read(animeControllerProvider.notifier).playbackCacheScope
        : null;
    _playbackTrace.recordBufferingChanged(
      buffering: false,
      fields: const <String, Object?>{'outcome': 'line_changed'},
    );
    _playbackTrace.record(
      'line_open_requested',
      fields: _lineTraceFields(line),
    );
    _revealPlayerControls();
    _anime4kController.resetVideo();
    final keepTimeline =
        external == _isExternalLine(_openedLine) &&
        requestedResumePosition > Duration.zero &&
        _duration > Duration.zero;
    setState(() {
      _line = line;
      _loadingLine = true;
      _playbackFailed = false;
      _playerMessage = keepTimeline
          ? '正在切换至 ${playbackLineProviderLabel(line)} · 将从 ${_formatSwitchPosition(requestedResumePosition)} 续播…'
          : '正在确认这条线路可以正常播放…';
      _position = keepTimeline ? requestedResumePosition : Duration.zero;
      if (!keepTimeline) _duration = Duration.zero;
      _buffer = Duration.zero;
    });
    _bindSupplementalSubtitles();
    final submitted = line;
    PlaybackLine? beforeCheck;
    if (!playbackLineCanStartImmediately(line) ||
        _lineController.needsReserveCheck(line)) {
      beforeCheck = _currentRow(submitted);
      // Inventory completion/replacement must not cancel an active media-open
      // check. Cancelled probes return the original candidate, not proof that
      // this device can fetch it; never hand that result to the decoder.
      final token = attempt.openProbe = _newPlayerProbe();
      final notifier = ref.read(animeControllerProvider.notifier);
      final accountVersion = notifier.accountContextVersion;
      bool acceptsProbe() =>
          ownsRequest() &&
          !token.isCancelled &&
          _inventoryCurrent &&
          notifier.accountContextVersion == accountVersion;
      try {
        final result = await _verifyForOpen(line, token);
        if (result == null || !acceptsProbe()) return;
        line = result;
      } catch (error) {
        // The native startup deadline is not armed until verification ends.
        // A hung resolver must not strand the page or start an unchecked URL.
        if (!acceptsProbe()) return;
        token.cancel();
        _playbackTrace.record(
          'line_probe_failed',
          fields: {
            'reason_code': error is TimeoutException
                ? 'probe_timeout'
                : 'probe_error',
          },
        );
        _handleRuntimeLineFailure(
          line,
          message: '线路验证失败，请重试或切换线路。',
          definitive: true,
        );
        return;
      } finally {
        attempt.openProbe = null;
      }
    }
    if (!ownsRequest()) return;
    // Inventory can confirm this request while its open check is pending.
    // Do not replace newer device evidence with a late failure.
    if (!line.available) {
      final current = _currentRow(submitted);
      if (current != null &&
          !identical(current, beforeCheck) &&
          current.clientVerified &&
          playbackLineCanStartImmediately(current)) {
        line = current;
      }
    }
    final removed = rememberPlaybackRejection(submitted, line);
    _lines = upsertPlaybackLine(
      removed
          ? _lines.where((row) => !samePlaybackRoute(row, submitted))
          : _lines,
      line,
    );
    // A sibling can have identified this exact request during the await.
    // The published row preserves the request and the probe's own rights.
    line = _currentRow(line) ?? line;
    // A client probe can reveal a captioned CDN behind a gateway. Do not
    // label a working stream as failed or erase it from the manual list.
    if (automatic && !attempt.manualRequest && _isManualOnlyLine(line)) {
      await _skipManualRoute(
        line,
        serial,
        recoveryEpoch,
        requestedResumePosition,
      );
      return;
    }
    if (!_isPlayableLine(line)) {
      // Charge the actual request, never a URL-less rejection placeholder.
      _lineController.markFailure(removed ? submitted : line, definitive: true);
      _sessionController.dispatch(
        PlaybackSessionEvent.lineFailed(
          line.id,
          reason: 'verification_rejected',
          hasAlternative: _nextPlayableLine() != null,
        ),
        generation: serial,
      );
      _playbackTrace.record('line_rejected', fields: _lineTraceFields(line));
      if (!_usesWebPlayer) unawaited(_stopNativePlaybackSafely());
      setState(() {
        _line = line;
        _opened = null;
        _loadingLine = false;
        _playing = false;
        _buffering = false;
        _playbackFailed = true;
        _playerMessage = _currentSettings.autoSwitchLine
            ? '这条线路不可用，正在自动寻找其他可播线路…'
            : '这条线路不可用，请重试或切换线路。';
      });
      if (_currentSettings.autoSwitchLine) {
        _startExpandedLineLookup(autoplay: true);
        unawaited(_tryAutoSwitchLine(resumePosition: requestedResumePosition));
      }
      return;
    }
    final url = line.url!.trim();
    final web = supportsWebStreamPlayer && shouldUseWebStreamPlayer(url);

    bool ownsMedia() => _ownsOpen(serial) && identical(_openedLine, line);

    void timeout(bool hard, bool hasAlternative) {
      attempt.timedOut = true;
      _sessionController.dispatch(
        hard
            ? PlaybackSessionEvent.hardTimeout(hasAlternative: hasAlternative)
            : PlaybackSessionEvent.softTimeout(hasAlternative: hasAlternative),
        generation: serial,
      );
    }

    void dispatched() {
      _note(PlaybackStep.open);
      _beginAnimeSample(line);
      attempt.pending = false;
      if (!web) {
        attempt.nativeErrorGuard = Timer(const Duration(milliseconds: 750), () {
          attempt.nativeErrorGuard = null;
        });
      }
      _playbackTrace.record(
        'player_open_dispatched',
        fields: {..._lineTraceFields(line), 'player': web ? 'web' : 'native'},
      );
    }

    _pendingInitialResumePosition = null;
    setState(() {
      _line = line;
      _opened = (
        line: line,
        account: _accountContextVersion,
        conflict: _lineController.differentWork(line),
      );
      if (web) {
        _position = requestedResumePosition;
        _loadingLine = true;
        _playbackFailed = false;
        // Browser events remain authoritative if autoplay is blocked.
        _playing = _wantsPlay;
      }
      _playerMessage = null;
    });
    if (web) {
      if (!ownsMedia()) return;
      dispatched();
      unawaited(_stopNativePlaybackSafely());
      _webVideo.startStartupWatchdog(
        isCurrent: ownsMedia,
        waitingForReady: () => _loadingLine,
        autoSwitchEnabled: () => _currentSettings.autoSwitchLine,
        hasAlternative: () => _nextPlayableLine() != null,
        onTimeout: (event) {
          final soft = event.phase == WebStartupTimeoutPhase.soft;
          timeout(!soft, event.hasAlternative);
          _handleRuntimeLineFailure(line, message: '这条线路长时间没有出画面，请重试或手动切换线路。');
        },
      );
      return;
    }
    try {
      if (supportsWebStreamPlayer) _webPlayerController.pause();
      final mayPrepareEarly =
          automatic &&
          (line.serverVerified || line.publicHttpOnly && line.clientVerified) &&
          _isPrefetchableLine(line) &&
          LocalRouteRanker.canRace(line) &&
          requestedResumePosition == Duration.zero &&
          _currentSettings.autoSwitchLine &&
          !widget.request.offlineOnly;
      final startupScope = _reserveScope;
      bool canRecoverStartup() =>
          _canRecoverAutomatically(recoveryEpoch, open: serial) &&
          startupScope == _reserveScope;
      var searchedForSpare = false;
      Future<void>? checkSpare({bool indexOnly = false}) {
        // Keep one check in flight. Repeated snapshots and aliases do
        // not spend the second attempt, even after a failed probe.
        if (!mayPrepareEarly ||
            !canRecoverStartup() ||
            !_loadingLine ||
            !_nativeVideo.awaitingFirstFrame ||
            _nativeVideo.hasDecodedFrame ||
            (!indexOnly &&
                _nativeVideo.receivingMedia &&
                !(attempt.tracksAnime &&
                    line.animePlaybackMirror &&
                    line.format.toLowerCase() == 'mp4' &&
                    _player.state.buffering &&
                    _player.state.buffer < const Duration(seconds: 2))) ||
            (indexOnly &&
                (_checkedSpares.isNotEmpty ||
                    _lineScanInProgress ||
                    _backupLookupInProgress ||
                    !_lineController.onlineCatalog)) ||
            _reserveProbeToken != null ||
            !_canRefreshReserve(starting: true)) {
          return null;
        }
        if (_checkedSpares.length >= 2 ||
            _lineController.canInterruptFor(_nextPlayableLine())) {
          return null;
        }
        final spare = _reserveCandidate(tried: _checkedSpares);
        if (spare != null &&
            _checkedSpares.add(playbackMediaRequestKey(spare))) {
          return _refreshReserve(spare, starting: true);
        }
        return null;
      }

      _nativeVideo.startFirstFrameWatchdog(
        onSlowIndex: () => checkSpare(indexOnly: true),
        prepareSilentOpen: mayPrepareEarly,
        watchSilentRecovery:
            automatic &&
            !softwareRetry &&
            !_expeditedRecovery &&
            !attempt.manualRequest &&
            !_manualSwitch.pending &&
            _pendingRecovery?.strategy == 'auto_switch' &&
            samePlaybackRoute(_pendingRecovery?.target, line) &&
            requestedResumePosition > Duration.zero &&
            line.clientVerified &&
            attempt.tracksAnime &&
            line.animePlaybackMirror &&
            (line.format.toLowerCase() == 'mp4' ||
                line.format.toLowerCase() == 'hls' &&
                    line.startupProfile !=
                        PlaybackStartupProfile.hlsLargeOpening),
        watchSlowStart:
            mayPrepareEarly &&
            attempt.tracksAnime &&
            line.animePlaybackMirror &&
            line.format.toLowerCase() == 'mp4',
        canSwitchSlow: () =>
            canRecoverStartup() &&
            _appInForeground &&
            !_retiredOpen &&
            _inventoryCurrent &&
            _currentSettings.autoSwitchLine &&
            _observingAnimeMirror &&
            _manualCheck == null &&
            !_recoveryController.seekInProgress &&
            !_recoveryController.hasTimelineReset &&
            _matchedReserveReady,
        resumePosition: requestedResumePosition,
        isCurrent: ownsMedia,
        readSnapshot: () {
          final next = _currentSettings.autoSwitchLine
              ? _nextPlayableLine()
              : null;
          return _nativeMediaEvents.readStartupSnapshot(
            currentOpenSerial: serial,
            playerState: _player.state,
            hasAlternative: next != null,
            hasVerifiedAlternative:
                _appInForeground &&
                canRecoverStartup() &&
                _lineController.canInterruptFor(next),
            decodedFrame: _nativeVideo.hasDecodedFrame,
            receivingMedia: _nativeVideo.receivingMedia,
          );
        },
        onFirstFrame: (snapshot) =>
            _confirmNativeFirstFrame(snapshot: snapshot),
        onNeedsBackup: () async {
          if (!canRecoverStartup() ||
              !_appInForeground ||
              !_currentSettings.autoSwitchLine ||
              !_lineController.onlineCatalog ||
              _reserveProbeToken != null ||
              _backupLookupInProgress) {
            return;
          }
          if (!searchedForSpare && !_scanning && _needsSingleBackup) {
            searchedForSpare = true;
            await _prepareSingleBackupLine();
          }
          await checkSpare();
        },
        onTimeout: (event) {
          final hardTimedOut = event.phase == NativeStartupTimeoutPhase.hard;
          if (event.silentRecovery) _expeditedRecovery = true;
          if (event.slowPackets || event.silentRecovery) {
            attempt.interruptOnly = true;
            attempt.requireMatchingCut = true;
          }
          _playbackTrace.record(
            'native_startup_timeout',
            fields: {
              'phase': event.phase.name,
              if (event.slowPackets) 'slow_packets': true,
              if (event.silentRecovery) 'silent_recovery': true,
              'has_alternative': event.hasAlternative,
              'has_video_size': (_player.state.videoParams.w ?? 0) > 0,
              'has_duration': _player.state.duration > Duration.zero,
              'has_position': _player.state.position > Duration.zero,
              'buffering': _player.state.buffering,
            },
          );
          timeout(hardTimedOut, event.hasAlternative);
          unawaited(
            _handleNativeStartupFailure(
              line,
              serial,
              recoveryEpoch,
              hardTimedOut: hardTimedOut,
            ),
          );
        },
      );
      final privateRequest = line is MediaLibraryPlaybackLine
          ? ref.read(mediaLibraryAdapterProvider)!.playbackRequestFor(line)
          : null;
      final opened = await _nativeVideo.openRequest(
        NativePlaybackRequest(
          url: url,
          headers: privateRequest?.headers ?? line.headers,
          format: line.format,
          publicHttpOnly: line.publicHttpOnly,
          adaptiveVod: line.adaptive && !line.isLive,
          verifiedLiveAction: line.managedLiveAction && line.clientVerified,
          isLive: line.isLive,
          serverVerified:
              !line.isLive &&
              (line.serverVerified ||
                  line.clientVerified && line.sourceInventoryId.isNotEmpty),
          privateLibraryOrigin: privateRequest?.origin,
          openingOwner: useOpening && identical(line, requestedLine)
              ? line
              : null,
          verifiedVod:
              privateRequest == null &&
                  !kIsWeb &&
                  (defaultTargetPlatform == TargetPlatform.windows ||
                      defaultTargetPlatform == TargetPlatform.android)
              ? ref.read(rulePlaybackResolverProvider).vodForNativeOpen(line)
              : null,
          resumePosition: requestedResumePosition,
        ),
        serial: serial,
        softwareRetry: softwareRetry,
        isCurrent: () =>
            ownsMedia() &&
            !attempt.failed &&
            (!attempt.pending || _inventoryCurrent),
        canPlay: () => _canRecoverAutomatically(recoveryEpoch),
        onDispatched: dispatched,
      );
      if (!opened || !ownsMedia() || attempt.failed) return;
      final openedState = _player.state;
      _anime4kController.refresh();
      setState(() {
        _playing = _wantsPlay && openedState.playing;
        if (openedState.duration > Duration.zero || !keepTimeline) {
          _duration = openedState.duration;
        }
        _buffer = openedState.buffer;
        _buffering = openedState.buffering;
        _loadingLine = _wantsPlay && !_nativeVideo.hasDecodedFrame;
        _playbackFailed = false;
        _playerMessage = null;
      });
      _syncSkipDuration();
    } catch (error) {
      if (_retireIfQuarantined() || !ownsMedia()) return;
      _nativeMediaEvents.invalidate();
      _playbackTrace.record(
        'line_open_failed',
        fields: <String, Object?>{
          ..._lineTraceFields(line),
          'error_type': error.runtimeType.toString(),
        },
      );
      _nativeVideo.cancelFirstFrameWatchdog();
      _handleRuntimeLineFailure(
        line,
        message: '当前线路无法播放：${_friendlyPlaybackError(error)}',
        definitive: softwareRetry,
      );
    }
  }

  Future<void> _handleNativeStartupFailure(
    PlaybackLine line,
    int serial,
    int recoveryEpoch, {
    required bool hardTimedOut,
  }) async {
    if (!_ownsOpen(serial)) return;
    final backup = _currentSettings.autoSwitchLine ? _nextPlayableLine() : null;
    final readyBackup =
        backup != null &&
        backup.clientVerified &&
        playbackLineCanStartImmediately(backup);
    if (!readyBackup &&
        _canRecoverAutomatically(recoveryEpoch) &&
        await _nativeVideo.trySoftwareDecoding(serial: serial) &&
        !_retiredOpen) {
      if (!_canRecoverAutomatically(recoveryEpoch, open: serial)) {
        return;
      }
      _playbackTrace.record(
        'decoder_fallback',
        fields: {'reason_code': 'no_decoded_video', 'decoder': 'software'},
      );
      await _openLine(
        line,
        automatic: true,
        softwareRetry: true,
        resumePosition: _currentRecoveryPosition,
      );
      return;
    }
    if (!_ownsOpen(serial)) return;
    if (_canRecoverAutomatically(recoveryEpoch)) {
      _recordRouteInterruption(line);
    }
    _handleRuntimeLineFailure(
      line,
      message: hardTimedOut ? '未能解码出画面，正在检查其他线路。' : '暂时没有出画面。',
      // The startup watchdog already spent this route's budget. Retrying the
      // same URL doubles the wait and defeats its soft-timeout backup choice.
      definitive: true,
    );
  }

  void _handleVideoOutputFailure(int serial) {
    if (!_ownsOpen(serial) || _attempt.outputFailed) return;
    // Every route on this player shares the lost output. Stop the old audio
    // before fencing commands, even between media generations.
    _attempt.failed = true;
    _attempt.outputFailed = true;
    _endAnimeSample(cancel: true);
    final stop = _stoppingEpisode ?? _stopNativePlaybackSafely();
    _retireEngine();
    unawaited(_finishFailedOutput(stop));
  }

  Future<void> _finishFailedOutput(Future<bool> stop) async {
    if (await stop || _nativeVideo.isDisposed) return;
    try {
      if (_player.platform case NativePlayer(isQuarantined: true)) return;
      await _player.pause();
    } catch (_) {
      // Stop and pause can both be rejected. Still release the broken engine.
    } finally {
      await _releaseNativeOnce();
    }
  }

  void _handleMediaTransportFailure(MediaTransportFailure failure) {
    if (!_acceptsMedia) return;
    // A disconnected network, an access restriction or an expired ticket is
    // not evidence of a bad version. Preserve ordinary retry/recovery behavior.
    if (_attempt.tracksAnime &&
        (failure.denied ||
            failure.kind == MediaTransportFailureKind.connection ||
            failure.kind == MediaTransportFailureKind.unknown ||
            failure.status == 410)) {
      _attempt.unattributedTransport = true;
    }
    _playbackTrace.record('media_request_failed', fields: failure.safeFields);
    final line = _line;
    if (_hasFrame) {
      final first = !_attempt.readError;
      _attempt.readError = true;
      final eligible = _canPrepareReserve;
      _recoveryController.noteReadFailure(
        unavailable: failure.mediaUnavailable,
        blocked: failure.segmentBlocked,
        trackStarvation: eligible,
      );
      if (first && eligible && !_scanning && _needsSingleBackup) {
        unawaited(_prepareSingleBackupLine());
      }
    }
    if (line == null ||
        !_loadingLine ||
        _nativeVideo.hasDecodedFrame ||
        !_canRecoverAutomatically(_automaticRecoveryEpoch) ||
        _attempt.failed ||
        failure.kind == MediaTransportFailureKind.unknown) {
      return;
    }
    _attempt.transportFailures++;
    // A failed request is not a failed movie: HLS can recover a single segment.
    // Look for a backup immediately, but only abandon startup after repeated
    // transport failures or an origin-wide block imposed by the VOD worker.
    if (_currentSettings.autoSwitchLine) {
      _startExpandedLineLookup(autoplay: true);
    }
    if (_attempt.transportFailures < 2 &&
        !failure.segmentBlocked &&
        !failure.openingMissing) {
      return;
    }
    _handleRuntimeLineFailure(
      line,
      message: failure.openingMissing
          ? '片头加载失败，已停止当前线路以免跳过内容。'
          : '当前线路连接失败，正在检查其他线路。',
      definitive: true,
    );
  }

  void _handleRuntimeLineFailure(
    PlaybackLine line, {
    required String message,
    bool definitive = false,
    AnimePlaybackFailure? evidence,
  }) {
    if (!mounted || _leaving || _ended || _attempt.failed) {
      return;
    }
    _attempt.failed = true;
    _cancelAdSwitch();
    _recoveryController.cancelNativeErrorObservation();
    final recoveryEpoch = _automaticRecoveryEpoch;
    final failedOpenSerial = _openLineSerial;
    final localDownload =
        widget.request.offlineOnly && line.providerId == 'offline';
    final recoverAutomatically =
        !localDownload &&
        !_isExternalLine(line) &&
        _canRecoverAutomatically(recoveryEpoch);
    _finishAnimeFailure(
      line,
      recoverAutomatically,
      definitive,
      confirmed: evidence,
    );
    // A single bad segment is recoverable. Demote the route only if that
    // open actually fails before showing a picture, never while paused.
    if (recoverAutomatically &&
        _attempt.tracksAnime &&
        _canPenalizeAnimeRoute &&
        samePlaybackRoute(line, _openedLine) &&
        (_attempt.transportFailures > 0 ||
            _attempt.readError ||
            evidence == AnimePlaybackFailure.transport)) {
      _lineController.noteAnimeHostFailure(line);
    }
    if (recoverAutomatically && !_hasFrame && _attempt.transportFailures > 0) {
      _recordRouteInterruption(line);
    }
    _cancelStartupWatchdogs();
    final resumePosition = _currentRecoveryPosition;
    if (!_usesWebPlayer) {
      // A paused, decoded picture still belongs to the viewer. Retire its
      // callbacks and pending seeks, but keep the frame and clock until a
      // manual reopen. stop() clears both in mpv even if playback is paused.
      _nativeMediaEvents.invalidate();
      _nativeVideo.resumeSeek.cancel();
      if (!_holdingPausedFrame) unawaited(_stopNativePlaybackSafely());
    }
    final nextAlternative = _nextPlayableLine();
    final hasAlternative = nextAlternative != null;
    final hasWarmupFallback = warmupFallbackReadyForImmediateRecovery(
      nextAlternative,
      expected: _warmupTransitionFallback,
      now: DateTime.now(),
      minValidity: const Duration(seconds: 5),
    );
    final warmupPrimaryFailed =
        samePlaybackRoute(line, _warmupTransitionPrimary) && hasWarmupFallback;
    if (warmupPrimaryFailed) {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionPrimaryFailed,
        fields: <String, Object?>{
          'provider': line.providerId,
          'fallback_count': 1,
          'reason_code': 'runtime_failure',
        },
      );
    } else if (samePlaybackRoute(line, _warmupTransitionFallback)) {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionFallbackFailed,
        fields: <String, Object?>{
          'provider': line.providerId,
          'reason_code': 'runtime_failure',
        },
      );
      _warmupTransitionFallback = null;
    }
    // Charge the retry budget only to an active recovery decision. The
    // failure event still retires the paused open and forces a manual reopen.
    final shouldSwitch =
        recoverAutomatically &&
        _lineController.markFailure(
          line,
          definitive:
              definitive ||
              _retiredOpen ||
              warmupPrimaryFailed ||
              // A native error before video starts is distinct from a brief
              // interruption after decoding. Use a ready independent route now.
              (!_usesWebPlayer &&
                  !_hasFrame &&
                  _currentSettings.autoSwitchLine &&
                  nextAlternative != null &&
                  playbackLineCanStartImmediately(nextAlternative)) ||
              shouldSwitchAfterPlaybackInterruption(
                position: resumePosition,
                hasAlternative: hasAlternative,
              ),
        );
    _sessionController.dispatch(
      PlaybackSessionEvent.lineFailed(
        line.id,
        reason: message,
        hasAlternative: hasAlternative,
      ),
    );
    _playbackTrace.record(
      'runtime_failure',
      fields: <String, Object?>{
        ..._lineTraceFields(line),
        'position_ms': resumePosition.inMilliseconds,
        'failure_count': _lineController.failureCount(line),
        'will_switch':
            recoverAutomatically &&
            shouldSwitch &&
            _currentSettings.autoSwitchLine,
      },
    );
    _playbackTrace.recordBufferingChanged(
      buffering: false,
      fields: <String, Object?>{..._lineTraceFields(line), 'outcome': 'failed'},
    );
    setState(() {
      _loadingLine = false;
      _playbackFailed = true;
      _playing = false;
      _buffering = false;
      _playerMessage = localDownload
          ? '本地视频无法播放，请在下载管理中检查文件位置和完整性。'
          : !recoverAutomatically
          ? '当前线路播放中断，点击播放可重新尝试。'
          : shouldSwitch
          ? (_currentSettings.autoSwitchLine
                ? '当前线路连续播放失败，正在自动切换备用线路…'
                : message)
          : '播放暂时中断，正在重试当前线路…';
    });
    if (!recoverAutomatically) return;
    // Reload resets the failure counter, so its first new failure may only queue
    // a retry. Let that current failure adopt an existing scan immediately too.
    if (_lineRepository.hasExpandedLookup) {
      _expandedRecoveryOwner = (
        epoch: recoveryEpoch,
        openSerial: failedOpenSerial,
      );
    }
    if (!shouldSwitch) {
      // A slow single route can never accumulate the buffer needed for idle
      // backup prefetch. Discover alternatives on its first failure while the
      // one permitted retry runs; a verified result still obeys pause/ownership.
      if (_currentSettings.autoSwitchLine && !hasAlternative) {
        _startExpandedLineLookup(autoplay: true);
      }
      _recoveryController.scheduleCurrentLineRetry(
        const Duration(milliseconds: 500),
        () async {
          if (!_canRecoverAutomatically(
                recoveryEpoch,
                open: failedOpenSerial,
              ) ||
              !samePlaybackRoute(_line, line) ||
              _lineController.failureCount(line) != 1) {
            return;
          }
          _beginPlaybackRecovery(
            line,
            strategy: 'current_line_retry',
            previous: line,
            position: resumePosition,
          );
          await _openLine(
            line,
            resumePosition: resumePosition,
            automatic: true,
          );
        },
      );
      return;
    }
    if (!_currentSettings.autoSwitchLine) {
      _recordFinalPlaybackFailure(reason: 'auto_switch_disabled');
      return;
    }
    if (_attempt._openingWarmupTransitionPrimary && warmupPrimaryFailed) {
      return;
    }
    if (!hasWarmupFallback) {
      _startExpandedLineLookup(autoplay: true);
    }
    unawaited(_tryAutoSwitchLine(resumePosition: resumePosition));
  }

  void _handlePlayerError(Object error) {
    if (_attempt.nativeErrorGuard?.isActive ?? false) {
      // stop/open can emit a delayed error from the previous media. The active
      // attempt still has its startup timer and will be judged independently.
      return;
    }
    _nativeVideo.cancelFirstFrameWatchdog();
    if (!_isPlayableLine(_line)) {
      if (!mounted) return;
      setState(() {
        _loadingLine = false;
        _playbackFailed = false;
        _playerMessage = null;
      });
      return;
    }
    final current = _line;
    if (!mounted) return;
    if (current != null) {
      if (_observeBufferedNativeError(current)) return;
      _handleRuntimeLineFailure(
        current,
        message: '当前线路无法播放：${_friendlyPlaybackError(error)}',
      );
    }
  }

  bool _observeBufferedNativeError(PlaybackLine line) {
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    final position = _position;
    final ahead = playbackBufferedAhead(position: position, buffer: _buffer);
    if (!_hasFrame ||
        _attempt.failed ||
        !_canRecoverAutomatically(epoch) ||
        !_playing ||
        _buffering ||
        _loadingLine ||
        _playbackFailed ||
        _nativeVideo.resumeSeek.blocksStallRecovery ||
        ahead < playbackStallBufferThreshold) {
      return false;
    }
    // A read-ahead failure can occur minutes before the current frame. Do
    // not throw away a running decoder and its entire cache on one log entry.
    final started = _recoveryController.observeNativeError(
      readVideoTime: () async {
        final value = double.tryParse(await _readMpvProperty('video-pts'));
        if (value == null || !value.isFinite) return null;
        return Duration(milliseconds: (value * 1000).round());
      },
      onCheck: (videoAdvanced) {
        if (!_canRecoverAutomatically(epoch, open: serial) ||
            !samePlaybackRoute(_line, line) ||
            !_acceptsNativeMedia(_player.state) ||
            _player.state.completed) {
          return;
        }
        if (_playing &&
            videoAdvanced != false &&
            _position - position >= const Duration(milliseconds: 250)) {
          _playbackTrace.record(
            'native_error_recovered',
            fields: {
              ..._lineTraceFields(line),
              'position_ms': _position.inMilliseconds,
              'video_advanced': ?videoAdvanced,
            },
          );
          return;
        }
        _handleRuntimeLineFailure(line, message: '当前线路播放中断，正在尝试恢复。');
      },
    );
    if (started) {
      _attempt.readError = true;
      _recoveryController.noteReadFailure();
      _playbackTrace.record(
        'native_error_observed',
        fields: {
          ..._lineTraceFields(line),
          'position_ms': position.inMilliseconds,
          'buffer_ahead_ms': ahead.inMilliseconds,
        },
      );
    }
    return true;
  }

  // A timed-out command may still be running. No route or episode is safe
  // on this engine, even if the command belonged to a previous generation.
  bool _retireIfQuarantined() {
    if (!mounted || _engineRetired) return true;
    final platform = _player.platform;
    if (platform is! NativePlayer || !platform.isQuarantined) return false;
    _retireEngine();
    return true;
  }

  void _retireEngine() {
    if (_engineRetired) return;
    _engineRetired = true;
    // Revoke network work even while leaving. Native teardown still owns
    // the surface and the handle until outstanding commands finish.
    _nativeVideo.retireTransport();
    _resetNextEpisodePrefetch();
    if (_leaving) return;
    _sessionController.dispatch(PlaybackSessionEvent.playbackPaused());
    _syncAnimeActivity();
    _nativeMediaEvents.invalidate();
    _nativeVideo.resumeSeek.cancel();
    _cancelAutomaticRecovery();
    _cancelStartupWatchdogs();
    _cancelSingleBackupLookup();
    unawaited(_lineRepository.cancelLookup());
    setState(() {
      _playing = false;
      _buffering = false;
      _loadingLine = false;
      _playbackFailed = true;
    });
  }

  Future<void> _guardNativeCommand(
    Future<void> command, {
    bool? playing,
  }) async {
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    try {
      await command;
    } catch (error) {
      if (_retireIfQuarantined() ||
          !_ownsOpen(serial) ||
          epoch != _automaticRecoveryEpoch) {
        return;
      }
      if (error is! StateError) rethrow;
      if (playing == null) {
        _showPlayerToast('播放器未能完成操作，请重试。');
        return;
      }
      // Native play/pause publishes its optimistic state before the command
      // is acknowledged. Stop on rejection so a failed pause cannot leak audio.
      if (playing != _wantsPlay) return;
      _nativeMediaEvents.invalidate();
      _sessionController.dispatch(PlaybackSessionEvent.playbackPaused());
      _cancelAutomaticRecovery();
      _cancelStartupWatchdogs();
      setState(() {
        _playing = false;
        _buffering = false;
        _loadingLine = false;
        _playbackFailed = true;
        _playerMessage = '播放控制失败，点击播放重试。';
      });
      final stopped = await _stopNativePlaybackSafely();
      if (!stopped && _ownsOpen(serial) && !_wantsPlay) {
        _releaseUncontrolledEngine();
      }
    }
  }

  // Stop and another playback command failed. Audio may still be running.
  void _releaseUncontrolledEngine() {
    if (_retireIfQuarantined()) return;
    _retireEngine();
    unawaited(_releaseNativeOnce());
  }

  Future<bool> _stopNativePlaybackSafely({
    bool switchingEpisode = false,
  }) async {
    if (_retireIfQuarantined()) return false;
    final episode = _episode.number.toInt();
    final serial = _openLineSerial;
    final page = _journalPage;
    void note(PlaybackStep step) => PlaybackJournal.note(
      step,
      page: page,
      episode: episode,
      serial: serial,
    );
    note(PlaybackStep.stopBegin);
    try {
      if (switchingEpisode) {
        await _nativeVideo.stopForSwitch();
      } else {
        await _player.stop();
      }
      note(PlaybackStep.stopped);
      return true;
    } catch (_) {
      note(PlaybackStep.stopFailed);
      if (_retireIfQuarantined() || !switchingEpisode) return false;
      // Every new episode or manual route awaits this shared stop. Silence
      // the outgoing audio before offering retry, even after rapid taps.
      try {
        await _player.pause();
      } catch (_) {
        _releaseUncontrolledEngine();
      }
      return false;
    }
  }

  Duration get _currentRecoveryPosition {
    if (_differentWork) return _lineResumePosition;
    // Audio timestamps can run for the entire startup deadline while video
    // stays black. Preserve the requested start until this open shows a frame.
    if (!_usesWebPlayer && !_sessionController.state.hasFrame) {
      return _lineResumePosition;
    }
    return _recoveryController.failedSeekTarget ??
        _nativeVideo.resumeSeek.recoveryPosition(_position);
  }

  Future<void> _tryAutoSwitchLine({Duration? resumePosition}) async {
    final openSerial = _openLineSerial;
    final recoveryEpoch = _automaticRecoveryEpoch;
    if (!_currentSettings.autoSwitchLine ||
        !_canRecoverAutomatically(recoveryEpoch)) {
      return;
    }
    await _recoveryController.runAutoSwitch(
      resumePosition: resumePosition,
      attempt: (targetResumePosition) async {
        if (!_canRecoverAutomatically(recoveryEpoch, open: openSerial) ||
            !_currentSettings.autoSwitchLine) {
          return;
        }
        final next = _nextPlayableLine();
        if (next == null) {
          if (!widget.request.offlineOnly && !_lineScanComplete) {
            _startExpandedLineLookup(autoplay: true);
          }
          if (!mounted) return;
          if (_lineScanInProgress) {
            setState(() {
              _playerMessage = '当前线路失败，正在后台搜索备用线路…';
            });
          } else {
            setState(() => _playerMessage = _noBackupMessage);
            _recordFinalPlaybackFailure(reason: 'no_backup_line');
          }
          return;
        }
        if (!mounted) return;
        final switchTarget = next;
        final previous = _line;
        _beginPlaybackRecovery(
          switchTarget,
          strategy: 'auto_switch',
          previous: previous,
          position: targetResumePosition,
        );
        setState(() {
          _line = switchTarget;
          _playerMessage = '正在尝试备用线路…';
        });
        await _openLine(
          switchTarget,
          resumePosition: targetResumePosition,
          automatic: true,
        );
      },
    );
  }

  PlaybackLine? _nextPlayableLine({
    PlaybackLine? refreshed,
    List<PlaybackLine>? expanded,
  }) {
    if (_isExternalLine(_line)) return null;
    final original = _manualSwitch.previous;
    if (original != null &&
        (_attempt.failed || _playbackFailed) &&
        _currentSettings.autoSwitchLine &&
        !_lineController.hasFailed(original) &&
        !_lineController.differentPlaybackEdit(_recoveryCut, original)) {
      final existing = (expanded ?? _lines)
          .where(
            (row) =>
                samePlaybackRoute(row, original) &&
                !_lineController.differentPlaybackEdit(_recoveryCut, row) &&
                playbackLineCanStartImmediately(row) &&
                (!_attempt.requireMatchingCut ||
                    _lineController.sameAnimeCut(_recoveryCut, row)) &&
                !LocalRouteRanker.instance.recentlyInterrupted(row) &&
                (_attempt.interruptOnly != true ||
                    _lineController.canInterruptFor(row)),
          )
          .toList();
      final fallback = _lineController.nextPlayableLine(
        currentLine: refreshed ?? _line,
        currentDuration: _recoveryCut,
        lines: existing,
        automaticReserve: true,
      );
      if (fallback != null) return fallback;
    }
    if (_attempt.interruptOnly case final interruptOnly?) {
      // A queued switch or later snapshot must satisfy the original gate.
      return _reserveCandidate(
        checkedOnlyFrom: expanded ?? _lines,
        interruptOnly: interruptOnly,
        matchCut: _attempt.requireMatchingCut,
      );
    }
    return _lineController.nextPlayableLine(
      currentLine: refreshed ?? _line,
      currentDuration: _recoveryCut,
      automaticReserve: _manualSwitch.previousDuration != null,
      starting:
          expanded == null &&
          _manualSwitch.previousDuration == null &&
          !_hasFrame &&
          _lineResumePosition == Duration.zero,
      lines: (expanded ?? _lines)
          .where((line) => !_isExternalLine(line))
          .toList(),
    );
  }

  bool _ownsOpen(int serial) => _canControlPlayer && serial == _openLineSerial;

  bool _canRecoverAutomatically(int epoch, {int? open}) =>
      _canControlPlayer &&
      (open == null || open == _openLineSerial) &&
      epoch == _automaticRecoveryEpoch &&
      !_ended &&
      _wantsPlay;

  void _cancelStartupWatchdogs() {
    _webVideo.cancelStartupWatchdog();
    _nativeVideo.cancelFirstFrameWatchdog();
  }

  void _cancelAutomaticRecovery() {
    _cancelAnimePreferenceRetry();
    if (_inventoryRetry != null) {
      _inventoryRetry!.cancel();
      _inventoryRetry = null;
      unawaited(_lineRepository.cancelLookup());
    }
    _clearManualSwitch();
    _nativeVideo.clearSlowStart();
    _automaticRecoveryEpoch++;
    _recoveryController.clearMediaLoss();
    _checkedSpares.clear();
    _lineController.cancelRiskyStartup();
    _reserveProbeToken?.cancel();
    _reserveProbeToken = null;
    _cancelAdSwitch();
    _recoveryController.cancelNativeErrorObservation();
    _attempt.openProbe?.cancel();
    _recoveryController.cancelCurrentLineRetry();
    _recoveryController.clearPendingAutoSwitch();
  }

  void _requestManualPlayback() {
    _cancelAutomaticRecovery();
    _sessionController.dispatch(PlaybackSessionEvent.playbackResumed());
    _syncAnimeActivity();
  }

  Future<void> _togglePlayPause() =>
      _showPause ? _pausePlayback() : _resumePlayback();

  Future<void> _pausePlayback() async {
    if (!_canControlPlayer) return;
    _nativeVideo.cancelNextOpening();
    _revealPlayerControls();
    _sessionController.dispatch(PlaybackSessionEvent.playbackPaused());
    _syncAnimeActivity();
    _cancelAutomaticRecovery();
    _cancelStartupWatchdogs();
    _cancelSingleBackupLookup();
    setState(() {
      _loadingLine = false;
      _playing = false;
    });
    if (_stoppingEpisode == null &&
        (_openedLine != null || _usesWebPlayer || _player.state.playing)) {
      await _applyIntent();
    }
  }

  Future<void> _resumePlayback() async {
    if (!_canControlPlayer) return;
    _revealPlayerControls();
    if (_stoppingEpisode != null) {
      setState(_requestManualPlayback);
      return;
    }
    _requestManualPlayback();
    if (!_isPlayableLine(_line)) {
      await _resolveLinesForCurrentEpisode();
      return;
    }
    // A pause during lookup or startup leaves no confirmed media to resume.
    // Reopen the selected line without marking the cancelled attempt as bad.
    if (!_sessionController.state.hasFrame ||
        _playbackFailed ||
        _loadingLine ||
        _ended ||
        _openedLine == null ||
        !_sessionController.state.acceptsMedia) {
      await _openLine(
        _line!,
        resumePosition: _ended && _position >= _duration
            ? Duration.zero
            : _currentRecoveryPosition,
      );
      return;
    }
    await _applyIntent();
  }

  Future<void> _applyIntent() async {
    final playing = _wantsPlay;
    if (_usesWebPlayer) {
      if (playing) {
        _webPlayerController.play();
      } else {
        _webPlayerController.pause();
      }
      return;
    }
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    await _guardNativeCommand(
      setNativePlayingIfCurrent(
        _player,
        playing: playing,
        isCurrent: () =>
            _ownsOpen(serial) &&
            _wantsPlay == playing &&
            (!playing || epoch == _automaticRecoveryEpoch),
      ),
      playing: playing,
    );
  }

  Future<void> _seekBy(Duration delta) {
    // Native time-pos may still be from before the last key repeat.
    // Keep the decoded position untouched for progress and recovery.
    final base =
        !_usesWebPlayer &&
            _hasFrame &&
            _line?.isLive == false &&
            _recoveryController.hasRecentNativeSeek
        ? _sessionController.state.position
        : _position;
    return _seekTo(base + delta);
  }

  Future<void> _seekTo(Duration target, {bool userScrub = false}) async {
    if (!_canControlPlayer) return;
    _clearManualSwitch();
    _nativeVideo.clearSlowStart();
    _recoveryController.clearNativeUnderrun();
    _nativeVideo.cancelNextOpening();
    _cancelAdSwitch();
    _recoveryController.cancelNativeErrorObservation();
    _revealPlayerControls();
    final position = target.isNegative
        ? Duration.zero
        : _duration > Duration.zero && target > _duration
        ? _duration
        : target;
    _watch?.previous = null;
    _sessionController.dispatch(PlaybackSessionEvent.userSeek(position));
    _animeSample?.seek(position);
    _animeVersion.interrupt();
    _resetPlaybackStallWatchdog(
      position: position,
      grace: const Duration(seconds: 5),
    );
    if (_ended || _usesWebPlayer) {
      if (_usesWebPlayer) _webPlayerController.seek(position);
      setState(() => _position = position);
      if (_usesWebPlayer) return;
    }
    _nativeVideo.finishStartupSync();
    if (!_hasFrame && !_differentWork) {
      _lineResumePosition = playbackRecoveryPosition(position);
    }
    final current = _line;
    _recoveryController.expectNativeSeek(
      position,
      guardEnd:
          _hasFrame &&
              current != null &&
              current.animePlaybackMirror &&
              !current.isLive &&
              !widget.request.offlineOnly
          ? _duration
          : null,
    );
    await _guardNativeCommand(
      _nativeVideo.seekTo(
        position,
        userScrub: userScrub,
        segmented:
            current != null &&
            !current.isLive &&
            current.acceptsPublicProbe &&
            !widget.request.offlineOnly &&
            _isHlsLine(current),
      ),
    );
  }

  Future<void> _setVolume(double value) async {
    _revealPlayerControls();
    await _applyVolume(value);
  }

  Future<void> _applyVolume(double value) =>
      _writeVolume(value.clamp(0, _maximumVolume).toDouble());

  Future<void> _writeVolume(double clamped) async {
    if (!_canControlPlayer) return;
    _manualVolumeOverride = true;
    setState(() {
      _muted = clamped <= 0;
      _volume = clamped;
      if (clamped > 0) _lastNonZeroVolume = clamped;
    });
    _appliedVolume = clamped;
    if (!_usesWebPlayer) await _guardNativeCommand(_player.setVolume(clamped));
  }

  bool get _canDownloadEpisodes {
    final request = widget.request;
    return !request.offlineOnly &&
        request.subject.source != 'direct' &&
        !request.subject.source.startsWith('m3u-channel:') &&
        _line?.isLive != true &&
        request.episodes.any(isMainEpisode) &&
        ref.read(animeControllerProvider.notifier).supportsOfflineDownloads;
  }

  Future<void> _openEpisodeDownloads(int account) async {
    if (!_ownsSettings(account) ||
        ModalRoute.of(context)?.isCurrent != true ||
        !_canDownloadEpisodes) {
      return;
    }
    final request = widget.request;
    final history = ref.read(animeControllerProvider).value?.history;
    await showBatchDownloadSheet(
      context,
      ref,
      bundle: AnimeDetailBundle(
        subject: request.subject,
        episodes: request.episodes,
        characters: const [],
        staff: const [],
        recommendations: const [],
      ),
      historyEntry: history
          ?.where((e) => sameSubjectIdentity(e.subject, request.subject))
          .firstOrNull,
    );
  }

  bool _ownsSettings(int version) {
    if (!_canControlPlayer || version != _accountContextVersion) return false;
    final owner = ref.read(animeControllerProvider.notifier);
    return owner.isAccountViewCurrent && owner.isAccountContextCurrent(version);
  }

  Future<void> _selectSpeed(double value) async {
    final settings = ref.read(animeControllerProvider).value?.settings;
    if (settings == null || settings.speed == value) return;
    await ref
        .read(animeControllerProvider.notifier)
        .updateSettings(settings.copyWith(speed: value));
  }

  Future<void> _adjustVolume(double delta) =>
      _setVolume((_muted ? _lastNonZeroVolume : _volume) + delta);

  Future<void> _toggleMute() {
    _revealPlayerControls();
    return _writeVolume(_muted ? _lastNonZeroVolume : 0);
  }

  Future<void> _reloadCurrentLine() async {
    if (!_canControlPlayer) return;
    _revealPlayerControls();
    _requestManualPlayback();
    if (_stoppingEpisode != null) return;
    _lineController.clearFailures();
    _attempt.failed = false;
    if (_isPlayableLine(_line) ||
        (_line != null && _canSelectPlaybackLine(_line!))) {
      await _openLine(_line!, resumePosition: _currentRecoveryPosition);
    } else {
      await _resolveLinesForCurrentEpisode();
    }
  }

  // Only retain a request actually opened by this page. An expanded lookup
  // can replace _line with new metadata or a new URL under the same id.
  void _rememberDecodedRoute(AnimeEpisode target, Object? scope) {
    if (scope == null ||
        scope != _recentScope ||
        _episodeKeyFor(target) == _currentEpisodeKey ||
        !PlaybackDiscoveryController.isPrefetchableSubject(
          widget.request.subject,
        )) {
      return;
    }
    final opened = _openedLine;
    if (_openedScope == scope &&
        !_attempt.temporaryChoice &&
        opened != null &&
        !_differentWork &&
        _lineController.canRememberDecoded(opened) &&
        opened is! MediaLibraryPlaybackLine &&
        opened.episodeId == _episode.id &&
        samePlaybackRoute(opened, _line) &&
        !opened.isLive &&
        _isPrefetchableLine(opened) &&
        playbackLineCanStartImmediately(opened) &&
        _hasFrame &&
        !_attempt.failed &&
        !_playbackFailed &&
        !_buffering &&
        !_loadingLine &&
        _lineController.failureCount(opened) == 0 &&
        _position >= _lineResumePosition + const Duration(seconds: 2) &&
        ref
            .read(animeControllerProvider.notifier)
            .allowsRecentRoute(widget.request.subject, _episode, opened)) {
      final key = _currentEpisodeKey;
      _recentRoutes.write(key, episodeIdentity: key, primary: opened);
    }
  }

  void _selectEpisode(AnimeEpisode episode) {
    if (!_canControlPlayer) return;
    zelunaSelectionHaptic();
    _revealPlayerControls();
    if (widget.request.offlineOnly) {
      if (_episodeKeyFor(episode) != _currentEpisodeKey) {
        _showPlayerToast('离线播放只能打开已经下载的当前集。');
      }
      setState(() => _clearPanel(_PanelKind.episode));
      return;
    }
    if (!_ended) unawaited(_persistPlaybackProgress(force: true));
    _cancelAutomaticRecovery();
    final controller = ref.read(animeControllerProvider.notifier);
    // A prefetched public route should not replace a user's current library
    // before the next episode has been looked up there.
    final mayReuse =
        _currentSettings.rememberLine &&
        controller.accountContextVersion == _accountContextVersion &&
        _line is! MediaLibraryPlaybackLine;
    final reuseScope = mayReuse
        ? (_accountContextVersion, controller.playbackCacheScope)
        : null;
    if (reuseScope != null) _rememberDecodedRoute(episode, reuseScope.$2);
    _clearWarmupTransitionState();
    final next = _nextEpisode;
    _resetNextEpisodePrefetch(
      keepOpening:
          mayReuse &&
          next != null &&
          _episodeKeyFor(episode) == _episodeKeyFor(next),
    );
    _skipController.resetForEpisode();
    final draft = _danmakuController.input.text;
    if (draft.isNotEmpty) _danmakuDrafts[_currentEpisodeKey] = draft;
    _resetDanmaku();
    // Snapshot the decoded route under its original generation before
    // transferring ownership to the newly selected episode.
    _sessionController.dispatch(
      PlaybackSessionEvent.episodeChanged(episode.id),
    );
    final playbackSerial = _openLineSerial;
    _replaceAttempt(_OpenAttempt());
    _closeAnimeEpisode(cancel: false, keepNetwork: true);
    _lineRepository.resetForEpisode(
      episodeId: episode.id,
      lookupInProgress: true,
    );
    _lineController.clearFailures();
    final history = controller.accountContextVersion == _accountContextVersion
        ? ref
              .read(animeControllerProvider)
              .value
              ?.history
              .where(
                (entry) =>
                    sameSubjectIdentity(entry.subject, widget.request.subject),
              )
              .firstOrNull
        : null;
    _pendingInitialResumePosition = history?.resumePositionFor(episode);
    _resetLinePlaybackState(_pendingInitialResumePosition ?? Duration.zero);
    _watch = null;
    setState(() {
      _setEpisode(episode);
      _bindAnimeEpisode(controller);
      final previousDraft = _danmakuDrafts.remove(_currentEpisodeKey);
      if (previousDraft != null) _danmakuController.input.text = previousDraft;
      _line = null;
      _opened = null;
      _playerMessage = null;
      _lineLookupMessage = null;
      _playbackFailed = false;
      _position = Duration.zero;
      _duration = Duration.zero;
      _buffer = Duration.zero;
      _clearPanel(_PanelKind.episode);
      _loadingLine = false;
    });
    _bindSupplementalSubtitles();
    _startPlaybackTrace();
    unawaited(
      _stopAndResolveSelectedEpisode(
        episodeKey: _currentEpisodeKey,
        playbackSerial: playbackSerial,
        reuseScope: reuseScope,
      ),
    );
  }

  bool _finishEpisodeStop(int serial, bool stopped) {
    if (!_ownsOpen(serial)) return false;
    _stoppingEpisode = null;
    if (stopped && _wantsPlay) return true;
    _sessionController.dispatch(PlaybackSessionEvent.playbackPaused());
    unawaited(_lineRepository.cancelLookup());
    setState(() {
      _playing = false;
      _buffering = false;
      _loadingLine = false;
      _playbackFailed = _line != null;
      final message = stopped ? '已暂停，点击播放继续。' : '未能停止上一集，点击播放重试。';
      _lineLookupMessage = _playerMessage = message;
    });
    return false;
  }

  Future<void> _stopAndResolveSelectedEpisode({
    required String episodeKey,
    required int playbackSerial,
    required (int, Object?)? reuseScope,
  }) async {
    final selected = _episodeSelection.select();
    // Two choices during the same stop still refer to one outgoing media.
    // Only the last generation may resolve its line after the stop returns.
    final stop = _stoppingEpisode ??= _stopNativePlaybackSafely(
      switchingEpisode: true,
    );
    final stopped = await stop;
    if (!await selected ||
        !_finishEpisodeStop(playbackSerial, stopped) ||
        _currentEpisodeKey != episodeKey) {
      return;
    }
    // The native stop and rapid-tap delay can outlive a source/account
    // switch. Publish no cached inventory until this request owns the page.
    final episode = _episode;
    final controller = ref.read(animeControllerProvider.notifier);
    final mayReuse =
        _currentSettings.rememberLine &&
        controller.accountContextVersion == _accountContextVersion &&
        reuseScope == (_accountContextVersion, controller.playbackCacheScope);
    var recent =
        mayReuse && reuseScope!.$2 != null && reuseScope.$2 == _recentScope
        ? _recentRoutes.read(
            _currentEpisodeKey,
            minValidity: _episodeTransitionSafetyMargin,
          )
        : null;
    if (recent != null &&
        !controller.allowsRecentRoute(
          widget.request.subject,
          episode,
          recent.primary,
        )) {
      _recentRoutes.remove(_currentEpisodeKey);
      recent = null;
    }
    final warmup = mayReuse
        ? _prefetchedFor(episode, _episodeTransitionSafetyMargin)
        : null;
    final now = DateTime.now();
    final prepared = <PlaybackLine>[
      for (final bundle in [?recent, ?warmup])
        ...buildWarmupTransitionInventory(
          bundle,
          expectedEpisodeIdentity: _currentEpisodeKey,
          now: now,
          minValidity: _episodeTransitionSafetyMargin,
        ),
    ];
    final preparedLines = _lineController.preparedRoutes(
      prepared,
      episode.id,
      recentlyDecoded: recent?.primary,
    );
    final preparedLine = preparedLines.firstOrNull;
    final preparedBundle = preparedLine == null
        ? null
        : recent?.allLines.contains(preparedLine) == true
        ? recent
        : warmup;
    _warmupTransitionPrimary = preparedLine;
    _warmupTransitionFallback = preparedLines.skip(1).firstOrNull;
    _attempt._openingWarmupTransitionPrimary = false;
    if (preparedLine != null) {
      _recentRoutes.remove(_currentEpisodeKey);
      _lineRepository.resetForEpisode(
        episodeId: episode.id,
        initialLines: preparedLines,
        lookupInProgress: false,
      );
      final cacheAge = DateTime.now().difference(preparedBundle!.preparedAt);
      _playbackTrace.record(
        identical(preparedBundle, recent)
            ? 'recent_episode_route_hit'
            : 'next_line_prefetch_cache_hit',
        fields: <String, Object?>{
          'episode_number': episode.number,
          'provider': preparedLine.providerId,
        },
      );
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionWarmupHit,
        fields: <String, Object?>{
          'provider': preparedLine.providerId,
          if (preparedBundle.preferredProviderId != null)
            'preferred_provider': preparedBundle.preferredProviderId,
          'line_count': preparedLines.length,
          'fallback_count': math.max(0, preparedLines.length - 1),
          'cache_age_ms': math.max(0, cacheAge.inMilliseconds),
        },
      );
    } else {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionWarmupMiss,
        fields: <String, Object?>{
          'reason_code': !_currentSettings.rememberLine
              ? 'disabled'
              : preparedBundle == null
              ? 'not_found_or_stale'
              : 'invalid_transition_inventory',
        },
      );
    }

    if (preparedLine != null && _isPlayableLine(preparedLine)) {
      _playbackTrace.recordContinuity(
        PlaybackContinuityTraceEvent.episodeTransitionPrimaryOpen,
        fields: <String, Object?>{'provider': preparedLine.providerId},
      );
      final recoveryEpoch = _automaticRecoveryEpoch;
      final opening = _openLine(
        preparedLine,
        automatic: true,
        deferWarmupFallback:
            preparedLines.length > 1 && _currentSettings.autoSwitchLine,
      );
      final primarySerial = _openLineSerial;
      final primary = _attempt;
      try {
        await opening;
      } finally {
        primary._openingWarmupTransitionPrimary = false;
      }
      if (!_ownsOpen(primarySerial) || _currentEpisodeKey != episodeKey) {
        return;
      }
      if (_playbackFailed) {
        // A failed open already owns its retry or expanded lookup. A new
        // quick lookup would cancel that work, clear the failure and reopen
        // the rejected route even when automatic switching is disabled.
        if (!_canRecoverAutomatically(recoveryEpoch) ||
            !_currentSettings.autoSwitchLine ||
            !warmupFallbackReadyForImmediateRecovery(
              _nextPlayableLine(),
              expected: _warmupTransitionFallback,
              now: DateTime.now(),
              minValidity: const Duration(seconds: 5),
            )) {
          return;
        }
        await _tryAutoSwitchLine(resumePosition: _currentRecoveryPosition);
        if (!_canRecoverAutomatically(recoveryEpoch) ||
            _currentEpisodeKey != episodeKey ||
            _playbackFailed) {
          return;
        }
      }
      await _resolveLinesForCurrentEpisode(autoplay: false);
    } else {
      await _resolveLinesForCurrentEpisode();
    }
  }

  PlaybackLine? _currentRow(PlaybackLine selected) =>
      _lines.where((l) => samePlaybackRoute(l, selected)).firstOrNull;

  void _clearManualSwitch() {
    _manualCheck?.cancel();
    _manualCheck = null;
    _manualSwitch.cancel();
  }

  bool _manualRowAllowed(PlaybackLine line) {
    if (!_canSelectPlaybackLine(line) || line.episodeId != _episode.id) {
      return false;
    }
    if (!_lineController.onlineCatalog || _isExternalLine(line)) return true;
    if (AnimeRoutePreferences.sourceBlocked(line)) return false;
    final order = _animeOrder();
    if (order == null || !line.acceptsPublicProbe) return true;
    if (line.needsDeviceCheck) return order.canProbe(line);
    // Keep the existing explicit-selection warning for a different edit.
    return order.isSelectable(line);
  }

  // A backend success alone does not prove that this device can read the
  // target. Keep the playing line alive while checking the chosen public URL.
  bool _needsMirrorHandoffCheck(PlaybackLine line) =>
      line.animePlaybackMirror &&
      line.animeMirror &&
      line.acceptsPublicProbe &&
      line.serverVerified &&
      !line.clientVerified &&
      !line.isLive &&
      !line.isChapterResolution;

  void _selectLine(PlaybackLine selected, {bool temporaryChoice = false}) {
    if (!_canControlPlayer || selected.episodeId != _episode.id) return;
    final line = _currentRow(selected);
    if (line == null || !_manualRowAllowed(line)) return;
    _clearManualSwitch();
    final previous = _openedLine;
    if (_lineController.onlineCatalog &&
        previous != null &&
        _hasFrame &&
        !_playbackFailed &&
        !_retiredOpen &&
        _inventoryCurrent &&
        !samePlaybackRoute(previous, line) &&
        !_isExternalLine(line) &&
        !_isExternalLine(previous) &&
        usesAnimePlaybackPolicy(widget.request.subject) &&
        (!playbackLineCanStartImmediately(line) ||
            _needsMirrorHandoffCheck(line) ||
            _lineController.needsReserveCheck(line))) {
      // Match an immediate switch: the source drawer must not swallow the
      // pause shortcut while the selected route is still being checked.
      setState(() => _clearPanel(_PanelKind.line));
      _revealPlayerControls();
      _requestPlayerFocus();
      unawaited(_checkManualTarget(line, previous, temporaryChoice));
      return;
    }
    _commitManualLine(line, temporaryChoice);
  }

  /// Leave the current decoder and its timeline in charge until the chosen
  /// request has passed the same device check as a regular open.
  Future<void> _checkManualTarget(
    PlaybackLine requested,
    PlaybackLine previous,
    bool temporaryChoice,
  ) async {
    final token = _manualCheck = _newPlayerProbe();
    final serial = _openLineSerial;
    final epoch = _automaticRecoveryEpoch;
    final scope = _reserveScope;
    bool current() =>
        _ownsOpen(serial) &&
        epoch == _automaticRecoveryEpoch &&
        !token.isCancelled &&
        identical(token, _manualCheck) &&
        _appInForeground &&
        _inventoryCurrent &&
        !_retiredOpen &&
        _reserveScope == scope &&
        !_attempt.failed &&
        !_ended &&
        samePlaybackRoute(previous, _openedLine);
    final name = ManualLineSwitchResult.publicLabel(requested) ?? '所选线路';
    _showPlayerToast('正在验证 $name');
    try {
      PlaybackLine? checked;
      try {
        checked = await _verifyForOpen(requested, token);
      } catch (_) {
        if (!current()) return;
      }
      if (!current()) return;
      final row = _currentRow(requested);
      final result =
          checked != null &&
              !checked.available &&
              row != null &&
              !identical(row, requested) &&
              row.clientVerified
          ? row
          : checked;
      if (row == null ||
          !_manualRowAllowed(row) ||
          result == null ||
          !samePlaybackRoute(requested, result) ||
          !_manualRowAllowed(result) ||
          (_needsMirrorHandoffCheck(requested) && !result.clientVerified) ||
          !playbackLineCanStartImmediately(result) ||
          _lineController.needsReserveCheck(result)) {
        final original = ManualLineSwitchResult.publicLabel(previous) ?? '原线路';
        _showPlayerToast('$name 未通过验证，已保留$original');
        _playbackTrace.record('manual_switch_rejected');
        return;
      }
      _lines = upsertPlaybackLine(_lines, result);
      _commitManualLine(result, temporaryChoice);
    } finally {
      if (identical(token, _manualCheck)) _manualCheck = null;
      token.cancel();
    }
  }

  void _commitManualLine(PlaybackLine line, bool temporaryChoice) {
    if (_lineController.differentWork(line)) {
      _showPlayerToast('这条线路可能是其他作品，本次播放不会更新原作进度');
    } else if (!samePlaybackRoute(_line, line) &&
        _position > Duration.zero &&
        _lineController.differentPlaybackEdit(_duration, line)) {
      _showPlayerToast('两条线路片长差异较大，按当前时间续播时剧情可能有偏差');
    }
    _revealPlayerControls();
    _requestManualPlayback();
    _resetNextEpisodePrefetch();
    _clearWarmupTransitionState();
    final resumePosition = _currentRecoveryPosition;
    final previous = _openedLine;
    if (_lineController.onlineCatalog &&
        !_isExternalLine(line) &&
        usesAnimePlaybackPolicy(widget.request.subject) &&
        !_isExternalLine(previous) &&
        !_lineController.differentWork(line)) {
      _manualSwitch.begin(
        previous: previous,
        previousDuration: _hasFrame ? _duration : null,
        target: line,
        intent: _automaticRecoveryEpoch,
        position: resumePosition,
      );
    }
    _lineController.clearFailure(line);
    _attempt.failed = false;
    if (!temporaryChoice && _animeOrder() == null && !_manualSwitch.pending) {
      _preferredProviderId = line.providerId;
    }
    setState(() {
      _line = line;
      _clearPanel(_PanelKind.line);
      _playerMessage = null;
      _playbackFailed = false;
    });
    unawaited(
      _openLine(
        line,
        resumePosition: resumePosition,
        temporaryChoice: temporaryChoice,
      ),
    );
  }

  String _formatSwitchPosition(Duration position) {
    final totalSeconds = position.inSeconds.clamp(0, 359999);
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    return hours > 0 ? '$hours:$mm:$ss' : '$mm:$ss';
  }

  void _reportAdAndSwitchLine(PlaybackLine line) {
    if (!mounted || _leaving || line.episodeId != _episode.id) return;
    _cancelAdSwitch();
    // A refreshed row can now point to a different CDN. Report the media
    // actually playing, not an unplayed replacement with the same row ID.
    final opened = _openedLine;
    final active =
        samePlaybackRoute(_line, line) && samePlaybackRoute(opened, line);
    _lineController.reportAd(active ? opened! : line);
    setState(() {
      _lines = rankPlaybackLinesForStartup(_lines);
    });
    if (!samePlaybackRoute(_line, line) ||
        !_appInForeground ||
        _loadingLine ||
        _playbackFailed ||
        !_wantsPlay) {
      _showPlayerToast('已标记，7 天内优先使用其他线路');
      return;
    }
    _resetNextEpisodePrefetch();
    _clearWarmupTransitionState();
    _pendingAdSwitch = (
      serial: _openLineSerial,
      timeout: Timer(
        const Duration(seconds: 10),
        () => _cancelAdSwitch(notify: true),
      ),
    );
    if (_tryAdSwitch()) return;
    _startExpandedLineLookup();
    if (!_lineScanInProgress) _cancelAdSwitch();
    _showPlayerToast(
      _pendingAdSwitch == null ? '已标记，暂时没有其他合适的线路' : '已标记，正在查找其他线路',
    );
  }

  void _cancelAdSwitch({bool notify = false}) {
    final pending = _pendingAdSwitch;
    if (pending == null) return;
    pending.timeout.cancel();
    _pendingAdSwitch = null;
    if (notify &&
        mounted &&
        !_leaving &&
        _appInForeground &&
        pending.serial == _openLineSerial &&
        !_playbackFailed) {
      _showPlayerToast('暂时没找到其他合适的线路，继续播放当前视频');
    }
  }

  // The next usable result may still be in flight when the user reports an
  // ad. Keep watching until a different, verified stream is actually ready.
  bool _tryAdSwitch() {
    final pending = _pendingAdSwitch;
    final current = _line;
    if (pending == null ||
        current == null ||
        pending.serial != _openLineSerial ||
        !_appInForeground ||
        _leaving ||
        _playbackFailed ||
        !_wantsPlay) {
      _cancelAdSwitch();
      return false;
    }
    final active = _openedLine;
    final playing = active != null && samePlaybackRoute(active, current)
        ? active
        : current;
    final replacement = _lineController.nextPlayableLine(
      currentLine: playing,
      currentDuration: _duration,
      lines: rankPlaybackLinesForStartup(
        _lines.where(
          (candidate) =>
              candidate.episodeId == _episode.id &&
              candidate.clientResolver == null &&
              !playbackRepeatsMediaRequest(candidate, playing) &&
              playbackLineCanStartImmediately(candidate),
        ),
      ),
      excludeAds: true,
    );
    if (replacement == null) return false;
    _cancelAdSwitch();
    _selectLine(replacement);
    return true;
  }

  Future<void> _pickLocalPlaybackFile() async {
    final visit = _panelVisit;
    final result = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: videoFileExtensions,
    );
    final file = result?.files.singleOrNull;
    final path = file?.xFile.path.trim() ?? '';
    if (path.isEmpty || !mounted || _leaving || visit != _panelVisit) return;
    final id = DateTime.now().microsecondsSinceEpoch;
    final line = PlaybackLine(
      id: 'local:$id',
      episodeId: _episode.id,
      providerId: 'local',
      providerName: '本地文件',
      title: file?.name ?? '本地视频',
      quality: '原始',
      format: directMediaFormat(path, detailed: true),
      url: localMediaPlaybackUrl(path),
      available: true,
    );
    await _playExternalLine(line);
  }

  Future<void> _openNetworkPlayback(
    String url,
    Map<String, String> headers,
  ) async {
    final value = url.trim();
    final uri = _networkPlaybackAddress(value);
    if (uri == null) {
      throw const FormatException('请输入完整的 http/https 视频地址');
    }
    final id = DateTime.now().microsecondsSinceEpoch;
    final line = PlaybackLine(
      id: 'network:$id',
      episodeId: _episode.id,
      providerId: 'network',
      providerName: '网络视频',
      title: uri.host,
      quality: '原始',
      format: directMediaFormat(value, detailed: true),
      url: value,
      headers: headers,
      available: true,
    );
    await _playExternalLine(line);
  }

  Future<void> _playExternalLine(PlaybackLine line) async {
    if (!_canControlPlayer || line.episodeId != _episode.id) return;
    _requestManualPlayback();
    setState(() {
      _lines = upsertPlaybackLine(_lines, line);
      _line = line;
      _clearPanel(_PanelKind.line);
      _playbackFailed = false;
      _playerMessage = null;
    });
    await _openLine(line);
  }

  bool get _canPlayPreviousEpisode => _previousEpisode != null;
  bool get _canPlayNextEpisode => _nextEpisode != null;

  Future<void> _playPreviousEpisode() async {
    final previous = _previousEpisode;
    if (previous != null) _selectEpisode(previous);
  }

  Future<void> _playNextEpisode() async {
    final next = _nextEpisode;
    if (next != null) _selectEpisode(next);
  }

  Future<void> _setFullscreen(bool enabled) async {
    if (!mounted || _leaving || _switchingWindowMode) return;
    final windows = _pipController.isWindows;
    if (windows && _fullscreen != enabled) {
      // The fullscreen button moves with the window. A stationary mouse
      // won't send a new hover event to clear the old toolbar's hot zone.
      _pointerInChromeHotZone = false;
    }
    _revealPlayerControls();
    if (_fullscreen == enabled) return;
    final wasMini = _pipActive;
    var actualState = _fullscreen;
    if (windows) _requestedWindowFullscreen = enabled;
    try {
      actualState = await _appFullscreen.setEnabled(enabled);
    } catch (_) {
      // Keep the previous state when the platform couldn't switch modes.
    } finally {
      _requestedWindowFullscreen = null;
    }
    if (!mounted) return;
    if (actualState != enabled) {
      if (windows) {
        setState(() {
          _fullscreen = actualState;
          _pipActive = wasMini;
        });
      }
      _showPlayerToast('系统未能切换全屏，请再次点击全屏按钮。');
      return;
    }
    if (windows) {
      // Borderless changes can leave the client size unchanged.
      if (_fullscreen != actualState) {
        setState(() {
          _fullscreen = actualState;
          if (actualState) _pipActive = false;
        });
      }
      if (enabled && _panel != null) {
        setState(() => _panel = null);
        _scheduleControlsHide();
      }
      if (!_hasOpenPanel && !_danmakuInputFocus.hasFocus) _requestPlayerFocus();
      return;
    }
    if (enabled) {
      await _enterSystemFullscreen();
    } else {
      await _restoreSystemUi();
    }
    if (!mounted) return;
    setState(() {
      _fullscreen = enabled;
      if (enabled) _panel = null;
    });
  }

  Future<void> _enterSystemFullscreen() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return;
    }
    await SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  Future<void> _restoreSystemUi() async {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return;
    }
    await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  Future<void> _handleBack() async {
    if (_switchingWindowMode) return;
    if (_hasOpenPanel) {
      _closePanels();
      return;
    }
    if (_fullscreen) {
      await _setFullscreen(false);
      return;
    }
    if (_leaving) return;
    _leaving = true;
    _note(PlaybackStep.leaving);
    _cancelAutomaticRecovery();
    _cancelStartupWatchdogs();
    _nativeVideo.resumeSeek.cancel();
    _supplementalSubtitles?.invalidate();
    _nativeMediaEvents.invalidate();
    _cancelSingleBackupLookup();
    // The repository detaches callbacks synchronously. A source may never
    // acknowledge cancellation, so it must not hold the decoder or the page.
    _lineRepository.cancelLookup().ignore();
    final stop = _stoppingEpisode ?? _stopNativePlaybackSafely();
    await _pipController.exitIfActive();
    await _persistPlaybackProgress(force: true);
    await _restoreSystemUi();
    await stop;
    if (mounted) safeNavigateBack(context);
  }

  (_PanelVisit?, int, AnimeEpisode) get _panelVisit =>
      (_panel, _accountContextVersion, _episode);
  bool get _hasOpenPanel => _panel != null;

  void _clearPanel(_PanelKind kind) {
    if (_panel?.kind == kind) _panel = null;
  }

  void _closePanels() {
    if (!_hasOpenPanel) return;
    setState(() => _panel = null);
    _revealPlayerControls();
  }

  void _togglePanel(_PanelKind kind) {
    if (_panel?.kind == kind) return _closePanels();
    _revealPlayerControls();
    setState(() => _panel = _PanelVisit(kind));
    if (kind == _PanelKind.line &&
        (_stoppingEpisode == null || _animeProbes == null) &&
        (_lineRepository.ruleCoverage?.remaining ?? 0) == 0) {
      _startExpandedLineLookup();
    }
    if (kind == _PanelKind.danmaku) unawaited(_loadDanmakuForCurrentEpisode());
  }

  Future<void> _setDanmakuEnabled(bool enabled) async {
    _revealPlayerControls();
    try {
      final current = ref.read(animeControllerProvider).value?.danmaku;
      if (current == null) return;
      await ref
          .read(animeControllerProvider.notifier)
          .updateDanmaku(current.copyWith(enabled: enabled));
    } catch (_) {
      if (mounted) _showPlayerToast('弹幕设置未保存，请重试');
    }
  }

  Future<void> _initializeSupplementalSubtitles() async {
    final epoch = ++_subtitleStoreEpoch;
    _supplementalSubtitles?.dispose();
    _supplementalSubtitles = null;
    _subtitleStorageError = null;
    final account = ref
        .read(animeControllerProvider)
        .value
        ?.accountSession
        .current
        ?.id;
    try {
      final store = await SubtitleStore.open(account);
      if (!mounted || epoch != _subtitleStoreEpoch || _leaving) return;
      final controller = SupplementalSubtitleController(store);
      _supplementalSubtitles = controller;
      // bind first, then listen: initialization may originate in a build.
      _bindSupplementalSubtitles();
      controller.addListener(_handleSupplementalSubtitlesChanged);
      setState(() {});
    } catch (_) {
      if (mounted && epoch == _subtitleStoreEpoch) {
        setState(() => _subtitleStorageError = '本地字幕存储暂时不可用，播放不受影响');
      }
    }
  }

  void _handleSupplementalSubtitlesChanged() {
    if (mounted && !_leaving) setState(() {});
  }

  void _bindSupplementalSubtitles() {
    final controller = _supplementalSubtitles;
    if (controller == null) return;
    // A manually opened file or link has its own subtitle preferences as
    // well as its own document. Neither belongs to the show behind it.
    final standalone = _isExternalLine(_line)
        ? 'standalone:${_line!.id}'
        : null;
    controller.bind(
      subject: standalone ?? widget.request.subject.identityKey,
      episode: standalone ?? _currentEpisodeKey,
      line: _line?.id ?? 'unselected',
      originalLanguage: widget.request.subject.language,
    );
    if (standalone == null &&
        controller.enabled &&
        !controller.bilingual &&
        controller.document == null &&
        !widget.request.offlineOnly &&
        controller.language != 'zh-Hans') {
      unawaited(_restoreOnlineSupplementalSubtitles(controller));
    }
  }

  Future<void> _restoreOnlineSupplementalSubtitles(
    SupplementalSubtitleController controller,
  ) async {
    final generation = controller.generation;
    final services = ref.read(animeControllerProvider).value?.services;
    if (services == null || !services.playbackBackendEnabled) return;
    final repository = SubtitleRepository(services);
    try {
      final prefs = controller.store.preferences(controller.subjectKey);
      final result = await repository.search(
        widget.request.subject,
        _episode,
        controller.language,
        confirmedEntryId: prefs['entryId'] as String?,
      );
      if (!mounted || !controller.isCurrent(generation)) return;
      controller.reportSource(result.message, expectedGeneration: generation);
      final matches = result.candidates
          .where(
            (item) =>
                item.autoMatch &&
                (item.provider == 'library' ||
                    (item.entryId == prefs['entryId'] &&
                        item.provider == prefs['provider'])),
          )
          .toList();
      if (matches.length != 1) {
        return; // ambiguous or unavailable is never auto-selected
      }
      final selected = matches.single;
      final cached =
          controller.store.sourceDocument(
            selected.provider,
            selected.entryId,
            selected.id,
            selected.language,
          ) ??
          await repository.download(selected);
      if (!mounted || !controller.isCurrent(generation)) return;
      await controller.selectDocument(cached, expectedGeneration: generation);
    } catch (_) {
      controller.reportSource(
        '服务器字幕暂时无法加载，原有中文字幕和播放不受影响；可在字幕面板重试',
        expectedGeneration: generation,
      );
    } finally {
      repository.dispose();
    }
  }

  Future<void> _copyPlaybackDiagnostics() async {
    final environment = await NativeVideoCompatibility.instance
        .diagnosticEnvironment();
    PackageInfo? version;
    try {
      version = await PackageInfo.fromPlatform().timeout(
        const Duration(seconds: 1),
      );
    } catch (_) {}
    if (!mounted) return;
    final report = _playbackTrace.diagnosticReport(
      summary: {
        ...environment,
        if (version != null)
          'app_version': '${version.version}+${version.buildNumber}',
        'platform': defaultTargetPlatform.name,
        'playback_phase': _sessionController.state.phase.name,
        if (PlaybackJournal.previous case final step?)
          'previous_playback_step': step.name,
        ..._nativeVideo.frameDiagnostics,
        'line_count': _lines.length,
        'verified_count': _lines
            .where((l) => l.available && (l.clientVerified || l.serverVerified))
            .length,
        'position_ms': _position.inMilliseconds,
        'probe_failures': _lines
            .where((l) => !l.available && l.sourceErrorCategory.isNotEmpty)
            .map((l) => l.sourceErrorCategory)
            .toSet()
            .take(12)
            .join(','),
      },
    );
    await Clipboard.setData(ClipboardData(text: report));
    if (mounted) _showPlayerToast('已复制脱敏诊断，不含账号、播放地址或请求凭据');
  }

  Future<void> _captureScreenshot(int serial) async {
    if (!_ownsOpen(serial)) return;
    _revealPlayerControls();
    if (!_hasFrame) {
      _showPlayerToast('这个视频暂时不能截图');
      return;
    }
    try {
      final bytes = await _player.screenshot(format: 'image/png');
      if (!_ownsOpen(serial)) return;
      if (bytes == null || bytes.isEmpty) {
        _showPlayerToast('这个视频暂时不能截图');
        return;
      }
      final safeTitle = widget.request.subject.title.replaceAll(
        RegExp(r'[\\/:*?"<>|]'),
        '_',
      );
      final path = await FilePicker.saveFile(
        dialogTitle: '保存视频截图',
        fileName:
            '${safeTitle}_EP${_episode.number}_${DateTime.now().millisecondsSinceEpoch}.png',
        bytes: bytes,
      );
      if (_ownsOpen(serial) && (path != null || kIsWeb)) {
        _showPlayerToast('截图已保存');
      }
    } catch (error) {
      if (_ownsOpen(serial)) {
        _showPlayerToast('截图失败：${_friendlyPlaybackError(error)}');
      }
    }
  }

  void _toggleTheaterMode() {
    // The edge handle moves when the right pane changes width.
    _pointerInChromeHotZone = false;
    _revealPlayerControls();
    setState(() => _theaterMode = !_theaterMode);
  }

  Future<void> _showExternalPlayback() async {
    final url = _line?.url?.trim() ?? '';
    if (!isExternalMediaUrl(url)) {
      _showPlayerToast('当前没有可分享的 HTTP 播放直链');
      return;
    }
    await showExternalPlaybackSheet(
      context,
      url: url,
      title: '${widget.request.subject.title} · ${_episode.displayTitle}',
    );
  }

  void _loadEnabledDanmakuAfterFirstFrame() {
    if (!mounted ||
        _leaving ||
        _isExternalLine(_openedLine) ||
        widget.request.offlineOnly ||
        widget.request.subject.source == 'direct' ||
        !_hasFrame ||
        !(ref.read(animeControllerProvider).value?.danmaku.enabled ?? false)) {
      return;
    }
    // Do not delay the video open: start only once its first frame is rendered.
    // The controller deduplicates same-episode loads and rejects stale results.
    unawaited(_loadDanmakuForCurrentEpisode());
  }

  Future<void> _loadDanmakuForCurrentEpisode({
    bool forceRefresh = false,
  }) async {
    final episode = _episode;
    await _danmakuController.loadEpisode(
      episodeId: episode.id,
      forceRefresh: forceRefresh,
      load: () => ref
          .read(animeControllerProvider.notifier)
          .danmakuTimelineForEpisode(
            widget.request.subject,
            episode,
            forceRefresh: forceRefresh,
          ),
    );
  }

  bool _ownsDanmaku(DanmakuController owner) =>
      mounted &&
      !_leaving &&
      identical(owner, _danmakuController) &&
      !owner.isDisposed &&
      ref
          .read(animeControllerProvider.notifier)
          .isAccountContextCurrent(_accountContextVersion);

  DanmakuController _newDanmakuController() =>
      DanmakuController()..addListener(_handleDanmakuChanged);

  // Only the unsent text can follow a return to the same episode. Local
  // echoes, timers and pending writes belong to one visit across its streams.
  void _resetDanmaku({bool reload = false}) {
    final previous = _danmakuController
      ..removeListener(_handleDanmakuChanged)
      ..changeEpisode();
    final current = _danmakuController = _newDanmakuController();
    // An account change may happen during build. Let the old text field
    // detach before disposing its controller or triggering a refresh.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      previous.dispose();
      if (reload && _ownsDanmaku(current)) {
        _skipController.updateDanmaku(current.remoteComments);
        _loadEnabledDanmakuAfterFirstFrame();
      }
    });
  }

  Future<void> _sendDanmaku(
    DanmakuController owner,
    String text, {
    required DanmakuSettings settings,
    required bool loggedIn,
  }) async {
    if (!_ownsDanmaku(owner)) return;
    final value = text.trim();
    if (value.isEmpty) return;
    if (_isExternalLine(_line) || _isExternalLine(_openedLine)) {
      _showPlayerToast('请切回原剧集后再发送弹幕。');
      return;
    }
    if (!settings.enabled) {
      _showPlayerToast('请先在弹幕设置中启用弹幕');
      return;
    }
    if (settings.blockKeywords.any(value.contains)) {
      _showPlayerToast('这条弹幕包含了你设置的屏蔽词');
      return;
    }
    if (!loggedIn) {
      _showPlayerToast('登录后才能发送弹幕');
      return;
    }
    switch (owner.sendLocal(text, settings: settings)) {
      case LocalDanmakuSendResult.disabled:
        _showPlayerToast('请先在弹幕设置中启用弹幕');
      case LocalDanmakuSendResult.blocked:
        _showPlayerToast('这条弹幕包含了你设置的屏蔽词');
      case LocalDanmakuSendResult.accepted:
        try {
          final comment = await ref
              .read(animeControllerProvider.notifier)
              .publishDanmaku(
                subject: widget.request.subject,
                episode: _episode,
                position: _position,
                text: value,
              );
          if (!_ownsDanmaku(owner)) return;
          owner.addRemoteComment(comment);
          _showPlayerToast('弹幕已发送');
        } catch (error) {
          if (!_ownsDanmaku(owner)) return;
          final reason = error is AccountException
              ? error.message
              : _friendlyPlaybackError(error);
          _showPlayerToast('发送失败：$reason');
        }
      case LocalDanmakuSendResult.empty:
        break;
    }
  }

  Future<void> _deleteDanmaku(
    DanmakuController owner,
    DanmakuComment comment,
  ) async {
    if (!_ownsDanmaku(owner)) return;
    try {
      await ref.read(animeControllerProvider.notifier).deleteDanmaku(comment);
      if (!_ownsDanmaku(owner)) return;
      owner.removeRemoteComment(comment.id, provider: comment.provider);
      _showPlayerToast('弹幕已删除');
    } catch (error) {
      if (!_ownsDanmaku(owner)) return;
      final reason = error is AccountException
          ? error.message
          : _friendlyPlaybackError(error);
      _showPlayerToast('删除失败：$reason');
    }
  }

  bool _acceptWebEvent(int generation, {bool afterFrame = false}) =>
      _acceptsMedia &&
      webPlaybackEventIsCurrent(
        eventGeneration: generation,
        currentGeneration: _openLineSerial,
      ) &&
      (!afterFrame ||
          webPlaybackHasFirstFrame(
            eventGeneration: generation,
            presentedGeneration: _sessionController.state.presentedGeneration,
          ));

  void _handleWebReady(int playbackGeneration) {
    if (!_acceptWebEvent(playbackGeneration) || _hasFrame) return;
    final current = _line;
    if (current == null) return;
    _webVideo.cancelStartupWatchdog();
    _completeFirstFrame(current);
  }

  void _handleWebError(int playbackGeneration) {
    if (!_acceptWebEvent(playbackGeneration)) return;
    final current = _line;
    if (current != null) {
      _handleRuntimeLineFailure(
        current,
        message: '这条线路在浏览器里打不开，可能是网络限制或对方不允许直接播放。',
      );
    }
  }

  void _handleWebPosition(int playbackGeneration, Duration value) {
    if (!_acceptWebEvent(playbackGeneration, afterFrame: true) ||
        value.isNegative) {
      return;
    }
    _notePlaybackProgress(value);
    _position = value;
    _timelineRevision.value++;
    _applyEpisodeSkips();
    _maybeRefreshNextEpisodePrefetch();
  }

  void _handleWebDuration(int playbackGeneration, Duration value) {
    if (!_acceptWebEvent(playbackGeneration) || value.isNegative) return;
    setState(() => _duration = value);
    _syncSkipDuration();
  }

  void _handleWebPlaying(int playbackGeneration, bool value) {
    if (!_acceptWebEvent(playbackGeneration) ||
        _playing == value ||
        !webPlaybackShouldApplyPlayingUpdate(
          loading: _loadingLine,
          playing: value,
        )) {
      return;
    }
    _applyPlaying(value);
  }

  // Native and browser events have already passed their platform's ownership
  // check. Only a user command changes the playback intent.
  void _applyPlaying(bool value) {
    if (value && !_wantsPlay) {
      unawaited(_applyIntent());
      return;
    }
    _sessionController.dispatch(
      PlaybackSessionEvent.playbackStateChanged(value),
    );
    setState(() => _playing = value);
    _resetPlaybackStallWatchdog(
      grace: value ? const Duration(seconds: 2) : Duration.zero,
    );
    if (value) {
      _checkResumedTail();
      _scheduleControlsHide();
      if (!_usesWebPlayer) _scheduleSingleBackupLookup();
    } else {
      _recoveryController.clearNativeUnderrun();
      _gestureController.cancelControlsHideTimer();
      _controlsVisible = true;
      unawaited(_persistPlaybackProgress(force: true));
      _recoveryController.cancelBackupLookup();
    }
  }

  void _handleWebEnded(int playbackGeneration) {
    if (!_acceptWebEvent(playbackGeneration, afterFrame: true)) return;
    _handleMediaEnd();
  }

  void _showPlayerToast(String message) {
    if (!mounted || _inPipMode) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }
}

// Created on the first credited picture, shared by retries of the same
// episode and dropped as a unit on account or episode changes.
final class _EpisodeWatch {
  _EpisodeWatch(this.previous);

  Duration? previous;
  Duration watched = Duration.zero;
  bool effective = false;
  bool completed = false;
  DateTime? persistedAt;
  bool persistedAsWatched = false;
}

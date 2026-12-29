import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/data/danmaku_repository.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/subtitles/subtitle_repository.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('native sampled and streamed first frames share completion wiring', () {
    final source = File('lib/src/player/player_page.dart').readAsStringSync();
    final start = source.indexOf('void _confirmNativeFirstFrame(');
    final end = source.indexOf('void _bindPlayer()', start);
    expect(start, isNonNegative);
    expect(end, greaterThan(start));
    final completion = source.substring(start, end);
    expect(completion, contains('_loadingLine = false;'));
    expect(completion, contains('_playbackFailed = false;'));
    expect(completion, contains('_recordFirstFrame(current);'));
    expect(completion, contains('_scheduleNextEpisodePrefetch();'));
    expect(
      source,
      contains('if (reachedFirstFrame) _confirmNativeFirstFrame();'),
    );
    expect(
      source.replaceAll(RegExp(r'\s+'), ' '),
      contains(
        'onFirstFrame: (snapshot) => _confirmNativeFirstFrame(snapshot: snapshot)',
      ),
    );
    final trace = source.substring(
      source.indexOf('void _recordFirstFrame('),
      source.indexOf('void _clearWarmupTransitionState()'),
    );
    expect(trace, contains('_loadEnabledDanmakuAfterFirstFrame();'));
  });

  test('anime controller remains a bounded orchestration surface', () {
    final controller = File('lib/src/data/anime_controller.dart');
    final lines = controller.readAsLinesSync();

    expect(
      lines.length,
      lessThanOrEqualTo(2550),
      reason:
          'Extract new catalog, playback, recommendation, account, or sync '
          'behavior into its existing focused controller instead of growing '
          'AnimeController.',
    );
  });

  test('super-resolution notices stay in the playback settings panel', () {
    final source = File('lib/src/player/player_page.dart').readAsStringSync();
    final surfaceGetter = RegExp(
      r'String\? get _surfaceMessage \{([\s\S]*?)\n  \}',
    ).firstMatch(source);

    expect(surfaceGetter, isNotNull);
    expect(
      surfaceGetter!.group(1),
      isNot(contains('_superResolutionStatusMessage')),
    );
    expect(source, isNot(contains('_showPlayerToast(message);')));
    expect(source, contains('_SuperResolutionPanelNotice(message: notice)'));
  });

  test('episode transitions consume the verified warmup bundle first', () {
    final controllerSource = File(
      'lib/src/data/anime_controller.dart',
    ).readAsStringSync();
    final playerSource = File(
      'lib/src/player/player_page.dart',
    ).readAsStringSync();

    expect(controllerSource, contains('prefetchedWarmupBundleForEpisode('));
    expect(playerSource, contains('buildWarmupTransitionInventory('));
    expect(playerSource, contains('initialLines: preparedLines'));
    expect(
      playerSource,
      contains('PlaybackContinuityTraceEvent.episodeTransitionWarmupHit'),
    );
    expect(
      playerSource,
      contains('PlaybackContinuityTraceEvent.episodeTransitionWarmupMiss'),
    );
    expect(playerSource, contains('_openingWarmupTransitionPrimary'));
    expect(playerSource, contains('warmupFallbackReadyForImmediateRecovery('));
  });

  test('player lifecycle wires the two-stage warmup and cancellation gates', () {
    final playerSource = File(
      'lib/src/player/player_page.dart',
    ).readAsStringSync();

    String section(String start, String end) {
      final startIndex = playerSource.indexOf(start);
      final endIndex = playerSource.indexOf(end, startIndex + start.length);
      expect(startIndex, isNonNegative, reason: 'missing $start');
      expect(endIndex, greaterThan(startIndex), reason: 'missing $end');
      return playerSource.substring(startIndex, endIndex);
    }

    final firstFrame = section(
      'void _recordFirstFrame(',
      'void _clearWarmupTransitionState()',
    ).replaceAll(RegExp(r'\s+'), ' ');
    expect(
      firstFrame,
      contains(
        'current = !_retiredOpen && _inventoryCurrent && _creditsCurrentEpisode;',
      ),
    );
    expect(
      firstFrame,
      contains(
        'if (current && _currentSettings.rememberLine && '
        '!_lineController.hasEditionConflict(line))',
      ),
    );
    expect(firstFrame, contains('_scheduleNextEpisodePrefetch();'));

    final schedule = section(
      'void _scheduleNextEpisodePrefetch()',
      'void _startNextEpisodePrefetch(',
    );
    expect(
      schedule,
      contains('_nextEpisodeWarmupCoordinator.scheduleInitial('),
    );
    expect(schedule, contains('_currentSettings.rememberLine &&'));
    expect(schedule, contains('_playing &&'));
    expect(schedule, contains('!_buffering &&'));

    final refresh = section(
      'void _maybeRefreshNextEpisodePrefetch()',
      'void _cancelNextEpisodePrefetch(',
    );
    expect(
      refresh,
      contains('_nextEpisodeWarmupCoordinator.requestNearTransitionRefresh('),
    );
    expect(refresh, contains('_startNextEpisodePrefetch(forceRefresh: true)'));

    final recovery = section('void _beginPlaybackRecovery(', 'void dispose()');
    expect(recovery, contains('_resetNextEpisodePrefetch();'));

    final episodeChange = section(
      'void _selectEpisode(',
      'Future<void> _stopAndResolveSelectedEpisode(',
    );
    expect(episodeChange, contains('_resetNextEpisodePrefetch('));
    expect(
      episodeChange.replaceAll(RegExp(r'\s+'), ' '),
      contains(
        'keepOpening: mayReuse && next != null && '
        '_episodeKeyFor(episode) == _episodeKeyFor(next)',
      ),
    );
    final reset = section(
      'void _cancelNextEpisodePrefetch(',
      'void _beginPlaybackRecovery(',
    );
    expect(
      reset,
      contains('if (!keepOpening) _nativeVideo.cancelNextOpening();'),
    );
    expect(reset, contains('_nativeVideo.cancelNextIndex();'));
    expect(reset, contains('token.cancel();'));
    expect(reset, contains('_nextEpisodeWarmupCoordinator.reset();'));

    final lineChange = section(
      'void _selectLine(',
      'Future<void> _pickLocalPlaybackFile()',
    );
    expect(lineChange, contains('_resetNextEpisodePrefetch();'));

    final dispose = section(
      'void dispose()',
      'void didChangeAppLifecycleState(',
    );
    expect(dispose, contains('_cancelNextEpisodePrefetch();'));
  });

  test('continuity telemetry uses the constrained event registry', () {
    final playerSource = File(
      'lib/src/player/player_page.dart',
    ).readAsStringSync();
    final traceSource = File(
      'lib/src/player/playback_performance_trace.dart',
    ).readAsStringSync();

    expect(playerSource, contains('_playbackTrace.recordContinuity('));
    for (final event in <String>[
      'next_warmup_started',
      'next_warmup_primary_ready',
      'next_warmup_fallback_ready',
      'next_warmup_refresh_started',
      'next_warmup_refresh_completed',
      'next_warmup_failed',
      'next_warmup_cancelled',
      'episode_transition_warmup_hit',
      'episode_transition_warmup_miss',
      'episode_transition_primary_open',
      'episode_transition_primary_failed',
      'episode_transition_fallback_hit',
      'episode_transition_fallback_failed',
    ]) {
      expect(traceSource, contains("'$event'"));
    }
  });

  test(
    'playback source framework returns lines for one episode only',
    () async {
      const subject = AnimeSubject(
        id: 1,
        title: '测试番剧',
        originalTitle: 'Test Anime',
        summary: 'summary',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'TV',
        language: '日语',
        region: '日本',
        status: '全12集',
        categories: [AnimeCategory(name: '动画')],
        tags: [AnimeTag(name: 'TV')],
        totalEpisodes: 12,
      );
      const episode = AnimeEpisode(
        id: 101,
        subjectId: 1,
        number: 1,
        title: '',
        airdate: '2026-01-01',
        duration: '24:00',
        description: '第一集',
      );

      final lines = await const EmptyPlaybackSourceRepository().linesForEpisode(
        subject,
        episode,
      );

      expect(lines, hasLength(1));
      expect(lines.single.episodeId, episode.id);
      expect(lines.single.available, isFalse);
      expect(lines.single.message, '暂时没有可用的播放地址。');
    },
  );

  test(
    'subtitle and danmaku repositories handle unavailable sources without keys',
    () async {
      const subject = AnimeSubject(
        id: 1,
        title: '测试番剧',
        originalTitle: 'Test Anime',
        summary: 'summary',
        coverUrl: null,
        bannerUrl: null,
        date: '2026-01-01',
        platform: 'TV',
        language: '日语',
        region: '日本',
        status: '全12集',
        categories: [AnimeCategory(name: '动画')],
        tags: [AnimeTag(name: 'TV')],
        totalEpisodes: 12,
      );
      const episode = AnimeEpisode(
        id: 101,
        subjectId: 1,
        number: 1,
        title: '',
        airdate: '2026-01-01',
        duration: '24:00',
        description: '第一集',
      );

      const settings = ExternalServiceSettings(
        playbackBackendEnabled: true,
        dandanplayDanmakuEnabled: false,
      );
      final paths = <String>[];
      var authenticated = false;
      final client = MockClient((request) async {
        paths.add(request.url.path);
        authenticated |= request.headers.containsKey('authorization');
        if (request.url.path.endsWith('/subtitles/search')) {
          return http.Response('', 503);
        }
        if (request.url.path.endsWith('/nav')) {
          return http.Response('{"code":-101}', 200);
        }
        return http.Response('{"code":0,"data":{"result":[]}}', 200);
      });
      final subtitles = SubtitleRepository(settings, client: client);
      final danmaku = DanmakuRepository(
        client: client,
        officialClient: MockClient(
          (_) async => http.Response('{"comments":[]}', 200),
        ),
      );
      addTearDown(subtitles.dispose);
      addTearDown(danmaku.close);
      final search = await subtitles.search(subject, episode, 'ja');
      final timeline = await danmaku.timelineForEpisode(
        subject,
        episode,
        settings,
      );
      expect(paths, contains(endsWith('/subtitles/search')));
      expect(paths, contains(endsWith('/search/type')));
      expect(authenticated, isFalse);
      expect(search.status, 'provider_unavailable');
      expect(search.candidates, isEmpty);
      final source = timeline.sources.singleWhere(
        (s) => s.provider == 'Bilibili',
      );
      expect(source.available, isFalse);
      expect(source.message, isNotEmpty);
      expect(timeline.comments, isEmpty);
    },
  );

  test('external service settings keep third-party tokens out of JSON', () {
    const settings = ExternalServiceSettings();
    final json = settings.toJson();

    expect(settings.mediaMetadataEnabled, isTrue);
    expect(settings.mediaMetadataProvider, 'TMDB + Cinemeta + TVMaze');
    expect(settings.tmdbEnabled, isTrue);
    expect(settings.cinemetaEnabled, isTrue);
    expect(settings.watchHubEnabled, isFalse);
    expect(settings.peerTubeEnabled, isTrue);
    expect(settings.wikimediaCommonsEnabled, isTrue);
    expect(settings.publicCollectionSyncEnabled, isTrue);
    expect(settings.bilibiliSubtitleEnabled, isTrue);
    expect(settings.dandanplayDanmakuEnabled, isTrue);
    expect(settings.bilibiliDanmakuEnabled, isTrue);
    expect(json, contains('dandanplayDanmakuEnabled'));
    expect(json, isNot(contains('dandanplayAppId')));
    expect(json, isNot(contains('dandanplayAppSecret')));
    expect(json, contains('cinemetaEnabled'));
    expect(json, contains('watchHubEnabled'));
    expect(json['watchHubEnabled'], isFalse);
    expect(json, contains('peerTubeEnabled'));
    expect(json, contains('wikimediaCommonsEnabled'));
    expect(json['tmdbEnabled'], isTrue);
    expect(json, isNot(contains('tmdbLanguage')));
    expect(json, isNot(contains('tmdbToken')));
    expect(json, isNot(contains('tmdbApiKey')));
    expect(json, isNot(contains('traktEnabled')));
    expect(json, isNot(contains('openSubtitlesEnabled')));
    expect(json, isNot(contains('dandanplayEnabled')));

    final migrated = ExternalServiceSettings.fromJson({
      ...json,
      'watchHubEnabled': true,
    });
    expect(migrated.watchHubEnabled, isFalse);
  });

  test('danmaku defaults on without overriding saved display preferences', () {
    expect(const DanmakuSettings().enabled, isTrue);
    expect(DanmakuSettings.fromJson(const {}).enabled, isTrue);
    expect(DanmakuSettings.fromJson(const {'enabled': false}).enabled, isFalse);
    expect(DanmakuSettings.fromJson(const {'enabled': true}).enabled, isTrue);
  });

  test('playback settings persist shortcut configuration', () {
    const settings = PlaybackSettings(
      superResolution: true,
      keyboardShortcutsEnabled: false,
      shortcutPlayPause: false,
      shortcutSeek: false,
      shortcutVolume: false,
      shortcutFullscreen: false,
      shortcutMute: false,
      shortcutReload: false,
    );

    final json = settings.toJson();
    final restored = PlaybackSettings.fromJson(json);

    expect(restored.superResolution, isTrue);
    expect(restored.keyboardShortcutsEnabled, isFalse);
    expect(restored.shortcutPlayPause, isFalse);
    expect(restored.shortcutSeek, isFalse);
    expect(restored.shortcutVolume, isFalse);
    expect(restored.shortcutFullscreen, isFalse);
    expect(restored.shortcutMute, isFalse);
    expect(restored.shortcutReload, isFalse);
  });

  test(
    'default repository ships empty and executes enabled extra rules per category',
    () async {
      const emptyRepo = RulePluginRepository();
      expect(emptyRepo.allRules, isEmpty);
      expect(emptyRepo.defaultState().installedIds, isEmpty);

      final animeRule = _animekoLookupRule(
        id: 'fixture:anime:1',
        name: 'Anime Fixture',
        host: 'anime.fixture.example',
        priority: 1,
      );
      final seriesRule = _animekoLookupRule(
        id: 'fixture:series:1',
        name: 'Series Fixture',
        host: 'series.fixture.example',
        priority: 1,
        contentType: RuleContentType.series,
      );
      final movieRule = _animekoLookupRule(
        id: 'fixture:movie:1',
        name: 'Movie Fixture',
        host: 'movie.fixture.example',
        priority: 1,
        contentType: RuleContentType.movie,
      );
      final all = [animeRule, seriesRule, movieRule];
      final repository = RulePluginRepository(extraRules: all);
      final state = RulePluginState(
        installedIds: {for (final r in all) r.id},
        enabledIds: {for (final r in all) r.id},
        approvedPermissionDigests: {
          for (final r in all) r.id: r.effectiveManifest.permissionDigest,
        },
        customRules: all,
      );
      final source = RulePlaybackSourceRepository(
        repository: repository,
        ruleState: state,
        resolver: RulePlaybackResolver(
          client: MockClient((_) async => http.Response('not found', 404)),
        ),
      );
      const episode = AnimeEpisode(
        id: 101,
        subjectId: 1,
        number: 1,
        title: '',
        airdate: '2026-01-01',
        duration: '24:00',
        description: '第一集',
      );

      final animeLines = await source.linesForEpisode(_animeSubject, episode);
      final seriesLines = await source.linesForEpisode(_seriesSubject, episode);
      final movieLines = await source.linesForEpisode(_movieSubject, episode);

      expect(repository.rulesFor(RuleContentType.anime), hasLength(1));
      expect(repository.rulesFor(RuleContentType.series), hasLength(1));
      expect(repository.rulesFor(RuleContentType.movie), hasLength(1));
      expect(animeLines, isNotEmpty);
      expect(seriesLines, isNotEmpty);
      expect(movieLines, isNotEmpty);
    },
  );

  test('rule importer persists user repository rules as real plugins', () {
    final bundle = const RuleImporter().importFromText('''
{
  "name": "测试仓库",
  "rules": [
    {
      "id": "demo",
      "name": "Demo Rule",
      "source": "custom",
      "contentType": "anime",
      "engine": "native",
      "baseUrl": "https://example.com",
      "searchUrl": "https://example.com/search?wd=@keyword",
      "kazumi": {
        "searchList": "//div",
        "searchName": "//a",
        "searchResult": "//a",
        "chapterRoads": "//ul",
        "chapterResult": "//li/a"
      }
    }
  ]
}
''');
    final repository = RulePluginRepository(extraRules: bundle.rules);

    expect(bundle.name, '测试仓库');
    expect(bundle.rules.single.id, 'custom:demo');
    expect(repository.byId('custom:demo'), isNotNull);
    expect(
      repository.rulesFor(RuleContentType.anime).map((rule) => rule.name),
      contains('Demo Rule'),
    );
  });

  test('rule playback source uses quick and expanded lookup modes', () async {
    final requestedHosts = <String>[];
    final rules = List.generate(
      14,
      (index) => _animekoLookupRule(
        id: 'custom:animeko:bulk$index',
        name: 'Bulk $index',
        host: 'rule$index.example',
        groupId: 'repo:creamycake-css1',
        priority: index,
      ),
    );
    final repository = RulePluginRepository(extraRules: rules);
    final source = RulePlaybackSourceRepository(
      repository: repository,
      ruleState: _approvedRuleState(rules),
      resolver: RulePlaybackResolver(
        client: MockClient((request) async {
          requestedHosts.add(request.url.host);
          return http.Response('not found', 404);
        }),
      ),
    );

    final quickLines = await source.linesForEpisode(_animeSubject, _episode);

    final quickHosts = requestedHosts.toSet().toList(growable: false);
    expect(quickHosts, hasLength(12));
    expect(quickHosts, [
      for (var index = 0; index < 12; index++) 'rule$index.example',
    ]);
    expect(
      quickLines.map((line) => line.providerName),
      isNot(contains('Bulk 12')),
    );

    requestedHosts.clear();
    final expandedLines = await source.linesForEpisodeMode(
      _animeSubject,
      _episode,
      expandAll: true,
    );

    final expandedHosts = requestedHosts.toSet().toList(growable: false);
    expect(expandedHosts, hasLength(14));
    expect(expandedHosts, [
      for (var index = 0; index < 14; index++) 'rule$index.example',
    ]);
    expect(expandedHosts.last, 'rule13.example');
    expect(expandedLines.map((line) => line.providerName), contains('Bulk 13'));
  });

  test(
    'quick lookup preserves per-group fairness when multiple subscriptions compete',
    () async {
      final requestedHosts = <String>[];
      final rules = [
        for (var index = 0; index < 8; index++)
          _animekoLookupRule(
            id: 'custom:animeko:groupA-$index',
            name: 'Group A $index',
            host: 'groupa-$index.example',
            groupId: 'repo:group-a',
            priority: index,
          ),
        for (var index = 0; index < 8; index++)
          _animekoLookupRule(
            id: 'custom:animeko:groupB-$index',
            name: 'Group B $index',
            host: 'groupb-$index.example',
            groupId: 'repo:group-b',
            priority: 100 + index,
          ),
      ];
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: RulePlaybackResolver(
          client: MockClient((request) async {
            requestedHosts.add(request.url.host);
            return http.Response('not found', 404);
          }),
        ),
      );

      await source.linesForEpisode(_animeSubject, _episode);

      final hosts = requestedHosts.toSet();
      expect(hosts, hasLength(12));
      expect(hosts.where((h) => h.startsWith('groupa-')), hasLength(6));
      expect(hosts.where((h) => h.startsWith('groupb-')), hasLength(6));
    },
  );

  test(
    'rule playback source puts the remembered provider inside quick lookup',
    () async {
      final requestedHosts = <String>[];
      final rules = List.generate(
        14,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:preferred-$index',
          name: 'Preferred $index',
          host: 'preferred-$index.example',
          groupId: 'repo:preferred',
          priority: index,
        ),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: RulePlaybackResolver(
          client: MockClient((request) async {
            requestedHosts.add(request.url.host);
            return http.Response('not found', 404);
          }),
        ),
      );

      await source.linesForEpisodeWithPreferredProvider(
        _animeSubject,
        _episode,
        preferredProviderId: rules.last.id,
      );

      expect(requestedHosts, contains('preferred-13.example'));
    },
  );

  test(
    'provider-aware warmup lets verified fallback finish before a slow preferred provider',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final preferred = _animekoLookupRule(
        id: 'custom:animeko:warmup-preferred-slow',
        name: 'Warmup preferred',
        host: 'warmup-preferred.example',
        groupId: 'warmup:preferred',
        priority: 0,
      );
      final fallback = _animekoLookupRule(
        id: 'custom:animeko:warmup-fallback-fast',
        name: 'Warmup fallback',
        host: 'warmup-fallback.example',
        groupId: 'warmup:fallback',
        priority: 1,
      );
      final resolver = _ProviderAwareRulePlaybackResolver(
        delays: {
          preferred.id: const Duration(milliseconds: 120),
          fallback.id: const Duration(milliseconds: 10),
        },
        availableRuleIds: {preferred.id, fallback.id},
        preferredProviderId: preferred.id,
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [preferred, fallback]),
        ruleState: _approvedRuleState([preferred, fallback]),
        resolver: resolver,
        cacheNamespace: 'provider-aware-independent-results',
      );

      var preferredCompleted = false;
      final preferredFuture = source
          .verifiedLinesForProvider(
            _animeSubject,
            _episode,
            providerId: preferred.id,
          )
          .then((lines) {
            preferredCompleted = true;
            return lines;
          });
      final fallbackFuture = source.verifiedFallbackLinesExcludingProvider(
        _animeSubject,
        _episode,
        excludedProviderId: preferred.id,
      );

      final fallbackLines = await fallbackFuture;
      expect(preferredCompleted, isFalse);
      expect(fallbackLines, hasLength(1));
      expect(fallbackLines.single.providerId, fallback.id);
      final preferredLines = await preferredFuture;
      expect(preferredLines, hasLength(1));
      expect(preferredLines.single.providerId, preferred.id);
      for (final line in <PlaybackLine>[...preferredLines, ...fallbackLines]) {
        expect(line.available, isTrue);
        expect(line.clientVerified || line.serverVerified, isTrue);
      }
    },
  );

  test(
    'provider-aware warmup partitions rules and bounds verified fallback work',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rules = List.generate(
        8,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:provider-aware-$index',
          name: 'Provider aware $index',
          host: 'provider-aware-$index.example',
          groupId: 'provider-aware-group:$index',
          priority: index,
        ),
      );
      final preferred = rules.first;
      final verifiedFallback = rules[5];
      final resolver = _ProviderAwareRulePlaybackResolver(
        delays: {
          preferred.id: const Duration(milliseconds: 80),
          for (final rule in rules.skip(1).take(4))
            rule.id: const Duration(milliseconds: 25),
          verifiedFallback.id: const Duration(milliseconds: 5),
          for (final rule in rules.skip(6))
            rule.id: const Duration(milliseconds: 80),
        },
        availableRuleIds: {preferred.id, verifiedFallback.id},
        preferredProviderId: preferred.id,
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        cacheNamespace: 'provider-aware-partition',
      );

      final results = await Future.wait(<Future<List<PlaybackLine>>>[
        source.verifiedLinesForProvider(
          _animeSubject,
          _episode,
          providerId: preferred.id,
        ),
        source.verifiedFallbackLinesExcludingProvider(
          _animeSubject,
          _episode,
          excludedProviderId: preferred.id,
        ),
      ]);

      expect(results.first.single.providerId, preferred.id);
      expect(results.last, hasLength(1));
      expect(results.last.single.providerId, verifiedFallback.id);
      expect(resolver.maxFallbackActive, lessThanOrEqualTo(4));
      expect(resolver.callCounts[preferred.id], 1);
      expect(resolver.callCounts.values, everyElement(lessThanOrEqualTo(1)));
      // Startup still verifies media, but does not expand every road for metadata.
      expect(resolver.verifyPlayableCalls, everyElement(isFalse));
    },
  );

  test(
    'provider-aware lookup resolves enabled extra rules by provider id',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final preferred = _animekoLookupRule(
        id: 'fixture:anime:preferred',
        name: 'Preferred Anime',
        host: 'preferred.anime.example',
        priority: 1,
      );
      final fallback = _animekoLookupRule(
        id: 'fixture:anime:fallback',
        name: 'Fallback Anime',
        host: 'fallback.anime.example',
        priority: 2,
      );
      final inventory = RulePluginRepository(extraRules: [preferred, fallback]);
      final state = RulePluginState(
        installedIds: {preferred.id, fallback.id},
        enabledIds: {preferred.id, fallback.id},
        approvedPermissionDigests: {
          preferred.id: preferred.effectiveManifest.permissionDigest,
          fallback.id: fallback.effectiveManifest.permissionDigest,
        },
        customRules: [preferred, fallback],
      );
      final resolver = _ProviderAwareRulePlaybackResolver(
        delays: <String, Duration>{
          preferred.id: Duration.zero,
          fallback.id: Duration.zero,
        },
        availableRuleIds: <String>{preferred.id, fallback.id},
        preferredProviderId: preferred.id,
      );
      final source = RulePlaybackSourceRepository(
        repository: inventory,
        ruleState: state,
        resolver: resolver,
        cacheNamespace: 'provider-aware-built-ins',
      );

      expect(
        source.canResolveProvider(_animeSubject, providerId: preferred.id),
        isTrue,
      );
      final preferredLines = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: preferred.id,
      );
      final fallbackLines = await source.verifiedFallbackLinesExcludingProvider(
        _animeSubject,
        _episode,
        excludedProviderId: preferred.id,
      );

      expect(preferredLines.single.providerId, preferred.id);
      expect(fallbackLines.single.providerId, fallback.id);

      final disabledState = state.copyWith(
        enabledIds: <String>{...state.enabledIds}..remove(preferred.id),
      );
      final disabledSource = RulePlaybackSourceRepository(
        repository: inventory,
        ruleState: disabledState,
        resolver: resolver,
        cacheNamespace: 'provider-aware-disabled-built-in',
      );
      final callsBeforeDisabledLookup = resolver.calls.length;
      expect(
        disabledSource.canResolveProvider(
          _animeSubject,
          providerId: preferred.id,
        ),
        isFalse,
      );
      expect(
        await disabledSource.verifiedLinesForProvider(
          _animeSubject,
          _episode,
          providerId: preferred.id,
        ),
        isEmpty,
      );
      expect(resolver.calls, hasLength(callsBeforeDisabledLookup));
    },
  );

  test(
    'real rule probe remains verified through provider-aware filtering and force refresh',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rule = _animekoLookupRule(
        id: 'custom:animeko:real-provider-refresh',
        name: 'Real provider refresh',
        host: 'rule-refresh.example',
        groupId: 'real-provider-refresh',
        priority: 0,
      );
      var playPageRequests = 0;
      final requestedUris = <Uri>[];
      final resolver = RulePlaybackResolver(
        client: MockClient((request) async {
          requestedUris.add(request.url);
          switch (request.url.path) {
            case '/search':
              return http.Response.bytes(
                utf8.encode(
                  '<div class="result"><a title="${_animeSubject.title}" '
                  'href="/detail">${_animeSubject.title}</a></div>',
                ),
                200,
                headers: const <String, String>{
                  'content-type': 'text/html; charset=utf-8',
                },
              );
            case '/detail':
              return http.Response.bytes(
                utf8.encode(
                  '<div class="playlist"><a href="/play/1">1</a></div>',
                ),
                200,
                headers: const <String, String>{
                  'content-type': 'text/html; charset=utf-8',
                },
              );
            case '/play/1':
              playPageRequests++;
              return http.Response.bytes(
                utf8.encode(
                  '<script>window.player={url:'
                  '"https://rule-refresh.example/video-$playPageRequests.mp4"};'
                  '</script>',
                ),
                200,
                headers: const <String, String>{
                  'content-type': 'text/html; charset=utf-8',
                },
              );
            case '/video-1.mp4':
            case '/video-2.mp4':
              return http.Response.bytes(
                <int>[
                  0,
                  0,
                  0,
                  24,
                  ...ascii.encode('ftyp'),
                  ...List<int>.filled(16, 0),
                ],
                206,
                headers: const <String, String>{
                  'content-type': 'video/mp4',
                  'content-range': 'bytes 0-23/24',
                },
              );
          }
          return http.Response('not found', 404);
        }),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: <RulePlugin>[rule]),
        ruleState: _approvedRuleState(<RulePlugin>[rule]),
        resolver: resolver,
        cacheNamespace: 'real-provider-refresh',
      );

      final first = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );
      final cached = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );
      final refreshed = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
        forceRefresh: true,
      );

      expect(first, isNotEmpty, reason: 'requests: $requestedUris');
      expect(first.single.clientVerified, isTrue);
      expect(cached.single.url, endsWith('/video-1.mp4'));
      expect(refreshed.single.url, endsWith('/video-2.mp4'));
      expect(refreshed.single.clientVerified, isTrue);
      expect(playPageRequests, 2);
    },
  );

  test('force refresh replaces a stale-soon rule cache entry', () async {
    RulePlaybackSourceRepository.clearRuntimeCaches();
    addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
    final rule = _animekoLookupRule(
      id: 'custom:animeko:stale-force-refresh',
      name: 'Stale force refresh',
      host: 'stale-force-refresh.example',
      groupId: 'stale-force-refresh',
      priority: 0,
    );
    final resolver = _SequencedVerifiedRulePlaybackResolver(<
      Future<List<PlaybackLine>> Function(
        RulePlugin,
        AnimeSubject,
        AnimeEpisode,
      )
    >[
      (rule, _, episode) async => <PlaybackLine>[
        _verifiedRuleLine(
          rule,
          episode,
          'https://media.example/old.m3u8',
          expiresAt: DateTime.now().add(const Duration(seconds: 10)),
        ),
      ],
      (rule, _, episode) async => <PlaybackLine>[
        _verifiedRuleLine(
          rule,
          episode,
          'https://media.example/fresh.m3u8',
          expiresAt: DateTime.now().add(const Duration(minutes: 10)),
        ),
      ],
    ]);
    final source = RulePlaybackSourceRepository(
      repository: RulePluginRepository(extraRules: <RulePlugin>[rule]),
      ruleState: _approvedRuleState(<RulePlugin>[rule]),
      resolver: resolver,
      cacheNamespace: 'stale-force-refresh',
    );

    final old = await source.verifiedLinesForProvider(
      _animeSubject,
      _episode,
      providerId: rule.id,
    );
    final cachedOld = await source.verifiedLinesForProvider(
      _animeSubject,
      _episode,
      providerId: rule.id,
    );
    final fresh = await source.verifiedLinesForProvider(
      _animeSubject,
      _episode,
      providerId: rule.id,
      forceRefresh: true,
    );
    final cachedFresh = await source.verifiedLinesForProvider(
      _animeSubject,
      _episode,
      providerId: rule.id,
    );

    expect(old.single.url, endsWith('/old.m3u8'));
    expect(cachedOld.single.url, endsWith('/old.m3u8'));
    expect(fresh.single.url, endsWith('/fresh.m3u8'));
    expect(cachedFresh.single.url, endsWith('/fresh.m3u8'));
    expect(resolver.calls, 2);
  });

  test(
    'late pre-refresh rule result cannot overwrite the refreshed cache',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rule = _animekoLookupRule(
        id: 'custom:animeko:late-force-refresh',
        name: 'Late force refresh',
        host: 'late-force-refresh.example',
        groupId: 'late-force-refresh',
        priority: 0,
      );
      final oldResult = Completer<List<PlaybackLine>>();
      final resolver = _SequencedVerifiedRulePlaybackResolver(<
        Future<List<PlaybackLine>> Function(
          RulePlugin,
          AnimeSubject,
          AnimeEpisode,
        )
      >[
        (_, _, _) => oldResult.future,
        (rule, _, episode) async => <PlaybackLine>[
          _verifiedRuleLine(
            rule,
            episode,
            'https://media.example/fresh-first.m3u8',
          ),
        ],
      ]);
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: <RulePlugin>[rule]),
        ruleState: _approvedRuleState(<RulePlugin>[rule]),
        resolver: resolver,
        cacheNamespace: 'late-force-refresh',
      );

      final oldLookup = source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );
      await resolver.firstCall.future;
      final fresh = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
        forceRefresh: true,
      );
      oldResult.complete(<PlaybackLine>[
        _verifiedRuleLine(
          rule,
          _episode,
          'https://media.example/late-old.m3u8',
        ),
      ]);
      final lateOld = await oldLookup;
      final cached = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );

      expect(fresh.single.url, endsWith('/fresh-first.m3u8'));
      expect(lateOld.single.url, endsWith('/late-old.m3u8'));
      expect(cached.single.url, endsWith('/fresh-first.m3u8'));
      expect(resolver.calls, 2);
    },
  );

  test(
    'force refresh invalidates every cached title alias for the episode',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rule = _animekoLookupRule(
        id: 'custom:animeko:title-alias-refresh',
        name: 'Title alias refresh',
        host: 'title-alias-refresh.example',
        groupId: 'title-alias-refresh',
        priority: 0,
      );
      final resolver = _SequencedVerifiedRulePlaybackResolver(<
        Future<List<PlaybackLine>> Function(
          RulePlugin,
          AnimeSubject,
          AnimeEpisode,
        )
      >[
        (rule, _, episode) async => <PlaybackLine>[
          _verifiedRuleLine(
            rule,
            episode,
            'https://media.example/title-a-old.m3u8',
          ),
        ],
        (_, _, _) async => const <PlaybackLine>[],
        (rule, _, episode) async => <PlaybackLine>[
          _verifiedRuleLine(
            rule,
            episode,
            'https://media.example/title-a-new.m3u8',
          ),
        ],
      ]);
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: <RulePlugin>[rule]),
        ruleState: _approvedRuleState(<RulePlugin>[rule]),
        resolver: resolver,
        cacheNamespace: 'title-alias-refresh',
      );
      final enrichedTitle = AnimeSubject.fromJson(<String, dynamic>{
        ..._animeSubject.toJson(),
        'title': '${_animeSubject.title} enriched',
      });

      final old = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );
      final unavailableRefresh = await source.verifiedLinesForProvider(
        enrichedTitle,
        _episode,
        providerId: rule.id,
        forceRefresh: true,
      );
      final afterRefresh = await source.verifiedLinesForProvider(
        _animeSubject,
        _episode,
        providerId: rule.id,
      );

      expect(old.single.url, endsWith('/title-a-old.m3u8'));
      expect(unavailableRefresh, isEmpty);
      expect(afterRefresh.single.url, endsWith('/title-a-new.m3u8'));
      expect(resolver.calls, 3);
    },
  );

  test(
    'one force-refresh operation clears shared resolver caches only once',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final preferred = _animekoLookupRule(
        id: 'custom:animeko:single-clear-preferred',
        name: 'Single clear preferred',
        host: 'single-clear-preferred.example',
        groupId: 'single-clear-preferred',
        priority: 0,
      );
      final fallback = _animekoLookupRule(
        id: 'custom:animeko:single-clear-fallback',
        name: 'Single clear fallback',
        host: 'single-clear-fallback.example',
        groupId: 'single-clear-fallback',
        priority: 1,
      );
      final resolver = _ProviderAwareRulePlaybackResolver(
        delays: <String, Duration>{
          preferred.id: Duration.zero,
          fallback.id: Duration.zero,
        },
        availableRuleIds: <String>{preferred.id, fallback.id},
        preferredProviderId: preferred.id,
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(
          extraRules: <RulePlugin>[preferred, fallback],
        ),
        ruleState: _approvedRuleState(<RulePlugin>[preferred, fallback]),
        resolver: resolver,
        cacheNamespace: 'single-clear-force-refresh',
      );
      final operationToken = RulePlaybackCancellationToken();

      final results = await Future.wait(<Future<List<PlaybackLine>>>[
        source.verifiedLinesForProvider(
          _animeSubject,
          _episode,
          providerId: preferred.id,
          forceRefresh: true,
          cancellationToken: operationToken,
        ),
        source.verifiedFallbackLinesExcludingProvider(
          _animeSubject,
          _episode,
          excludedProviderId: preferred.id,
          forceRefresh: true,
          cancellationToken: operationToken,
        ),
      ]);

      expect(results, everyElement(isNotEmpty));
      expect(resolver.clearCacheCalls, 1);
      operationToken.cancel();
    },
  );

  test(
    'provider-aware cancellation returns promptly and rejects a late verified result',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rule = _animekoLookupRule(
        id: 'custom:animeko:provider-aware-cancel',
        name: 'Provider aware cancel',
        host: 'provider-aware-cancel.example',
        groupId: 'provider-aware-cancel',
        priority: 0,
      );
      final delays = <String, Duration>{
        rule.id: const Duration(milliseconds: 600),
      };
      final resolver = _ProviderAwareRulePlaybackResolver(
        delays: delays,
        availableRuleIds: {rule.id},
        preferredProviderId: 'custom:animeko:remembered-provider',
        completeAfterCancellation: true,
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: _approvedRuleState([rule]),
        resolver: resolver,
        cacheNamespace: 'provider-aware-cancellation',
      );
      final cancellationToken = RulePlaybackCancellationToken();
      final stopwatch = Stopwatch()..start();

      final lookup = source.verifiedFallbackLinesExcludingProvider(
        _animeSubject,
        _episode,
        excludedProviderId: 'custom:animeko:remembered-provider',
        cancellationToken: cancellationToken,
      );
      await resolver.firstCall.future.timeout(const Duration(seconds: 1));
      cancellationToken.cancel();
      final cancelledLines = await lookup.timeout(
        const Duration(milliseconds: 300),
      );
      stopwatch.stop();

      expect(cancelledLines, isEmpty);
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 300)));
      expect(resolver.cancellationObserved, contains(rule.id));

      await Future<void>.delayed(const Duration(milliseconds: 650));
      delays[rule.id] = Duration.zero;
      final freshLines = await source.verifiedFallbackLinesExcludingProvider(
        _animeSubject,
        _episode,
        excludedProviderId: 'custom:animeko:remembered-provider',
      );
      expect(freshLines.single.providerId, rule.id);
      expect(resolver.callCounts[rule.id], 2);
    },
  );

  test(
    'rule playback source preserves public-only safety through latency copy and cache',
    () async {
      RulePlaybackSourceRepository.clearRuntimeCaches();
      addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
      final rule = _animekoLookupRule(
        id: 'custom:public-only-copy',
        name: 'Public only copy',
        host: 'public-only.example',
        groupId: 'test:public-only-copy',
        priority: 0,
      );
      final repository = RulePluginRepository(extraRules: [rule]);
      final source = RulePlaybackSourceRepository(
        repository: repository,
        ruleState: _approvedRuleState([rule]),
        resolver: _PublicOnlyLineResolver(),
        cacheNamespace: 'test:public-only-copy',
      );

      final first = await source.linesForEpisode(_animeSubject, _episode);
      final cached = await source.linesForEpisode(_animeSubject, _episode);

      expect(first.single.latency, isNotNull);
      expect(first.single.publicHttpOnly, isTrue);
      expect(cached.single.publicHttpOnly, isTrue);
    },
  );

  test(
    'quick rule lookup returns a fast playable line without waiting for slow rules',
    () async {
      final rules = List.generate(
        5,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:quick-performance-$index',
          name: 'Quick performance $index',
          host: 'quick-performance-$index.example',
          groupId: 'group:$index',
          priority: index == 4 ? -100 : index,
          quickSearch: index != 4,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          rules[0].id: const Duration(milliseconds: 600),
          rules[1].id: const Duration(milliseconds: 20),
          rules[2].id: const Duration(milliseconds: 600),
          rules[3].id: const Duration(milliseconds: 600),
          rules[4].id: Duration.zero,
        },
        availableRuleIds: {rules[1].id},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
      );

      final stopwatch = Stopwatch()..start();
      final lines = await source.linesForEpisode(_animeSubject, _episode);
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 500)));
      expect(resolver.calls, hasLength(4));
      expect(resolver.calls, isNot(contains(rules[4].id)));
      expect(resolver.maxActive, 4);
      expect(
        lines.where((line) => line.available).map((line) => line.providerId),
        contains(rules[1].id),
      );

      await Future<void>.delayed(const Duration(milliseconds: 650));
      resolver.calls.clear();
      const nextEpisode = AnimeEpisode(
        id: 102,
        subjectId: 1,
        number: 2,
        title: '',
        airdate: '2026-01-08',
        duration: '24:00',
        description: 'second episode',
      );
      await source.linesForEpisode(_animeSubject, nextEpisode);
      expect(resolver.calls.first, rules[1].id);
      await Future<void>.delayed(const Duration(milliseconds: 650));
    },
  );

  test(
    'quick and expanded rule lookups keep verification caches separate',
    () async {
      final rule = _animekoLookupRule(
        id: 'custom:animeko:verification-cache',
        name: 'Verification cache',
        host: 'verification-cache.example',
        groupId: 'verification-cache',
        priority: 0,
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {rule.id: Duration.zero},
        availableRuleIds: {rule.id},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: _approvedRuleState([rule]),
        resolver: resolver,
      );

      await source.linesForEpisode(_animeSubject, _episode);
      await source.linesForEpisodeMode(
        _animeSubject,
        _episode,
        expandAll: true,
      );

      expect(resolver.calls, [rule.id, rule.id]);
      expect(resolver.verifyPlayableCalls, [false, true]);
    },
  );

  test('rule lookup caches isolate accounts and skip private rules', () async {
    RulePlaybackSourceRepository.clearRuntimeCaches();
    addTearDown(RulePlaybackSourceRepository.clearRuntimeCaches);
    final baseRule = _animekoLookupRule(
      id: 'custom:animeko:account-cache',
      name: 'Account cache',
      host: 'account-cache.example',
      groupId: 'account-cache',
      priority: 0,
    );
    final resolver = _DelayedRulePlaybackResolver(
      delays: {baseRule.id: Duration.zero},
      availableRuleIds: {baseRule.id},
    );

    RulePlaybackSourceRepository sourceFor(
      RulePlugin rule,
      String cacheNamespace,
    ) {
      return RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: _approvedRuleState([rule]),
        resolver: resolver,
        cacheNamespace: cacheNamespace,
      );
    }

    final accountA = sourceFor(baseRule, 'account-a:1');
    await accountA.linesForEpisode(_animeSubject, _episode);
    await accountA.linesForEpisode(_animeSubject, _episode);
    expect(resolver.calls, [baseRule.id]);

    final accountB = sourceFor(baseRule, 'account-b:1');
    await accountB.linesForEpisode(_animeSubject, _episode);
    expect(resolver.calls, [baseRule.id, baseRule.id]);

    final changedConfig = baseRule.copyWith(
      requestHeaders: const {'X-Variant': 'new-config'},
    );
    await sourceFor(
      changedConfig,
      'account-a:1',
    ).linesForEpisode(_animeSubject, _episode);
    expect(resolver.calls, [baseRule.id, baseRule.id, baseRule.id]);

    final privateRule = baseRule.copyWith(
      requestHeaders: const {'Cookie': 'session=private'},
    );
    final privateSource = sourceFor(privateRule, 'account-private:1');
    await privateSource.linesForEpisode(_animeSubject, _episode);
    await privateSource.linesForEpisode(_animeSubject, _episode);
    expect(resolver.calls, [
      baseRule.id,
      baseRule.id,
      baseRule.id,
      baseRule.id,
      baseRule.id,
    ]);
  });

  test('successful episode cache survives Chinese title enrichment', () async {
    final rule = _animekoLookupRule(
      id: 'custom:animeko:title-enrichment-cache',
      name: 'Title enrichment cache',
      host: 'title-enrichment-cache.example',
      groupId: 'title-enrichment-cache',
      priority: 0,
    );
    final resolver = _DelayedRulePlaybackResolver(
      delays: {rule.id: Duration.zero},
      availableRuleIds: {rule.id},
    );
    final source = RulePlaybackSourceRepository(
      repository: RulePluginRepository(extraRules: [rule]),
      ruleState: _approvedRuleState([rule]),
      resolver: resolver,
      cacheNamespace: 'title-enrichment-cache-test',
    );

    await source.linesForEpisode(_animeSubject, _episode);
    await source.linesForEpisode(
      AnimeSubject.fromJson({..._animeSubject.toJson(), 'title': '测试番剧（中文增强）'}),
      _episode,
    );

    expect(resolver.calls, [rule.id]);
  });

  test(
    'quick lookup budget cancels unfinished rule waves instead of caching them',
    () async {
      final rules = List.generate(
        8,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:budget-$index',
          name: 'Budget $index',
          host: 'budget-$index.example',
          groupId: 'budget-group:$index',
          priority: index,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          for (var index = 0; index < rules.length; index++)
            rules[index].id: index < 4
                ? Duration.zero
                : const Duration(milliseconds: 500),
        },
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        quickLookupBudget: const Duration(milliseconds: 120),
      );

      final stopwatch = Stopwatch()..start();
      await source.linesForEpisode(_animeSubject, _episode);
      stopwatch.stop();

      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 350)));
      expect(resolver.calls, hasLength(8));
      expect(resolver.verifyPlayableCalls, everyElement(isFalse));

      await Future<void>.delayed(const Duration(milliseconds: 550));
      resolver.calls.clear();
      resolver.verifyPlayableCalls.clear();
      await source.linesForEpisode(_animeSubject, _episode);
      expect(resolver.calls, [
        rules[4].id,
        rules[5].id,
        rules[6].id,
        rules[7].id,
      ]);
    },
  );

  test(
    'expanded rule lookup scans every rule with bounded concurrency',
    () async {
      final rules = List.generate(
        52,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:expanded-performance-$index',
          name: 'Expanded performance $index',
          host: 'expanded-performance-$index.example',
          groupId: 'expanded-group:$index',
          priority: index,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          for (final rule in rules) rule.id: const Duration(milliseconds: 8),
        },
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
      );

      final lines = await source.linesForEpisodeMode(
        _animeSubject,
        _episode,
        expandAll: true,
      );

      expect(resolver.calls, hasLength(52));
      expect(resolver.maxActive, 6);
      expect(lines, hasLength(52));
      expect(lines.last.providerId, rules.last.id);
    },
  );

  test(
    'progressive lookup emits a fast line before slower sources and completes the inventory',
    () async {
      final rules = List.generate(
        3,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:progressive-$index',
          name: 'Progressive $index',
          host: 'progressive-$index.example',
          groupId: 'progressive-group:$index',
          priority: index,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          rules[0].id: const Duration(milliseconds: 15),
          rules[1].id: const Duration(milliseconds: 90),
          rules[2].id: const Duration(milliseconds: 150),
        },
        availableRuleIds: rules.map((rule) => rule.id).toSet(),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        cacheNamespace: 'progressive-test',
      );
      final updates = <PlaybackLineLookupUpdate>[];
      final stopwatch = Stopwatch()..start();
      Duration? firstUpdateAt;

      await source.lineUpdatesForEpisode(_animeSubject, _episode).listen((
        update,
      ) {
        updates.add(update);
        firstUpdateAt ??= stopwatch.elapsed;
      }).asFuture<void>();
      stopwatch.stop();

      expect(firstUpdateAt, isNotNull);
      expect(firstUpdateAt!, lessThan(const Duration(milliseconds: 80)));
      expect(updates.first.phase, PlaybackLineLookupPhase.discovery);
      expect(updates.first.lines.where((line) => line.available), hasLength(1));
      expect(updates.first.lines.single.latency, isNotNull);
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.lines.where((line) => line.available), hasLength(3));
      expect(resolver.calls, hasLength(6));
      expect(
        resolver.verifyPlayableCalls.where((value) => value),
        hasLength(3),
      );
    },
  );

  test(
    'progressive candidates are checked before a stalled peer finishes discovery',
    () async {
      final rules = List.generate(
        8,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:staggered-$index',
          name: 'Staggered $index',
          host: 'staggered-$index.example',
          groupId: 'staggered:$index',
          priority: index,
        ),
      );
      final blocked = Completer<void>();
      final resolver = _DelayedRulePlaybackResolver(
        delays: const {},
        availableRuleIds: {rules.first.id},
        discoveryGates: {rules[1].id: blocked.future},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        cacheNamespace: 'progressive-staggered-test',
      );
      final validated = Completer<void>();
      final updates = <PlaybackLineLookupUpdate>[];
      final done = source
          .lineUpdatesForEpisode(_animeSubject, _episode)
          .forEach((update) {
            updates.add(update);
            if (update.phase == PlaybackLineLookupPhase.verification &&
                update.resolvedProviderId == rules.first.id &&
                !validated.isCompleted) {
              validated.complete();
            }
          });
      try {
        await validated.future.timeout(const Duration(seconds: 1));
        expect(
          updates.any((u) => u.resolvedProviderId == rules[1].id),
          isFalse,
        );
        expect(updates.last.isComplete, isFalse);
      } finally {
        blocked.complete();
        await done;
      }
      expect(resolver.maxActive, lessThanOrEqualTo(6));
      expect(
        resolver.verifyPlayableCalls.where((flag) => flag),
        hasLength(rules.length),
      );
      expect(updates.last.isComplete, isTrue);
      expect(
        updates.last.lines
            .singleWhere((l) => l.providerId == rules.first.id)
            .available,
        isTrue,
      );
    },
  );

  test(
    'progressive verification removes an optimistic provider result',
    () async {
      final rule = _animekoLookupRule(
        id: 'custom:animeko:progressive-removed',
        name: 'Progressive removed',
        host: 'progressive-removed.example',
        groupId: 'progressive-removed',
        priority: 0,
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {rule.id: Duration.zero},
        availableRuleIds: {rule.id},
        emptyVerifiedRuleIds: {rule.id},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: _approvedRuleState([rule]),
        resolver: resolver,
        cacheNamespace: 'progressive-removal-test',
      );
      final updates = await source
          .lineUpdatesForEpisode(_animeSubject, _episode)
          .toList();

      expect(updates.first.lines.single.providerId, rule.id);
      final verified = updates.firstWhere(
        (update) => update.phase == PlaybackLineLookupPhase.verification,
      );
      expect(verified.resolvedProviderId, rule.id);
      expect(verified.lines, isEmpty);
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.lines, isEmpty);
    },
  );

  test(
    'progressive discovery resumes after short time slices and scans every rule',
    () async {
      final rules = List.generate(
        14,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:progressive-slice-$index',
          name: 'Progressive slice $index',
          host: 'progressive-slice-$index.example',
          groupId: 'progressive-slice-group:$index',
          priority: index,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          for (final rule in rules) rule.id: const Duration(milliseconds: 20),
        },
        availableRuleIds: {rules.last.id},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        progressiveDiscoveryTimeSlice: const Duration(milliseconds: 3),
        progressiveVerificationTimeSlice: const Duration(milliseconds: 3),
        progressiveDiscoveryRuleTimeout: const Duration(milliseconds: 200),
        progressiveVerificationRuleTimeout: const Duration(milliseconds: 200),
        cacheNamespace: 'progressive-slice-test',
      );

      final updates = await source
          .lineUpdatesForEpisode(_animeSubject, _episode)
          .toList();
      final discoveryUpdates = updates
          .where((update) => update.phase == PlaybackLineLookupPhase.discovery)
          .toList(growable: false);
      final discoveryRuleIds = <String>[
        for (var index = 0; index < resolver.calls.length; index++)
          if (!resolver.verifyPlayableCalls[index]) resolver.calls[index],
      ];
      final verifiedRuleIds = <String>[
        for (var index = 0; index < resolver.calls.length; index++)
          if (resolver.verifyPlayableCalls[index]) resolver.calls[index],
      ];

      expect(discoveryUpdates, hasLength(rules.length));
      expect(discoveryUpdates.last.completedRules, rules.length);
      expect(
        discoveryUpdates.map((update) => update.totalRules),
        everyElement(rules.length),
      );
      expect(discoveryRuleIds.toSet(), rules.map((rule) => rule.id).toSet());
      expect(verifiedRuleIds.toSet(), rules.map((rule) => rule.id).toSet());
      expect(resolver.maxActive, 6);
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.completedRules, rules.length);
      expect(updates.last.totalRules, rules.length);
      expect(
        updates.last.lines
            .singleWhere((line) => line.providerId == rules.last.id)
            .available,
        isTrue,
      );
    },
  );

  test(
    'full progressive inventory revisits unavailable providers as well',
    () async {
      final rules = List.generate(
        4,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:progressive-candidates-$index',
          name: 'Progressive candidates $index',
          host: 'progressive-candidates-$index.example',
          groupId: 'progressive-candidates-group:$index',
          priority: index,
        ),
      );
      final candidateIds = {rules[0].id, rules[2].id};
      final resolver = _DelayedRulePlaybackResolver(
        delays: {for (final rule in rules) rule.id: Duration.zero},
        availableRuleIds: candidateIds,
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        cacheNamespace: 'progressive-candidates-test',
      );

      final updates = await source
          .lineUpdatesForEpisode(_animeSubject, _episode)
          .toList();
      final verificationUpdates = updates
          .where(
            (update) => update.phase == PlaybackLineLookupPhase.verification,
          )
          .toList(growable: false);
      final verifiedRuleIds = <String>[
        for (var index = 0; index < resolver.calls.length; index++)
          if (resolver.verifyPlayableCalls[index]) resolver.calls[index],
      ];

      expect(verifiedRuleIds.toSet(), rules.map((rule) => rule.id).toSet());
      expect(verifiedRuleIds, hasLength(rules.length));
      expect(verificationUpdates, hasLength(rules.length));
      expect(
        verificationUpdates.map((update) => update.totalRules),
        everyElement(rules.length),
      );
      expect(verificationUpdates.last.completedRules, rules.length);
      expect(updates.last.isComplete, isTrue);
    },
  );

  test(
    'a discovery timeout stays visible until the full pass recovers',
    () async {
      final rule = _animekoLookupRule(
        id: 'custom:animeko:progressive-timeout',
        name: 'Progressive timeout',
        host: 'progressive-timeout.example',
        groupId: 'progressive-timeout',
        priority: 0,
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {rule.id: const Duration(milliseconds: 60)},
        availableRuleIds: {rule.id},
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: [rule]),
        ruleState: _approvedRuleState([rule]),
        resolver: resolver,
        progressiveDiscoveryTimeSlice: const Duration(milliseconds: 2),
        progressiveDiscoveryRuleTimeout: const Duration(milliseconds: 8),
        cacheNamespace: 'progressive-timeout-test',
      );

      final updates = await source
          .lineUpdatesForEpisode(_animeSubject, _episode)
          .toList();
      final timeoutUpdate = updates.firstWhere(
        (update) => update.phase == PlaybackLineLookupPhase.discovery,
      );
      final timeoutLine = timeoutUpdate.lines.single;

      expect(timeoutUpdate.completedRules, 1);
      expect(timeoutUpdate.totalRules, 1);
      expect(timeoutUpdate.timedOut, isTrue);
      expect(timeoutLine.providerId, rule.id);
      expect(timeoutLine.available, isFalse);
      expect(timeoutLine.url, isNull);
      expect(timeoutLine.message, contains('检索超时'));
      expect(updates.last.isComplete, isTrue);
      expect(updates.last.timedOut, isTrue);
      expect(resolver.verifyPlayableCalls, [false, true]);
      expect(updates.last.lines.single.available, isTrue);
    },
  );

  test('completed rule scan never cancels its caller token', () async {
    final rule = _animekoLookupRule(
      id: 'custom:animeko:caller-token',
      name: 'Caller token',
      host: 'caller-token.example',
      groupId: 'caller-token',
      priority: 0,
    );
    final source = RulePlaybackSourceRepository(
      repository: RulePluginRepository(extraRules: [rule]),
      ruleState: _approvedRuleState([rule]),
      resolver: _DelayedRulePlaybackResolver(
        delays: {rule.id: Duration.zero},
        availableRuleIds: {rule.id},
      ),
      cacheNamespace: 'caller-token-lifetime-test',
    );
    final parent = RulePlaybackCancellationToken();
    final updates = await source
        .lineUpdatesForEpisode(
          _animeSubject,
          _episode,
          cancellationToken: parent,
        )
        .toList();
    expect(updates.last.isComplete, isTrue);
    expect(
      parent.isCancelled,
      isFalse,
      reason:
          'closing this producer must not cancel backend discovery or page scan state',
    );
  });

  test(
    'parent cancellation still stops an owned progressive rule session',
    () async {
      final rules = List.generate(
        10,
        (index) => _animekoLookupRule(
          id: 'custom:animeko:parent-cancel-$index',
          name: 'Parent cancel $index',
          host: 'parent-cancel-$index.example',
          groupId: 'parent-cancel-group:$index',
          priority: index,
        ),
      );
      final resolver = _DelayedRulePlaybackResolver(
        delays: {
          rules.first.id: const Duration(milliseconds: 5),
          for (final rule in rules.skip(1))
            rule.id: const Duration(milliseconds: 100),
        },
        availableRuleIds: rules.map((rule) => rule.id).toSet(),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedRuleState(rules),
        resolver: resolver,
        cacheNamespace: 'parent-cancel-owned-rule-session',
      );
      final parent = RulePlaybackCancellationToken();
      final snapshots = <PlaybackLineLookupUpdate>[];
      var callsAtCancellation = 0;
      await source
          .lineUpdatesForEpisode(
            _animeSubject,
            _episode,
            cancellationToken: parent,
          )
          .forEach((update) {
            snapshots.add(update);
            callsAtCancellation = resolver.calls.length;
            parent.cancel();
          })
          .timeout(const Duration(seconds: 1));
      expect(parent.isCancelled, isTrue);
      expect(snapshots, hasLength(1));
      expect(snapshots.single.isComplete, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(resolver.calls, hasLength(callsAtCancellation));
      expect(resolver.verifyPlayableCalls, everyElement(isFalse));
    },
  );

  test('cancelling progressive lookup stops dispatching new rules', () async {
    final rules = List.generate(
      10,
      (index) => _animekoLookupRule(
        id: 'custom:animeko:cancel-$index',
        name: 'Cancel $index',
        host: 'cancel-$index.example',
        groupId: 'cancel-group:$index',
        priority: index,
      ),
    );
    final resolver = _DelayedRulePlaybackResolver(
      delays: {
        rules.first.id: const Duration(milliseconds: 10),
        for (final rule in rules.skip(1))
          rule.id: const Duration(milliseconds: 120),
      },
      availableRuleIds: rules.map((rule) => rule.id).toSet(),
    );
    final source = RulePlaybackSourceRepository(
      repository: RulePluginRepository(extraRules: rules),
      ruleState: _approvedRuleState(rules),
      resolver: resolver,
      cacheNamespace: 'progressive-cancel-test',
    );
    final firstUpdate = Completer<void>();
    final cancellationToken = RulePlaybackCancellationToken();
    final subscription = source
        .lineUpdatesForEpisode(
          _animeSubject,
          _episode,
          cancellationToken: cancellationToken,
        )
        .listen((_) {
          if (!firstUpdate.isCompleted) firstUpdate.complete();
        });

    await firstUpdate.future;
    await subscription.cancel();
    final callsAtCancellation = resolver.calls.length;
    await Future<void>.delayed(const Duration(milliseconds: 180));

    expect(
      cancellationToken.isCancelled,
      isFalse,
      reason:
          'cancel only the owned child, not a caller shared with another producer',
    );
    expect(callsAtCancellation, lessThan(rules.length));
    expect(resolver.calls, hasLength(callsAtCancellation));
    expect(resolver.verifyPlayableCalls, everyElement(isFalse));
  });
}

RulePluginState _approvedRuleState(List<RulePlugin> rules) {
  return RulePluginState(
    installedIds: rules.map((rule) => rule.id).toSet(),
    enabledIds: rules.map((rule) => rule.id).toSet(),
    approvedPermissionDigests: {
      for (final rule in rules)
        rule.id: rule.effectiveManifest.permissionDigest,
    },
    customRules: rules,
  );
}

const _animeSubject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全12集',
  categories: [AnimeCategory(name: '动画')],
  tags: [AnimeTag(name: '番剧')],
  totalEpisodes: 12,
);

const _seriesSubject = AnimeSubject(
  id: 169,
  title: 'Breaking Bad',
  originalTitle: 'Breaking Bad',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2008-01-20',
  platform: 'Scripted',
  language: 'English',
  region: 'United States',
  status: 'Ended',
  categories: [AnimeCategory(name: 'Drama')],
  tags: [AnimeTag(name: 'TVMaze')],
  totalEpisodes: 62,
  source: 'tvmaze',
);

const _movieSubject = AnimeSubject(
  id: 2875,
  title: 'Inception',
  originalTitle: 'Inception',
  summary: 'summary',
  coverUrl: null,
  bannerUrl: null,
  date: '2010-07-08',
  platform: 'Movie',
  language: 'English',
  region: 'United States',
  status: '电影',
  categories: [AnimeCategory(name: '电影')],
  tags: [AnimeTag(name: 'Wikidata')],
  totalEpisodes: 1,
  source: 'wikidata',
);

const _episode = AnimeEpisode(
  id: 101,
  subjectId: 1,
  number: 1,
  title: '',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '第一集',
);

RulePlugin _animekoLookupRule({
  required String id,
  required String name,
  required String host,
  String groupId = 'repo:fixture',
  required int priority,
  bool quickSearch = true,
  RuleContentType contentType = RuleContentType.anime,
}) {
  return RulePlugin(
    id: id,
    name: name,
    version: '2',
    source: RuleSourceKind.custom,
    contentType: contentType,
    engine: 'animeko-web-selector',
    updatedAt: DateTime(2026, 5, 6),
    qualityScore: 80,
    tags: const ['Animeko', 'CSS'],
    baseUrl: 'https://$host/',
    searchUrl: 'https://$host/search?wd={keyword}',
    searchable: true,
    quickSearch: quickSearch,
    filterable: false,
    groupId: groupId,
    priority: priority,
    animeko: AnimekoWebSelectorConfig(
      searchUrl: 'https://$host/search?wd={keyword}',
      subjectFormatId: 'a',
      channelFormatId: 'index-grouped',
      subjectA: const AnimekoSubjectAConfig(selectLists: '.result a'),
      channelFlattened: const AnimekoChannelFlattenedConfig(
        selectEpisodeLists: '.playlist',
        selectEpisodesFromList: 'a',
        matchEpisodeSortFromName: r'(?<ep>\d+)',
      ),
      matchVideoUrl: r'(?<v>https?:\/\/.+\.(m3u8|mp4))',
    ),
  );
}

class _DelayedRulePlaybackResolver extends RulePlaybackResolver {
  _DelayedRulePlaybackResolver({
    required this.delays,
    this.availableRuleIds = const {},
    this.emptyVerifiedRuleIds = const {},
    this.discoveryGates = const {},
  });

  final Map<String, Future<void>> discoveryGates;

  final Map<String, Duration> delays;
  final Set<String> availableRuleIds;
  final Set<String> emptyVerifiedRuleIds;
  final List<String> calls = <String>[];
  final List<bool> verifyPlayableCalls = <bool>[];
  int active = 0;
  int maxActive = 0;

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    calls.add(rule.id);
    verifyPlayableCalls.add(verifyPlayable);
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (!verifyPlayable && discoveryGates.containsKey(rule.id)) {
        await discoveryGates[rule.id];
      }
      await Future<void>.delayed(delays[rule.id] ?? Duration.zero);
      if (verifyPlayable && emptyVerifiedRuleIds.contains(rule.id)) {
        return const [];
      }
      final available = availableRuleIds.contains(rule.id);
      return [
        PlaybackLine(
          id: '${rule.id}:${episode.id}',
          episodeId: episode.id,
          providerId: rule.id,
          providerName: rule.name,
          title: '${subject.title} ${episode.number}',
          quality: available ? '1080P' : 'unknown',
          format: available ? 'HLS' : 'unknown',
          url: available
              ? 'https://${rule.id.hashCode}.example/video.m3u8'
              : null,
          available: available,
          message: available ? null : 'not found',
        ),
      ];
    } finally {
      active--;
    }
  }
}

class _SequencedVerifiedRulePlaybackResolver extends RulePlaybackResolver {
  _SequencedVerifiedRulePlaybackResolver(this._steps);

  final List<
    Future<List<PlaybackLine>> Function(
      RulePlugin rule,
      AnimeSubject subject,
      AnimeEpisode episode,
    )
  >
  _steps;
  final Completer<void> firstCall = Completer<void>();
  int calls = 0;

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    final index = calls++;
    if (!firstCall.isCompleted) firstCall.complete();
    if (index >= _steps.length) {
      throw StateError('No resolver response configured for call $index.');
    }
    return _steps[index](rule, subject, episode);
  }
}

PlaybackLine _verifiedRuleLine(
  RulePlugin rule,
  AnimeEpisode episode,
  String url, {
  DateTime? expiresAt,
}) => PlaybackLine(
  id: '${rule.id}:${episode.id}:${url.hashCode}',
  episodeId: episode.id,
  providerId: rule.id,
  providerName: rule.name,
  title: episode.displayTitle,
  quality: '1080P',
  format: 'HLS',
  url: url,
  clientVerified: true,
  expiresAt: expiresAt,
  available: true,
);

class _ProviderAwareRulePlaybackResolver extends RulePlaybackResolver {
  _ProviderAwareRulePlaybackResolver({
    required this.delays,
    required this.availableRuleIds,
    required this.preferredProviderId,
    this.completeAfterCancellation = false,
  });

  final Map<String, Duration> delays;
  final Set<String> availableRuleIds;
  final String preferredProviderId;
  final bool completeAfterCancellation;
  final List<String> calls = <String>[];
  final List<bool> verifyPlayableCalls = <bool>[];
  final Map<String, int> callCounts = <String, int>{};
  final Set<String> cancellationObserved = <String>{};
  final Completer<void> firstCall = Completer<void>();
  int clearCacheCalls = 0;
  int _activeFallback = 0;
  int maxFallbackActive = 0;

  @override
  void clearCaches() {
    clearCacheCalls++;
    super.clearCaches();
  }

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    calls.add(rule.id);
    verifyPlayableCalls.add(verifyPlayable);
    callCounts.update(rule.id, (count) => count + 1, ifAbsent: () => 1);
    if (!firstCall.isCompleted) firstCall.complete();
    final isFallback = rule.id != preferredProviderId;
    if (isFallback) {
      _activeFallback++;
      if (_activeFallback > maxFallbackActive) {
        maxFallbackActive = _activeFallback;
      }
    }
    final cancelled = Completer<void>();
    final unlinkCancellation = cancellationToken?.register(() {
      cancellationObserved.add(rule.id);
      if (!cancelled.isCompleted) cancelled.complete();
    });
    try {
      final delay = Future<void>.delayed(delays[rule.id] ?? Duration.zero);
      if (completeAfterCancellation) {
        await delay;
      } else {
        await Future.any<void>(<Future<void>>[delay, cancelled.future]);
        if (cancellationToken?.isCancelled ?? false) return const [];
      }
      final available = availableRuleIds.contains(rule.id);
      return <PlaybackLine>[
        PlaybackLine(
          id: '${rule.id}:${episode.id}',
          episodeId: episode.id,
          providerId: rule.id,
          providerName: rule.name,
          title: '${subject.title} ${episode.number}',
          quality: available ? '1080P' : 'unknown',
          format: available ? 'HLS' : 'unknown',
          url: available
              ? 'https://media.example/${Uri.encodeComponent(rule.id)}.m3u8'
              : null,
          // The real quick resolver also verifies manifest/segment availability.
          clientVerified: available,
          expiresAt: available
              ? DateTime.now().add(const Duration(minutes: 10))
              : null,
          available: available,
          message: available ? null : 'not found',
        ),
      ];
    } finally {
      unlinkCancellation?.call();
      if (isFallback) _activeFallback--;
    }
  }
}

class _PublicOnlyLineResolver extends RulePlaybackResolver {
  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    return [
      PlaybackLine(
        id: '${rule.id}:${episode.id}',
        episodeId: episode.id,
        providerId: rule.id,
        providerName: rule.name,
        title: episode.displayTitle,
        quality: '1080P',
        format: 'MP4',
        url: 'https://media.example/video.mp4',
        publicHttpOnly: true,
        available: true,
      ),
    ];
  }
}

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/lines/playback_line_repository.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'continue searches only the untouched sources and keeps earlier lines',
    (tester) async {
      final rules = List.generate(
        37,
        (i) => _directApiRule(
          id: 'custom:tvbox:page-$i',
          name: '来源$i',
          host: 'page-$i.example.com',
          priority: i,
        ),
      );
      final resolver = _CountingResolver(
        availableIds: rules.map((r) => r.id).toSet(),
      );
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: rules),
        ruleState: _approvedState(rules),
        resolver: resolver,
      );
      final repository = PlaybackLineRepository(
        initialEpisodeId: _sampleEpisode.id,
        loadQuickLines: (_, _, _) async => [],
        verifyLine: (line, _) async => line,
        loadExpandedLines: (s, e, t) =>
            source.lineUpdatesForEpisode(s, e, cancellationToken: t),
        loadSingleBackup: (_, _, _, _) async => [],
      );
      addTearDown(repository.dispose);
      int started = 0;
      void run([PlaybackRuleCoverage? coverage]) {
        final accepted = repository.startExpandedLookup(
          subject: _sampleSubject,
          episode: _sampleEpisode,
          hasActivePlayableLine: repository.lines.isNotEmpty,
          continueWith: coverage == null
              ? null
              : (s, e, t) => source.lineUpdatesForEpisode(
                  s,
                  e,
                  cancellationToken: t,
                  continueFrom: coverage,
                ),
          preserveLoadedLine: (lines) => lines,
          onUpdate: (_) {},
          onError: (error, _) => fail(error.toString()),
          onDone: () {},
        );
        if (accepted) started++;
      }

      Future<void> settle() async {
        for (var i = 0; i < 100 && repository.hasExpandedLookup; i++) {
          await tester.pump(Duration.zero);
        }
        expect(repository.hasExpandedLookup, isFalse);
      }

      Future<void> panel(double width) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: width,
              height: 360,
              child: PlaybackSourcePanel(
                lines: repository.lines,
                selected: repository.lines.firstOrNull,
                failedRequests: const {},
                scanning: repository.scanInProgress,
                completedRules: repository.scanCompletedRules,
                totalRules: repository.scanTotalRules,
                ruleCoverage: repository.ruleCoverage,
                onContinue: run,
                onSelected: (_) => fail('a search must not select a route'),
                onPickLocal: () async {},
                onOpenNetwork: (_, _) async {},
                onSearch: () async =>
                    fail('a continuation must not restart the scan'),
                onCopyDiagnostics: () async {},
              ),
            ),
          ),
        ),
      );
      await panel(288);
      expect(find.text('重新查找'), findsOneWidget);
      expect(find.text('搜索全部'), findsNothing);
      expect(find.textContaining('规则来源已查'), findsNothing);
      run();
      await settle();
      expect(repository.lines, hasLength(24));
      final initialOrder = repository.lines
          .map((line) => line.providerId)
          .toList();
      for (final width in [560.0, 288.0]) {
        await panel(width);
        expect(find.text('规则来源已查 24 个，剩余 13 个'), findsOneWidget);
        expect(find.byTooltip('复制播放诊断'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      final next = find.text('继续查找');
      await tester.tap(next);
      await tester.tap(next);
      expect(started, 2);
      await settle();
      await panel(288);
      expect(next, findsNothing);
      expect(find.text('规则来源已查 37 个，剩余 0 个'), findsOneWidget);
      final providers = repository.lines.map((l) => l.providerId);
      expect(providers.take(24), initialOrder);
      expect(providers, hasLength(37));
      expect(providers.toSet(), rules.map((r) => r.id).toSet());
      expect(resolver.discoveryCalls, hasLength(37));
      repository.resetForEpisode(
        episodeId: _sampleEpisode.id,
        lookupInProgress: false,
      );
      expect(repository.ruleCoverage, isNull);
    },
  );

  test(
    'expanded line lookup bounds total rules, caps WebView rules, prioritizes direct APIs, and skips empty rules in verification',
    () async {
      final directRules = List.generate(
        18,
        (i) => _directApiRule(
          id: 'custom:tvbox:direct-$i',
          name: 'Direct API $i',
          host: 'direct-$i.example.com',
          priority: 100 + i,
        ),
      );
      final webViewRules = List.generate(
        27,
        (i) => _webViewRule(
          id: 'custom:animeko:webview-$i',
          name: 'WebView Site $i',
          host: 'webview-$i.example.com',
          priority: 10 + i,
        ),
      );
      final allRules = <RulePlugin>[...webViewRules, ...directRules];
      final candidateIds = {directRules[0].id, directRules[1].id};
      final resolver = _CountingResolver(availableIds: candidateIds);
      final state = _approvedState(allRules);
      final source = RulePlaybackSourceRepository(
        repository: RulePluginRepository(extraRules: allRules),
        ruleState: state,
        resolver: resolver,
        cacheNamespace: 'v302-bounded-expanded-lookup',
      );

      final updates = await source
          .lineUpdatesForEpisode(_sampleSubject, _sampleEpisode)
          .toList();

      expect(updates.last.isComplete, isTrue);
      expect(resolver.discoveryCalls.length, lessThanOrEqualTo(24));

      final webViewDiscoveryCount = resolver.discoveryCalls
          .where((id) => id.startsWith('custom:animeko:webview-'))
          .length;
      final directDiscoveryCount = resolver.discoveryCalls
          .where((id) => id.startsWith('custom:tvbox:direct-'))
          .length;
      expect(webViewDiscoveryCount, lessThanOrEqualTo(6));
      expect(directDiscoveryCount, 18);

      // Large inventories must NOT re-query empty/failed rules in verification.
      expect(resolver.verificationCalls.toSet(), candidateIds);
      expect(resolver.verificationCalls, hasLength(candidateIds.length));
      // A small remainder still uses the WebView cap of the original large pool.
      var coverage = updates.last.ruleCoverage!;
      while (coverage.remaining > 0) {
        final last = await source
            .lineUpdatesForEpisode(
              _sampleSubject,
              _sampleEpisode,
              continueFrom: coverage,
            )
            .last;
        final next = last.ruleCoverage!;
        expect(next.checked - coverage.checked, inInclusiveRange(1, 3));
        expect(next.remaining, lessThan(coverage.remaining));
        coverage = next;
      }
      expect(coverage.checked, allRules.length);
      expect(
        resolver.discoveryCalls.toSet(),
        allRules.map((r) => r.id).toSet(),
      );
      expect(resolver.discoveryCalls, hasLength(allRules.length));
    },
  );

  testWidgets(
    'PlaybackSourcePanel renders large line lists lazily via SliverList',
    (tester) async {
      final lines = List.generate(
        120,
        (i) => PlaybackLine(
          id: 'line-$i',
          episodeId: _sampleEpisode.id,
          providerId: 'provider-$i',
          providerName: '源站 $i',
          title: '线路 $i',
          quality: '1080P',
          format: 'HLS',
          url: 'https://cdn$i.example.com/stream.m3u8',
          available: true,
          clientVerified: true,
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 600,
              child: PlaybackSourcePanel(
                lines: lines,
                selected: lines.first,
                failedRequests: const {},
                scanning: false,
                completedRules: 24,
                totalRules: 24,
                onSelected: (_) {},
                onPickLocal: () async {},
                onOpenNetwork: (_, _) async {},
                onSearch: () async {},
              ),
            ),
          ),
        ),
      );

      expect(find.byType(CustomScrollView), findsOneWidget);
      expect(find.byKey(const ValueKey('line-0')), findsOneWidget);
      // Off-screen row #119 must not be eagerly inflated.
      expect(find.byKey(const ValueKey('line-119')), findsNothing);
    },
  );
}

const _sampleSubject = AnimeSubject(
  id: 302001,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: '',
  ratingScore: 9.0,
  date: '2026-01-01',
  platform: 'TV',
  region: '日本',
  language: '日语',
  coverUrl: '',
  bannerUrl: '',
  totalEpisodes: 12,
  status: '已完结',
  source: 'bangumi',
  categories: [],
  tags: [],
);

const _sampleEpisode = AnimeEpisode(
  id: 30200101,
  subjectId: 302001,
  number: 1,
  title: '第 1 集',
  airdate: '2026-01-01',
  duration: '24:00',
  description: '',
);

RulePlugin _directApiRule({
  required String id,
  required String name,
  required String host,
  required int priority,
}) {
  return RulePlugin(
    id: id,
    name: name,
    version: '1.0',
    source: RuleSourceKind.tvbox,
    contentType: RuleContentType.anime,
    engine: 'tvbox-json-api',
    updatedAt: DateTime.utc(2026, 11, 22),
    qualityScore: 60,
    tags: const ['TVBox', 'JSON API'],
    baseUrl: 'https://$host/api.php/provide/vod',
    searchUrl: 'https://$host/api.php/provide/vod',
    searchable: true,
    quickSearch: true,
    filterable: false,
    priority: priority,
    groupId: 'repo:lunatv',
  );
}

RulePlugin _webViewRule({
  required String id,
  required String name,
  required String host,
  required int priority,
}) {
  return RulePlugin(
    id: id,
    name: name,
    version: '1.0',
    source: RuleSourceKind.custom,
    contentType: RuleContentType.anime,
    engine: 'animeko-web-selector',
    updatedAt: DateTime.utc(2026, 11, 22),
    qualityScore: 80,
    tags: const ['Animeko'],
    baseUrl: 'https://$host/',
    searchUrl: 'https://$host/search?wd={keyword}',
    searchable: true,
    quickSearch: false,
    filterable: false,
    requiresWebView: true,
    priority: priority,
    groupId: 'repo:animeko',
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

RulePluginState _approvedState(List<RulePlugin> rules) {
  final ids = rules.map((r) => r.id).toSet();
  return RulePluginState(
    installedIds: ids,
    enabledIds: ids,
    customRules: rules,
    approvedPermissionDigests: {
      for (final r in rules)
        if (r.effectiveManifest.requiresApproval)
          r.id: r.effectiveManifest.permissionDigest,
    },
  );
}

class _CountingResolver extends RulePlaybackResolver {
  _CountingResolver({required this.availableIds});

  final Set<String> availableIds;
  final List<String> discoveryCalls = <String>[];
  final List<String> verificationCalls = <String>[];

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {
    if (verifyPlayable) {
      verificationCalls.add(rule.id);
    } else {
      discoveryCalls.add(rule.id);
    }
    if (!availableIds.contains(rule.id)) {
      return const <PlaybackLine>[];
    }
    return <PlaybackLine>[
      PlaybackLine(
        id: '${rule.id}:ep:${episode.id}',
        episodeId: episode.id,
        providerId: rule.id,
        providerName: rule.name,
        title: '${rule.name} 线路',
        quality: '1080P',
        format: 'HLS',
        url: 'https://stream.example.com/${rule.id}.m3u8',
        available: true,
        clientVerified: verifyPlayable,
      ),
    ];
  }
}

import 'dart:convert';

import 'package:anime/src/catalog/catalog_query.dart';
import 'package:anime/src/core/safety/content_safety.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:anime/src/rules/bundled_moontv_sources.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_page.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:anime/src/sources/maccms_catalog_service.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:anime/src/sources/source_catalog_repository.dart';
import 'package:anime/src/sources/source_controller.dart';
import 'package:anime/src/sources/source_rule_bridge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MiscSettings & ContentSafety', () {
    test('safeMode defaults to true and migrates legacy JSON safely', () {
      const defaults = MiscSettings();
      expect(defaults.safeMode, isTrue);

      final legacy = MiscSettings.fromJson({'keepScreenOn': false});
      expect(legacy.safeMode, isTrue);

      final disabled = defaults.copyWith(safeMode: false);
      final roundTrip = MiscSettings.fromJson(disabled.toJson());
      expect(roundTrip.safeMode, isFalse);
    });

    test(
      'built-in MoonTV catalog contains 41 unique HTTPS verified sources',
      () {
        final rules = buildBuiltInMoonTvRules();
        expect(rules, hasLength(41));

        final endpoints = rules.map((r) => r.baseUrl).toSet();
        expect(endpoints, hasLength(41));
        for (final rule in rules) {
          expect(rule.baseUrl, startsWith('https://'));
          expect(rule.engine, 'tvbox-json-api');
          expect(rule.searchable, isTrue);
          expect(rule.canResolveNatively, isTrue);
          expect(rule.managedInternal, isFalse);
          expect(
            rule.supportedContentTypes,
            containsAll(RuleContentType.values),
          );
        }

        final regular = rules
            .where((r) => !ContentSafety.isAdultRule(r))
            .toList();
        final adult = rules.where(ContentSafety.isAdultRule).toList();
        expect(regular, hasLength(22));
        expect(adult, hasLength(19));
      },
    );

    test('ContentSafety avoids false positives on mainstream labels', () {
      expect(ContentSafety.isAdultCategoryLabel('里番动漫'), isTrue);
      expect(ContentSafety.isAdultCategoryLabel('伦理片'), isTrue);
      expect(ContentSafety.isAdultCategoryLabel('港台三级'), isTrue);
      expect(ContentSafety.isAdultCategoryLabel('福利'), isTrue);
      expect(ContentSafety.isAdultCategoryLabel('R18'), isTrue);
      expect(ContentSafety.isAdultCategoryLabel('Hentai'), isTrue);

      expect(ContentSafety.isAdultCategoryLabel('国产动漫'), isFalse);
      expect(ContentSafety.isAdultCategoryLabel('Avatar'), isFalse);
      expect(ContentSafety.isAdultCategoryLabel('Java 教程'), isFalse);
      expect(ContentSafety.isAdultCategoryLabel('HD中文字幕'), isFalse);
      expect(ContentSafety.isAdultCategoryLabel('校园制服'), isFalse);
    });

    test('RuleImporter automatically marks adult MoonTV api_site entries', () {
      final bundle = const RuleImporter().importFromText(
        jsonEncode({
          'api_site': {
            'liangzi': {
              'name': 'TV-量子资源',
              'api': 'https://cj.lziapi.com/api.php/provide/vod',
            },
            'lebo': {
              'name': 'AV-乐播资源',
              'api': 'https://lbapi9.com/api.php/provide/vod',
            },
            'dadi': {
              'name': '大地资源网络',
              'api': 'https://dadiapi.com/api.php/provide/vod',
            },
          },
        }),
      );
      final liangzi = bundle.rules.firstWhere((r) => r.name.contains('量子'));
      final lebo = bundle.rules.firstWhere((r) => r.name.contains('乐播'));
      final dadi = bundle.rules.firstWhere((r) => r.name.contains('大地'));

      expect(ContentSafety.isAdultRule(liangzi), isFalse);
      expect(ContentSafety.isAdultRule(lebo), isTrue);
      expect(ContentSafety.isAdultRule(dadi), isTrue);
    });
  });

  group('SourceController built-in MoonTV provisioning', () {
    test(
      'auto-provisions 41 visible built-in rules offline and skips internal refresh',
      () async {
        final seedRepo = BundledCommunitySubscriptionRepository(
          includeLocalBuiltInCatalog: true,
        );
        final storage = _MemorySourceStorage();
        final controller = SourceController(
          storage: storage,
          catalogRepository: const _EmptyCatalogRepository(),
          sourceRuleBridge: const SourceRuleBridge(),
          publishSnapshot: (_) {},
          communitySubscriptions: seedRepo,
          resolveBootstrapEndpoint: () => null,
          now: () => DateTime.utc(2026, 12, 6),
        );
        addTearDown(controller.dispose);

        final snapshot = await controller.loadForAccount(
          accountId: 'local-user',
          contextVersion: 1,
        );
        expect(snapshot.rulePlugins.customRules, hasLength(41));
        expect(snapshot.rulePlugins.installedIds, hasLength(41));
        expect(snapshot.rulePlugins.enabledIds, hasLength(41));
        expect(
          visibleUserRules(
            snapshot.rulePlugins.customRules,
            repositories: snapshot.rulePlugins.repositories,
          ),
          hasLength(41),
        );

        // Refreshing remote repositories ignores the internal builtin scheme.
        final refresh = await controller.refreshRuleRepositories();
        expect(refresh.repositoryCount, 0);
        expect(refresh.failedCount, 0);
      },
    );
  });

  group('Safe Mode playback & Bangumi enforcement', () {
    test(
      'Safe Mode blocks adult sources and filters adult MacCMS categories',
      () async {
        final requestedHosts = <String>[];
        final client = MockClient((request) async {
          requestedHosts.add(request.url.host);
          if (request.url.host == 'www.mdzyapi.com') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'list': [
                    {
                      'vod_id': 99,
                      'vod_name': '测试作品',
                      'type_name': '里番动漫',
                      'vod_play_from': 'modum3u8',
                      'vod_play_url':
                          '第1集\$https://cdn.example/test/index.m3u8',
                    },
                  ],
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response(
            '#EXTM3U\n#EXTINF:5,\nseg.ts\n',
            200,
            headers: {'content-type': 'application/vnd.apple.mpegurl'},
          );
        });

        final rules = buildBuiltInMoonTvRules()
            .where(
              (r) =>
                  r.id == 'builtin:moontv:modu' ||
                  r.id == 'builtin:moontv:av_lebo',
            )
            .toList(growable: false);
        final ruleState = RulePluginState(
          installedIds: {for (final r in rules) r.id},
          enabledIds: {for (final r in rules) r.id},
          customRules: rules,
          approvedPermissionDigests: {
            for (final r in rules) r.id: r.effectiveManifest.permissionDigest,
          },
        );
        final resolver = RulePlaybackResolver(client: client);
        final subject = const AnimeSubject(
          id: 1001,
          title: '测试作品',
          originalTitle: '测试作品',
          summary: '',
          coverUrl: null,
          bannerUrl: null,
          date: '2025-01-01',
          platform: 'TV',
          language: '日语',
          region: '日本',
          status: '已完结',
          categories: [],
          tags: [AnimeTag(name: '里番')],
          totalEpisodes: 1,
        );
        const episode = AnimeEpisode(
          id: 100101,
          subjectId: 1001,
          number: 1,
          title: '第1集',
          airdate: null,
          duration: '',
          description: '',
        );

        // Safe Mode ON: adult rule is never requested AND 里番动漫 item is rejected.
        RulePlaybackSourceRepository.clearRuntimeCaches();
        final safeRepo = RulePlaybackSourceRepository(
          repository: RulePluginRepository(extraRules: rules),
          ruleState: ruleState,
          resolver: resolver,
          safeMode: true,
        );
        final safeLines = await safeRepo.linesForEpisode(subject, episode);
        expect(requestedHosts, isNot(contains('lbapi9.com')));
        expect(safeLines.where((l) => l.available), isEmpty);

        // Safe Mode OFF: 里番动漫 item resolves cleanly.
        RulePlaybackSourceRepository.clearRuntimeCaches();
        final openRepo = RulePlaybackSourceRepository(
          repository: RulePluginRepository(extraRules: rules),
          ruleState: ruleState,
          resolver: resolver,
          safeMode: false,
        );
        final openLines = await openRepo.linesForEpisode(subject, episode);
        expect(openLines.any((l) => l.available), isTrue);
      },
    );

    test(
      'Bangumi queryCatalog excludes NSFW in Safe Mode and unlocks 里番 when off',
      () async {
        final capturedBodies = <Map<String, dynamic>>[];
        final client = MockClient((request) async {
          if (request.method == 'POST') {
            capturedBodies.add(
              (jsonDecode(request.body) as Map).cast<String, dynamic>(),
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'total': 2,
                'data': [
                  {
                    'id': 101,
                    'type': 2,
                    'name': 'Normal Anime',
                    'name_cn': '普通番剧',
                    'date': '2025-04-01',
                    'nsfw': false,
                    'tags': [
                      {'name': 'TV', 'count': 10},
                    ],
                  },
                  {
                    'id': 202,
                    'type': 2,
                    'name': 'Hentai OVA',
                    'name_cn': '测试里番',
                    'date': '2025-04-01',
                    'nsfw': true,
                    'tags': [
                      {'name': 'OVA', 'count': 10},
                    ],
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });
        final repo = BangumiMetadataRepository(client: client);
        addTearDown(repo.close);

        final safePage = await repo.queryCatalog(
          const CatalogQuery(
            contentType: SubjectContentType.anime,
            sort: CatalogSortMode.popular,
          ),
          includeNsfw: false,
        );
        expect(safePage.subjects.map((s) => s.id), [101]);
        expect((capturedBodies.first['filter'] as Map)['nsfw'], isFalse);

        capturedBodies.clear();
        final hentaiPage = await repo.queryCatalog(
          const CatalogQuery(
            contentType: SubjectContentType.anime,
            sort: CatalogSortMode.popular,
            genre: '里番',
          ),
          includeNsfw: true,
        );
        expect(hentaiPage.subjects.map((s) => s.id), [202]);
        expect((capturedBodies.first['filter'] as Map)['nsfw'], isTrue);
        expect(
          ContentSafety.isAdultSubject(hentaiPage.subjects.single),
          isTrue,
        );
      },
    );
  });

  group('MacCmsCatalogService direct search, browse & playback', () {
    test(
      'respects Safe Mode for search, browse, categories and playback',
      () async {
        final hitHosts = <String>[];
        final client = MockClient((request) async {
          hitHosts.add(request.url.host);
          if (request.url.queryParameters['ac'] == 'list') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'class': [
                    {'type_id': 1, 'type_name': '国产动漫'},
                    {'type_id': 2, 'type_name': '里番动漫'},
                    {'type_id': 3, 'type_name': '伦理片'},
                  ],
                  'list': const [],
                }),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'page': 1,
                'pagecount': 1,
                'total': 2,
                'list': [
                  {
                    'vod_id': 10,
                    'vod_name': '普通动画',
                    'type_name': '国产动漫',
                    'vod_play_from': 'modum3u8',
                    'vod_play_url':
                        '第1集\$https://cdn.example/normal/ep1.m3u8#第2集\$https://cdn.example/normal/ep2.m3u8',
                  },
                  {
                    'vod_id': 20,
                    'vod_name': '里番测试',
                    'type_name': '里番动漫',
                    'vod_play_from': 'modum3u8',
                    'vod_play_url': '第1集\$https://cdn.example/adult/ep1.m3u8',
                  },
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        });

        final service = MacCmsCatalogService(client: client);
        addTearDown(service.close);
        final allRules = buildBuiltInMoonTvRules();
        final modu = allRules.firstWhere((r) => r.id == 'builtin:moontv:modu');
        final lebo = allRules.firstWhere(
          (r) => r.id == 'builtin:moontv:av_lebo',
        );

        // Safe Mode ON: adult rule skipped, 里番动漫 category & item filtered out.
        final safeBrowse = await service.browse(rule: modu, safeMode: true);
        expect(safeBrowse.categories.map((c) => c.name), ['国产动漫']);
        expect(safeBrowse.items.map((i) => i.title), ['普通动画']);

        final blockedAdult = await service.browse(rule: lebo, safeMode: true);
        expect(blockedAdult.items, isEmpty);
        expect(hitHosts, isNot(contains('lbapi9.com')));

        // Safe Mode OFF: categories & adult items visible and directly playable.
        final openBrowse = await service.browse(rule: modu, safeMode: false);
        expect(
          openBrowse.categories.map((c) => c.name),
          containsAll(['国产动漫', '里番动漫', '伦理片']),
        );
        expect(openBrowse.items, hasLength(2));
        final adultVod = openBrowse.items.firstWhere((i) => i.vodId == '20');
        expect(adultVod.isAdult, isTrue);
        final bundle = adultVod.toDetailBundle();
        expect(bundle.episodes, hasLength(1));
        final lines = await service.playbackLinesForSubject(
          bundle.subject,
          bundle.episodes.first,
          rules: [modu],
          safeMode: false,
        );
        expect(lines, hasLength(1));
        expect(lines.single.url, 'https://cdn.example/adult/ep1.m3u8');

        // Re-enabling Safe Mode blocks playback of that cached adult subject.
        final blockedLines = await service.playbackLinesForSubject(
          bundle.subject,
          bundle.episodes.first,
          rules: [modu],
          safeMode: true,
        );
        expect(blockedLines, isEmpty);
      },
    );
  });

  group('UI widgets: Settings Safe Mode & RuleManagementPage filtering', () {
    testWidgets(
      'SettingsHubPage shows Safe Mode switch ON by default and confirms turning OFF',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final fakeController = _FakeSafeModeAnimeController(safeMode: true);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              animeControllerProvider.overrideWith(() => fakeController),
            ],
            child: const MaterialApp(home: SettingsHubPage()),
          ),
        );
        await tester.pumpAndSettle();

        final switchFinder = find.byKey(
          const ValueKey('settingsSafeModeSwitch'),
        );
        expect(switchFinder, findsOneWidget);
        expect(tester.widget<Switch>(switchFinder).value, isTrue);

        // Turning OFF requires confirmation dialog.
        await tester.tap(switchFinder);
        await tester.pumpAndSettle();
        expect(find.text('关闭安全模式？'), findsOneWidget);

        await tester.tap(find.text('确认关闭'));
        await tester.pumpAndSettle();
        expect(fakeController.currentSafeMode, isFalse);
        expect(tester.widget<Switch>(switchFinder).value, isFalse);

        // Turning ON applies immediately without dialog.
        await tester.tap(switchFinder);
        await tester.pumpAndSettle();
        expect(find.text('关闭安全模式？'), findsNothing);
        expect(fakeController.currentSafeMode, isTrue);
      },
    );

    testWidgets(
      'RuleManagementPage hides adult rules in Safe Mode and shows adult group when OFF',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final rules = buildBuiltInMoonTvRules();
        final ruleState = RulePluginState(
          installedIds: {for (final r in rules) r.id},
          enabledIds: {for (final r in rules) r.id},
          customRules: rules,
          approvedPermissionDigests: {
            for (final r in rules) r.id: r.effectiveManifest.permissionDigest,
          },
        );

        final fakeController = _FakeSafeModeAnimeController(
          safeMode: true,
          rulePlugins: ruleState,
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              animeControllerProvider.overrideWith(() => fakeController),
            ],
            child: const MaterialApp(home: RuleManagementPage()),
          ),
        );
        await tester.pumpAndSettle();

        // Safe Mode ON: adult group is hidden and installed metric shows only 22.
        expect(find.text('成人 / 里番采集源'), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('ruleMetric:已安装')),
            matching: find.text('22'),
          ),
          findsOneWidget,
        );

        // Turn Safe Mode OFF: adult group appears and installed metric shows 41.
        await fakeController.setSafeMode(false);
        await tester.pumpAndSettle();
        expect(find.text('成人 / 里番采集源'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('ruleMetric:已安装')),
            matching: find.text('41'),
          ),
          findsOneWidget,
        );
      },
    );
  });
}

class _MemorySourceStorage implements SourceStorage {
  final Map<String, Object?> values = {};

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    values[key] = value;
  }
}

class _EmptyCatalogRepository extends SourceCatalogRepository {
  const _EmptyCatalogRepository();

  @override
  Future<SourceCatalogState> loadCatalog({
    Map<String, bool> enabledOverrides = const {},
  }) async => const SourceCatalogState();
}

class _FakeSafeModeAnimeController extends AnimeController {
  _FakeSafeModeAnimeController({
    required bool safeMode,
    RulePluginState rulePlugins = const RulePluginState(),
  }) : _safeMode = safeMode,
       _rulePlugins = rulePlugins;

  bool _safeMode;
  final RulePluginState _rulePlugins;

  bool get currentSafeMode => _safeMode;

  @override
  Future<AnimeState> build() async => _state();

  AnimeState _state() => AnimeState(
    homeFeed: const AnimeHomeFeed(
      hero: AnimeSubject(
        id: 1,
        title: '测试',
        originalTitle: 'Test',
        summary: '',
        coverUrl: null,
        bannerUrl: null,
        date: null,
        platform: 'TV',
        language: '日语',
        region: '日本',
        status: '',
        categories: [],
        tags: [],
        totalEpisodes: 1,
      ),
      recent: [],
      recommended: [],
      index: [],
      categories: [],
      tags: [],
    ),
    misc: MiscSettings(safeMode: _safeMode),
    rulePlugins: _rulePlugins,
  );

  @override
  Future<void> updateMisc(MiscSettings settings) async {
    _safeMode = settings.safeMode;
    state = AsyncData(_state());
  }

  @override
  Future<void> setSafeMode(bool enabled) async {
    await updateMisc(MiscSettings(safeMode: enabled));
  }
}

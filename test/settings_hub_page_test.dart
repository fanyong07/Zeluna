import 'dart:async';

import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/app/anime_app.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<_HomeSettingsController> form(WidgetTester tester, Widget page) async {
    await _setViewport(tester);
    final controller = _HomeSettingsController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => controller)],
        child: MaterialApp(home: page),
      ),
    );
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('a pending preference reset never affects a new account', (
    tester,
  ) async {
    var count = 0;
    final controller = await form(
      tester,
      HomeSettingsPage(onResetRecommendationPreferences: () async => count++),
    );
    await tester.tap(
      find.byKey(const ValueKey('reset_recommendation_preferences')),
    );
    await tester.pumpAndSettle();
    controller.switchAccount();
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('confirm_reset_recommendation_preferences')),
    );
    await tester.pumpAndSettle();
    expect(count, 0);
    expect(find.text('推荐偏好已重置'), findsNothing);
  });

  testWidgets('recommendation edits preserve hidden tab preferences', (
    tester,
  ) async {
    final controller = await form(tester, const HomeSettingsPage());
    controller.setRecentTab();
    await tester.tap(find.byKey(const ValueKey('setting_switch_个性化推荐')));
    expect(find.byType(Radio<AnimeHomeTab>), findsNothing);
    expect(controller.updated?.defaultTab, AnimeHomeTab.recent);
    expect(controller.updated?.personalizedRecommendations, isFalse);
  });

  testWidgets('a rendered playback edit expires on account switch', (
    tester,
  ) async {
    final controller = await form(tester, const SettingsPage());
    final view = tester.widget<PlaybackSettingsView>(
      find.byType(PlaybackSettingsView),
    );
    controller.switchAccount();
    view.onChanged(view.settings.copyWith(autoNext: !view.settings.autoNext));
    await tester.pumpAndSettle();
    expect(controller.playbackWrites, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('appearance edits compose and cannot cross owners', (
    tester,
  ) async {
    final controller = await form(tester, const AppearanceSettingsPage());
    final compact = find.byKey(const ValueKey('setting_switch_紧凑列表'));
    final motion = find.byKey(const ValueKey('setting_switch_减少动效'));
    await tester.scrollUntilVisible(
      motion,
      260,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(compact);
    await tester.tap(motion);
    expect(controller.appearanceUpdates, hasLength(2));
    expect(controller.appearanceUpdates.last.compactMode, isTrue);
    expect(controller.appearanceUpdates.last.reduceMotion, isTrue);
    controller.switchAccount();
    await tester.tap(compact);
    expect(controller.appearanceUpdates, hasLength(2));
    await tester.pumpAndSettle();
  });

  testWidgets('feedback has one pending save and keeps a newer draft', (
    tester,
  ) async {
    final controller = await form(tester, const FeedbackPage());
    final field = find.byType(TextField).last;
    final save = find.text('保存到本地反馈箱');
    await tester.enterText(field, 'draft');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.tap(save);
    await tester.pump();
    expect(controller.submissions, ['draft']);
    await tester.enterText(field, 'edited');
    controller.saving.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(find.text('edited'), findsOneWidget);

    controller.saving = Completer();
    await tester.tap(save);
    await tester.enterText(field, 'new draft');
    controller.saving.complete();
    await tester.pumpAndSettle();
    expect(controller.submissions, ['draft', 'edited']);
    expect(find.text('new draft'), findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(controller.submissions, ['draft', 'edited', 'new draft']);
    expect(find.text('new draft'), findsNothing);
  });

  for (final feedback in [true, false]) {
    testWidgets('local form edits stay with their owner (feedback=$feedback)', (
      tester,
    ) async {
      final controller = await form(
        tester,
        feedback ? const FeedbackPage() : const DanmakuSettingsPage(),
      );
      final field = find.byType(TextField).last;
      await tester.scrollUntilVisible(
        field,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.enterText(field, 'private draft');
      controller.refreshPreferences();
      await tester.pumpAndSettle();
      expect(find.text('private draft'), findsOneWidget);
      controller.switchAccount();
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        field,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('private draft'), findsNothing);
      if (!feedback) expect(find.text('current'), findsOneWidget);
    });
  }

  testWidgets('two service switches in one frame edit the latest settings', (
    tester,
  ) async {
    final controller = await _serviceForm(tester);
    await tester.tap(
      find.byKey(const ValueKey('setting_switch_启用 Bilibili 弹幕')),
    );
    await tester.tap(find.byKey(const ValueKey('setting_switch_启用自建弹幕库')));
    expect(controller.updated?.customDanmakuEnabled, isTrue);
    expect(controller.updated?.bilibiliDanmakuEnabled, isFalse);
    expect(controller.updated?.danmakuTimelineSync, isTrue);
  });

  testWidgets(
    'a rendered service action expires on account switch before the next frame',
    (tester) async {
      final controller = await _serviceForm(tester);
      controller.version++;
      await tester.tap(find.byKey(const ValueKey('setting_switch_启用自建弹幕库')));
      expect(controller.updated, isNull);
    },
  );

  testWidgets(
    'the hub prioritizes playback and links to recommendation controls',
    (tester) async {
      await _setViewport(tester);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_FakeAnimeController.new),
          ],
          child: const AnimeApp(),
        ),
      );
      await tester.pumpAndSettle();
      final router = ProviderScope.containerOf(
        tester.element(find.byType(AnimeApp)),
      ).read(routerProvider);
      router.go('/settings');
      await tester.pumpAndSettle();
      expect(find.text('播放设置').hitTestable(), findsOneWidget);
      expect(find.text('片源与媒体库'), findsOneWidget);
      expect(find.text('打开媒体'), findsOneWidget);
      expect(find.text('私有媒体库'), findsOneWidget);
      expect(find.text('扩展来源'), findsOneWidget);
      expect(find.text('服务与支持'), findsOneWidget);
      expect(find.text('反馈记录'), findsOneWidget);
      expect(find.text('版本信息'), findsOneWidget);
      expect(find.text('下载管理'), findsNothing);
      await tester.tap(find.text('主页设置'));
      await tester.pumpAndSettle();
      expect(find.byType(HomeSettingsPage), findsOneWidget);
      expect(find.text('重置推荐偏好'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('settings hub does not expose API configuration entries', (
    tester,
  ) async {
    await _setViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const SettingsHubPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('影视资料与 API'), findsNothing);
    expect(find.text('番剧资料与 API'), findsNothing);
    expect(find.text('播放设置'), findsOneWidget);
    expect(find.text('弹幕显示'), findsOneWidget);
    expect(find.text('弹幕来源'), findsOneWidget);
    expect(find.text('Zeluna + 2 个'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('legacy API settings routes return to the settings hub', (
    tester,
  ) async {
    await _setViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(AnimeApp)),
    );
    final router = container.read(routerProvider);

    for (final route in const [
      '/settings/services/media',
      '/settings/services/anime',
      '/settings/services/sync',
      '/settings/services/sync?legacy=1',
    ]) {
      router.go(route);
      await tester.pumpAndSettle();
      expect(router.routeInformationProvider.value.uri.path, '/settings');
      expect(find.byType(SettingsHubPage), findsOneWidget);
      expect(find.byType(ServiceSettingsPage), findsNothing);
      expect(find.text('启用公开收藏同步'), findsNothing);
      expect(find.text('自动记录播放历史'), findsNothing);
      expect(find.text('Bangumi 同步'), findsOneWidget);
      expect(find.text('影视资料与 API'), findsNothing);
      expect(find.text('番剧资料与 API'), findsNothing);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('danmaku sources are reachable from the settings hub', (
    tester,
  ) async {
    await _setViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(AnimeApp)),
    );
    container.read(routerProvider).go('/settings');
    await tester.pumpAndSettle();

    await tester.tap(find.text('弹幕来源'));
    await tester.pumpAndSettle();

    expect(
      find.text('弹幕源：Zeluna / 弹弹play开放弹幕网络 / Bilibili / 自建弹幕库'),
      findsOneWidget,
    );
    expect(find.textContaining('游客可读取，登录后可发送'), findsOneWidget);
    expect(find.text('启用弹弹play开放弹幕网络'), findsOneWidget);
    expect(find.text('由 Zeluna 服务端安全接入，无需填写密钥'), findsOneWidget);
    expect(find.text('弹弹play开放弹幕网络'), findsOneWidget);
    expect(find.text('官方网站：www.dandanplay.com'), findsOneWidget);
    expect(find.textContaining('AppId'), findsNothing);
    expect(find.textContaining('AppSecret'), findsNothing);
    expect(find.text('启用 Bilibili 弹幕'), findsOneWidget);
    expect(find.text('启用自建弹幕库'), findsOneWidget);
    expect(find.text('弹幕时间轴同步'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('media sources settings can add and remove a private library', (
    tester,
  ) async {
    await _setViewport(tester);
    FlutterSecureStorage.setMockInitialValues({});
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_FakeAnimeController.new),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AnimeApp)),
    );
    container.read(routerProvider).go('/settings');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('私有媒体库'));
    await tester.tap(find.text('私有媒体库'));
    await tester.pumpAndSettle();
    expect(find.text('还没有添加媒体库'), findsOneWidget);

    await tester.tap(find.text('添加媒体库'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(3));
    expect(tester.widget<TextField>(fields.at(2)).obscureText, isTrue);
    await tester.enterText(fields.at(0), '我的片库');
    await tester.enterText(fields.at(1), 'https://nas.local/emby');
    await tester.enterText(fields.at(2), 'fixture-emby-ui');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('我的片库'), findsOneWidget);
    expect(find.text('fixture-emby-ui'), findsNothing);

    await tester.tap(find.byTooltip('移除媒体库'));
    await tester.pumpAndSettle();
    expect(find.text('移除媒体库？'), findsOneWidget);
    await tester.tap(find.text('移除'));
    await tester.pumpAndSettle();
    expect(find.text('还没有添加媒体库'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('self-hosted HTTP requires a visible warning confirmation', (
    tester,
  ) async {
    await _setViewport(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _SelfHostedSettingsController.new,
          ),
        ],
        child: MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const ServiceSettingsPage(kind: 'playback'),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('使用在线服务'), findsNothing);
    expect(find.text('未启用，请检查服务地址和安全设置'), findsOneWidget);
    expect(find.text('自托管 HTTP（不安全） · http://192.168.1.20'), findsOneWidget);
    expect(find.text('允许不安全 HTTP'), findsOneWidget);
    final toggle = find.byKey(const ValueKey('setting_switch_允许不安全 HTTP'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(find.text('允许不安全 HTTP？'), findsOneWidget);
    expect(find.textContaining('不会向它发送你的云账号登录凭据'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(ServiceSettingsPage)),
    );
    final controller =
        container.read(animeControllerProvider.notifier)
            as _SelfHostedSettingsController;
    expect(controller.updated, isNull);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('confirm_insecure_playback_backend')),
    );
    await tester.pumpAndSettle();
    expect(controller.updated?.allowInsecurePlaybackBackend, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home settings persist the recommendation switch and expose reset',
    (tester) async {
      await _setViewport(tester);
      var reset = false;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_HomeSettingsController.new),
          ],
          child: MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: HomeSettingsPage(
              onResetRecommendationPreferences: () async => reset = true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('个性化推荐'), findsOneWidget);
      final toggle = find.byKey(const ValueKey('setting_switch_个性化推荐'));
      await tester.tap(toggle);
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(HomeSettingsPage)),
      );
      final controller =
          container.read(animeControllerProvider.notifier)
              as _HomeSettingsController;
      expect(controller.updated?.personalizedRecommendations, isFalse);

      final resetAction = find.byKey(
        const ValueKey('reset_recommendation_preferences'),
      );
      await tester.ensureVisible(resetAction);
      await tester.tap(resetAction);
      await tester.pumpAndSettle();
      expect(find.text('重置推荐偏好？'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('confirm_reset_recommendation_preferences')),
      );
      await tester.pumpAndSettle();
      expect(reset, isTrue);
      expect(find.text('推荐偏好已重置'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'anime cover controls show device usage and require confirmation',
    (tester) async {
      var clears = 0;
      final controller = await form(
        tester,
        HomeSettingsPage(
          readCoverUsage: () async =>
              clears == 0 ? (count: 42, bytes: 2510000) : (count: 0, bytes: 0),
          clearCovers: () async {
            clears++;
          },
        ),
      );
      expect(find.textContaining('42 张'), findsOneWidget);
      expect(find.textContaining('2.51 MB'), findsOneWidget);
      final toggle = find.byKey(const ValueKey('setting_switch_预加载番剧封面'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(controller.updated?.preloadAnimeCovers, isFalse);
      expect(controller.updated?.personalizedRecommendations, isTrue);
      final row = find.text('番剧封面缓存');
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(clears, 0);
      await tester.tap(row);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('confirm-clear-anime-covers')),
      );
      await tester.pumpAndSettle();
      expect(clears, 1);
      expect(find.text('暂无缓存'), findsOneWidget);
      expect(controller.playbackWrites, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('home settings route delegates recommendation reset', (
    tester,
  ) async {
    await _setViewport(tester);
    _HomeSettingsController.resetCalls = 0;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(_HomeSettingsController.new),
        ],
        child: const AnimeApp(),
      ),
    );
    await tester.pumpAndSettle();

    final container = ProviderScope.containerOf(
      tester.element(find.byType(AnimeApp)),
    );
    container.read(routerProvider).go('/profile/home-settings');
    await tester.pumpAndSettle();

    final resetAction = find.byKey(
      const ValueKey('reset_recommendation_preferences'),
    );
    await tester.ensureVisible(resetAction);
    await tester.tap(resetAction);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('confirm_reset_recommendation_preferences')),
    );
    await tester.pumpAndSettle();

    expect(_HomeSettingsController.resetCalls, 1);
    expect(find.text('推荐偏好已重置'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

Future<void> _setViewport(WidgetTester tester) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(430, 900);
  addTearDown(tester.view.reset);
}

Future<_SelfHostedSettingsController> _serviceForm(WidgetTester tester) async {
  await _setViewport(tester);
  final controller = _SelfHostedSettingsController();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => controller)],
      child: const MaterialApp(home: ServiceSettingsPage(kind: 'danmaku')),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

class _FakeAnimeController extends AnimeController {
  @override
  Future<AnimeState> build() async => const AnimeState(homeFeed: _feed);
}

class _SelfHostedSettingsController extends AnimeController {
  ExternalServiceSettings? updated;
  int version = 0;

  @override
  int get accountContextVersion => version;

  @override
  bool isAccountContextCurrent(int version) => version == this.version;

  @override
  Future<AnimeState> build() async => const AnimeState(
    homeFeed: _feed,
    services: ExternalServiceSettings(
      playbackBackendEnabled: false,
      playbackBackendEndpoint: 'http://192.168.1.20',
      playbackBackendSelfHosted: true,
      allowInsecurePlaybackBackend: false,
    ),
  );

  @override
  Future<void> updateServices(ExternalServiceSettings settings) async {
    updated = settings;
    state = AsyncData(state.requireValue.copyWith(services: settings));
  }
}

class _HomeSettingsController extends AnimeController {
  static int resetCalls = 0;
  HomePreferences? updated;
  var playbackWrites = 0;

  @override
  Future<void> updateSettings(PlaybackSettings settings) async {
    playbackWrites++;
  }

  void setRecentTab() {
    final current = state.requireValue;
    state = AsyncData(
      current.copyWith(
        homePreferences: current.homePreferences.copyWith(
          defaultTab: AnimeHomeTab.recent,
        ),
      ),
    );
  }

  final appearanceUpdates = <AppearanceSettings>[];

  @override
  Future<void> updateAppearance(AppearanceSettings value) async {
    appearanceUpdates.add(value);
    state = AsyncData(state.requireValue.copyWith(appearance: value));
  }

  final submissions = <String>[];
  var saving = Completer<void>();

  @override
  Future<void> submitFeedback({
    required String title,
    required String content,
    AnimeSubject? subject,
  }) {
    submissions.add(content);
    return saving.future;
  }

  @override
  Future<AnimeState> build() async => const AnimeState(homeFeed: _feed);

  @override
  Future<void> updateHomePreferences(HomePreferences preferences) async {
    updated = preferences;
    state = AsyncData(
      state.requireValue.copyWith(homePreferences: preferences),
    );
  }

  void refreshPreferences() {
    final current = state.requireValue;
    state = AsyncData(
      current.copyWith(
        feedbacks: [...current.feedbacks],
        danmaku: current.danmaku.copyWith(enabled: !current.danmaku.enabled),
      ),
    );
  }

  void switchAccount() {
    final user = LocalAccount(
      id: 'fixture',
      email: 'fixture@example.invalid',
      nickname: 'fixture',
      createdAt: DateTime.utc(2020),
      lastLoginAt: DateTime.utc(2020),
    );
    state = AsyncData(
      state.requireValue.copyWith(
        accountSession: LocalAccountSession(current: user),
        danmaku: const DanmakuSettings(blockKeywords: ['current']),
      ),
    );
  }

  @override
  Future<void> resetRecommendationPreferences() async {
    resetCalls++;
  }
}

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: '设置页测试数据。',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '中文',
  region: '中国',
  status: '连载',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);

const _feed = AnimeHomeFeed(
  hero: _subject,
  recent: [_subject],
  recommended: [_subject],
  index: [_subject],
  categories: [],
  tags: [],
);

import 'dart:async';

import 'package:anime/src/app/anime_app.dart';
import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:anime/src/shared_ui/settings_navigation.dart';
import 'package:anime/src/updates/app_update_card.dart';
import 'package:anime/src/updates/app_update_controller.dart';
import 'package:anime/src/updates/app_update_download.dart';
import 'package:anime/src/updates/app_update_models.dart';
import 'package:anime/src/updates/app_update_platform.dart';
import 'package:anime/src/updates/app_update_repository.dart';
import 'package:anime/src/updates/app_update_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:package_info_plus/package_info_plus.dart';

void main() {
  testWidgets(
    'Windows library and tools open immediately and return in place',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(2048, 1080);
      addTearDown(tester.view.reset);
      FlutterSecureStorage.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'Zeluna',
        packageName: appUpdatePackageName,
        version: '1.3.1',
        buildNumber: '87',
        buildSignature: '',
      );
      final updates = AppUpdateController(
        supported: true,
        repository: _UpdateRepository(),
        downloader: _UnexpectedDownloader(),
        platform: _UpdatePlatform(),
        store: _MemoryUpdateStore(),
      );
      addTearDown(updates.dispose);
      final owner = ProviderContainer(
        overrides: [
          animeControllerProvider.overrideWith(() => _ProfileController(7)),
          appUpdateControllerProvider.overrideWithValue(updates),
        ],
      );
      addTearDown(owner.dispose);
      final router = owner.read(routerProvider)..go('/profile');
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: owner,
          child: MaterialApp.router(
            theme: AnimeTheme.light(),
            routerConfig: router,
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder tile(String title) => find.byWidgetPredicate(
        (w) => w is SettingsShortcut && w.title == title,
      );
      expect(tile('观看记录'), findsOneWidget);
      expect(find.byType(SettingsShortcut), findsNWidgets(4));
      expect(find.byType(SettingsRailRow), findsNothing);
      expect(find.text('登录 / 注册'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(AppChrome.profileHistorySectionKey),
          matching: find.text('历史 1'),
        ),
        findsOneWidget,
      );
      expect(tile('扩展来源'), findsNothing);
      expect(tile('版本信息'), findsNothing);
      expect(
        tester.getTopLeft(find.text('最近观看')).dy,
        lessThan(tester.getTopLeft(find.text('我的收藏')).dy),
      );
      tester.view.physicalSize = const Size(2048, 440);
      await tester.pumpAndSettle();
      final profile = find.byType(ProfilePage);
      final element = tester.element(profile);
      final scroll = Scrollable.of(tester.element(tile('观看记录'))).position;
      await tester.drag(tile('观看记录'), const Offset(0, -100));
      await tester.pumpAndSettle();
      expect(scroll.pixels, greaterThan(0));
      Future<void> openAndReturn(
        Finder target,
        String path,
        Finder page,
        Element owner,
        ScrollPosition scroll,
      ) async {
        await tester.ensureVisible(target);
        await tester.pumpAndSettle();
        final offset = scroll.pixels;
        expect(target.hitTestable(), findsOneWidget, reason: path);
        await tester.tap(target);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        final chrome = find.byType(AppChrome);
        expect(page, findsNothing, reason: path);
        final context = tester.element(chrome);
        expect(GoRouterState.of(context).uri.path, path);
        final route = ModalRoute.of(context)! as PageRoute;
        expect(route.transitionDuration, Duration.zero, reason: path);
        expect(route.reverseTransitionDuration, Duration.zero, reason: path);
        expect(tester.getTopLeft(chrome).dx, 0, reason: path);
        await tester.tap(find.byTooltip('返回'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 16));
        expect(tester.element(page), same(owner), reason: path);
        expect(scroll.pixels, closeTo(offset, 0.01), reason: path);
        expect(tester.takeException(), isNull, reason: path);
      }

      for (final (target, path) in [
        (find.text('登录 / 注册'), '/profile/account'),
        (tile('追番列表'), '/profile/following'),
        (tile('全部收藏'), '/profile/favorites'),
        (tile('下载管理'), '/profile/offline'),
        (tile('观看记录'), '/history'),
      ]) {
        await openAndReturn(target, path, profile, element, scroll);
      }
      await tester.ensureVisible(find.text('全部历史'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部历史'));
      await tester.pumpAndSettle();
      expect(find.text('收起历史'), findsOneWidget);
      tester.view.physicalSize = const Size(900, 800);
      await tester.pumpAndSettle();
      expect(
        tester.getRect(tile('观看记录')).left,
        tester.getRect(tile('全部收藏')).left,
      );
      expect(
        tester.getRect(tile('追番列表')).right,
        tester.getRect(tile('下载管理')).right,
      );
      tester.view.physicalSize = const Size(1500, 860);
      await tester.pumpAndSettle();
      await tester.tap(find.text('设置').hitTestable().first);
      await tester.pumpAndSettle();
      final hub = find.byType(SettingsHubPage);
      final hubElement = tester.element(hub);
      final list = Scrollable.of(tester.element(tile('播放设置'))).position;
      expect(find.byType(SettingsShortcut), findsNWidgets(12));
      for (final row in [
        ['播放设置', '外观与主题', '主页设置'],
        ['扩展来源', '私有媒体库', '打开媒体'],
        ['弹幕显示', '弹幕来源', 'Bangumi 同步'],
        ['在线服务', '反馈记录', '版本信息'],
      ]) {
        final top = tester.getTopLeft(tile(row.first)).dy;
        for (final label in row) {
          expect(tester.getTopLeft(tile(label)).dy, closeTo(top, .01));
        }
      }
      tester.view.physicalSize = const Size(1500, 520);
      await tester.pumpAndSettle();
      for (final (label, path) in [
        ('播放设置', '/settings/playback'),
        ('外观与主题', '/profile/appearance'),
        ('主页设置', '/profile/home-settings'),
        ('扩展来源', '/profile/rules'),
        ('私有媒体库', '/settings/media-sources'),
        ('打开媒体', '/player/open'),
        ('弹幕显示', '/profile/danmaku'),
        ('弹幕来源', '/settings/services/danmaku'),
        ('Bangumi 同步', '/settings/bangumi'),
        ('在线服务', '/settings/services/playback'),
        ('反馈记录', '/profile/feedback'),
        ('版本信息', '/profile/version'),
      ]) {
        await openAndReturn(tile(label), path, hub, hubElement, list);
      }
      expect(list.pixels, greaterThan(0));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  for (final viewport in const {
    'mobile': Size(390, 844),
    'landscape': Size(844, 390),
    'tablet': Size(1280, 900),
  }.entries) {
    testWidgets(
      '${viewport.key} settings opens updates and retains scroll when returning',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = viewport.value;
        addTearDown(tester.view.reset);
        PackageInfo.setMockInitialValues(
          appName: 'Zeluna',
          packageName: appUpdatePackageName,
          version: '1.3.1',
          buildNumber: '87',
          buildSignature: '',
        );

        final repository = _UpdateRepository();
        // Both sizes exercise layout with a supported update environment;
        // desktop width does not imply native Windows APK update support.
        final updates = AppUpdateController(
          supported: true,
          repository: repository,
          downloader: _UnexpectedDownloader(),
          platform: _UpdatePlatform(),
          store: _MemoryUpdateStore(),
          now: () => DateTime.utc(2026, 1, 1),
        );
        addTearDown(updates.dispose);
        final router = GoRouter(
          initialLocation: '/profile',
          routes: [
            GoRoute(path: '/profile', builder: (_, _) => const ProfilePage()),
            GoRoute(
              path: '/settings',
              builder: (_, _) => const SettingsHubPage(),
            ),
            GoRoute(
              path: '/profile/version',
              builder: (_, _) => const VersionInfoPage(),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              animeControllerProvider.overrideWith(_ProfileController.new),
              appUpdateControllerProvider.overrideWithValue(updates),
            ],
            child: MaterialApp.router(
              theme: AnimeTheme.dark(),
              routerConfig: router,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final profile = find.byType(ProfilePage);
        expect(profile, findsOneWidget);
        expect(find.text('个人中心'), findsOneWidget);
        expect(find.text('版本信息'), findsNothing);
        expect(find.byType(VersionInfoPage), findsNothing);
        expect(repository.calls, 0);
        expect(router.canPop(), isFalse);
        final originalProfile = tester.element(profile);
        final stacked = viewport.value.width < AppBreakpoints.desktop;
        await tester.tap(
          stacked ? find.byTooltip('系统设置') : find.text('设置').last,
        );
        await tester.pumpAndSettle();
        final hub = find.byType(SettingsHubPage);
        final originalHub = tester.element(hub);
        final settingsList = find
            .descendant(of: hub, matching: find.byType(ListView))
            .first;
        final settingsScrollable = find
            .descendant(of: settingsList, matching: find.byType(Scrollable))
            .first;
        final state = tester.state<ScrollableState>(settingsScrollable);
        final shortcut = find.descendant(of: hub, matching: find.text('版本信息'));
        await tester.scrollUntilVisible(
          shortcut.hitTestable(),
          120,
          scrollable: settingsScrollable,
        );
        await tester.pumpAndSettle();
        expect(shortcut.hitTestable(), findsOneWidget);
        expect(find.text('应用更新').hitTestable(), findsOneWidget);
        final originalScrollOffset = state.position.pixels;
        if (viewport.value.width < AppBreakpoints.compact) {
          expect(originalScrollOffset, greaterThan(0));
        }
        expect(tester.takeException(), isNull);

        // Enter through the real tile, never by pushing the route in the test.
        await tester.tap(shortcut);
        await tester.pumpAndSettle();
        final versionPage = find.byType(VersionInfoPage);
        expect(versionPage, findsOneWidget);
        expect(profile, findsNothing);
        expect(
          GoRouterState.of(tester.element(versionPage)).uri.path,
          '/profile/version',
        );
        expect(router.canPop(), isTrue);
        expect(find.text('版本信息'), findsOneWidget);
        expect(find.text('v1.3.1'), findsOneWidget);
        final updateCard = find.descendant(
          of: versionPage,
          matching: find.byType(AppUpdateCard),
        );
        expect(updateCard, findsOneWidget);
        expect(repository.calls, 0);
        expect(updates.phase, AppUpdatePhase.idle);
        final labelX = tester.getTopLeft(find.text('应用')).dx;
        expect(tester.getTopLeft(find.text('应用更新')).dx, closeTo(labelX, .01));

        final checkButton = find.descendant(
          of: updateCard,
          matching: find.widgetWithText(OutlinedButton, '检查更新'),
        );
        await tester.ensureVisible(checkButton);
        await tester.pumpAndSettle();
        expect(checkButton.hitTestable(), findsOneWidget);
        expect(tester.getTopLeft(checkButton).dx, closeTo(labelX, .01));
        expect(tester.widget<OutlinedButton>(checkButton).onPressed, isNotNull);
        await tester.tap(checkButton);
        await tester.pump();
        expect(repository.calls, 1);
        expect(updates.phase, AppUpdatePhase.checking);
        expect(find.text('正在检查更新…'), findsOneWidget);

        repository.result.complete(_release);
        await tester.pumpAndSettle();
        expect(updates.phase, AppUpdatePhase.available);
        expect(find.text('发现新版本'), findsOneWidget);
        expect(tester.getTopLeft(find.text('发现新版本')).dx, closeTo(labelX, .01));
        expect(find.textContaining('v1.3.2'), findsOneWidget);
        expect(find.text(_release.notes), findsOneWidget);
        final downloadButton = find.descendant(
          of: updateCard,
          matching: find.widgetWithText(FilledButton, '下载更新'),
        );
        await tester.ensureVisible(downloadButton);
        await tester.pumpAndSettle();
        expect(downloadButton.hitTestable(), findsOneWidget);
        expect(
          tester.widget<FilledButton>(downloadButton).onPressed,
          isNotNull,
        );
        expect(tester.takeException(), isNull);

        // Exercise the actual version-page back action and retained page state.
        await tester.tap(
          find.descendant(
            of: versionPage,
            matching: find.widgetWithIcon(IconButton, Icons.arrow_back),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.element(hub), same(originalHub));
        expect(find.byType(VersionInfoPage), findsNothing);
        expect(find.byType(AppUpdateCard), findsNothing);
        expect(GoRouterState.of(tester.element(hub)).uri.path, '/settings');
        expect(tester.state<ScrollableState>(settingsScrollable), same(state));
        expect(state.position.pixels, closeTo(originalScrollOffset, 0.01));
        expect(shortcut.hitTestable(), findsOneWidget);
        if (stacked) {
          await tester.tap(find.byTooltip('返回'));
          await tester.pumpAndSettle();
          expect(tester.element(profile), same(originalProfile));
          expect(find.text('个人中心'), findsOneWidget);
          expect(router.canPop(), isFalse);
        }
        expect(repository.calls, 1);
        expect(tester.takeException(), isNull);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      },
    );
  }
}

class _ProfileController extends AnimeController {
  _ProfileController([this.count = 0]);
  final int count;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: _feed,
    history: [
      for (var i = 1; i <= count; i++)
        LibraryEntry(
          subject: AnimeSubject.fromJson({'id': i, 'title': '历史 $i'}),
          updatedAt: DateTime.utc(2026, 1, i),
        ),
    ],
  );
}

// Null artwork keeps the real profile widgets independent of image networking.
const _subject = AnimeSubject(
  id: 1,
  title: '导航回归测试',
  originalTitle: 'Profile navigation fixture',
  summary: '个人中心与版本页导航测试。',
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

final _release = UpdateRelease(
  version: '1.3.2',
  buildNumber: 88,
  apkUri: Uri.parse('https://example.com/zeluna-test.apk'),
  sha256: 'a' * 64,
  bytes: 1024 * 1024,
  notes: '导航回归测试更新说明',
);

class _UpdateRepository implements AppUpdateRepository {
  final result = Completer<UpdateRelease?>();
  int calls = 0;

  @override
  Future<UpdateRelease?> check(UpdateCancellation cancellation) {
    calls++;
    return result.future;
  }
}

class _UnexpectedDownloader implements AppUpdateDownloader {
  @override
  Future<String> download(
    UpdateRelease release, {
    required String directory,
    required UpdateCancellation cancellation,
    required void Function(UpdateProgress) onProgress,
  }) async => throw StateError('Navigation must not download an update');

  @override
  Future<void> discard(String path, {String? directory}) async =>
      throw StateError('Navigation must not discard an update');
}

class _UpdatePlatform implements AppUpdatePlatform {
  @override
  Future<InstalledUpdateEnvironment> environment() async =>
      const InstalledUpdateEnvironment(
        packageName: appUpdatePackageName,
        versionName: '1.3.1',
        versionCode: 87,
        sdkInt: 35,
        supportedAbis: ['arm64-v8a'],
        canRequestInstallPackages: true,
      );

  @override
  Future<UpdateDownloadDirectory> downloadDirectory() async =>
      throw StateError('Navigation must not allocate download storage');

  @override
  Future<void> verify(String path, UpdateRelease release) async =>
      throw StateError('Navigation must not verify an installer');

  @override
  Future<bool> openInstallPermission() async =>
      throw StateError('Navigation must not open install settings');

  @override
  Future<bool> install(String path, UpdateRelease release) async =>
      throw StateError('Navigation must not launch an installer');
}

class _MemoryUpdateStore implements AppUpdateStore {
  Map<String, dynamic> _value = {};

  @override
  Future<Map<String, dynamic>> read() async => Map.of(_value);

  @override
  Future<void> write(Map<String, dynamic> value) async {
    _value = Map.of(value);
  }
}

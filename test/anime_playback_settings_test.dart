import 'dart:async';

import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_playback_history.dart';
import 'package:anime/src/playback/anime_route_order.dart';
import 'package:anime/src/playback/anime_route_preferences.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

class _SettingsBox implements Box<dynamic> {
  final data = <dynamic, dynamic>{};
  bool fail = false;
  Completer<void>? blocked;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => data[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async {
    if (fail) throw StateError('example write error');
    if (blocked != null) await blocked!.future;
    data[key] = value;
  }

  @override
  Future<void> delete(dynamic key) async {
    data.remove(key);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Controller extends AnimeController {
  final box = _SettingsBox();
  @override
  late final animeRoutePreferences = AnimeRoutePreferences(box)
    ..loadForAccount(accountId: null, contextVersion: 0);
  @override
  late final animePlaybackHistory = AnimePlaybackHistory(box)
    ..loadForAccount(accountId: null, contextVersion: 0)
    ..setNetwork('wifi');
  int version = 0;
  @override
  int get accountContextVersion => version;
  @override
  bool isAccountContextCurrent(int version) => version == this.version;
  @override
  bool get hasAnimeRouting => true;

  void switchAccount() {
    version++;
    animeRoutePreferences.loadForAccount(
      accountId: 'other',
      contextVersion: version,
    );
    animePlaybackHistory.loadForAccount(
      accountId: 'other',
      contextVersion: version,
    );
  }

  Future<void> seed() async {
    animePlaybackHistory
        .begin(
          const PlaybackLine(
            id: 'test',
            episodeId: 1,
            providerId: 'crawler.example',
            providerName: '源A',
            title: '第1集',
            quality: '1080P',
            format: 'MP4',
            url: 'https://media.example/v.mp4',
            available: true,
            clientVerified: true,
            animeEpisodeMirror: true,
          ),
          expectedContextVersion: version,
        )
        ?.finish(failure: AnimePlaybackFailure.timeout);
    await animePlaybackHistory.settleWrites();
    expect(animePlaybackHistory.entryCount, 1);
  }

  @override
  Future<AnimeState> build() async => const AnimeState(homeFeed: _feed);
}

Future<_Controller> _open(
  WidgetTester tester, {
  TargetPlatform platform = TargetPlatform.android,
  Size size = const Size(360, 800),
  double scale = 1,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final controller = _Controller();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => controller)],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme:
            (platform == TargetPlatform.windows
                    ? AnimeTheme.light()
                    : AnimeTheme.dark())
                .copyWith(platform: platform),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: const SettingsPage(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(find.text('失败时自动换线'), findsOneWidget);
  expect(find.text('线路记忆'), findsOneWidget);
  final entry = find.text('番剧播放偏好');
  expect(entry, findsOneWidget);
  await _tap(tester, entry);
  return controller;
}

Future<void> _tap(WidgetTester tester, Finder control) async {
  await Scrollable.ensureVisible(tester.element(control), alignment: 0.5);
  await tester.pumpAndSettle();
  await tester.tap(control);
  await tester.pumpAndSettle();
}

Finder _key(String value) => find.byKey(ValueKey(value));

Future<void> _choose(WidgetTester tester, String option, String value) async {
  await _tap(tester, _key('setting_choice_$option'));
  await _tap(tester, find.text(value).last);
}

Future<void> _order(WidgetTester tester) async {
  await _tap(tester, _key('setting_switch_自定义来源顺序'));
  await tester.scrollUntilVisible(
    _key('drag-源A'),
    100,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('detail and first play share live network and learned choices', (
    tester,
  ) async {
    const method = MethodChannel('app.anime.anime/network-status');
    const changes = MethodChannel('app.anime.anime/download-network-changes');
    final messenger = tester.binding.defaultBinaryMessenger;
    var kind = 'wifi';
    var calls = 0;
    messenger.setMockMethodCallHandler(method, (call) async {
      calls++;
      return [kind, calls, kind == 'cellular'];
    });
    messenger.setMockMethodCallHandler(changes, (call) async => null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(method, null);
      messenger.setMockMethodCallHandler(changes, null);
    });
    final owner = _Controller();
    final history = owner.animePlaybackHistory;
    PlaybackLine row(String id) => PlaybackLine(
      id: id,
      episodeId: 42,
      providerId: 'crawler.example',
      sourceName: '源$id',
      providerName: '源$id',
      title: '第 1 集',
      quality: '1080P',
      videoHeight: 1080,
      url: 'https://media.example/$id.mp4',
      format: 'MP4',
      vodSeconds: 1400,
      available: true,
      clientVerified: true,
      animeMirror: true,
      animeEpisodeMirror: true,
    );
    final a = row('A'), b = row('B');
    for (var i = 0; i < 3; i++) {
      final sample = history.begin(b, expectedContextVersion: 0)!
        ..firstFrame(elapsed: const Duration(milliseconds: 200));
      for (var sec = 0; sec < 15; sec++) {
        sample.progress(Duration(seconds: sec));
      }
      sample.finish();
    }
    final order = AnimeRouteOrder(
      episodeId: 42,
      catalogKey: 'bangumi:123',
      choice: AnimeRouteChoice(),
      history: history,
    );
    history.setNetwork('unknown');
    expect(order.preferReady([a, b]), isNull);
    final watch = owner.watchAnimeNetwork()!;
    await tester.pump();
    expect(history.networkKind, 'wifi');
    expect(order.preferReady([a, b]), same(b));
    expect(owner.watchAnimeNetwork(), same(watch));
    await tester.pump(const Duration(minutes: 2));
    expect(calls, 1);
    kind = 'cellular';
    await watch.refresh();
    expect(history.networkKind, 'cellular');
    expect(order.preferReady([a, b]), isNull);
    kind = 'wifi';
    await watch.refresh();
    expect(order.preferReady([a, b]), same(b));
    watch.dispose();
    await tester.pump();
  });

  testWidgets(
    'playback settings keep their existing switches and open anime preferences',
    (tester) async {
      await _open(tester);
      expect(find.text('优先画质'), findsOneWidget);
      expect(find.text('字幕偏好'), findsOneWidget);
      expect(find.text('自动学习'), findsOneWidget);
      expect(find.text('自定义来源顺序'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'touch reordering persists without losing selected quality or subtitles',
    (tester) async {
      final controller = await _open(tester);
      final store = controller.animeRoutePreferences;
      await _choose(tester, '优先画质', '4K');
      await _choose(tester, '字幕偏好', '简中');
      await _order(tester);
      expect(_key('drag-源A').hitTestable(), findsOneWidget);
      final drag = await tester.startGesture(tester.getCenter(_key('drag-源A')));
      await drag.moveBy(const Offset(0, 24));
      await tester.pump();
      await drag.moveBy(const Offset(0, 36));
      await tester.pumpAndSettle();
      await drag.up();
      await tester.pumpAndSettle();
      expect(store.global.sourceOrder.take(2), ['源B', '源A']);
      expect(store.global.sourceOrder, unorderedEquals(animeRouteSources));
      await store.settleWrites();
      final restarted = AnimeRoutePreferences(controller.box)
        ..loadForAccount(accountId: null, contextVersion: 0);
      expect(restarted.global.quality, AnimeRouteQuality.p2160);
      expect(restarted.global.subtitle, AnimeRouteSubtitle.simplified);
      expect(restarted.global.sourceOrder, store.global.sourceOrder);
      restarted.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Windows arrows and keyboard reorder new sources and restore defaults separately',
    (tester) async {
      final controller = await _open(
        tester,
        platform: TargetPlatform.windows,
        size: const Size(1180, 900),
      );
      await controller.seed();
      await tester.pumpAndSettle();
      final store = controller.animeRoutePreferences;
      await _choose(tester, '优先画质', '1080P');
      await _choose(tester, '字幕偏好', '繁中');
      await _order(tester);
      await _tap(tester, find.byTooltip('上移源E'));
      expect(store.global.sourceOrder.elementAt(3), '源E');
      final icon = find.descendant(
        of: _key('源E'),
        matching: find.byIcon(Icons.keyboard_arrow_up_rounded),
      );
      Focus.of(tester.element(icon)).requestFocus();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(store.global.sourceOrder.elementAt(2), '源E');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pumpAndSettle();
      expect(store.global.sourceOrder.elementAt(1), '源E');
      await _tap(tester, _key('setting_switch_自定义来源顺序'));
      expect(store.global.sourceOrder, isEmpty);
      await _tap(tester, _key('setting_switch_自定义来源顺序'));
      expect(store.global.sourceOrder.elementAt(1), '源E');
      await _tap(tester, _key('reset-anime-defaults'));
      await _tap(tester, find.text('取消'));
      expect(store.global.quality, AnimeRouteQuality.p1080);
      expect(store.global.subtitle, AnimeRouteSubtitle.traditional);
      await _tap(tester, _key('reset-anime-defaults'));
      await _tap(tester, _key('confirm-anime-defaults'));
      expect(store.global.quality, AnimeRouteQuality.auto);
      expect(store.global.subtitle, AnimeRouteSubtitle.any);
      expect(store.global.sourceOrder, isEmpty);
      expect(controller.animePlaybackHistory.entryCount, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a new source can be moved even if the saved order predates it', (
    tester,
  ) async {
    final controller = await _open(tester);
    final store = controller.animeRoutePreferences;
    const saved = ['源D', '源A', '源B', '源C'];
    await store.setGlobal(
      const AnimeRouteDefaults(sourceOrder: saved),
      expectedContextVersion: controller.version,
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      _key('drag-源A'),
      100,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(store.global.sourceOrder, saved);
    await _tap(tester, find.byTooltip('上移源E'));
    expect(store.global.sourceOrder.take(5), ['源D', '源A', '源B', '源E', '源C']);
    expect(store.global.sourceOrder, unorderedEquals(animeRouteSources));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'turning learning off preserves statistics until confirmed reset and leaves preferences intact',
    (tester) async {
      final controller = await _open(tester);
      final history = controller.animePlaybackHistory;
      await controller.seed();
      await tester.pumpAndSettle();
      await _choose(tester, '字幕偏好', '繁中');
      await _tap(tester, _key('setting_switch_自动学习'));
      expect(history.enabled, isFalse);
      expect(history.entryCount, 1);
      await _tap(tester, _key('reset-anime-statistics'));
      await _tap(tester, find.text('取消'));
      expect(history.entryCount, 1);
      await _tap(tester, _key('reset-anime-statistics'));
      await _tap(tester, _key('confirm-anime-statistics'));
      expect(history.entryCount, 0);
      expect(history.enabled, isFalse);
      expect(
        controller.animeRoutePreferences.global.subtitle,
        AnimeRouteSubtitle.traditional,
      );
      expect(find.text('暂无播放统计'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an old account confirmation or switch cannot edit the next owner',
    (tester) async {
      final controller = await _open(tester);
      await controller.seed();
      await tester.pumpAndSettle();
      final stale = tester
          .widget<Switch>(_key('setting_switch_自动学习'))
          .onChanged!;
      await _tap(tester, _key('reset-anime-statistics'));
      controller.switchAccount();
      await controller.seed();
      stale(false);
      await tester.pumpAndSettle();
      await _tap(tester, _key('confirm-anime-statistics'));
      expect(controller.animePlaybackHistory.entryCount, 1);
      expect(controller.animePlaybackHistory.enabled, isTrue);
      expect(find.byType(PlaybackSettingsView), findsOneWidget);
      expect(find.text('账号已切换，已退出原账号的番剧偏好'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('switching accounts dismisses any open choice without saving', (
    tester,
  ) async {
    final controller = await _open(tester);
    await _tap(tester, _key('setting_choice_优先画质'));
    expect(find.text('4K'), findsOneWidget);
    controller.switchAccount();
    await tester.pumpAndSettle();
    expect(find.text('4K'), findsNothing);
    expect(find.byType(PlaybackSettingsView), findsOneWidget);
    expect(
      controller.animeRoutePreferences.global.quality,
      AnimeRouteQuality.auto,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('slow or failed learning changes leave statistics intact', (
    tester,
  ) async {
    final controller = await _open(tester);
    final history = controller.animePlaybackHistory;
    await controller.seed();
    await tester.pumpAndSettle();
    final learning = _key('setting_switch_自动学习');
    final blocked = controller.box.blocked = Completer<void>();
    try {
      await _tap(tester, learning);
      expect(tester.widget<Switch>(learning).onChanged, isNull);
      await _tap(tester, _key('reset-anime-statistics'));
      expect(_key('confirm-anime-statistics'), findsNothing);
    } finally {
      blocked.complete();
    }
    await history.settleWrites();
    await tester.pumpAndSettle();
    expect(history.enabled, isFalse);
    controller.box.fail = true;
    await _tap(tester, _key('reset-anime-statistics'));
    await _tap(tester, _key('confirm-anime-statistics'));
    expect(history.entryCount, 1);
    expect(find.text('未能保存更改，请重试'), findsOneWidget);
    expect(tester.widget<Switch>(learning).onChanged, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'narrow screen and large text support choices, sorting and storage errors',
    (tester) async {
      final controller = await _open(
        tester,
        size: const Size(320, 720),
        scale: 1.65,
      );
      controller.box.fail = true;
      await _choose(tester, '优先画质', '4K');
      expect(
        controller.animeRoutePreferences.global.quality,
        AnimeRouteQuality.auto,
      );
      expect(find.text('未能保存更改，请重试'), findsOneWidget);
      controller.box.fail = false;
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      await _order(tester);
      await _tap(tester, find.byTooltip('上移源B'));
      expect(controller.animeRoutePreferences.global.sourceOrder.first, '源B');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a second edit uses the latest state before the first write settles',
    (tester) async {
      final controller = await _open(tester);
      final blocked = controller.box.blocked = Completer<void>();
      try {
        await _choose(tester, '优先画质', '4K');
        await _choose(tester, '字幕偏好', '简中');
      } finally {
        blocked.complete();
      }
      await controller.animeRoutePreferences.settleWrites();
      final restarted = AnimeRoutePreferences(controller.box)
        ..loadForAccount(accountId: null, contextVersion: 0);
      expect(restarted.global.quality, AnimeRouteQuality.p2160);
      expect(restarted.global.subtitle, AnimeRouteSubtitle.simplified);
      restarted.dispose();
      expect(tester.takeException(), isNull);
    },
  );
}

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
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

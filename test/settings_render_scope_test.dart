import 'dart:async';
import 'package:anime/src/accounts/account_page.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/media_download_task.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:anime/src/sync/sync_controller.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/library/following_update_tracker.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/profile/profile_page.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_page.dart';
import 'package:anime/src/settings/bangumi_sync_page.dart';
import 'package:anime/src/settings/settings_page.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:anime/src/shared_ui/settings_ui.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Store extends BangumiCredentialStore {
  @override
  Future<BangumiCredentialStatus> readStatus({String? accountId}) async =>
      const BangumiCredentialStatus.notConfigured();
}

class _Repository extends Fake implements BangumiMetadataRepository {}

class _Tracker extends FollowingUpdateTracker {
  _Tracker() : super(_Repository());
  int? aired;
  @override
  int? latestAiredFor(String subjectKey) => aired;
}

class _Account extends AnimeController {
  final tracker = _Tracker();
  final batches = <Completer<List<RuleHealthProbeResult>>>[];
  var disables = 0;

  @override
  Future<List<RuleHealthProbeResult>> probeEnabledRulePlugins({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) {
    final next = Completer<List<RuleHealthProbeResult>>();
    batches.add(next);
    return next.future;
  }

  @override
  void cancelRuleHealthProbe() {}

  @override
  Future<int> disableFailedRulePlugins(
    Iterable<RuleHealthProbeResult> results,
  ) async {
    disables++;
    return results.length;
  }

  AppearanceSettings get appearance => state.requireValue.appearance;
  @override
  Future<void> updateAppearance(AppearanceSettings settings) async {
    change((s) => s.copyWith(appearance: settings));
  }

  final sourceWrites = <({List<String> ids, bool enabled})>[];

  @override
  Future<void> setInstalledRulePluginsEnabled(
    Iterable<String> ids,
    bool enabled,
  ) => response.future;

  @override
  Future<void> toggleVideoSource(String id, bool enabled) =>
      setVideoSourcesEnabled([id], enabled);

  @override
  Future<void> setVideoSourcesEnabled(
    Iterable<String> ids,
    bool enabled,
  ) async {
    sourceWrites.add((ids: ids.toList(), enabled: enabled));
    change(
      (s) => s.copyWith(
        sourceCatalog: s.sourceCatalog.applyEnabledOverrides({
          for (final id in ids) id: enabled,
        }),
      ),
    );
  }

  final requests = <String>[];
  final response = Completer<void>();
  @override
  Future<void> requestRegistrationCode(String email) {
    requests.add('register');
    return response.future;
  }

  @override
  Future<void> requestPasswordResetCode(String email) {
    requests.add('reset');
    return response.future;
  }

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: _feed,
    sourceCatalog: SourceCatalogState(
      sources: [
        VideoSource.fromJson({
          'id': 'fixture-1',
          'kind': 'tvBox',
          'name': '示例一',
          'health': 'healthy',
        }),
        VideoSource.fromJson({
          'id': 'fixture-2',
          'kind': 'liveM3u',
          'name': '示例二',
          'enabled': false,
        }),
      ],
      totalSources: 2,
      availablePlaybackRuleCount: 2,
      activePlaybackRuleCount: 1,
    ),
  );
  final scans = <Completer<DownloadStorageSnapshot>>[];
  int removals = 0;
  @override
  bool get isDownloadDomainReady => true;
  @override
  Future<DownloadStorageSnapshot> downloadStorageSnapshot() {
    final scan = Completer<DownloadStorageSnapshot>();
    scans.add(scan);
    return scan.future;
  }

  @override
  Future<void> deleteCurrentAccount({required String password}) async {
    removals++;
  }

  @override
  Future<void> updateSettings(PlaybackSettings next) async =>
      change((s) => s.copyWith(settings: next));
  @override
  Future<void> updateServices(ExternalServiceSettings next) async =>
      change((s) => s.copyWith(services: next));
  AnimeState get snapshot => state.requireValue;
  void change(AnimeState Function(AnimeState) update) {
    state = AsyncData(update(state.requireValue));
  }
}

const _subject = AnimeSubject(
  id: 1,
  title: '测试番剧',
  originalTitle: 'Test Anime',
  summary: '测试',
  coverUrl: null,
  bannerUrl: null,
  date: '2026',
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
  recent: [],
  recommended: [],
  index: [],
  categories: [],
  tags: [],
);
final _user = LocalAccount(
  id: 'fixture-account-test',
  email: 'sample@example.test',
  nickname: '本地样本',
  createdAt: DateTime.utc(2026),
  lastLoginAt: DateTime.utc(2026),
  cloudAuthenticated: true,
);

List<LibraryEntry> _favorites(AnimeState state) => state.favorites;

LibraryEntry _entry(
  int id, {
  int episode = 2,
  String source = 'fixture',
  String? key,
  int? previous,
  List<int> aliases = const [],
}) => LibraryEntry(
  subject: AnimeSubject.fromJson({
    ..._subject.toJson(),
    'id': id,
    'title': '样本 $id',
    'source': source,
    'stableKey': key ?? '$source-$id',
    'legacyId': previous,
    'legacyIds': aliases,
  }),
  episode: AnimeEpisode(
    id: episode,
    subjectId: id,
    number: episode,
    title: '',
    airdate: null,
    duration: '',
    description: '',
  ),
  positionSeconds: 20,
  durationSeconds: 100,
  updatedAt: DateTime.utc(2026),
);
Future<_Account> _mount(WidgetTester tester, Widget page) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1440, 960);
  addTearDown(tester.view.reset);
  final owner = _Account();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        animeControllerProvider.overrideWith(() => owner),
        followingUpdateTrackerProvider.overrideWith((ref) => owner.tracker),
        bangumiCredentialStoreProvider.overrideWith((ref) => _Store()),
      ],
      child: MaterialApp(home: page),
    ),
  );
  await tester.pumpAndSettle();
  return owner;
}

class _RuleReads extends RulePluginState {
  int scans = 0;

  @override
  List<RulePlugin> get customRules {
    scans++;
    return super.customRules;
  }
}

class _LargeCatalog extends SourceCatalogState {
  _LargeCatalog()
    : super(
        sources: [
          for (var i = 0; i < 400; i++)
            VideoSource.fromJson({
              'id': 'source-$i',
              'name': '来源 $i',
              'kind': 'tvBox',
            }),
        ],
      );
  @override
  int playbackRuleCountFor(String sourceId) => 1;
}

void main() {
  Future<void> tapProbe(WidgetTester tester, {bool cancel = false}) async {
    await tester.tap(find.byTooltip(cancel ? '体检中' : '一键测速体检'));
    await tester.pump();
  }

  const failed = RuleHealthProbeResult(
    ruleId: 'sample',
    ruleName: '测试源',
    status: RuleHealthStatus.unreachable,
  );
  final signedIn = LocalAccountSession(current: _user, available: [_user]);

  for (final changeAccount in [false, true]) {
    testWidgets(
      'retired health batch cannot end a retry (account change=$changeAccount)',
      (tester) async {
        final owner = await _mount(tester, const RuleManagementPage());
        await tapProbe(tester);
        if (changeAccount) {
          owner.change((s) => s.copyWith(accountSession: signedIn));
          await tester.pump();
        } else {
          await tapProbe(tester, cancel: true);
        }
        expect(find.byTooltip('一键测速体检'), findsOneWidget);
        await tapProbe(tester);
        // A cancelled source batch is allowed to finish later with no results.
        owner.batches.first.complete([]);
        await tester.pump();
        expect(find.byTooltip('体检中'), findsOneWidget);
        owner.batches.last.complete([failed]);
        await tester.pumpAndSettle();
        await tester.tap(find.text('禁用失效源'));
        await tester.pumpAndSettle();
        expect(owner.disables, 1);
      },
    );
  }

  testWidgets('an obsolete warning cannot target a newer health batch', (
    tester,
  ) async {
    final owner = await _mount(tester, const RuleManagementPage());
    await tapProbe(tester);
    owner.batches.single.complete([failed]);
    await tester.pumpAndSettle();
    final action = find.text('禁用失效源');
    expect(action, findsOneWidget);
    await tapProbe(tester);
    if (action.evaluate().isNotEmpty) await tester.tap(action);
    await tester.pump();
    expect(owner.disables, 0);
    owner.batches.last.complete([]);
    await tester.pumpAndSettle();
  });

  for (final inline in [true, false]) {
    for (final details in [true, false]) {
      testWidgets(
        'setting choice keeps descriptions, selects exactly once and closes (inline=$inline, details=$details)',
        (tester) async {
          final changes = <int>[];
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SettingsChoiceRow<int>(
                  title: '选项',
                  subtitle: '摘要',
                  value: 1,
                  options: const [1, 2],
                  labelOf: (value) => '值$value',
                  descriptionOf: details ? (value) => '说明$value' : null,
                  presentation: inline
                      ? SettingsChoicePresentation.inline
                      : SettingsChoicePresentation.sheet,
                  onChanged: changes.add,
                ),
              ),
            ),
          );
          expect(find.text('值2'), findsNothing);
          await tester.tap(find.text('选项'));
          await tester.pumpAndSettle();
          expect(find.text('值2'), findsOneWidget);
          expect(find.text('说明2'), details ? findsOneWidget : findsNothing);
          await tester.tap(find.text('值2'));
          await tester.pumpAndSettle();
          expect(changes, [2]);
          expect(find.text('值2'), findsNothing);
        },
      );
    }
  }
  testWidgets(
    'appearance follows system, manual overrides and OLED keep other preferences',
    (tester) async {
      final owner = await _mount(tester, const AppearanceSettingsPage());
      AppearanceSettings value() => owner.appearance;
      Future<void> toggle(String label) async {
        final control = find.byKey(ValueKey('setting_switch_$label'));
        await tester.ensureVisible(control);
        await tester.tap(control);
        await tester.pumpAndSettle();
      }

      expect(find.text('表面微染主题色'), findsNothing);
      await toggle('跟随系统');
      expect(value().followSystem, isTrue);
      await toggle('深色模式');
      expect(value().followSystem, isFalse);
      expect(value().darkMode, isFalse);
      await toggle('纯黑 OLED 深色');
      expect(value().pureBlackOled, isTrue);
      expect(value().darkMode, isFalse);
      owner.change(
        (s) => s.copyWith(
          appearance: s.appearance.copyWith(accentMode: ThemeAccentMode.preset),
        ),
      );
      await tester.pumpAndSettle();
      await toggle('表面微染主题色');
      expect(value().tintedSurfaces, isTrue);
      expect(value().pureBlackOled, isTrue);
    },
  );
  for (final registering in [true, false]) {
    testWidgets(
      'account field roles and duplicate code requests (registration=$registering)',
      (tester) async {
        final owner = await _mount(tester, const AccountSettingsPage());
        await tester.tap(find.text(registering ? '创建新账号' : '忘记密码'));
        await tester.pumpAndSettle();
        final fields = find.byType(TextField);
        final emailIndex = registering ? 1 : 0;
        expect(fields, findsNWidgets(emailIndex + 4));
        TextField input(int i) => tester.widget(fields.at(emailIndex + i));
        expect(
          input(0).autofillHints,
          contains(
            registering ? AutofillHints.newUsername : AutofillHints.username,
          ),
        );
        expect(input(1).autofillHints, contains(AutofillHints.oneTimeCode));
        expect(input(1).keyboardType, TextInputType.number);
        expect(input(2).autofillHints, contains(AutofillHints.newPassword));
        expect(input(2).textInputAction, TextInputAction.next);
        expect(input(3).textInputAction, TextInputAction.done);
        for (final index in [2, 3]) {
          expect(input(index).obscureText, isTrue);
        }
        await tester.tap(find.byTooltip('显示密码'));
        await tester.pumpAndSettle();
        expect(input(2).obscureText || input(3).obscureText, isFalse);
        final request = find.text('发送验证码');
        await tester.ensureVisible(request);
        await tester.tap(request);
        await tester.pump();
        expect(input(0).enabled, isFalse);
        await tester.tap(request);
        await tester.pump();
        expect(owner.requests, [registering ? 'register' : 'reset']);
        owner.response.complete();
        await tester.pumpAndSettle();
        expect(input(0).enabled, isTrue);
        expect(find.textContaining('验证码已发送'), findsOneWidget);
      },
    );
  }

  testWidgets('source rows are prepared on demand as the user scrolls', (
    tester,
  ) async {
    final owner = await _mount(tester, const RuleManagementPage());
    final catalog = _LargeCatalog();
    owner.change((state) => state.copyWith(sourceCatalog: catalog));
    await tester.pumpAndSettle();
    Set<Key?> mounted() => tester
        .widgetList<Switch>(find.byType(Switch, skipOffstage: false))
        .map((widget) => widget.key)
        .where(
          (key) =>
              key is ValueKey<String> &&
              key.value.startsWith('automaticRulePackage:source-'),
        )
        .toSet();
    final initial = mounted();
    expect(initial.length, inInclusiveRange(1, 30));
    expect(find.text('来源 0'), findsOneWidget);
    final list = find
        .ancestor(
          of: find.text('来源 0'),
          matching: find.byType(CustomScrollView),
        )
        .first;
    await tester.drag(list, const Offset(0, -750));
    await tester.pumpAndSettle();
    final after = mounted();
    expect(after.difference(initial), isNotEmpty);
    expect(after.length, inInclusiveRange(1, 30));
    expect(find.text('来源 399', skipOffstage: false), findsNothing);
  });

  testWidgets(
    'profile tracks the latest history without rescanning unchanged sources',
    (tester) async {
      final owner = await _mount(tester, const ProfilePage());
      tester.view.physicalSize = const Size(1440, 1600);
      final rules = _RuleReads();
      LibraryEntry progress(int seconds) => LibraryEntry(
        subject: _subject,
        updatedAt: DateTime.utc(2026),
        note: '进度 $seconds',
        positionSeconds: seconds,
      );
      owner.change(
        (s) => s.copyWith(rulePlugins: rules, history: [progress(0)]),
      );
      await tester.pumpAndSettle();
      expect(rules.scans, 0);
      for (var tick = 1; tick <= 8; tick++) {
        owner.change((s) => s.copyWith(history: [progress(tick)]));
        await tester.pump();
      }
      expect(find.text('进度 8'), findsOneWidget);
      expect(rules.scans, 0);
      owner.change(
        (s) => s.copyWith(accountSession: signedIn, favorites: [_entry(46)]),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(_user.email), findsOneWidget);
      expect(find.text('我的收藏'), findsOneWidget);
      expect(find.text('样本 46'), findsOneWidget);
      expect(find.text('已加入追番 · 打开详情'), findsNothing);
      expect(find.text('片源与媒体库'), findsNothing);
      owner.change(
        (s) => s.copyWith(
          accountSession: const LocalAccountSession(),
          favorites: [],
          history: [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining(_user.email), findsNothing);
      expect(find.text('样本 46'), findsNothing);
      expect(find.text('进度 8'), findsNothing);
    },
  );

  testWidgets(
    'settings counts only public subscriptions and ignores playback ticks',
    (tester) async {
      final owner = await _mount(tester, const SettingsHubPage());
      final rules = _RuleReads();
      owner.change((s) => s.copyWith(rulePlugins: rules));
      await tester.pumpAndSettle();
      expect(rules.scans, greaterThan(0));
      final initial = rules.scans;
      for (var tick = 1; tick <= 8; tick++) {
        owner.change((s) => s.copyWith(history: [_entry(tick)]));
        await tester.pump();
      }
      expect(rules.scans, initial);
      owner.change(
        (s) => s.copyWith(
          accountSession: signedIn,
          rulePlugins: RulePluginState(
            repositories: [
              for (final internal in [true, false])
                RuleRepositoryRecord(
                  id: '$internal',
                  name: '样本',
                  url: '',
                  importedAt: DateTime.utc(2026),
                  ruleCount: 0,
                  managedInternal: internal,
                ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('1 个订阅 · 0 条自定义'), findsOneWidget);
      expect(find.text('片源与媒体库'), findsOneWidget);
      owner.change(
        (s) => s.copyWith(
          accountSession: const LocalAccountSession(),
          rulePlugins: const RulePluginState(),
          history: [],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('1 个订阅 · 0 条自定义'), findsNothing);
      expect(find.text('管理自定义播放来源'), findsOneWidget);
    },
  );

  for (final target in [true, false]) {
    for (final switchAccount in [false, true]) {
      testWidgets(
        'all sources use one scoped write (enable=$target, switch=$switchAccount)',
        (tester) async {
          final owner = await _mount(tester, const RuleManagementPage());
          final sources = [
            for (var i = 0; i < 130; i++)
              VideoSource.fromJson({
                'id': 'fixture-$i',
                'name': '测试组',
                'kind': 'tvBox',
                'enabled': i == 128 ? target : !target,
              }),
          ];
          final catalog = SourceCatalogState(
            sources: sources,
            // #128 is already in the requested state, #129 cannot play.
            playbackRuleCounts: {for (final s in sources.take(129)) s.id: 1},
          );
          owner.change((s) => s.copyWith(sourceCatalog: catalog));
          await tester.pumpAndSettle();
          final submit = find.text(target ? '全部启用' : '全部关闭');
          await tester.tap(submit);
          if (switchAccount) {
            owner.change((s) => s.copyWith(accountSession: signedIn));
          } else {
            await tester.tap(submit);
          }
          owner.response.complete();
          await tester.pumpAndSettle();
          if (switchAccount) {
            expect(owner.sourceWrites, isEmpty);
            expect(find.textContaining('全部扩展来源'), findsNothing);
          } else {
            expect(owner.sourceWrites, hasLength(1));
            expect(owner.sourceWrites.single.enabled, target);
            expect(
              owner.sourceWrites.single.ids,
              sources.take(128).map((s) => s.id),
            );
            expect(find.textContaining('全部扩展来源'), findsOneWidget);
          }
        },
      );
    }
  }

  for (final page in const [RuleManagementPage(), RuleRepositoryPage()]) {
    testWidgets(
      '${page.runtimeType} reuses source lists only within the same account and rules',
      (tester) async {
        final owner = await _mount(tester, page);
        final rules = _RuleReads();
        owner.change((s) => s.copyWith(rulePlugins: rules));
        await tester.pumpAndSettle();
        final initial = rules.scans;
        expect(initial, greaterThan(0));
        if (page is RuleManagementPage) {
          await tapProbe(tester);
          owner.batches.single.complete([]);
        } else {
          await tester.tap(
            find.byKey(const ValueKey('ruleRepositoryRail:movie')),
          );
        }
        await tester.pumpAndSettle();
        expect(rules.scans - initial, 0);
        owner.change((s) => s.copyWith(accountSession: signedIn));
        await tester.pumpAndSettle();
        expect(rules.scans, greaterThan(initial));
        final replacement = _RuleReads();
        owner.change((s) => s.copyWith(rulePlugins: replacement));
        await tester.pumpAndSettle();
        expect(replacement.scans, greaterThan(0));
      },
    );
  }

  testWidgets(
    'failed rule update stops before the catalog write and allows retry',
    (tester) async {
      final owner = await _mount(tester, const RuleManagementPage());
      owner.change(
        (s) => s.copyWith(
          sourceCatalog: s.sourceCatalog.copyWith(
            playbackRuleCounts: const {'fixture-1': 1},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final action = find.text('全部关闭');
      await tester.tap(action);
      owner.response.completeError(StateError('fixture'));
      await tester.pumpAndSettle();
      expect(owner.sourceWrites, isEmpty);
      expect(find.text('未能更新全部扩展来源，请稍后重试'), findsOneWidget);
      expect(
        tester
            .widget<OutlinedButton>(find.widgetWithText(OutlinedButton, '全部关闭'))
            .onPressed,
        isNotNull,
      );
    },
  );

  testWidgets(
    'long profile history is lazy and stays open across a jump to the last page',
    (tester) async {
      final owner = await _mount(tester, const ProfilePage());
      owner.change(
        (s) => s.copyWith(history: List.generate(80, (i) => _entry(i))),
      );
      await tester.pumpAndSettle();
      final expand = find.text('全部历史 ›');
      await tester.ensureVisible(expand);
      await tester.pumpAndSettle();
      final scroll = Scrollable.of(tester.element(expand)).position;
      await tester.tap(expand);
      await tester.pumpAndSettle();
      expect(find.text('收起历史'), findsOneWidget);
      final eager = find.text('样本 79').evaluate().isNotEmpty;
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('样本 79').hitTestable(), findsOneWidget);
      scroll.jumpTo(0);
      await tester.pumpAndSettle();
      final jump = find.text('观看记录').last;
      await tester.ensureVisible(jump);
      await tester.pumpAndSettle();
      await tester.tap(jump);
      await tester.pumpAndSettle();
      expect(find.text('收起历史').hitTestable(), findsOneWidget);
      await tester.tap(find.text('收起历史'));
      await tester.pumpAndSettle();
      expect(find.text('全部历史 ›'), findsOneWidget);
      expect(eager, isFalse);
    },
  );

  testWidgets(
    'following ignores a recycled work number and keeps the first valid alias',
    (tester) async {
      final owner = await _mount(
        tester,
        LibraryPage(
          title: '追番',
          emptyTitle: '空',
          emptyMessage: '待添加',
          entriesOf: (s) => s.following,
          showFollowingUpdates: true,
        ),
      );
      owner.tracker.aired = 12;
      final conflict = _entry(9, key: 'other-work', episode: 12);
      final alias = _entry(22, previous: 9, episode: 4);
      final exact = _entry(9, episode: 8);
      owner.change(
        (s) => s.copyWith(
          following: [_entry(9)],
          history: [conflict, alias, exact],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('未看 9 集'), findsOneWidget);
      owner.change((s) => s.copyWith(history: [conflict, exact]));
      await tester.pumpAndSettle();
      expect(find.text('未看 5 集'), findsOneWidget);
      owner.change((s) => s.copyWith(history: [conflict]));
      await tester.pumpAndSettle();
      expect(find.text('未看 11 集'), findsOneWidget);
    },
  );

  testWidgets(
    'following keeps the first matching history alias across migrations and reordering',
    (tester) async {
      final owner = await _mount(
        tester,
        LibraryPage(
          title: '追番',
          emptyTitle: '空',
          emptyMessage: '待添加',
          entriesOf: (s) => s.following,
          showFollowingUpdates: true,
        ),
      );
      owner.tracker.aired = 7;
      final unrelated = _entry(14, source: 'other', episode: 12);
      final alias = _entry(22, source: ' FIXTURE ', previous: 14);
      final exact = _entry(9, episode: 8);
      owner.change(
        (s) => s.copyWith(
          following: [
            _entry(9, aliases: [11, 14]),
          ],
          history: [unrelated, alias, exact],
        ),
      );
      await tester.pumpAndSettle();
      final badge = find.text('未看 6 集');
      final before = tester.widget(badge);
      owner.change(
        (s) => s.copyWith(
          history: [unrelated, alias.copyWith(positionSeconds: 40), exact],
        ),
      );
      await tester.pumpAndSettle();
      final retained = tester.widget(badge);
      // The tracker can expire without notifying. The next checkpoint must
      // both expire the override and keep watching for threshold changes.
      owner.tracker.aired = null;
      for (final (position, label) in [(50, '未看 11 集'), (90, '未看 10 集')]) {
        owner.change(
          (s) => s.copyWith(
            history: [
              unrelated,
              alias.copyWith(positionSeconds: position),
              exact,
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
      }
      owner.change((s) => s.copyWith(history: [exact, alias]));
      await tester.pumpAndSettle();
      expect(find.text('未看 5 集'), findsOneWidget);
      owner.change(
        (s) => s.copyWith(
          history: [
            _entry(
              90,
              source: 'other',
              episode: 12,
              key: 'fixture-9',
            ).copyWith(positionSeconds: 90),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('已追平'), findsOneWidget);
      expect(retained, same(before));
    },
  );

  testWidgets(
    'only the current history row changes and removal never leaves a stale slot',
    (tester) async {
      final owner = await _mount(tester, const HistoryPage());
      owner.change((s) => s.copyWith(history: [_entry(1), _entry(2)]));
      await tester.pumpAndSettle();
      final fixed = tester.widget(find.text('样本 2'));
      owner.change((s) => s.copyWith(history: [_entry(3), s.history.last]));
      await tester.pumpAndSettle();
      expect(tester.widget(find.text('样本 2')), same(fixed));
      expect(find.text('样本 1'), findsNothing);
      expect(find.text('样本 3'), findsWidgets);
      owner.change((s) => s.copyWith(history: []));
      await tester.pumpAndSettle();
      expect(find.text('还没有观看记录'), findsOneWidget);
      expect(find.byTooltip('清空历史'), findsNothing);
    },
  );

  testWidgets(
    'a burst of download updates queues one rescan and account changes drop old usage',
    (tester) async {
      final owner = await _mount(tester, const DownloadManagementPage());
      final entry = _entry(12);
      final task = MediaDownloadTask(
        id: 'sample',
        subject: entry.subject,
        episode: entry.episode!,
        createdAt: entry.updatedAt,
        updatedAt: entry.updatedAt,
        status: MediaDownloadTaskStatus.paused,
        totalBytes: 100,
      );
      for (var i = 1; i <= 8; i++) {
        owner.change(
          (s) => s.copyWith(offlineTasks: [task.copyWith(downloadedBytes: i)]),
        );
        await tester.pump();
      }
      expect(owner.scans, hasLength(1));
      const usage = DownloadStorageSnapshot(
        totalBytes: 2048,
        accountBytes: 1024,
        byWorkBytes: {},
        orphanedPaths: [],
        failedPaths: [],
        expiredTemporaryPaths: [],
        entries: [],
      );
      owner.scans.first.complete(usage);
      await tester.pumpAndSettle();
      expect(owner.scans, hasLength(2));
      final previous = find.textContaining('当前账号 1.0 KB');
      expect(previous, findsOneWidget);
      owner.change((s) => s.copyWith(accountSession: signedIn));
      await tester.pumpAndSettle();
      expect(previous, findsNothing);
      owner.scans[1].complete(usage);
      await tester.pumpAndSettle();
      expect(previous, findsNothing);
      owner.scans.last.complete(usage);
      await tester.pumpAndSettle();
      expect(previous, findsOneWidget);
    },
  );

  testWidgets(
    'sync updates just the account status and old confirmations cannot cross accounts',
    (tester) async {
      final owner = await _mount(tester, const AccountSettingsPage());
      owner.change((s) => s.copyWith(accountSession: signedIn));
      await tester.pumpAndSettle();
      final field = tester.widget(find.byType(TextField).first);
      owner.change(
        (s) => s.copyWith(
          syncStatus: const SyncStatus(
            phase: SyncPhase.pending,
            pendingMutations: 5,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('5 项等待同步'), findsWidgets);
      final afterSync = tester.widget(find.byType(TextField).first);
      final remove = find.text('清除此设备的账号数据');
      await tester.ensureVisible(remove);
      await tester.pumpAndSettle();
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, 'fixture');
      owner.change(
        (s) => s.copyWith(accountSession: const LocalAccountSession()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('确认清除'));
      await tester.pumpAndSettle();
      expect(owner.removals, 0);
      expect(afterSync, same(field));
    },
  );

  testWidgets(
    'volume changes retain unrelated sections and edits use the latest preferences',
    (tester) async {
      final owner = await _mount(tester, const SettingsPage());
      final unchanged = tester.widget(find.text('自动续播'));
      owner.change(
        (s) => s.copyWith(settings: s.settings.copyWith(volumeBoost: .72)),
      );
      await tester.pumpAndSettle();
      expect(tester.widget(find.text('自动续播')), same(unchanged));
      for (final name in ['自动续播', '自动跳过识别到的片头']) {
        final toggle = find.byKey(ValueKey('setting_switch_$name'));
        await tester.ensureVisible(toggle);
        await tester.pumpAndSettle();
        await tester.tap(toggle);
        await tester.pumpAndSettle();
      }
      expect(owner.snapshot.settings.volumeBoost, .72);
      expect(owner.snapshot.settings.autoNext, isFalse);
      expect(owner.snapshot.settings.autoSkipOp, isTrue);
    },
  );

  for (final switchAccount in [false, true]) {
    testWidgets(
      'endpoint edits preserve concurrent changes (account changed=$switchAccount)',
      (tester) async {
        final owner = await _mount(
          tester,
          const ServiceSettingsPage(kind: 'danmaku'),
        );
        final edit = find.text('自建接口地址');
        await tester.ensureVisible(edit);
        await tester.pumpAndSettle();
        await tester.tap(edit);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), '  fixture  ');
        owner.change(
          (s) => s.copyWith(
            accountSession: switchAccount ? signedIn : null,
            services: s.services.copyWith(
              customDanmakuEndpoint: 'updated',
              customDanmakuEnabled: true,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存'));
        await tester.pumpAndSettle();
        expect(
          owner.snapshot.services.customDanmakuEndpoint,
          switchAccount ? 'updated' : 'fixture',
        );
        expect(owner.snapshot.services.customDanmakuEnabled, isTrue);
      },
    );
  }

  testWidgets('playback editor and discovery agree on incomplete addresses', (
    tester,
  ) async {
    final owner = await _mount(
      tester,
      const ServiceSettingsPage(kind: 'playback'),
    );
    final original = owner.snapshot.services.playbackBackendEndpoint;
    await tester.ensureVisible(find.text('服务地址'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('服务地址'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('playback_backend_endpoint_field'));
    final save = find.byKey(const ValueKey('save_playback_backend_endpoint'));
    await tester.enterText(field, 'https:///catalog');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(owner.snapshot.services.playbackBackendEndpoint, original);
    expect(field, findsOneWidget);
    await tester.enterText(field, ' https://example.com/catalog/// ');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(
      owner.snapshot.services.playbackBackendEndpoint,
      'https://example.com/catalog',
    );
    expect(owner.snapshot.services.playbackBackendSelfHosted, isTrue);
    expect(field, findsNothing);
  });

  testWidgets('a new account cannot inherit an old transport confirmation', (
    tester,
  ) async {
    final owner = await _mount(
      tester,
      const ServiceSettingsPage(kind: 'playback'),
    );
    owner.change(
      (s) => s.copyWith(
        services: s.services.copyWith(
          playbackBackendSelfHosted: true,
          playbackBackendEndpoint: '',
          playbackBackendEnabled: false,
          allowInsecurePlaybackBackend: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('setting_switch_允许不安全 HTTP'));
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    owner.change((s) => s.copyWith(accountSession: signedIn));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('confirm_insecure_playback_backend')),
    );
    await tester.pumpAndSettle();
    expect(owner.snapshot.services.allowInsecurePlaybackBackend, isFalse);
  });
  const pages = [
    ProfilePage(),
    DownloadManagementPage(),
    FeedbackPage(),
    LibraryPage(
      title: '收藏',
      emptyTitle: '空',
      emptyMessage: '待添加',
      entriesOf: _favorites,
    ),
    SettingsHubPage(),
    RuleManagementPage(),
    RuleRepositoryPage(),
    AccountSettingsPage(),
    SettingsPage(),
    ServiceSettingsPage(kind: 'playback'),
    BangumiSyncPage(),
    DanmakuSettingsPage(),
    MiscSettingsPage(),
    AppearanceSettingsPage(),
    HomeSettingsPage(),
  ];
  for (final page in pages) {
    testWidgets(
      '${page.runtimeType} ignores playback ticks and observes identity changes',
      (tester) async {
        final owner = await _mount(tester, page);
        final content = find.byType(AppChrome).evaluate().isNotEmpty
            ? find.byType(AppChrome)
            : find.byType(Scaffold);
        Widget shell() => tester.widget(content.first);
        final before = shell();
        var rendered = 0;
        var previous = before;
        for (var i = 1; i <= 8; i++) {
          owner.change(
            (state) => state.copyWith(
              history: [
                LibraryEntry(
                  subject: _subject,
                  updatedAt: DateTime.utc(2026),
                  positionSeconds: i,
                ),
              ],
            ),
          );
          await tester.pump();
          if (!identical(previous, shell())) rendered++;
          previous = shell();
        }
        expect(rendered, 0);
        final session = LocalAccountSession(current: _user, available: [_user]);
        owner.change((state) => state.copyWith(accountSession: session));
        await tester.pumpAndSettle();
        final signedIn = shell();
        expect(signedIn, isNot(same(before)));
        owner.change(
          (state) =>
              state.copyWith(accountSession: const LocalAccountSession()),
        );
        await tester.pumpAndSettle();
        expect(shell(), isNot(same(signedIn)));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('hub summaries change with the preferences they display', (
    tester,
  ) async {
    final owner = await _mount(tester, const SettingsHubPage());
    owner.change(
      (state) => state.copyWith(
        misc: const MiscSettings(bangumiAutoSyncProgress: true),
        danmaku: state.danmaku.copyWith(enabled: false),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('自动同步进度'), findsOneWidget);
    expect(find.text('关闭'), findsOneWidget);
    owner.change(
      (state) => state.copyWith(
        misc: const MiscSettings(bangumiAutoSyncProgress: false),
        danmaku: state.danmaku.copyWith(enabled: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('自动同步进度'), findsNothing);
    expect(find.text('开启'), findsOneWidget);
  });

  testWidgets('source list still handles toggles, empty and load error', (
    tester,
  ) async {
    final owner = await _mount(tester, const RuleManagementPage());
    owner.change(
      (state) => state.copyWith(
        sourceCatalog: state.sourceCatalog.copyWith(
          playbackRuleCounts: const {'fixture-1': 1},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('示例一'), findsOneWidget);
    final firstSwitch = find.byKey(
      const ValueKey('automaticRulePackage:fixture-1'),
    );
    expect(find.text('还没有扩展来源'), findsNothing);
    expect(tester.widget<Switch>(firstSwitch).value, isTrue);
    owner.change(
      (state) => state.copyWith(
        sourceCatalog: state.sourceCatalog.toggleSource('fixture-1', false),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(firstSwitch).value, isFalse);
    owner.change(
      (state) => state.copyWith(sourceCatalog: const SourceCatalogState()),
    );
    await tester.pumpAndSettle();
    expect(find.text('示例一'), findsNothing);
    expect(find.text('还没有扩展来源'), findsOneWidget);
    owner.change(
      (state) => state.copyWith(
        sourceCatalog: const SourceCatalogState(
          loadError: 'private-catalog-diagnostic',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('private-catalog-diagnostic'), findsNothing);
    expect(find.textContaining('自动来源暂时无法加载'), findsOneWidget);
    expect(find.text('还没有扩展来源'), findsNothing);
  });
}

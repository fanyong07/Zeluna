import 'dart:async';
import 'dart:convert';

import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_page.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:anime/src/sources/source_catalog_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('bulk actions cannot claim an unapproved rule is enabled', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1180, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final owner = _PermissionUiAnimeController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => owner)],
        child: const MaterialApp(home: RuleManagementPage()),
      ),
    );
    await tester.pumpAndSettle();
    final all = find.ancestor(
      of: find.text('全部启用'),
      matching: find.byWidgetPredicate((widget) => widget is OutlinedButton),
    );
    expect(tester.widget<OutlinedButton>(all).onPressed, isNull);
    final group = find.byKey(const ValueKey('ruleGroupToggle:anime'));
    expect(tester.widget<FilledButton>(group).onPressed, isNull);
    expect(find.textContaining('1 个需单独授权'), findsOneWidget);
    await tester.tap(find.byTooltip('展开番剧规则'));
    await tester.pumpAndSettle();
    final toggle = find.byKey(ValueKey('ruleToggle:${_rule.id}'));
    expect(find.text('待授权'), findsOneWidget);
    expect(find.text('原生解析'), findsOneWidget);
    expect(find.textContaining('开启前请先确认'), findsOneWidget);
    expect(tester.widget<Switch>(toggle).onChanged, isNotNull);
    expect(tester.widget<Switch>(toggle).value, isFalse);
  });

  final futureRule = _rule.copyWith(
    permissionManifest: _rule.permissionManifest!.copyWith(
      minimumCoreVersion: '99.0.0',
    ),
  );
  testWidgets('a rule preview explains core incompatibility before install', (
    tester,
  ) async {
    final owner = await _openImport(
      tester,
      '从剪贴板导入',
      clipboard: jsonEncode({
        'rules': [futureRule.toJson()],
      }),
    );
    expect(find.textContaining('版本不兼容'), findsOneWidget);
    expect(owner.attempts, isEmpty);
  });

  for (final (approved, width) in const [(false, 400.0), (true, 1180.0)]) {
    testWidgets(
      'core incompatibility takes precedence over approval=$approved',
      (tester) async {
        tester.view.physicalSize = Size(width, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final owner = _PermissionUiAnimeController()
          ..initialPlugins = RulePluginState(
            installedIds: {futureRule.id},
            customRules: [futureRule],
            approvedPermissionDigests: {
              if (approved)
                futureRule.id: futureRule.effectiveManifest.permissionDigest,
            },
          );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => owner)],
            child: const MaterialApp(home: RuleManagementPage()),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('需单独授权'), findsNothing);
        await tester.tap(find.byTooltip('展开番剧规则'));
        await tester.pumpAndSettle();
        final toggle = tester.widget<Switch>(
          find.byKey(ValueKey('ruleToggle:${futureRule.id}')),
        );
        expect(toggle.value, isFalse);
        expect(toggle.onChanged, isNull);
        expect(find.text('版本不兼容'), findsOneWidget);
        expect(find.textContaining('请更新 Zeluna'), findsOneWidget);
        expect(find.text('待授权'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a stored invalid subscription reports its error on the repository page',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final owner = _ReviewController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => owner)],
          child: const MaterialApp(home: RuleRepositoryPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('预览订阅并确认权限'));
      await tester.pumpAndSettle();
      expect(find.text('请输入完整的 http/https JSON 文件地址。'), findsOneWidget);
      expect(find.byType(RuleRepositoryPage), findsOneWidget);
      expect(owner.attempts, isEmpty);
    },
  );

  for (final started in [false, true]) {
    testWidgets(
      'retiring a subscription drops its review and errors, started=$started',
      (tester) async {
        tester.view.physicalSize = const Size(1180, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final owner = _ReviewController();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(() => owner)],
            child: const MaterialApp(home: RuleRepositoryPage()),
          ),
        );
        await tester.pumpAndSettle();
        final review = tester
            .widget<ActionChip>(find.byType(ActionChip).first)
            .onPressed!;
        if (started) review();
        owner.removeSubscription();
        await tester.pumpAndSettle();
        expect(find.byTooltip('预览订阅并确认权限'), findsNothing);
        if (!started) review();
        await tester.pumpAndSettle();
        expect(find.text('请输入完整的 http/https JSON 文件地址。'), findsNothing);
        expect(owner.attempts, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'automatic groups scan each source once per snapshot and keep ordered toggles',
    (tester) async {
      tester.view.physicalSize = const Size(1180, 1100);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final first = _CountingCatalog();
      final owner = _PackageController(first);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => owner)],
          child: const MaterialApp(home: RuleManagementPage()),
        ),
      );
      await tester.pumpAndSettle();
      const key = ValueKey('automaticRulePackage:0|2');
      final group = find.byKey(key);
      expect(tester.widget<Switch>(group).value, isFalse);
      expect(find.textContaining('共 4 条线路'), findsOneWidget);
      expect(find.textContaining('同名来源已启用 1/2'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('automaticRulePackage:3')),
        findsNothing,
      );
      await tester.tap(group);
      await tester.tap(find.byKey(const ValueKey('automaticRulePackage:1')));
      await tester.pumpAndSettle();
      expect(owner.writes, ['0,2=true', '1=false']);
      final cold = first.reads;
      await tester.tap(find.byTooltip('展开番剧规则'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('一键测速体检'));
      await tester.pump();
      owner.completeHealthProbe();
      await tester.pumpAndSettle();
      expect(first.reads, cold);
      expect(cold, first.sources.length);
      final staleToggle = tester.widget<Switch>(group).onChanged!;
      final replacement = _CountingCatalog(allEnabled: true);
      owner.replace(replacement);
      await tester.pumpAndSettle();
      expect(tester.widget<Switch>(group).value, isTrue);
      expect(find.textContaining('同名来源已启用 2/2'), findsOneWidget);
      expect(replacement.reads, replacement.sources.length);
      staleToggle(false);
      await tester.pump();
      expect(owner.writes, ['0,2=true', '1=false']);
      await tester.tap(group);
      await tester.pump();
      expect(owner.writes.last, '0,2=false');
    },
  );

  testWidgets(
    'a batch preview needs one confirmation and does not enable rules before it',
    (tester) async {
      tester.view.physicalSize = const Size(400, 840);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': _batchJson} : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      final controller = _PermissionUiAnimeController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => controller)],
          child: const MaterialApp(home: RuleManagementPage()),
        ),
      );
      await tester.pumpAndSettle();

      Future<void> openPreview() async {
        await tester.tap(find.byTooltip('添加规则'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('从剪贴板导入'));
        await tester.pumpAndSettle();
      }

      await openPreview();
      expect(find.text('预览规则 · 本地测试合集'), findsOneWidget);
      expect(find.textContaining('页面域名：media.example'), findsWidgets);
      expect(controller.confirmedRules, isEmpty);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(controller.confirmedRules, isEmpty);

      await openPreview();
      await tester.tap(find.text('全部安装并启用'));
      await tester.pumpAndSettle();
      expect(controller.confirmations, 1);
      expect(controller.confirmedRules.map((rule) => rule.name), [
        '电影测试源',
        '剧集测试源',
      ]);
      expect(find.text('确认规则权限'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'approval sends the displayed revision and rejects stale dialogs',
    (tester) async {
      tester.view.physicalSize = const Size(1000, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final owner = _ApprovalController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => owner)],
          child: const MaterialApp(home: RuleManagementPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('展开番剧规则'));
      await tester.pumpAndSettle();
      Future<void> confirmAfter(void Function() change) async {
        await tester.tap(
          find.byKey(const ValueKey('ruleToggle:custom:permission-ui')),
        );
        await tester.pumpAndSettle();
        change();
        await tester.pumpAndSettle();
        await tester.tap(find.text('批准并启用'));
        await tester.pumpAndSettle();
      }

      owner.viewCurrent = false;
      await tester.tap(
        find.byKey(const ValueKey('ruleToggle:custom:permission-ui')),
      );
      await tester.pumpAndSettle();
      expect(find.text('批准并启用'), findsNothing);
      expect(owner.attempts, isEmpty);
      owner.viewCurrent = true;
      await confirmAfter(owner.refresh);
      expect(owner.attempts, [
        (_rule.id, _rule.effectiveManifest.permissionDigest, 1),
      ]);
      expect(find.text('规则已变更，请重新确认权限'), findsOneWidget);
      await confirmAfter(() => owner.version++);
      expect(owner.attempts, hasLength(1));
      expect(find.text('账号已切换，请重新确认规则权限'), findsOneWidget);
    },
  );

  for (final retire in ['switch', 'close']) {
    testWidgets('two-step refresh stops after account or page $retire', (
      tester,
    ) async {
      final owner = _ApprovalController();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(() => owner)],
          child: const MaterialApp(home: RuleManagementPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('刷新'));
      await tester.pump();
      expect(owner.startedRefresh, isTrue);
      if (retire == 'switch') {
        owner.version++;
      } else {
        await tester.pumpWidget(const SizedBox.shrink());
      }
      owner.managedRefresh.complete(true);
      await tester.pumpAndSettle();
      expect(owner.repositoryRefreshes, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('untrusted rule shows its complete permissions before enabling', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          animeControllerProvider.overrideWith(
            _PermissionUiAnimeController.new,
          ),
        ],
        child: const MaterialApp(home: RuleManagementPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('展开番剧规则'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('ruleToggle:custom:permission-ui')),
    );
    await tester.pumpAndSettle();

    expect(find.text('确认规则权限'), findsOneWidget);
    expect(find.text('批准并启用'), findsOneWidget);
    expect(find.text('未信任'), findsWidgets);
    expect(find.text('page.example.com'), findsOneWidget);
    expect(find.text('media.example.net'), findsOneWidget);
    expect(find.text('仅当前任务'), findsOneWidget);
    expect(find.text('Referer、User-Agent'), findsOneWidget);
    expect(find.textContaining('规则更新后会再问你一次'), findsOneWidget);

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('确认规则权限'), findsNothing);
  });

  testWidgets('health check exposes cancellation while the batch is running', (
    tester,
  ) async {
    final controller = _PermissionUiAnimeController();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [animeControllerProvider.overrideWith(() => controller)],
        child: const MaterialApp(home: RuleManagementPage()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('一键测速体检'));
    await tester.pump();
    expect(find.byTooltip('体检中'), findsOneWidget);
    await tester.tap(find.byTooltip('体检中'));
    expect(controller.healthCancelCalls, 1);
    controller.completeHealthProbe();
    await tester.pumpAndSettle();
    expect(find.byTooltip('一键测速体检'), findsOneWidget);
  });
  testWidgets('selective install retries without changing the approval set', (
    tester,
  ) async {
    final controller = await _openImport(tester, '从剪贴板导入');
    final action = find.widgetWithText(OutlinedButton, '仅安装所选');
    expect(tester.widget<OutlinedButton>(action).onPressed, isNull);
    await tester.tap(find.byType(CheckboxListTile).last);
    await tester.pumpAndSettle();
    controller.pending = Completer<void>();
    await tester.tap(action);
    await tester.pump();
    expect(controller.attempts.single, ['剧集测试源']);
    expect(tester.widget<OutlinedButton>(action).onPressed, isNull);
    expect(
      tester
          .widget<CheckboxListTile>(find.byType(CheckboxListTile).first)
          .onChanged,
      isNull,
    );
    expect(find.text('正在导入'), findsOneWidget);
    controller.pending!.completeError(const FormatException('模拟保存失败'));
    controller.pending = null;
    await tester.pumpAndSettle();
    expect(find.text('模拟保存失败'), findsOneWidget);
    expect(
      tester.widget<CheckboxListTile>(find.byType(CheckboxListTile).last).value,
      isTrue,
    );
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(controller.attempts, [
      ['剧集测试源'],
      ['剧集测试源'],
    ]);
    expect(controller.confirmations, 0);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('已安装 1 条规则，未额外启用'), findsOneWidget);
  });

  testWidgets('a rule preview cannot install into a different account', (
    tester,
  ) async {
    final controller = await _openImport(tester, '从剪贴板导入');
    controller.version++;
    await tester.tap(find.text('全部安装并启用'));
    await tester.pumpAndSettle();
    expect(controller.attempts, isEmpty);
    expect(find.text('账号已切换，请重新打开规则预览。'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('empty and incomplete repository addresses keep the form open', (
    tester,
  ) async {
    final controller = await _openImport(tester, '粘贴 GitHub 仓库或规则文件地址');
    await tester.tap(find.text('扫描 / 预览'));
    await tester.pumpAndSettle();
    expect(find.text('请输入 GitHub 仓库或规则文件地址'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'incomplete');
    await tester.tap(find.text('扫描 / 预览'));
    await tester.pumpAndSettle();
    expect(find.text('请输入完整的 http/https JSON 文件地址。'), findsOneWidget);
    expect(find.text('incomplete'), findsOneWidget);
    expect(controller.attempts, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('saving a site does not require a parser or enable search', (
    tester,
  ) async {
    final controller = await _openImport(tester, '手动添加站点');
    await tester.enterText(find.byType(TextField).first, '离线站点');
    await tester.enterText(
      find.byType(TextField).at(1),
      'https://site.example/',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = controller.manual.single;
    expect(saved['searchUrl'], isEmpty);
    expect(saved['searchable'], isFalse);
    expect(saved['quickSearch'], isFalse);
    expect(find.text('已保存站点「离线站点」，未启用自动查线'), findsOneWidget);
  });

  testWidgets('invalid site and rejected import never claim success', (
    tester,
  ) async {
    final controller = await _openImport(tester, '手动添加站点');
    await tester.enterText(find.byType(TextField).first, '离线站点');
    for (final address in [
      '无效地址',
      'about:blank',
      'https://site.invalid:70000/',
      'https://bad host.invalid/',
    ]) {
      await tester.enterText(find.byType(TextField).at(1), address);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(find.text('请填写可打开的 http 或 https 站点主页'), findsOneWidget);
      expect(controller.manual, isEmpty);
    }
    controller.acceptManual = false;
    await tester.enterText(
      find.byType(TextField).at(1),
      'https://site.example/',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(controller.manual, hasLength(1));
    expect(find.text('未保存站点，请检查名称和地址'), findsOneWidget);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('已保存站点'), findsNothing);
  });

  testWidgets(
    'manual save validates the form and commits the selected type exactly once',
    (tester) async {
      final controller = await _openImport(tester, '手动添加站点');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(controller.manual, isEmpty);
      expect(find.text('请填写站点名称和主页'), findsOneWidget);
      await _fillManual(tester);
      await tester.tap(find.byType(DropdownButtonFormField<RuleContentType>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(RuleContentType.movie.label).last);
      await tester.pumpAndSettle();
      controller.pending = Completer<void>();
      await tester.tap(find.text('保存'));
      await tester.tap(find.text('保存'));
      await tester.pump();
      expect(controller.manual, hasLength(1));
      expect(
        tester.widget<TextField>(find.byType(TextField).first).enabled,
        isFalse,
      );
      final rule = controller.manual.single;
      expect(rule['name'], r'测试 "A" \B');
      expect(rule['baseUrl'], 'https://site.example/');
      expect(rule['searchUrl'], 'https://site.example/?q=@keyword');
      expect(rule['contentType'], 'movie');
      expect(rule['source'], 'custom');
      expect(rule['unsupportedReason'], isNotEmpty);
      expect(rule['filterable'], isFalse);
      controller.pending!.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text(r'已保存站点「测试 "A" \B」，未启用自动查线'), findsOneWidget);
    },
  );

  testWidgets(
    'manual save failure preserves input for retry and rechecks account scope',
    (tester) async {
      final controller = await _openImport(tester, '手动添加站点');
      await _fillManual(tester);
      controller.pending = Completer<void>();
      await tester.tap(find.text('保存'));
      await tester.pump();
      controller.pending!.completeError(const FormatException('本地写入失败'));
      controller.pending = null;
      await tester.pumpAndSettle();
      expect(find.text('本地写入失败'), findsOneWidget);
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        tester
            .widget<EditableText>(find.byType(EditableText).first)
            .controller
            .text,
        contains('测试'),
      );
      controller.version++;
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(controller.manual, hasLength(1));
      expect(find.textContaining('账号已切换'), findsOneWidget);
    },
  );
}

Future<_ImportController> _openImport(
  WidgetTester tester,
  String label, {
  String clipboard = _batchJson,
}) async {
  tester.view.physicalSize = const Size(1040, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async =>
        call.method == 'Clipboard.getData' ? {'text': clipboard} : null,
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );
  final controller = _ImportController();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [animeControllerProvider.overrideWith(() => controller)],
      child: const MaterialApp(home: RuleManagementPage()),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byTooltip('添加规则'));
  await tester.pumpAndSettle();
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
  return controller;
}

Future<void> _fillManual(WidgetTester tester) async {
  final fields = find.byType(TextField);
  await tester.enterText(fields.at(0), r'  测试 "A" \B  ');
  await tester.enterText(fields.at(1), ' https://site.example/ ');
  await tester.enterText(fields.at(2), ' https://site.example/?q=@keyword ');
  await tester.pumpAndSettle();
}

class _ReviewController extends _ImportController {
  void removeSubscription() {
    final snapshot = state.requireValue;
    state = AsyncData(
      snapshot.copyWith(
        rulePlugins: snapshot.rulePlugins.copyWith(repositories: const []),
      ),
    );
  }

  @override
  Future<AnimeState> build() async {
    final snapshot = await super.build();
    return snapshot.copyWith(
      rulePlugins: snapshot.rulePlugins.copyWith(
        repositories: [
          RuleRepositoryRecord(
            id: 'fixture',
            name: '演示合集',
            url: 'incomplete',
            importedAt: DateTime.utc(2026),
            ruleCount: 1,
          ),
        ],
      ),
    );
  }
}

class _ApprovalController extends _PermissionUiAnimeController {
  var version = 1;
  var viewCurrent = true;

  @override
  bool get isAccountViewCurrent => viewCurrent;

  final managedRefresh = Completer<bool>();
  var startedRefresh = false;
  var repositoryRefreshes = 0;

  @override
  Future<bool> refreshManagedCommunityRules() {
    startedRefresh = true;
    return managedRefresh.future;
  }

  @override
  Future<RuleRepositoryRefreshResult> refreshRuleRepositories() async {
    repositoryRefreshes++;
    return const RuleRepositoryRefreshResult(
      repositoryCount: 0,
      refreshedCount: 0,
      failedCount: 0,
      ruleCount: 0,
    );
  }

  final attempts = <(String, String, int)>[];

  @override
  int get accountContextVersion => version;

  @override
  bool isAccountContextCurrent(int expected) => expected == version;

  void refresh() {
    final current = state.requireValue;
    state = AsyncData(
      current.copyWith(
        rulePlugins: current.rulePlugins.copyWith(
          customRules: [_rule.copyWith(version: '3.0')],
        ),
      ),
    );
  }

  @override
  Future<bool> approveRulePluginPermissionsAndEnable(
    String id, {
    required String expectedDigest,
    required int expectedAccountContextVersion,
  }) async {
    attempts.add((id, expectedDigest, expectedAccountContextVersion));
    return false;
  }
}

class _ImportController extends _PermissionUiAnimeController {
  bool acceptManual = true;
  final manual = <Map<String, dynamic>>[];
  final attempts = <List<String>>[];
  Completer<void>? pending;
  int version = 1;

  @override
  int get accountContextVersion => version;

  @override
  bool isAccountContextCurrent(int expected) => expected == version;

  @override
  Future<RuleImportResult> importRuleRepositoryText(String text) async {
    final bundle = jsonDecode(text) as Map;
    manual.add((bundle['rules'] as List).single as Map<String, dynamic>);
    await pending?.future;
    return RuleImportResult(
      repositoryName: bundle['name'],
      ruleCount: 1,
      installedCount: acceptManual ? 1 : 0,
      enabledCount: 0,
    );
  }

  @override
  Future<RuleImportResult> importSelectedRulePlugins({
    required String repositoryName,
    required List<RulePlugin> rules,
    String sourceUrl = '',
    bool enable = false,
    bool isComplete = true,
  }) async {
    attempts.add(rules.map((rule) => rule.name).toList());
    await pending?.future;
    return super.importSelectedRulePlugins(
      repositoryName: repositoryName,
      rules: rules,
      sourceUrl: sourceUrl,
      enable: enable,
      isComplete: isComplete,
    );
  }
}

class _CountingCatalog extends SourceCatalogState {
  _CountingCatalog({bool allEnabled = false})
    : super(
        sources: [
          for (final (index, name) in [
            'Demo',
            'Single',
            ' demo ',
            'Hidden',
          ].indexed)
            VideoSource.fromJson({
              'id': '$index',
              'name': name,
              'kind': 'tvBox',
              'enabled': index != 2 || allEnabled,
            }),
        ],
        playbackRuleCounts: const {'0': 3, '1': 2, '2': 1},
      );

  int reads = 0;

  @override
  int playbackRuleCountFor(String id) {
    reads++;
    return super.playbackRuleCountFor(id);
  }
}

class _PackageController extends _PermissionUiAnimeController {
  _PackageController(this.catalog);
  final SourceCatalogState catalog;
  final writes = <String>[];

  @override
  Future<AnimeState> build() async =>
      (await super.build()).copyWith(sourceCatalog: catalog);

  void replace(SourceCatalogState next) {
    state = AsyncData(state.requireValue.copyWith(sourceCatalog: next));
  }

  @override
  Future<void> toggleVideoSource(String id, bool enabled) async =>
      writes.add('$id=$enabled');

  @override
  Future<void> setVideoSourcesEnabled(
    Iterable<String> ids,
    bool enabled,
  ) async => writes.add('${ids.join(',')}=$enabled');
}

class _PermissionUiAnimeController extends AnimeController {
  RulePluginState? initialPlugins;
  var confirmations = 0;
  var healthCancelCalls = 0;
  List<RulePlugin> confirmedRules = [];
  Completer<List<RuleHealthProbeResult>>? _healthProbe;

  @override
  Future<List<RuleHealthProbeResult>> probeEnabledRulePlugins({
    Duration timeout = const Duration(seconds: 5),
    int concurrency = 6,
  }) {
    _healthProbe = Completer<List<RuleHealthProbeResult>>();
    return _healthProbe!.future;
  }

  @override
  void cancelRuleHealthProbe() {
    healthCancelCalls++;
  }

  void completeHealthProbe() {
    if (!(_healthProbe?.isCompleted ?? true)) {
      _healthProbe!.complete(const <RuleHealthProbeResult>[]);
    }
  }

  @override
  Future<RuleImportResult> importSelectedRulePlugins({
    required String repositoryName,
    required List<RulePlugin> rules,
    String sourceUrl = '',
    bool enable = false,
    bool isComplete = true,
  }) async {
    if (enable) {
      confirmations++;
      confirmedRules = rules;
    }
    return RuleImportResult(
      repositoryName: repositoryName,
      ruleCount: rules.length,
      installedCount: rules.length,
      enabledCount: enable ? rules.length : 0,
    );
  }

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: const AnimeHomeFeed(
      hero: _subject,
      recent: [],
      recommended: [],
      index: [],
      categories: [],
      tags: [],
    ),
    rulePlugins:
        initialPlugins ??
        RulePluginState(installedIds: {_rule.id}, customRules: [_rule]),
  );
}

const _batchJson = '''
{
  "name": "本地测试合集",
  "sites": [
    {"type":1,"api":"https://media.example/a","name":"电影测试源"},
    {"type":1,"api":"https://media.example/b","name":"剧集测试源"}
  ]
}
''';

final _rule = RulePlugin(
  id: 'custom:permission-ui',
  name: '权限测试规则',
  version: '2.0',
  source: RuleSourceKind.custom,
  contentType: RuleContentType.anime,
  engine: 'native',
  updatedAt: DateTime.utc(2026, 8, 1),
  qualityScore: 80,
  tags: ['test'],
  baseUrl: 'https://page.example.com/',
  searchUrl: 'https://page.example.com/search?wd=@keyword',
  searchable: true,
  quickSearch: true,
  filterable: false,
  kazumi: KazumiParserConfig(
    searchList: '//article',
    searchName: '//h2',
    searchResult: '//a',
    chapterRoads: '//ul',
    chapterResult: '//li/a',
  ),
  permissionManifest: const RulePermissionManifest(
    id: 'custom:permission-ui',
    name: '权限测试规则',
    version: '2.0',
    engine: 'native',
    contentTypes: ['anime'],
    sourceRepository: 'https://rules.example.org/index.json',
    contentHash: '',
    signature: '',
    trustLevel: RuleTrustLevel.untrusted,
    pageDomains: ['page.example.com'],
    mediaDomains: ['media.example.net'],
    javascript: true,
    webViewSniffing: true,
    cookiePolicy: RuleCookiePolicy.taskScoped,
    cleartextHttp: false,
    customReferer: true,
    customOrigin: false,
    customUserAgent: true,
    minimumCoreVersion: '1.0.0',
  ),
);

const _subject = AnimeSubject(
  id: 1,
  title: '测试',
  originalTitle: 'Test',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: '',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 1,
);

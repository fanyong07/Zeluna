import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/anime_probe_session.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/ui/anime_probe_controls.dart';
import 'package:anime/src/player/ui/playback_line_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PlaybackLine row(int id, {bool verified = false}) => PlaybackLine(
  id: 'r$id',
  providerId: 'provider$id',
  episodeId: 11,
  providerName: '源${String.fromCharCode(64 + id)}',
  title: '1080P',
  quality: '1080P',
  format: 'MP4',
  url: 'https://cdn.example/video/$id.mp4?signature=private',
  available: true,
  serverVerified: true,
  clientVerified: verified,
  latency: const Duration(milliseconds: 3),
);

void main() {
  testWidgets(
    'pin, temporary playback and undo remain usable on a narrow screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late BuildContext page;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.6)),
            child: child!,
          ),
          home: Builder(
            builder: (context) {
              page = context;
              return const Scaffold();
            },
          ),
        ),
      );
      for (final option in {
        '设为本番优先': AnimeLineAction.pin,
        '仅本次使用': AnimeLineAction.once,
        '撤销广告标记': AnimeLineAction.undo,
        '取消本番偏好': AnimeLineAction.unpin,
        '恢复默认顺序': AnimeLineAction.reset,
      }.entries) {
        final pinned = option.value == AnimeLineAction.unpin;
        final reported = option.value == AnimeLineAction.undo;
        final result = showAnimeLineOptions(
          context: page,
          name: '源AB-123',
          canPin: !reported,
          hasPin: pinned,
          pinned: pinned,
          canSelect: true,
          canReset: true,
          reported: reported,
          canRetest: true,
          reason: '近期播放稳定',
          response: const Duration(milliseconds: 20),
          firstChunk: const Duration(milliseconds: 171),
          firstFrame: const Duration(milliseconds: 620),
        );
        await tester.pumpAndSettle();
        expect(find.text('响应 20 ms'), findsOneWidget);
        expect(find.text('首块 171 ms'), findsOneWidget);
        expect(find.text('解码首帧 620 ms'), findsOneWidget);
        if (pinned || reported) expect(find.text('设为本番优先'), findsNothing);
        if (reported) expect(find.text('标记疑似广告'), findsNothing);
        await tester.ensureVisible(find.text(option.key));
        await tester.pumpAndSettle();
        await tester.tap(find.text(option.key));
        await tester.pumpAndSettle();
        expect(await result, option.value);
        expect(tester.takeException(), isNull);
      }
      for (final approved in [false, true]) {
        final result = confirmAnimeRouteReset(page);
        await tester.pumpAndSettle();
        await tester.tap(find.text(approved ? '恢复默认' : '取消'));
        await tester.pumpAndSettle();
        expect(await result, approved);
        expect(tester.takeException(), isNull);
      }
    },
  );

  test('failed estimates disappear without losing precise byte counts', () {
    final v = row(1, verified: true).withEvidence(format: 'HLS');
    final old = v.withEvidence(
      sizeBytes: 45200,
      sizeEstimated: true,
      sizeLabel: '约 45 KB',
    );
    final current = mergePlaybackLineMediaMetadata(
      current: old,
      metadata: v,
      clearStaleEstimate: true,
    );
    expect(current.sizeBytes, isNull);
    expect(current.sizeLabel, isNull);
    expect(current.sizeEstimated, isFalse);
    expect(
      mergePlaybackLineMediaMetadata(
        current: old.withEvidence(sizeEstimated: false),
        metadata: v,
        clearStaleEstimate: true,
      ).sizeBytes,
      45200,
    );
  });

  test('stable positions survive a late result, disappear on panel close', () {
    final order = AnimePanelOrder();
    final a = row(1), b = row(2), c = row(3);
    order.stabilize([a, b]);
    final updated = [c, b.withEvidence(latency: Duration.zero), a];
    order.stabilize(updated);
    expect(updated.map((e) => e.id), ['r1', 'r2', 'r3']);
    order.clear();
    final next = [b, a];
    order.stabilize(next);
    expect(next.first.id, 'r2');
  });

  testWidgets(
    'only measured values appear and a retest never selects the route',
    (t) async {
      var chosen = 0, options = 0;
      final calls = <Completer<PlaybackLine>>[];
      final line = row(1);
      final session = AnimeProbeSession(
        episodeId: 11,
        verify: (item, token) {
          final task = Completer<PlaybackLine>();
          calls.add(task);
          return task.future;
        },
        onResult: (_, _) {},
      );
      addTearDown(session.dispose);
      final leases = <Object>{};
      void visibility(Object o, bool shown) {
        if (shown) {
          leases.add(o);
        } else {
          leases.remove(o);
        }
        session.setPanelOpen(leases.isNotEmpty);
      }

      final order = AnimePanelOrder();
      Widget page({double width = 352, double scale = 1}) => MaterialApp(
        home: Scaffold(
          body: MediaQuery(
            data: MediaQueryData(
              size: Size(width, 680),
              textScaler: TextScaler.linear(scale),
            ),
            child: SizedBox(
              width: width,
              height: 580,
              child: AnimeLineScope(
                session: session,
                order: order,
                onVisibility: visibility,
                options: (context, item) {
                  options++;
                  session.retest(item);
                },
                pinned: (_) => false,
                child: AnimeProbePanel(
                  child: ListView(
                    children: [
                      PlaybackLineTile(
                        line: line,
                        selected: true,
                        compact: true,
                        index: 0,
                        onTap: () => chosen++,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      session.sync([line], scanning: false, ready: false, buffering: false);
      await t.pumpWidget(page());
      expect(leases.length, 1);
      expect(find.text('未测'), findsOneWidget);
      expect(find.text('3ms'), findsNothing);
      expect(find.textContaining('private'), findsNothing);
      session.sync([line], scanning: false, ready: true, buffering: false);
      await t.pumpAndSettle();
      expect(find.text('测速中'), findsOneWidget);
      await t.tap(find.text('停止检测'));
      await t.pumpAndSettle();
      expect(find.text('未测'), findsOneWidget);
      expect(find.text('继续检测'), findsOneWidget);
      calls.single.complete(
        line.withEvidence(outcome: ClientProbeOutcome.passed),
      );
      await t.pumpAndSettle();
      expect(find.text('未测'), findsOneWidget);
      await t.tap(find.text('继续检测'));
      await t.pumpAndSettle();
      calls.last.complete(
        line.withEvidence(
          outcome: ClientProbeOutcome.passed,
          latency: const Duration(milliseconds: 853),
          probeResponseTime: const Duration(milliseconds: 23),
          probeFirstChunkTime: const Duration(milliseconds: 45),
          sizeBytes: 64000000,
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('45ms'), findsOneWidget);
      expect(find.text('853ms'), findsNothing);
      expect(find.text('全部重测'), findsOneWidget);
      expect(
        t.getCenter(find.text('当前')).dx,
        lessThan(t.getCenter(find.text('45ms')).dx),
      );
      expect(
        (t.getCenter(find.text('当前')).dy - t.getCenter(find.text('45ms')).dy)
            .abs(),
        lessThan(4),
      );
      final menu = find.byKey(const ValueKey('line-options-r1'));
      final card = t.getRect(find.byKey(const ValueKey('route-tap-r1')));
      expect(t.getCenter(menu).dx, greaterThan(card.right - 48));
      await t.tapAt(Offset(card.center.dx, t.getCenter(menu).dy));
      await t.pumpAndSettle();
      expect(chosen, 1);
      expect(options, 0);
      await t.tap(menu);
      await t.pumpAndSettle();
      expect(options, 1);
      expect(calls.length, 3);
      expect(chosen, 1);
      for (final width in [320.0, 398.0, 760.0]) {
        await t.pumpWidget(page(width: width, scale: 1.7));
        await t.pumpAndSettle();
        expect(t.takeException(), isNull);
        expect(leases.length, 1);
      }
      await t.pumpWidget(const SizedBox.shrink());
      expect(leases, isEmpty);
      expect(session.budget.panelOpen, isFalse);
      calls.last.complete(line);
      await t.pump();
    },
  );
}

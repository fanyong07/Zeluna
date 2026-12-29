import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/player/player_page.dart';
import 'package:anime/src/player/ui/playback_line_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PlaybackLine _row(
  String id,
  int delay, {
  int episode = 8,
  String request = 'original',
  String status = '',
  bool available = true,
}) => PlaybackLine(
  id: id,
  providerName: '源$id',
  providerId: id,
  episodeId: episode,
  title: '第$episode集',
  quality: '',
  format: 'HLS',
  url: status == PlaybackDiscoveryStatus.notQueried
      ? null
      : 'https://cdn.example/$id.m3u8',
  headers: {'X-Fixture': request},
  latency: Duration(milliseconds: delay),
  available: available,
  clientVerified: status.isEmpty,
  requiresClientProbe: status == PlaybackDiscoveryStatus.clientProbeRequired,
  diagnosticStatus: status,
);

Widget _host(
  List<PlaybackLine> lines, {
  bool compact = false,
  List<PlaybackLine> failed = const [],
  ValueChanged<PlaybackLine>? select,
  Future<void> Function()? search,
  bool scanning = false,
}) {
  final errors = failed.map(playbackMediaRequestKey).toSet();
  final selected = failed.firstOrNull;
  return MaterialApp(
    home: Scaffold(
      body: compact
          ? PortraitPlaybackLineList(
              lines: lines,
              selectedLine: selected,
              failedRequests: errors,
              onSelected: select ?? (_) {},
            )
          : PlaybackSourcePanel(
              lines: lines,
              selected: selected,
              failedRequests: errors,
              scanning: scanning,
              completedRules: 2,
              totalRules: 5,
              onSelected: select ?? (_) {},
              onPickLocal: () async {},
              onOpenNetwork: (_, _) async {},
              onSearch: search ?? () async {},
            ),
    ),
  );
}

void main() {
  final pending = _row(
    'B',
    10,
    status: PlaybackDiscoveryStatus.clientProbeRequired,
  );
  final chapter = _row(
    'R',
    5,
    status: PlaybackDiscoveryStatus.clientResolverRequired,
  );
  final unavailable = _row(
    'rejected',
    5,
    available: false,
    status: PlaybackDiscoveryStatus.routeUnavailable,
  );
  final next = _row('C', 210);
  final other = _row('D', 300);
  final failed = [for (var i = 1; i <= 4; i++) _row('A-$i', 15 + i)];
  for (final compact in [true, false]) {
    testWidgets(
      'real alternatives visible before failed or pending rows compact=$compact',
      (tester) async {
        tester.view.physicalSize = const Size(360, 580);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final taps = <PlaybackLine>[];
        final lines = [...failed, unavailable, pending, chapter, other, next];
        final original = List<PlaybackLine>.of(lines);
        await tester.pumpWidget(
          _host(lines, compact: compact, failed: failed, select: taps.add),
        );
        expect(find.text('源C').hitTestable(), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('源C')).dy,
          lessThan(tester.getTopLeft(find.text('源D')).dy),
        );
        await tester.tap(find.text('源C'));
        expect(taps, [same(next)]);
        expect(lines, orderedEquals(original));
        if (!compact) {
          expect(find.textContaining('共 8 条线路，2 条可以播放'), findsOneWidget);
        }
      },
    );

    testWidgets('same slot replacement cannot steal a press compact=$compact', (
      tester,
    ) async {
      final taps = <PlaybackLine>[];
      Future<void> show(PlaybackLine e) =>
          tester.pumpWidget(_host([e], compact: compact, select: taps.add));
      for (final replacement in [
        _row('C', 200, episode: 9),
        _row('C', 205, request: 'changed'),
      ]) {
        await show(next);
        final finger = await tester.startGesture(
          tester.getCenter(find.text('源C')),
        );
        await show(replacement);
        await finger.up();
        await tester.pump();
        expect(taps, isEmpty);
        await tester.tap(find.text('源C'));
        expect(taps, [same(replacement)]);
        taps.clear();
      }
      await show(next);
      final finger = await tester.startGesture(
        tester.getCenter(find.text('源C')),
      );
      final refreshed = _row('C', 300);
      await show(refreshed);
      await finger.up();
      expect(taps, [same(refreshed)]);
    });
    testWidgets(
      'a press follows the same request when rows move compact=$compact',
      (tester) async {
        final taps = <PlaybackLine>[];
        Future<void> show(PlaybackLine e) => tester.pumpWidget(
          _host([e, other], compact: compact, select: taps.add),
        );
        await show(next);
        final pos = tester.getTopLeft(find.text('源C'));
        final finger = await tester.startGesture(
          tester.getCenter(find.text('源C')),
        );
        final refreshed = _row('C', 490);
        await show(refreshed);
        expect(tester.getTopLeft(find.text('源C')).dy, greaterThan(pos.dy));
        await finger.up();
        await tester.pump();
        expect(taps, [same(refreshed)]);
        await tester.tap(find.text('源D'));
        expect(taps, [same(refreshed), same(other)]);
      },
    );
  }

  testWidgets('a diagnostic label without verification stays pending', (
    tester,
  ) async {
    await tester.pumpWidget(
      _host([_row('V', 12, status: PlaybackDiscoveryStatus.serverVerified)]),
    );
    expect(find.text('共 1 条线路，0 条可以播放'), findsOneWidget);
    expect(find.textContaining('待验证'), findsOneWidget);
    expect(find.byIcon(Icons.verified_rounded), findsNothing);
  });
  testWidgets('pending, failed retry, untouched and unresolved are distinct', (
    tester,
  ) async {
    final untouched = _row(
      'U',
      88,
      status: PlaybackDiscoveryStatus.notQueried,
      available: false,
    );
    final taps = <PlaybackLine>[];
    for (final entry in [pending, failed.first, chapter, untouched]) {
      await tester.pumpWidget(
        _host([entry], compact: true, failed: [failed.first], select: taps.add),
      );
      if (entry == pending) expect(find.textContaining('待验证'), findsOneWidget);
      if (entry == failed.first) {
        expect(find.text('播放失败 · 可重试'), findsOneWidget);
      }
      await tester.tap(find.byKey(ValueKey('line-name-${entry.id}')));
      await tester.pumpAndSettle();
    }
    expect(taps, [same(pending), same(failed.first)]);
    final untouchedText = tester.widget<Text>(
      find.byKey(const ValueKey('line-status-U')),
    );
    expect(untouchedText.data, contains('未检查'));
    expect(
      untouchedText.style?.color,
      PlaybackLineTileColors.unknown(Brightness.light),
    );
  });

  testWidgets(
    'empty inventory searches in one tap and ignores repeat presses',
    (tester) async {
      final done = Completer<void>();
      var searches = 0;
      Future<void> search() {
        searches++;
        return done.future;
      }

      await tester.pumpWidget(_host([], search: search));
      expect(find.textContaining('仍在查找中'), findsNothing);
      final button = find.byKey(const ValueKey('playbackSourceMode:搜索'));
      await tester.tap(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      expect(searches, 1);
      await tester.tap(find.byKey(const ValueKey('playbackSourceMode:直链')));
      await tester.pump();
      final input = find.byKey(const ValueKey('lineNetworkUrl'));
      await tester.enterText(input, 'https://draft.example/media');
      done.complete();
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(input).controller?.text,
        'https://draft.example/media',
      );
      final headers = find.byKey(const ValueKey('lineNetworkHeaders'));
      await tester.enterText(headers, 'Referer: https://draft.example/');
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(searches, 2);
      await tester.tap(find.byKey(const ValueKey('playbackSourceMode:直链')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(headers).controller?.text,
        'Referer: https://draft.example/',
      );
      expect(
        tester.widget<TextField>(input).controller?.text,
        'https://draft.example/media',
      );
      await tester.pumpWidget(_host([], search: search, scanning: true));
      await tester.tap(button);
      await tester.pump();
      expect(searches, 2);
    },
  );
}

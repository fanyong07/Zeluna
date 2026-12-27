import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/route_ad_risk.dart';
import 'package:anime/src/playback/playback_request_identity.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/player_page.dart'
    show PortraitPlaybackLineList;
import 'package:anime/src/player/ui/playback_line_tile.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _route = PlaybackLine(
  id: 'slot',
  episodeId: 7,
  providerId: 'test',
  providerName: '源A-3',
  animeMirror: true,
  title: 'test',
  quality: 'auto',
  format: 'HLS',
  url: 'https://media.invalid/main.m3u8',
  available: true,
);

const _master = '''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=640x360
low.m3u8
''';

void main() {
  test('late metadata and inventory can observe another HLS child', () async {
    var reads = 0;
    var high = 0;
    final resolver = RulePlaybackResolver(
      client: MockClient((request) async {
        reads++;
        final path = request.url.path;
        if (path == '/main.m3u8') return http.Response(_master, 200);
        if (path == '/high.m3u8' && ++high == 2) {
          throw TimeoutException('optional rendition timeout');
        }
        if (path.endsWith('.m3u8')) {
          return http.Response(
            '#EXTM3U\n#EXTINF:10,\nopen.ts\n#EXTINF:1190,\nnext.ts\n#EXT-X-ENDLIST\n',
            200,
          );
        }
        return http.Response.bytes(
          List<int>.filled(376, 0)
            ..[0] = 0x47
            ..[188] = 0x47,
          206,
        );
      }),
    );
    final opened = await resolver.verifyPlaybackLine(
      line: _route,
      enrichMetadata: false,
    );
    final full = await resolver.verifyPlaybackLine(line: opened);
    expect(opened.videoHeight, 1080);
    expect(full.videoHeight, 360);
    final enriched = mergePlaybackLineMediaMetadata(
      current: opened,
      metadata: full,
    );
    final inventory = mergePlaybackLineSnapshot(
      currentLines: [opened],
      snapshotLines: [full],
    );

    for (final update in [enriched, inventory.single]) {
      expect(samePlaybackRoute(opened, update), isTrue);
      expect(update.videoHeight, 360);
      expect(update.sizeBytes, 90000000);
    }
    expect(reads, 7);
  });

  final opened = _route.withEvidence(
    outcome: ClientProbeOutcome.passed,
    adaptive: true,
    quality: '1080P',
    videoWidth: 1920,
    videoHeight: 1080,
  );
  final refreshed = opened.withEvidence(
    quality: '360P',
    videoWidth: 640,
    videoHeight: 360,
    sizeBytes: 90000000,
    sizeEstimated: true,
    captionEvidence: RouteAdRisk.burnedIn,
  );

  testWidgets('only visible metrics follow the active decoded HLS rendition', (
    tester,
  ) async {
    final receipt = refreshed.probeReceipt;
    for (final compact in [false, true]) {
      PlaybackLine? tapped;
      PlaybackLine? reported;
      final list = compact
          ? PortraitPlaybackLineList(
              lines: [refreshed],
              selectedLine: opened,
              failedRequests: const {},
              onSelected: (line) => tapped = line,
              onReportAd: (line) => reported = line,
            )
          : PlaybackLineTile(line: refreshed, selected: true, index: 0);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlaybackMetricScope(
              decoded: opened,
              child: SizedBox(width: compact ? 280 : 640, child: list),
            ),
          ),
        ),
      );
      final tile = find.byType(PlaybackLineTile);
      final context = tester.element(tile);
      expect(tester.widget<PlaybackLineTile>(tile).line, same(refreshed));
      expect(PlaybackMetricScope.quality(context, refreshed), '1080P');
      expect(PlaybackMetricScope.qualityChip(context, refreshed), '1080P');
      expect(find.text('源A-3'), findsOneWidget);
      expect(find.text('1920×1080'), findsOneWidget);
      expect(find.text('大小未知'), findsOneWidget);
      expect(find.text('640×360'), findsNothing);
      if (compact) {
        await tester.tap(find.text('源A-3'));
        await tester.pumpAndSettle();
        expect(tapped, same(refreshed));
        final report = find.text('有广告换线');
        await tester.ensureVisible(report);
        await tester.pumpAndSettle();
        await tester.tap(report);
        await tester.pumpAndSettle();
        expect(reported, same(refreshed));
      }
      expect(refreshed.probeReceipt, same(receipt));
      expect(refreshed.captionEvidence, RouteAdRisk.burnedIn);
      expect(refreshed.videoHeight, 360);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'decoder changes, unrelated rows and equivalent sizes retain probe data',
    (tester) async {
      final selected = PlaybackLineTile(line: refreshed, selected: true);
      for (final (decoded, row) in [
        (opened, selected),
        (null, selected),
        (refreshed, selected),
        (opened.withEvidence(isLive: true), selected),
        (opened.withEvidence(format: 'MP4'), selected),
        (opened.withEvidence(outcome: ClientProbeOutcome.retryable), selected),
        (opened, PlaybackLineTile(line: refreshed)),
        (opened, selected),
      ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PlaybackMetricScope(decoded: decoded, child: row),
            ),
          ),
        );
        final active = identical(decoded, opened) && row.selected;
        expect(find.text(active ? '1920×1080' : '640×360'), findsOneWidget);
        expect(
          find.text(active ? '大小未知' : playbackLineSizeLabel(refreshed)),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      }
    },
  );
}

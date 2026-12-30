import 'package:anime/src/app/app_theme.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/client_media_resolver.dart';
import 'package:anime/src/playback/local_route_ranker.dart';
import 'package:anime/src/player/playback_line_display.dart';
import 'package:anime/src/player/ui/playback_line_tile.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('route text and actions stay legible on the selected surface', (
    tester,
  ) async {
    for (final theme in [AnimeTheme.dark(), AnimeTheme.light()]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: PlaybackLineTile(
              line: _line(),
              selected: true,
              onReportAd: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final card = tester.widget<Material>(
        find.byKey(const ValueKey('line-surface-line')),
      );
      final background = Color.alphaBlend(
        card.color!,
        theme.scaffoldBackgroundColor,
      ).computeLuminance();
      final view = tester.widget<TextButton>(
        find.byKey(const ValueKey('view-line-url-line')),
      );
      final colors = [
        _textColor(tester, 'line-resolution-line')!,
        _textColor(tester, 'line-url-line')!,
        _textColor(tester, 'line-size-line')!,
        view.style!.foregroundColor!.resolve({})!,
        for (final band in PlaybackLineLatencyBand.values)
          PlaybackLineTileColors.latency(band, theme.brightness),
      ];
      for (final color in colors) {
        final ink = color.computeLuminance();
        final ratio = (ink + 0.05) / (background + 0.05);
        expect(
          ratio < 1 ? 1 / ratio : ratio,
          greaterThanOrEqualTo(4.5),
          reason: '${theme.brightness} $color',
        );
      }
    }
  });

  testWidgets('route tiles keep ad risk internal at both layout sizes', (
    tester,
  ) async {
    final ranker = LocalRouteRanker.instance;
    addTearDown(ranker.resetForTesting);
    for (final (line, risk) in [
      (
        _line(url: 'https://v.bfvvs.example/feature.m3u8'),
        RouteAdRisk.burnedIn,
      ),
      (
        _line(url: 'https://v.dbokutv.example/feature.m3u8'),
        RouteAdRisk.promotion,
      ),
      (_line(adFallback: true), RouteAdRisk.fallbackOnly),
      (_line(), RouteAdRisk.unknown),
    ]) {
      expect(ranker.adRisk(line), risk);
      for (final compact in [true, false]) {
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: compact ? 280 : 640,
              child: PlaybackLineTile(
                line: line,
                selected: true,
                compact: compact,
              ),
            ),
            textScale: 1.35,
          ),
        );
        expect(find.byKey(ValueKey('line-ad-risk-${line.id}')), findsNothing);
        expect(find.textContaining(RegExp('广告|推广|仅作备选')), findsNothing);
        expect(find.text('当前'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets(
    'route cards omit ad actions and query locations without changing selection',
    (tester) async {
      final line = _line();
      final ranker = LocalRouteRanker.instance;
      addTearDown(ranker.resetForTesting);
      var taps = 0;
      Widget host(bool selected) => _host(
        SizedBox(
          width: 295,
          child: PlaybackLineTile(
            line: line,
            selected: selected,
            compact: true,
            onTap: () => taps++,
            onReportAd: () => ranker.markLineAsAd(line),
          ),
        ),
        textScale: 1.25,
      );
      for (final selected in [true, false]) {
        await tester.pumpWidget(host(selected));
        expect(find.textContaining('广告'), findsNothing);
        expect(find.byKey(const ValueKey('report-ad-line')), findsNothing);
        expect(
          find.byKey(const ValueKey('line-query-location-line')),
          findsNothing,
        );
        await tester.tap(find.byKey(const ValueKey('line-name-line')));
        await tester.pumpAndSettle();
      }
      expect(taps, 2);
      expect(ranker.isAdDemoted(line), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'source, current, latency and redacted address fit one header above a compact metric row',
    (tester) async {
      for (final width in [285.0, 320.0, 354.0, 444.0, 720.0]) {
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: width,
              child: PlaybackLineTile(
                line: _line(
                  providerName: '源C',
                  title: '· 1080P',
                  latencyMs: 82,
                  width: null,
                  height: null,
                  clientVerified: true,
                  url: 'https://media.example.test/folder/video.mp4?part=demo',
                ),
                selected: true,
                index: 0,
                compact: width < 360,
                onReportAd: () {},
              ),
            ),
          ),
        );
        final name = _rect(tester, 'line-name-line');
        final current = _rect(tester, 'line-selected-line');
        final latency = _rect(tester, 'line-latency-line');
        final url = _rect(tester, 'line-url-line');
        expect(name.right, lessThan(current.left));
        expect(current.right, lessThan(latency.left));
        expect(latency.right, lessThan(url.left));
        expect(latency.center.dy, closeTo(name.center.dy, 1));
        expect(url.center.dy, closeTo(latency.center.dy, 1));
        expect(find.text('· 1080P'), findsNothing);
        expect(find.text('源标 1080P'), findsOneWidget);
        expect(find.textContaining('私密信息'), findsNothing);
        expect(
          _rect(tester, 'line-surface-line').height,
          lessThanOrEqualTo(width < 320 ? 125 : 110),
          reason: '$width',
        );
        await tester.pumpWidget(
          _host(
            SizedBox(
              width: width,
              child: PlaybackLineTile(
                line: _line(
                  providerName: '源D',
                  latencyMs: 248,
                  clientVerified: true,
                ),
                index: 1,
                compact: width < 360,
              ),
            ),
          ),
        );
        final ordinaryName = _rect(tester, 'line-name-line');
        final ordinaryLatency = _rect(tester, 'line-latency-line');
        expect(
          ordinaryLatency.left - ordinaryName.right,
          inInclusiveRange(4, 9),
        );
        expect(ordinaryLatency.center.dy, closeTo(ordinaryName.center.dy, 1));
        expect(find.text('当前'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('latency thresholds retain semantic colors including selection', (
    tester,
  ) async {
    const cases = <int, PlaybackLineLatencyBand>{
      500: PlaybackLineLatencyBand.fast,
      501: PlaybackLineLatencyBand.moderate,
      1500: PlaybackLineLatencyBand.moderate,
      1501: PlaybackLineLatencyBand.slow,
    };
    for (final brightness in Brightness.values) {
      for (final entry in cases.entries) {
        final line = _line(latencyMs: entry.key);
        for (final selected in [false, true]) {
          await tester.pumpWidget(
            _host(
              PlaybackLineTile(line: line, selected: selected),
              brightness: brightness,
            ),
          );
          await tester.pumpAndSettle();
          expect(
            _textColor(tester, 'line-latency-line'),
            PlaybackLineTileColors.latency(entry.value, brightness),
          );
          expect(
            _textColor(tester, 'line-size-line'),
            PlaybackLineTileColors.size(brightness),
          );
          expect(
            _textColor(tester, 'line-resolution-line'),
            PlaybackLineTileColors.resolution(brightness),
          );
          expect(
            _textColor(tester, 'line-url-line'),
            PlaybackLineTileColors.unknown(brightness),
          );
          expect(find.text('${entry.key}ms'), findsOneWidget);
          expect(find.text('约 50.0 MB'), findsOneWidget);
          expect(find.text('1920×1080'), findsOneWidget);
          expect(find.text('当前'), selected ? findsOneWidget : findsNothing);
          expect(tester.takeException(), isNull);
        }
      }
    }
  });

  testWidgets(
    'unknown and invalid metrics are neutral gray without fake data',
    (tester) async {
      final line = _line(
        latencyMs: -1,
        sizeBytes: 0,
        sizeLabel: '30 MB',
        width: 0,
        height: -1,
        quality: 'unknown',
        format: 'auto',
      );
      await tester.pumpWidget(
        _host(PlaybackLineTile(line: line, selected: true)),
      );
      for (final metric in ['latency', 'size', 'resolution', 'format']) {
        expect(
          _textColor(tester, 'line-$metric-line'),
          PlaybackLineTileColors.unknown(Brightness.dark),
        );
      }
      expect(find.text('速度未知'), findsOneWidget);
      expect(find.text('大小未知'), findsOneWidget);
      expect(find.text('分辨率未知'), findsOneWidget);
      expect(find.text('格式未知'), findsOneWidget);
      expect(find.textContaining('30 MB'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('anime lines show the configured public name, suffix included', (
    tester,
  ) async {
    for (final tag in ['源A', '源B-3', '源C', '源D-12']) {
      final line = _line(
        providerId: 'crawler.anich',
        providerName: tag,
        sourceName: '聚合线路',
        title: '聚合线路 · $tag',
        animeMirror: true,
      );
      await tester.pumpWidget(_host(PlaybackLineTile(line: line)));
      expect(find.text(tag), findsOneWidget);
      expect(find.textContaining('AniCh'), findsNothing);
      expect(find.textContaining('聚合线路'), findsNothing);
      expect(find.byKey(const ValueKey('line-title-line')), findsNothing);
    }
  });

  testWidgets(
    'real upstream names replace catalog prefixes in name and title',
    (tester) async {
      final line = _line(
        providerId: 'crawler.anich',
        providerName: 'AniCh · hb-10',
        sourceName: 'Animeko · hb-10',
        title: 'AniCh · hb-10',
      );
      await tester.pumpWidget(_host(PlaybackLineTile(line: line)));
      expect(find.text('hb-10'), findsOneWidget);
      expect(find.textContaining('AniCh'), findsNothing);
      expect(find.textContaining('Animeko'), findsNothing);
      expect(find.byKey(const ValueKey('line-title-line')), findsNothing);

      await tester.pumpWidget(
        _host(
          PlaybackLineTile(
            line: _line(
              providerId: 'crawler.kazumi',
              providerName: 'Kazumi · xfdmneo',
              sourceName: '',
              title: 'Kazumi · 第1集',
            ),
          ),
        ),
      );
      expect(find.text('稀饭动漫'), findsOneWidget);
      expect(find.text('第1集'), findsOneWidget);
      expect(find.textContaining('Kazumi'), findsNothing);

      await tester.pumpWidget(
        _host(
          PlaybackLineTile(
            line: _line(
              providerId: 'crawler.animeko',
              providerName: 'Animeko · dm-yhdm',
              title: '',
            ),
          ),
        ),
      );
      expect(find.text('樱花动漫'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('URL paths and labels cannot echo private stream credentials', (
    tester,
  ) async {
    const stream = 'https://cdn.example/live/demo-name/demo-key/118.ts';
    final line = _line(
      url: stream,
      providerName: stream,
      sourceName: stream,
      title: '高清 $stream',
    );
    await tester.pumpWidget(_host(PlaybackLineTile(line: line)));
    expect(find.textContaining('私密'), findsNothing);
    for (final label in tester.widgetList<Text>(find.byType(Text))) {
      expect(label.data, isNot(contains('demo-')));
      expect(label.semanticsLabel, isNot(contains('demo-')));
    }
  });
  testWidgets(
    'a verified line with no timing cannot show available after failure',
    (tester) async {
      final line = _line(clientVerified: true);
      await tester.pumpWidget(
        _host(PlaybackLineTile(line: line, runtimeFailed: true, onTap: () {})),
      );
      expect(find.text('可用'), findsNothing);
      expect(find.text('速度未知'), findsOneWidget);
      expect(find.text('播放失败 · 可重试'), findsOneWidget);
    },
  );
  testWidgets('row preview omits credentials, query and fragment', (
    tester,
  ) async {
    const raw = 'https://user:pass@cdn.example/video.mp4?sig=test#part';
    await tester.pumpWidget(_host(PlaybackLineTile(line: _line(url: raw))));
    final preview = tester.widget<Text>(
      find.byKey(const ValueKey('line-url-line')),
    );
    expect(preview.data, contains('cdn.example/video.mp4'));
    for (final private in ['user', 'pass', 'sig=', 'part']) {
      expect(preview.data, isNot(contains(private)));
      expect(preview.semanticsLabel, isNot(contains(private)));
    }
    expect(find.textContaining('私密'), findsNothing);
  });

  testWidgets('copy and full selectable URL do not select the route', (
    tester,
  ) async {
    final fullUrl =
        'https://cdn.example/video/${'long-segment-' * 30}'
        '/index.m3u8?token=unmodified%2Bvalue&expires=123456789';
    var selections = 0;
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
    await tester.pumpWidget(
      _host(
        PlaybackLineTile(
          line: _line(url: fullUrl),
          onTap: () => selections++,
        ),
      ),
    );
    final preview = tester.widget<Text>(
      find.byKey(const ValueKey('line-url-line')),
    );
    expect(preview.data, contains('/index.m3u8'));
    expect(preview.data, isNot(contains('unmodified')));
    expect(preview.semanticsLabel, isNot(contains('unmodified')));
    expect(find.textContaining('私密'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('copy-line-url-line')));
    await tester.pump();
    expect(copied, [fullUrl]);
    expect(selections, 0);

    await tester.tap(find.byKey(const ValueKey('view-line-url-line')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('line-url-dialog-line')), findsOneWidget);
    expect(find.textContaining('私密'), findsOneWidget);
    expect(
      tester
          .widget<SelectableText>(
            find.byKey(const ValueKey('line-full-url-line')),
          )
          .data,
      fullUrl,
    );
    await tester.tap(find.byKey(const ValueKey('copy-full-line-url-line')));
    await tester.pump();
    expect(copied, [fullUrl, fullUrl]);
    expect(selections, 0);
    await tester.tap(find.byKey(const ValueKey('close-line-url-line')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('line-name-line')));
    expect(selections, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'failed media candidate remains visible with URL and measured colors',
    (tester) async {
      await tester.pumpWidget(
        _host(
          PlaybackLineTile(
            line: _line(
              available: false,
              diagnosticStatus: PlaybackDiscoveryStatus.routeUnavailable,
              latencyMs: 266,
            ),
            runtimeFailed: true,
            selected: true,
          ),
        ),
      );
      expect(find.text('播放失败'), findsOneWidget);
      expect(find.textContaining('可重试'), findsNothing);
      expect(find.byKey(const ValueKey('line-url-line')), findsOneWidget);
      expect(find.byKey(const ValueKey('copy-line-url-line')), findsOneWidget);
      expect(
        _textColor(tester, 'line-latency-line'),
        PlaybackLineTileColors.latency(
          PlaybackLineLatencyBand.fast,
          Brightness.dark,
        ),
      );
      expect(
        tester
            .widget<InkWell>(find.byKey(const ValueKey('route-tap-line')))
            .onTap,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'unavailable source keeps curated diagnostics without a fake URL',
    (tester) async {
      final line = _line(
        available: false,
        url: '',
        diagnosticStatus: PlaybackDiscoveryStatus.searchMiss,
        title: '',
      );
      await tester.pumpWidget(_host(PlaybackLineTile(line: line)));
      expect(find.textContaining('未找到匹配'), findsOneWidget);
      expect(find.text(playbackSourceStateExplanation(line)), findsOneWidget);
      expect(find.byKey(const ValueKey('line-url-line')), findsNothing);
      expect(find.byKey(const ValueKey('copy-line-url-line')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('pending resolver is visibly pending rather than a video link', (
    tester,
  ) async {
    final descriptor = ClientMediaResolverDescriptor(
      pageUrl: Uri.parse('https://chapter.example/play/1.html'),
      referer: Uri.parse('https://chapter.example/'),
      ruleId: 'xfdmneo',
      ruleName: '稀饭动漫',
      userAgent: '',
      pageHosts: const ['chapter.example'],
      mediaHosts: const ['cdn.example'],
    );
    var selections = 0;
    await tester.pumpWidget(
      _host(
        PlaybackLineTile(
          line: _line(
            clientResolver: descriptor,
            available: false,
            requiresClientProbe: true,
            latencyMs: null,
            url: descriptor.pageUrl.toString(),
            diagnosticStatus: PlaybackDiscoveryStatus.clientResolverRequired,
          ),
          onTap: () => selections++,
        ),
      ),
    );
    expect(find.text('本机解析中'), findsOneWidget);
    expect(find.textContaining('尚未证明可播'), findsOneWidget);
    expect(find.textContaining('chapter.example'), findsNothing);
    expect(find.byKey(const ValueKey('copy-line-url-line')), findsNothing);
    expect(
      _textColor(tester, 'line-latency-line'),
      PlaybackLineTileColors.unknown(Brightness.dark),
    );
    expect(
      tester
          .widget<InkWell>(find.byKey(const ValueKey('route-tap-line')))
          .onTap,
      isNull,
    );
    await tester.tap(find.byKey(const ValueKey('line-name-line')));
    expect(selections, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '320px and 360px large text wrap metrics and URL actions without overflow',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var selections = 0;
      final longUrl = 'https://cdn.example/${'unbroken' * 100}/master.m3u8';
      for (final width in [320.0, 360.0]) {
        tester.view.physicalSize = Size(width, 900);
        for (final compact in [false, true]) {
          await tester.pumpWidget(
            _host(
              PlaybackLineTile(
                line: _line(
                  providerName: 'Kazumi · 稀饭动漫长站点名称测试手机线路显示',
                  title: '官方字幕完整线路说明${'长文本' * 12}',
                  url: longUrl,
                  diagnosticStatus: PlaybackDiscoveryStatus.routeUnavailable,
                  available: false,
                ),
                selected: true,
                runtimeFailed: true,
                index: 999,
                compact: compact,
                onTap: () => selections++,
              ),
              textScale: 2.4,
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final rowRect = tester.getRect(find.byType(PlaybackLineTile));
          expect(rowRect.width, width);
          final latency = _rect(tester, 'line-latency-line');
          final size = _rect(tester, 'line-size-line');
          final resolution = _rect(tester, 'line-resolution-line');
          final format = _rect(tester, 'line-format-line');
          expect(latency.bottom, lessThanOrEqualTo(resolution.top));
          for (final field in [latency, size, resolution, format]) {
            expect(field.left, greaterThanOrEqualTo(rowRect.left));
            expect(field.right, lessThanOrEqualTo(rowRect.right));
          }
          expect(resolution.overlaps(size), isFalse);
          expect(size.overlaps(format), isFalse);
          expect(format.overlaps(resolution), isFalse);
          expect(find.text('本机重查（本集）'), findsNothing);
          expect(find.byKey(const ValueKey('local-query-line')), findsNothing);
          await tester.ensureVisible(
            find.byKey(const ValueKey('view-line-url-line')),
          );
          await tester.tap(find.byKey(const ValueKey('view-line-url-line')));
          await tester.pumpAndSettle();
          expect(find.byType(SelectableText), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.tap(find.byKey(const ValueKey('close-line-url-line')));
          await tester.pumpAndSettle();
          expect(selections, 0);
        }
      }
    },
  );

  testWidgets(
    'rows keep full width padding gutter and metric tracks across selection hover and URL lengths',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final lines = [
        _line(id: 'short', latencyMs: 9, url: 'https://a.test/v.m3u8'),
        _line(
          id: 'long',
          latencyMs: 123456,
          sizeBytes: 9876543210,
          width: 7680,
          height: 4320,
          format: 'DASH',
          url: 'https://cdn.example/${'long-segment-' * 40}/master.m3u8',
        ),
        _line(
          id: 'unknown',
          title: '第1集 · 官方字幕完整线路',
          latencyMs: null,
          sizeBytes: null,
          width: null,
          height: null,
          quality: '',
          format: '',
          url: 'https://b.test/1.mp4',
        ),
      ];
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      for (final width in [320.0, 360.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 2400);
        for (final compact in [false, true]) {
          for (final selectedId in ['short', 'long']) {
            await tester.pumpWidget(
              _host(
                Column(
                  children: [
                    for (var i = 0; i < lines.length; i++)
                      PlaybackLineTile(
                        line: lines[i],
                        index: i == 0
                            ? 0
                            : i == 1
                            ? 98
                            : 999,
                        compact: compact,
                        selected: lines[i].id == selectedId,
                        onTap: () {},
                      ),
                  ],
                ),
              ),
            );
            await tester.pumpAndSettle();
            final expectedSurface = _rect(tester, 'line-surface-short');
            final expectedContent = _rect(tester, 'line-content-short');
            final gutterWidth = _rect(tester, 'line-gutter-short').width;
            final inset = compact ? 10.0 : 12.0;
            final metricXs = [
              for (final metric in ['resolution', 'size', 'format'])
                _rect(tester, 'line-$metric-short').left,
            ];
            expect(expectedSurface.width, width);
            for (final line in lines) {
              final id = line.id;
              final surface = _rect(tester, 'line-surface-$id');
              final content = _rect(tester, 'line-content-$id');
              final gutter = _rect(tester, 'line-gutter-$id');
              expect(surface.left, expectedSurface.left);
              expect(surface.right, expectedSurface.right);
              expect(_rect(tester, 'route-tap-$id').width, surface.width);
              expect(gutter.left - surface.left, inset);
              expect(gutter.width, gutterWidth);
              expect(content.left, expectedContent.left);
              expect(content.left - gutter.right, 8);
              expect(surface.right - content.right, inset);
              for (final part in ['name', 'title']) {
                expect(_rect(tester, 'line-$part-$id').left, content.left);
              }
              final speed = _rect(tester, 'line-latency-$id');
              final address = _rect(tester, 'line-url-$id');
              expect(speed.right, lessThan(address.left));
              expect(speed.overlaps(address), isFalse);
              expect(_rect(tester, 'line-url-$id').right, content.right);
              expect(_rect(tester, 'view-line-url-$id').left, content.left);
              for (var i = 0; i < metricXs.length; i++) {
                final metric = ['resolution', 'size', 'format'][i];
                expect(_rect(tester, 'line-$metric-$id').left, metricXs[i]);
              }
              final beforeHover = _rect(tester, 'line-surface-$id');
              await mouse.moveTo(surface.center);
              await tester.pumpAndSettle();
              expect(_rect(tester, 'line-surface-$id'), beforeHover);
              expect(_rect(tester, 'route-tap-$id').width, surface.width);
            }
            final metrics = [
              for (final metric in ['resolution', 'size', 'format'])
                _rect(tester, 'line-$metric-short'),
            ];
            expect(metrics.map((r) => r.top).toSet(), hasLength(1));
            expect(metrics.map((r) => r.left).toSet(), hasLength(3));
            expect(metrics[0].right, lessThan(metrics[1].left));
            expect(metrics[1].right, lessThan(metrics[2].left));
            expect(tester.takeException(), isNull);
          }
        }
      }
    },
  );

  testWidgets(
    'pending explanation grows naturally at large text instead of clipping',
    (tester) async {
      tester.view.physicalSize = const Size(320, 2400);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final line = _line(
        url: '',
        available: false,
        title: '',
        latencyMs: null,
        diagnosticStatus: PlaybackDiscoveryStatus.searchMiss,
      );
      await tester.pumpWidget(_host(PlaybackLineTile(line: line, index: 999)));
      final regular = _rect(tester, 'line-explanation-line');
      await tester.pumpWidget(
        _host(PlaybackLineTile(line: line, index: 999), textScale: 2.4),
      );
      final large = _rect(tester, 'line-explanation-line');
      final surface = _rect(tester, 'line-surface-line');
      expect(large.height, greaterThan(regular.height));
      expect(large.bottom, lessThanOrEqualTo(surface.bottom - 8));
      final explanation = tester.widget<Text>(
        find.byKey(const ValueKey('line-explanation-line')),
      );
      expect(explanation.maxLines, isNull);
      expect(explanation.overflow, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'metric semantics identify measurements without relying on color',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        _host(PlaybackLineTile(line: _line(latencyMs: 266))),
      );
      expect(find.bySemanticsLabel(RegExp('延迟：266ms')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('视频大小：约 50.0 MB')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('分辨率：1920×1080')), findsOneWidget);
      semantics.dispose();
    },
  );
}

Rect _rect(WidgetTester tester, String key) =>
    tester.getRect(find.byKey(ValueKey(key)));

Color? _textColor(WidgetTester tester, String key) =>
    tester.widget<Text>(find.byKey(ValueKey(key))).style?.color;

Widget _host(
  Widget child, {
  Brightness brightness = Brightness.dark,
  double textScale = 1,
}) => MaterialApp(
  theme: ThemeData(brightness: brightness, useMaterial3: true),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(
      context,
    ).copyWith(textScaler: TextScaler.linear(textScale)),
    child: child!,
  ),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

PlaybackLine _line({
  String id = 'line',
  String providerId = 'crawler.kazumi',
  String providerName = 'Kazumi · xfdmneo',
  String sourceName = '',
  String title = '第1集',
  int? latencyMs,
  int? sizeBytes = 50 * 1024 * 1024,
  String? sizeLabel,
  int? width = 1920,
  int? height = 1080,
  String quality = '1080P',
  String format = 'HLS',
  String url = 'https://cdn.example/index.m3u8',
  bool animeMirror = false,
  bool adFallback = false,
  bool available = true,
  bool requiresClientProbe = false,
  bool clientVerified = false,
  String diagnosticStatus = '',
  ClientMediaResolverDescriptor? clientResolver,
}) => PlaybackLine(
  id: id,
  episodeId: 1,
  providerId: providerId,
  providerName: providerName,
  sourceName: sourceName,
  animeMirror: animeMirror,
  title: title,
  quality: quality,
  format: format,
  url: url,
  adFallback: adFallback,
  clientResolver: clientResolver,
  latency: latencyMs == null ? null : Duration(milliseconds: latencyMs),
  sizeBytes: sizeBytes,
  sizeLabel: sizeLabel,
  sizeEstimated: true,
  videoWidth: width,
  videoHeight: height,
  available: available,
  requiresClientProbe: requiresClientProbe,
  clientVerified: clientVerified,
  diagnosticStatus: diagnosticStatus,
);

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/player/danmaku_overlay.dart';
import 'package:anime/src/player/subtitles/subtitle_document.dart';
import 'package:anime/src/player/subtitles/subtitle_overlay.dart';
import 'package:anime/src/player/subtitles/subtitle_panel.dart';
import 'package:anime/src/player/subtitles/subtitle_repository.dart';
import 'package:anime/src/player/subtitles/subtitle_store.dart';
import 'package:anime/src/player/subtitles/supplemental_subtitle_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart'
    show AudioTrack, SubtitleTrack, Track, Tracks;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const subject = AnimeSubject(
  id: 100,
  title: '字幕演示作品',
  originalTitle: 'Subtitle Demo',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 2,
);
AnimeEpisode episode(int n) => AnimeEpisode(
  id: n,
  subjectId: 100,
  number: n,
  title: '',
  airdate: null,
  duration: '',
  description: '',
);
Uint8List srt(String text) =>
    Uint8List.fromList(utf8.encode('1\n00:00:01,000 --> 00:00:05,000\n$text'));

Future<SupplementalSubtitleController> controller({
  bool withDocument = false,
  SubtitleStore? store,
}) async {
  final c = SupplementalSubtitleController(store ?? SubtitleStore());
  c.bind(
    subject: subject.identityKey,
    episode: episode(1).identityKey(subjectKey: subject.identityKey),
    line: 'line-a',
    originalLanguage: 'ja',
  );
  if (withDocument) {
    await c.selectDocument(
      parseSubtitle(srt('今日は、いい天気ですね。'), 'Demo 01.srt', 'ja'),
      expectedGeneration: c.generation,
    );
  }
  return c;
}

Widget panel(
  SupplementalSubtitleController c, {
  double width = 430,
  double scale = 1,
  List<AnimeEpisode>? episodes,
  http.Client? httpClient,
  Future<List<SubtitleImportFile>> Function()? pickFiles,
}) => MaterialApp(
  theme: ThemeData.dark(),
  builder: (context, child) => MediaQuery(
    data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
    child: child!,
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.centerRight,
      child: SizedBox(
        width: width,
        child: SupplementalSubtitlePanel(
          controller: c,
          subject: subject,
          episode: episodes?.first ?? episode(1),
          episodes: episodes ?? [episode(1), episode(2)],
          pickFiles: pickFiles,
          createRepository: () => SubtitleRepository(
            const ExternalServiceSettings(),
            client:
                httpClient ??
                MockClient(
                  (_) async => http.Response(
                    jsonEncode({
                      'status': 'provider_unavailable',
                      'message': '来源不可用，请导入字幕',
                      'candidates': [],
                    }),
                    200,
                    headers: {
                      'content-type': 'application/json; charset=utf-8',
                    },
                  ),
                ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  testWidgets('内嵌轨道与外挂字幕独立，可选择实际音轨并显式关闭内嵌字幕', (tester) async {
    final c = await controller(withDocument: true);
    const audio = AudioTrack('1', '日语音轨', 'ja');
    const sub = SubtitleTrack('2', null, 'zh');
    AudioTrack? chosenAudio;
    SubtitleTrack? chosenSub;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SupplementalSubtitlePanel(
            controller: c,
            subject: subject,
            episode: episode(1),
            episodes: [episode(1)],
            createRepository: () =>
                SubtitleRepository(const ExternalServiceSettings()),
            embeddedTracks: EmbeddedTrackControls(
              tracks: const Tracks(
                audio: [AudioTrack('auto', null, null), audio],
                subtitle: [sub],
              ),
              selected: const Track(),
              onAudioTrack: (t) => chosenAudio = t,
              onSubtitleTrack: (t) => chosenSub = t,
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('日语音轨 · ja'));
    await tester.tap(find.text('zh'));
    expect(chosenAudio, audio);
    expect(chosenSub, sub);
    await tester.tap(find.text('关闭内嵌字幕'));
    expect(chosenSub, SubtitleTrack.no());
    expect(c.textAt(const Duration(seconds: 2)), isNotEmpty);
  });

  testWidgets(
    'enabling captions fetches the unique server library file without import',
    (tester) async {
      final c = await controller();
      addTearDown(c.dispose);
      var searches = 0;
      var downloads = 0;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/search')) {
          searches++;
          return http.Response(
            jsonEncode({
              'status': 'found',
              'message': '已找到服务器内置字幕',
              'candidates': [
                {
                  'id': '0123456789abcdef0123456789abcdef',
                  'provider': 'library',
                  'entry_id': subject.identityKey,
                  'file_name': 'original.ja.srt',
                  'language': 'ja',
                  'auto_match': true,
                  'reasons': ['已核对作品和分集'],
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        downloads++;
        return http.Response.bytes(srt('服务器原文'), 200);
      });
      await tester.pumpWidget(panel(c, httpClient: client));
      await tester.tap(find.text('显示外挂字幕'));
      await tester.pumpAndSettle();
      expect(searches, 1);
      expect(downloads, 1);
      expect(c.textAt(const Duration(seconds: 2)), '服务器原文');
      expect(
        c.store.documentFor(c.episodeKey, 'ja')?.fileName,
        'original.ja.srt',
      );
      final beforeDisable = c.generation;
      await tester.tap(find.text('显示外挂字幕'));
      await tester.pumpAndSettle();
      expect(c.enabled, isFalse);
      expect(c.textAt(const Duration(seconds: 2)), isEmpty);
      expect(
        await c.selectDocument(
          parseSubtitle(srt('late'), 'late.srt', 'ja'),
          expectedGeneration: beforeDisable,
        ),
        isFalse,
      );
      await tester.tap(find.text('显示外挂字幕'));
      await tester.pumpAndSettle();
      expect(c.textAt(const Duration(seconds: 2)), '服务器原文');
      expect(downloads, 1, reason: 're-enabling uses the local file cache');
    },
  );
  testWidgets(
    'panel supports 220px landscape and portrait with enlarged text',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      final c = await controller(withDocument: true);
      addTearDown(c.dispose);
      for (final size in [
        const Size(568, 320),
        const Size(430, 900),
        const Size(1280, 720),
      ]) {
        tester.view.physicalSize = size;
        for (final scale in [1.0, 1.6]) {
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: panel(
                c,
                width: size.width > size.height ? 220 : size.width,
                scale: scale,
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull, reason: '$size scale $scale');
          expect(find.text('保留片源字幕，只补原文'), findsOneWidget);
        }
      }
    },
  );
  testWidgets(
    'single import and unavailable online search keep native subtitle intact',
    (tester) async {
      final c = await controller();
      addTearDown(c.dispose);
      await tester.pumpWidget(
        panel(
          c,
          pickFiles: () async => [SubtitleImportFile('01.srt', srt('Hello'))],
        ),
      );
      await tester.tap(find.text('导入字幕'));
      await tester.pumpAndSettle();
      expect(c.document?.fileName, '01.srt');
      expect(c.enabled, isTrue);
      await tester.tap(find.text('查找内置日语'));
      await tester.pumpAndSettle();
      expect(find.text('来源不可用，请导入字幕'), findsOneWidget);
      expect(c.document?.fileName, '01.srt');
      await tester.tap(find.text('当前片源已有双语'));
      await tester.pumpAndSettle();
      expect(c.bilingual, isTrue);
      expect(c.visible, isFalse);
      expect(tester.takeException(), isNull);
    },
  );
  for (final importing in [false, true]) {
    testWidgets(
      'subtitle ownership: stale save on line rebind, batch=$importing',
      (tester) async {
        final pending = Completer<void>();
        var paused = false;
        final store = SubtitleStore(
          persist: (data) async {
            // Hold only the final preferences write in either action.
            if ((data['preferences'] as Map).isNotEmpty) {
              paused = true;
              await pending.future;
            }
          },
        );
        final c = await controller(store: store);
        addTearDown(c.dispose);
        var searches = 0;
        await tester.pumpWidget(
          panel(
            c,
            httpClient: MockClient((_) async {
              searches++;
              return http.Response('{}', 200);
            }),
            pickFiles: () async => [
              SubtitleImportFile('Demo 01.srt', srt('first')),
              SubtitleImportFile('Demo 02.srt', srt('second')),
            ],
          ),
        );
        if (importing) {
          await tester.tap(find.text('导入字幕'));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(find.text('确认并保存分集字幕'), 200);
          await tester.tap(find.text('确认并保存分集字幕'));
        } else {
          await tester.tap(find.text('查找内置日语'));
        }
        await tester.pump();
        expect(paused, isTrue);
        // Retrying the same media leaves the panel mounted, but rebinds it.
        c.bind(
          subject: c.subjectKey,
          episode: c.episodeKey,
          line: c.lineKey,
          originalLanguage: 'ja',
        );
        pending.complete();
        await tester.pumpAndSettle();
        expect(searches, 0);
        expect(find.textContaining('已保存 2 集字幕'), findsNothing);
        if (importing) {
          expect(find.text('确认并保存分集字幕'), findsOneWidget);
        }
      },
    );
  }

  testWidgets(
    'subtitle ownership: manual import survives an older online restore',
    (tester) async {
      final c = await controller();
      addTearDown(c.dispose);
      await c.setEnabled(true);
      // PlayerPage records this generation before restoring the missing file.
      final online = c.generation;
      await tester.pumpWidget(
        panel(
          c,
          pickFiles: () async => [SubtitleImportFile('mine.srt', srt('mine'))],
        ),
      );
      await tester.tap(find.text('导入字幕'));
      await tester.pumpAndSettle();
      expect(c.document?.fileName, 'mine.srt');
      final applied = await c.selectDocument(
        parseSubtitle(srt('late'), 'online.srt', 'ja'),
        expectedGeneration: online,
      );
      expect(applied, isFalse);
      c.reportSource('old lookup failed', expectedGeneration: online);
      expect(c.sourceMessage, isNull);
      expect(c.textAt(const Duration(seconds: 2)), 'mine');
      expect(c.store.documentFor(c.episodeKey, 'ja')?.fileName, 'mine.srt');
    },
  );

  for (final sharedId in [false, true]) {
    testWidgets(
      'subtitle ownership: batch import follows seasons, shared id=$sharedId',
      (tester) async {
        final episodes = [
          for (final n in [1, 2])
            AnimeEpisode(
              id: sharedId ? 3 : n,
              stableKey: sharedId ? 'same-key' : null,
              number: n == 1 ? 3 : 15,
              seasonNumber: n,
              seasonEpisodeNumber: 3,
              subjectId: subject.id,
              title: '',
              airdate: null,
              duration: '',
              description: '',
            ),
        ];
        String key(AnimeEpisode e) =>
            e.scopedKey(subjectKey: subject.identityKey);
        final c = await controller();
        addTearDown(c.dispose);
        final legacy = episodes.first.identityKey(
          subjectKey: subject.identityKey,
        );
        await c.store.bindDocument(
          legacy,
          parseSubtitle(srt('legacy'), 'legacy.srt', 'ja'),
        );
        c.bind(
          subject: subject.identityKey,
          episode: key(episodes.first),
          line: 'line-a',
          originalLanguage: 'ja',
        );
        await tester.pumpWidget(
          panel(
            c,
            episodes: episodes,
            pickFiles: () async => [
              SubtitleImportFile('Demo S01E03.srt', srt('first')),
              SubtitleImportFile('Demo S02E03.srt', srt('second')),
            ],
          ),
        );
        await tester.tap(find.text('导入字幕'));
        await tester.pumpAndSettle();
        expect(c.document, isNull);
        await tester.scrollUntilVisible(find.text('确认并保存分集字幕'), 200);
        expect(find.text('第1季 · 第3集'), findsWidgets);
        expect(find.text('第2季 · 第3集'), findsWidgets);
        await tester.tap(find.text('确认并保存分集字幕'));
        await tester.pumpAndSettle();
        expect(c.textAt(const Duration(seconds: 2)), 'first');
        expect(c.store.documentFor(legacy, 'ja')?.fileName, 'legacy.srt');
        expect(
          c.store.documentFor(key(episodes.last), 'ja')?.cues.single.text,
          'second',
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'standalone subtitles allow a single file without searching or rebinding a show',
    (tester) async {
      final c = await controller(withDocument: true);
      addTearDown(c.dispose);
      final episodeKey = c.episodeKey;
      final original = c.document!.hash;
      final before = c.store.preferences(c.subjectKey);
      c.bind(
        subject: 'standalone:network:1',
        episode: 'standalone:network:1',
        line: 'network:1',
        originalLanguage: 'ja',
      );
      var searches = 0;
      var batch = true;
      await tester.pumpWidget(
        panel(
          c,
          httpClient: MockClient((_) async {
            searches++;
            return http.Response('{}', 200);
          }),
          pickFiles: () async => [
            SubtitleImportFile('Demo 01.srt', srt('local')),
            if (batch) SubtitleImportFile('Demo 02.srt', srt('other')),
          ],
        ),
      );
      expect(find.text('查找内置日语'), findsNothing);
      await tester.tap(find.text('显示外挂字幕'));
      await tester.pumpAndSettle();
      expect(searches, 0);
      await tester.tap(find.text('导入字幕'));
      await tester.pumpAndSettle();
      expect(find.text('确认分集绑定'), findsNothing);
      expect(c.document, isNull);
      batch = false;
      await tester.tap(find.text('导入字幕'));
      await tester.pumpAndSettle();
      expect(c.textAt(const Duration(seconds: 2)), 'local');
      expect(c.store.documentFor(episodeKey, 'ja')?.hash, original);
      expect(
        c.store.documentFor(
          episode(2).scopedKey(subjectKey: subject.identityKey),
          'ja',
        ),
        isNull,
      );
      expect(c.store.preferences(subject.identityKey), before);
    },
  );

  testWidgets(
    'batch import requires confirmation and binds each episode independently',
    (tester) async {
      final c = await controller();
      addTearDown(c.dispose);
      await tester.pumpWidget(
        panel(
          c,
          pickFiles: () async => [
            SubtitleImportFile('Demo 01.srt', srt('first')),
            SubtitleImportFile('Demo 02.srt', srt('second')),
          ],
        ),
      );
      await tester.tap(find.text('导入字幕'));
      await tester.pumpAndSettle();
      expect(c.document, isNull);
      await tester.scrollUntilVisible(find.text('确认并保存分集字幕'), 200);
      await tester.tap(find.text('确认并保存分集字幕'));
      await tester.pumpAndSettle();
      expect(c.textAt(const Duration(seconds: 2)), 'first');
      expect(
        c.store
            .documentFor(
              episode(2).identityKey(subjectKey: subject.identityKey),
              'ja',
            )
            ?.cues
            .single
            .text,
        'second',
      );
    },
  );
  testWidgets(
    'overlay leaves existing Chinese visible and danmaku outside its band',
    (tester) async {
      final c = await controller(withDocument: true);
      addTearDown(c.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                const Align(
                  alignment: Alignment.bottomCenter,
                  child: Text('片源原有中文字幕'),
                ),
                SupplementalSubtitleOverlay(
                  controller: c,
                  position: const Duration(seconds: 2),
                ),
              ],
            ),
          ),
        ),
      );
      expect(find.text('片源原有中文字幕'), findsOneWidget);
      expect(find.text('今日は、いい天気ですね。'), findsOneWidget);
      final band = supplementalSubtitleBounds(
        const Size(800, 600),
        c,
        TextScaler.noScaling,
        text: 'original',
      );
      expect(
        danmakuDisplayBounds(
          const Size(800, 600),
          1,
          excludedArea: band,
        ).overlaps(band),
        isFalse,
      );
      await c.setBilingual(true);
      await tester.pump();
      expect(find.text('片源原有中文字幕'), findsOneWidget);
      expect(find.text('今日は、いい天気ですね。'), findsNothing);
    },
  );
  testWidgets('render subtitle surfaces for visual review', (tester) async {
    if (!const bool.fromEnvironment('SUBTITLE_SCREENSHOTS')) return;
    final loader = FontLoader('NotoSansSC')
      ..addFont(rootBundle.load('assets/fonts/NotoSansSC-400.ttf'));
    await loader.load();
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    final c = await controller(withDocument: true);
    addTearDown(c.dispose);
    for (final size in [
      const Size(1280, 720),
      const Size(430, 900),
      const Size(568, 320),
    ]) {
      tester.view.physicalSize = size;
      final boundaryKey = GlobalKey();
      final overlayKey = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark().copyWith(
            textTheme: ThemeData.dark().textTheme.apply(
              fontFamily: 'NotoSansSC',
            ),
          ),
          home: Scaffold(
            body: RepaintBoundary(
              key: boundaryKey,
              child: Row(
                children: [
                  if (size.width > 600)
                    Expanded(
                      child: ColoredBox(
                        color: const Color(0xFF17232A),
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            const Center(
                              child: Icon(
                                Icons.movie_outlined,
                                size: 110,
                                color: Color(0xFF3F535D),
                              ),
                            ),
                            const Positioned(
                              left: 0,
                              right: 0,
                              bottom: 64,
                              child: Text(
                                '片源原有中文字幕保持不变',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 24),
                              ),
                            ),
                            SupplementalSubtitleOverlay(
                              key: overlayKey,
                              controller: c,
                              position: const Duration(seconds: 2),
                            ),
                          ],
                        ),
                      ),
                    ),
                  SizedBox(
                    width: size.width > 600 ? 400 : size.width,
                    child: SupplementalSubtitlePanel(
                      controller: c,
                      subject: subject,
                      episode: episode(1),
                      episodes: [episode(1), episode(2)],
                      createRepository: () => SubtitleRepository(
                        const ExternalServiceSettings(
                          playbackBackendEnabled: false,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final boundary =
          boundaryKey.currentContext!.findRenderObject()
              as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        final directory = Directory('artifacts/subtitle-qa');
        await directory.create(recursive: true);
        await File(
          '${directory.path}/subtitles-${size.width.round()}x${size.height.round()}.png',
        ).writeAsBytes(data!.buffer.asUint8List());
        image.dispose();
      });
    }
  });
}

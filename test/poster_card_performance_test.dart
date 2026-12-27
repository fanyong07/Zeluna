import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:anime/src/shared_ui/poster_image_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('missing backdrop artwork leaves foreground text legible', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Stack(
          fit: StackFit.expand,
          children: [
            BackdropArt(bannerUrl: null, posterUrl: null),
            Text('测试片名'),
          ],
        ),
      ),
    );
    expect(find.text('测试片名'), findsOneWidget);
    expect(find.byIcon(Icons.movie_filter_rounded), findsNothing);
  });

  test(
    'native Bangumi artwork uses catalog relay without moving video or other images',
    () {
      final base = Uri.parse('https://catalog.example/prefix');
      final images = posterImageCandidates(
        'https://lain.bgm.tv/pic/cover/l/27/ff/demo.jpg',
        targetPixelWidth: 350,
        catalogProxyBase: base,
      );
      final first = Uri.parse(images.first);
      expect(first.host, 'catalog.example');
      expect(first.path, '/prefix/api/v3/catalog/image');
      expect(
        first.queryParameters['url'],
        'https://lain.bgm.tv/r/400/pic/cover/l/27/ff/demo.jpg',
      );
      expect(images.last, startsWith('https://lain.bgm.tv/'));
      expect(
        posterImageCandidates(
          'https://image.tmdb.org/t/p/w300/a.jpg',
          catalogProxyBase: base,
        ).single,
        'https://image.tmdb.org/t/p/w300/a.jpg',
      );
      expect(
        posterImageCandidates(
          'https://private.example/a.jpg',
          catalogProxyBase: base,
        ).single,
        'https://private.example/a.jpg',
      );
    },
  );

  testWidgets('native artwork scope is applied at the actual image widget', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: PosterNetworkScope(
          catalogBase: Uri.parse('https://catalog.example'),
          child: const SizedBox(
            width: 120,
            height: 180,
            child: PosterArt(
              coverUrl: 'https://lain.bgm.tv/pic/cover/l/27/ff/demo.jpg',
              title: '封面',
            ),
          ),
        ),
      ),
    );
    final provider =
        tester.widget<Image>(find.byType(Image)).image as ResizeImage;
    expect(
      (provider.imageProvider as NetworkImage).url,
      startsWith('https://catalog.example/api/v3/catalog/image?'),
    );
  });

  testWidgets('bounded poster decodes near its physical display size', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 800);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(
            width: 100,
            height: 150,
            child: PosterArt(
              coverUrl: 'https://example.invalid/poster.jpg',
              title: '测试海报',
            ),
          ),
        ),
      ),
    );

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image as ResizeImage;
    expect(provider.width, 200);
    expect(
      provider.height,
      isNull,
      reason: 'one decode bound preserves source aspect ratio',
    );
    expect(image.filterQuality, FilterQuality.low);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('poster uses the cover fallback when the banner is absent', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: SizedBox(
          width: 120,
          height: 180,
          child: PosterArt(
            coverUrl: null,
            fallbackCoverUrl: 'https://example.invalid/fallback.jpg',
            title: '测试海报',
          ),
        ),
      ),
    );

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image as ResizeImage;
    final network = provider.imageProvider as NetworkImage;
    expect(network.url, 'https://example.invalid/fallback.jpg');
  });

  testWidgets('old Bangumi original url uses a display-sized thumbnail', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 800);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(
            width: 160,
            height: 240,
            child: PosterArt(
              coverUrl:
                  'https://lain.bgm.tv/pic/cover/l/27/ff/377130_wDU1x.jpg',
              title: 'Witch Hat Atelier',
            ),
          ),
        ),
      ),
    );

    final image = tester.widget<Image>(find.byType(Image));
    final provider = image.image as ResizeImage;
    final network = provider.imageProvider as PosterImageProvider;
    expect(
      network.url,
      'https://lain.bgm.tv/r/400/pic/cover/l/27/ff/377130_wDU1x.jpg',
    );
  });

  test('poster candidates keep smaller sources first and original fallback', () {
    final bangumi = posterImageCandidates(
      'https://lain.bgm.tv/pic/cover/l/27/ff/377130_wDU1x.jpg',
      targetPixelWidth: 350,
    );
    expect(
      bangumi.first,
      'https://lain.bgm.tv/r/400/pic/cover/l/27/ff/377130_wDU1x.jpg',
    );
    expect(
      bangumi,
      contains('https://lain.bgm.tv/pic/cover/l/27/ff/377130_wDU1x.jpg'),
    );

    final anilist = posterImageCandidates(
      'https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/demo.jpg',
      targetPixelWidth: 320,
    );
    expect(
      anilist.first,
      'https://s4.anilist.co/file/anilistcdn/media/anime/cover/medium/demo.jpg',
    );
    expect(anilist.last, contains('/cover/large/'));
  });

  test(
    'Bangumi http cover is upgraded and sized from the large cover path',
    () {
      final candidates = posterImageCandidates(
        'http://lain.bgm.tv/pic/cover/c/1c/b4/390200_Z9jPp.jpg',
        targetPixelWidth: 350,
        catalogProxyBase: Uri.parse('https://catalog.example'),
      );
      expect(candidates.first, contains('/api/v3/catalog/image?'));
      final proxied = Uri.parse(candidates.first);
      expect(
        proxied.queryParameters['url'],
        'https://lain.bgm.tv/r/400/pic/cover/l/1c/b4/390200_Z9jPp.jpg',
      );
      expect(
        candidates.where(
          (item) => RegExp(r'/r/\d+/pic/cover/c/').hasMatch(item),
        ),
        isEmpty,
      );
      expect(
        candidates,
        contains('https://lain.bgm.tv/pic/cover/c/1c/b4/390200_Z9jPp.jpg'),
      );
      expect(
        createPosterImageProvider(
          Uri.parse(candidates.first).queryParameters['url']!,
          allowHtmlFallback: false,
        ),
        isA<PosterImageProvider>(),
      );
    },
  );

  test('small TMDB portraits and banners keep their original as fallback', () {
    const base = 'https://image.tmdb.org/t/p';
    expect(posterImageCandidates('$base/w500/a.jpg', targetPixelWidth: 160), [
      '$base/w185/a.jpg',
      '$base/w500/a.jpg',
    ]);
    expect(posterImageCandidates('$base/w1280/b.jpg', targetPixelWidth: 700), [
      '$base/w780/b.jpg',
      '$base/w1280/b.jpg',
    ]);
    expect(posterImageCandidates('$base/w1280/b.jpg', targetPixelWidth: 1000), [
      '$base/w1280/b.jpg',
    ]);
  });

  test('web candidates use same-origin proxy for images without CORS', () {
    final candidates = posterImageCandidates(
      'https://s4.anilist.co/file/anilistcdn/media/anime/cover/large/demo.jpg',
      targetPixelWidth: 320,
      webProxyBase: Uri.parse('https://zeluna.example/app/'),
    );

    expect(candidates.first, startsWith('https://zeluna.example/image-proxy?'));
    expect(
      Uri.parse(candidates.first).queryParameters['url'],
      'https://s4.anilist.co/file/anilistcdn/media/anime/cover/medium/demo.jpg',
    );
    expect(
      candidates,
      contains(
        'https://s4.anilist.co/file/anilistcdn/media/anime/cover/medium/demo.jpg',
      ),
    );
  });

  test('web candidates proxy Bangumi thumbnails before direct fallback', () {
    final candidates = posterImageCandidates(
      'https://lain.bgm.tv/pic/cover/l/27/ff/377130_wDU1x.jpg',
      targetPixelWidth: 350,
      webProxyBase: Uri.parse('http://127.0.0.1:5190/catalog'),
    );

    expect(candidates.first, startsWith('http://127.0.0.1:5190/image-proxy?'));
    expect(
      Uri.parse(candidates.first).queryParameters['url'],
      'https://lain.bgm.tv/r/400/pic/cover/l/27/ff/377130_wDU1x.jpg',
    );
    expect(candidates[1], startsWith('http://127.0.0.1:5190/image-proxy?'));
    expect(
      candidates.last,
      'https://lain.bgm.tv/pic/cover/l/27/ff/377130_wDU1x.jpg',
    );
  });

  test(
    'web candidates try proxied poster before a broken banner direct URL',
    () {
      const banner =
          'https://media.kitsu.app/anime/cover_images/8403/original.png';
      const poster =
          'https://media.kitsu.app/anime/poster_images/8403/large.jpg';
      final candidates = posterImageCandidates(
        banner,
        fallbackValues: const [poster],
        webProxyBase: Uri.parse('http://127.0.0.1:5190/anime'),
      );

      expect(Uri.parse(candidates[0]).queryParameters['url'], banner);
      expect(Uri.parse(candidates[1]).queryParameters['url'], poster);
      expect(candidates[2], banner);
      expect(candidates[3], poster);
    },
  );

  testWidgets('landscape poster card avoids per-card blur filters', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: SizedBox(
            width: 280,
            height: 180,
            child: PosterCard(subject: _subject, landscape: true, onTap: _noop),
          ),
        ),
      ),
    );

    expect(find.byType(ImageFiltered), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
  });
  group('shouldShowPosterRating', () {
    test('无评分或占位满分（无投票）不显示', () {
      expect(shouldShowPosterRating(score: null, ratingTotal: null), isFalse);
      expect(shouldShowPosterRating(score: 0, ratingTotal: 10), isFalse);
      expect(shouldShowPosterRating(score: 10.0, ratingTotal: null), isFalse);
      expect(shouldShowPosterRating(score: 10.0, ratingTotal: 0), isFalse);
    });

    test('真实评分显示，包括有投票的满分', () {
      expect(shouldShowPosterRating(score: 8.7, ratingTotal: null), isTrue);
      expect(shouldShowPosterRating(score: 10.0, ratingTotal: 812), isTrue);
    });
  });
}

void _noop() {}

const _subject = AnimeSubject(
  id: 1,
  title: '测试动画',
  originalTitle: 'Test Anime',
  summary: '',
  coverUrl: 'demo:FF334455',
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '连载中',
  categories: [],
  tags: [],
  totalEpisodes: 12,
);

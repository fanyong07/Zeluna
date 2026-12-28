import 'dart:async';

import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _cover = 'https://example.invalid/main.jpg';
const _second = 'https://example.invalid/alternate.jpg';
const _third = 'https://example.invalid/next.jpg';

// Leave the image pending and trigger errors at a deterministic frame boundary.
class _Binding extends AutomatedTestWidgetsFlutterBinding {
  @override
  ImageCache createImageCache() => _PendingImages();
}

class _PendingImages extends ImageCache {
  late Completer<ImageInfo> pending;

  @override
  ImageStreamCompleter putIfAbsent(
    Object key,
    ImageStreamCompleter Function() loader, {
    ImageErrorListener? onError,
  }) {
    pending = Completer<ImageInfo>();
    return OneFrameImageStreamCompleter(pending.future);
  }
}

void main() {
  _Binding();

  testWidgets(
    'desktop keeps a decoded cover on resize only for the same work',
    (tester) async {
      final cache = PaintingBinding.instance.imageCache as _PendingImages;
      Future<void> show(double width, String cover) => tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: width,
              height: 220,
              child: PosterArt(coverUrl: cover, retainOnResize: true),
            ),
          ),
        ),
      );
      const art = 'https://image.tmdb.org/t/p/w500/test.jpg';
      await show(143, art);
      final first = cache.pending;
      expect(find.byType(PosterPlaceholder), findsOneWidget);
      final frame = await tester.runAsync(
        () => createTestImage(width: 12, height: 18, cache: false),
      );
      first.complete(ImageInfo(image: frame!));
      await tester.pumpAndSettle();
      final raw = find.byType(RawImage);
      expect(tester.widget<RawImage>(raw).image, isNotNull);
      await show(149, art);
      expect(cache.pending, same(first));
      await show(482, art);
      expect(cache.pending, isNot(same(first)));
      expect(find.byType(PosterPlaceholder), findsNothing);
      expect(tester.widget<RawImage>(raw).image, isNotNull);
      await show(482, _second);
      expect(find.byType(PosterPlaceholder), findsOneWidget);
      expect(raw, findsNothing);
    },
  );

  testWidgets(
    'equivalent display models reuse the card and keep the latest action',
    (tester) async {
      const item = AnimeSubject(
        id: 42,
        title: '测试',
        originalTitle: '',
        summary: '',
        coverUrl: 'demo:FF123456',
        bannerUrl: null,
        date: '2026',
        platform: 'TV',
        language: '',
        region: '',
        status: '连载中',
        categories: [],
        tags: [],
        totalEpisodes: 12,
      );
      final calls = <int>[];
      Future<void> show(AnimeSubject subject, int target) => tester.pumpWidget(
        MaterialApp(
          home: PosterCard(subject: subject, onTap: () => calls.add(target)),
        ),
      );
      Widget face() =>
          tester.widget(find.byKey(const ValueKey('posterCardInk')));
      await show(item, 1);
      final before = face();
      await show(item.copyWith(), 2);
      expect(identical(face(), before), isTrue);
      await tester.tap(find.byKey(const ValueKey('posterCardInk')));
      await tester.pumpAndSettle();
      expect(calls, [2]);
      await show(item.copyWith(status: '已完结'), 3);
      expect(find.text('连载中'), findsNothing);
      expect(find.text('已完结'), findsOneWidget);
    },
  );

  test('a malformed cover cannot prevent relay fallback to a valid poster', () {
    final urls = posterImageCandidates(
      'https://[broken',
      catalogProxyBase: Uri.parse('https://catalog.example'),
      fallbackValues: const ['https://api.bgm.tv/image.jpg'],
    );
    expect(Uri.parse(urls.first).host, 'catalog.example');
    expect(urls.last, 'https://api.bgm.tv/image.jpg');
    expect(urls, hasLength(2));
  });

  testWidgets(
    'changing the fallback invalidates a queued failure for the previous list',
    (tester) async {
      Future<void> show(String fallback) => tester.pumpWidget(
        MaterialApp(
          home: PosterArt(
            coverUrl: _cover,
            fallbackCoverUrl: fallback,
            title: '测试',
          ),
        ),
      );
      final target = find.byType(Image);
      Image current() => tester.widget<Image>(target);
      void fail() => current().errorBuilder!(
        tester.element(target),
        StateError('offline'),
        null,
      );

      await show(_second);
      fail();
      await show(_third);
      await tester.pump();
      expect(
        (current().key as ValueKey<String>).value.split('/').last,
        'main.jpg',
      );

      fail();
      fail();
      tester.binding.scheduleFrame();
      await tester.pump();
      await tester.pump();
      expect(
        (current().key as ValueKey<String>).value.split('/').last,
        'next.jpg',
      );
      await show(_second);
      expect(current().key, const ValueKey(_cover));
      fail();
      await tester.pumpWidget(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'poster shares unchanged image but updates size, relay, style and placeholder',
    (tester) async {
      const bgm = 'http://lain.bgm.tv/pic/cover/m/12/a.jpg';
      final art = find.byType(Image);
      Image current() => tester.widget<Image>(art);
      Future<void> show({
        double width = 120,
        double ratio = 1,
        Uri? relay,
        BoxFit fit = BoxFit.cover,
        Alignment alignment = Alignment.center,
        String title = '封面',
        String? url = bgm,
      }) => tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(devicePixelRatio: ratio),
            child: PosterNetworkScope(
              catalogBase: relay,
              child: Center(
                child: SizedBox(
                  width: width,
                  height: 180,
                  child: PosterArt(
                    coverUrl: url,
                    title: title,
                    fit: fit,
                    alignment: alignment,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await show();
      final first = current();
      await show();
      expect(current(), same(first));
      await show(relay: Uri.parse('https://catalog.example/prefix/'));
      expect(
        (current().key as ValueKey<String>).value,
        startsWith('https://catalog.example/prefix/api/v3/catalog/image?'),
      );
      await show(width: 140, ratio: 2);
      expect((current().image as ResizeImage).width, 280);
      expect(
        current().key,
        const ValueKey('https://lain.bgm.tv/r/400/pic/cover/l/12/a.jpg'),
      );
      await show(
        relay: Uri.parse('https://catalog.example/prefix/'),
        fit: BoxFit.contain,
        alignment: Alignment.topCenter,
        title: '替换',
      );
      final image = current();
      expect(image.fit, BoxFit.contain);
      expect(image.alignment, Alignment.topCenter);
      expect(
        (image.key as ValueKey<String>).value,
        startsWith('https://catalog.example/prefix/api/v3/catalog/image?'),
      );
      expect(
        tester.widget<PosterPlaceholder>(find.byType(PosterPlaceholder)).title,
        '替换',
      );
      await show(url: 'https://[broken');
      expect(art, findsNothing);
      await show(url: 'demo:FFCCAA00');
      expect(art, findsNothing);
      expect(
        tester.widget<PosterPlaceholder>(find.byType(PosterPlaceholder)).color,
        const Color(0xFFCCAA00),
      );
      await show();
      expect(current().key, first.key);
    },
  );
}

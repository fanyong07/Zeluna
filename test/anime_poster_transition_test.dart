import 'dart:async';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/poster_card.dart';
import 'package:anime/src/shared_ui/poster_image_provider_io.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Binding extends AutomatedTestWidgetsFlutterBinding {
  @override
  ImageCache createImageCache() => _Frames();
}

class _Frames extends ImageCache {
  final requests = <Completer<ImageInfo>>[];
  @override
  ImageStreamCompleter? putIfAbsent(
    Object key,
    ImageStreamCompleter Function() loader, {
    ImageErrorListener? onError,
  }) => super.putIfAbsent(key, () {
    final request = Completer<ImageInfo>();
    requests.add(request);
    return OneFrameImageStreamCompleter(request.future);
  }, onError: onError);
}

const original = AnimeSubject(
  id: 7721,
  title: '回访样本',
  originalTitle: '',
  summary: '',
  coverUrl: 'https://lain.bgm.tv/pic/cover/l/ab/xy/a.jpg',
  bannerUrl: null,
  date: '2026',
  platform: 'TV',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 8,
);

void main() {
  _Binding();
  testWidgets(
    'a tapped anime card supplies its actual frame through loading and failure, never another title',
    (tester) async {
      final cache = PaintingBinding.instance.imageCache as _Frames;
      cache.requests.clear();
      PosterPreview? preview;
      Future<void> show(Widget child) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: Center(child: child)),
        ),
      );
      await show(
        SizedBox(
          width: 118,
          height: 222,
          child: PosterCard(
            subject: original,
            onTap: () {},
            onOpenWithPoster: (value) => preview = value,
          ),
        ),
      );
      final first = cache.requests.single;
      final provider =
          tester.widget<Image>(find.byType(Image)).image as ResizeImage;
      expect((provider.imageProvider as PosterImageProvider).anime, isTrue);
      final image = await tester.runAsync(
        () => createTestImage(width: 12, height: 18, cache: false),
      );
      first.complete(ImageInfo(image: image!));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(PosterArt),
          matching: find.byType(Opacity),
        ),
        findsNothing,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(PosterCard));
      await tester.pump();
      expect(preview, isNotNull);
      Widget detail(String id, {double width = 510}) => SizedBox(
        width: width,
        height: 580,
        child: PosterArt(
          coverUrl: original.coverUrl,
          animeKey: id,
          preview: preview,
        ),
      );
      await show(detail(original.identityKey));
      for (var i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.byType(PosterPlaceholder), findsNothing);
        expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 12);
      }
      expect(cache.requests, hasLength(2));
      cache.requests.last.completeError(const FormatException('offline'));
      await tester.pump();
      expect(find.byType(PosterPlaceholder), findsNothing);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 12);
      await show(detail('bangumi:7788'));
      await tester.pump();
      expect(find.byType(PosterPlaceholder), findsOneWidget);
      expect(find.byType(RawImage), findsNothing);

      // Reopen at a fresh decode size. The small cover must remain behind
      // the larger frame until the latter is completely opaque.
      await show(detail(original.identityKey, width: 350));
      await tester.pump();
      final upgrade = cache.requests.last;
      final larger = await tester.runAsync(
        () => createTestImage(width: 48, height: 72, cache: false),
      );
      upgrade.complete(ImageInfo(image: larger!));
      await tester.pump();
      var blended = false;
      for (var i = 0; i < 16; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.byType(PosterPlaceholder), findsNothing);
        final widths = tester
            .widgetList<RawImage>(find.byType(RawImage))
            .map((w) => w.image?.width)
            .toList();
        expect(widths, contains(48));
        final opacity = tester.widget<Opacity>(find.byType(Opacity));
        if (opacity.opacity < 1) {
          expect(widths, contains(12));
          blended = true;
        }
      }
      expect(blended, isTrue);
      expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 48);
      await show(const SizedBox());
      expect(tester.takeException(), isNull);
    },
  );
}

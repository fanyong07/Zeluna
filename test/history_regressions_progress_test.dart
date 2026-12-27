import 'package:anime/src/catalog/catalog_page.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final (position, duration) in [(0, 100), (25, 0), (25, 100)]) {
    testWidgets(
      'sidebar keeps title and progress together at $position/$duration',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final latest = _entry(2, position, duration);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              animeControllerProvider.overrideWith(
                () => _History([latest, _entry(1, 80, 100)]),
              ),
            ],
            child: const MaterialApp(home: CatalogPage()),
          ),
        );
        await tester.pumpAndSettle();
        final sidebar = find.byWidget(
          tester.widget<AppChrome>(find.byType(AppChrome)).bottomPlayer!,
        );
        expect(
          find.descendant(of: sidebar, matching: find.text('作品2')),
          findsOneWidget,
        );
        final bars = find.descendant(
          of: sidebar,
          matching: find.byType(LinearProgressIndicator),
        );
        if (position == 0 || duration == 0) {
          expect(bars, findsNothing);
          expect(
            find.descendant(of: sidebar, matching: find.text('继续播放')),
            findsOneWidget,
          );
        } else {
          expect(tester.widget<LinearProgressIndicator>(bars).value, 0.25);
        }
      },
    );
  }
}

LibraryEntry _entry(int id, int position, int duration) => LibraryEntry(
  subject: AnimeSubject.fromJson({'id': id, 'title': '作品$id'}),
  episode: AnimeEpisode.fromJson({
    'id': id * 100,
    'subjectId': id,
    'number': 1,
  }),
  updatedAt: DateTime.utc(2026, 1, id),
  positionSeconds: position,
  durationSeconds: duration,
);

final class _History extends AnimeController {
  _History(this.entries);
  final List<LibraryEntry> entries;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed(
      hero: AnimeSubject.fromJson({'id': 3, 'title': '今日推荐'}),
      recent: const [],
      recommended: const [],
      index: const [],
      categories: const [],
      tags: const [],
    ),
    history: entries,
  );
}

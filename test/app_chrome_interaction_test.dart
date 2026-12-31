import 'dart:async';

import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/search_history_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/subject_content_type.dart';
import 'package:anime/src/shared_ui/app_chrome.dart';
import 'package:anime/src/shared_ui/app_interactions.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';

void main() {
  for (final reduced in [false, true]) {
    testWidgets(
      'reopening the sidebar respects its width and reduced motion ($reduced)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1440, 900);
        sideNavigationCollapsed.value = true;
        addTearDown(() {
          sideNavigationCollapsed.value = false;
          tester.view.reset();
        });
        await tester.pumpWidget(
          ProviderScope(
            overrides: [animeControllerProvider.overrideWith(_Controller.new)],
            child: MaterialApp(
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(disableAnimations: reduced),
                child: child!,
              ),
              home: const AppChrome(
                active: ChromeDestination.home,
                child: SizedBox.expand(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final toggle = find.byKey(const ValueKey('sideNavigationToggle'));
        final search = find.byType(TextField);
        final narrow = tester.getCenter(search).dx;
        await tester.tap(toggle);
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(milliseconds: 60));
        final during = tester.getCenter(search).dx;
        await tester.pumpAndSettle();
        final wide = tester.getCenter(search).dx;
        expect(during, reduced ? equals(wide) : inExclusiveRange(narrow, wide));
        expect(wide - narrow, closeTo(72, .01));
        expect(find.text('Zeluna'), findsOneWidget);
      },
    );
  }

  for (final width in [390.0, 1120.0]) {
    testWidgets('every destination selects and reselects at width $width', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final router = GoRouter(
        routes: [
          for (final item in ChromeDestination.values)
            GoRoute(
              path: item.route,
              builder: (_, _) => AppChrome(
                active: item,
                showSearch: false,
                child: const SizedBox.expand(),
              ),
            ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [animeControllerProvider.overrideWith(_Controller.new)],
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      for (final item in ChromeDestination.values) {
        router.go(item.route);
        await tester.pumpAndSettle();
        final sharedFilmTab =
            width < 960 && item == ChromeDestination.animatedFilm;
        final label = find.text(
          sharedFilmTab ? ChromeDestination.movie.label : item.label,
        );
        if (sharedFilmTab) {
          expect(find.text(item.label), findsNothing);
          expect(find.text(ChromeDestination.favorite.label), findsOneWidget);
        }
        expect(tester.widget<Text>(label).style?.fontWeight, FontWeight.w700);
        final visible = ChromeDestination.values.where(
          (d) => find.text(d.label).evaluate().isNotEmpty,
        );
        expect(
          visible,
          hasLength(width < 960 ? 5 : ChromeDestination.values.length),
        );
        var reselected = 0;
        void onReselect() => reselected++;
        TabReselectBus.register(item.route, onReselect);
        try {
          await tester.tap(label);
          await tester.pumpAndSettle();
          expect(reselected, 1);
          final other = item == ChromeDestination.home
              ? ChromeDestination.anime
              : ChromeDestination.home;
          await tester.tap(find.text(other.label));
          await tester.pumpAndSettle();
          expect(router.state.uri.path, other.route);
          expect(reselected, 1);
        } finally {
          TabReselectBus.unregister(item.route, onReselect);
        }
      }
    });
  }

  testWidgets(
    'search shortcuts respect other editors and dismiss late results',
    (tester) async {
      final controller = _Controller();
      final editor = FocusNode();
      addTearDown(editor.dispose);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(() => controller),
            searchHistoryStoreProvider.overrideWithValue(_History()),
          ],
          child: MaterialApp(
            home: AppChrome(
              active: ChromeDestination.home,
              child: TextField(focusNode: editor),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.byType(TextField).first;
      final search = tester.widget<TextField>(field).focusNode!;
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();
      expect(search.hasFocus, isTrue);
      expect(find.text('History fixture'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(search.hasFocus, isFalse);
      expect(find.text('History fixture'), findsNothing);

      editor.requestFocus();
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.slash);
      await tester.pumpAndSettle();
      expect(editor.hasFocus, isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(search.hasFocus, isTrue);

      await tester.enterText(field, 'old');
      await tester.pump(const Duration(milliseconds: 301));
      await tester.enterText(field, 'new');
      await tester.pump(const Duration(milliseconds: 301));
      expect(controller.pending.keys, ['old', 'new']);
      controller.reply('new');
      await tester.pumpAndSettle();
      expect(find.text('new result'), findsOneWidget);
      controller.reply('old');
      await tester.pumpAndSettle();
      expect(find.text('old result'), findsNothing);
      expect(find.text('new result'), findsOneWidget);

      await tester.enterText(field, 'late');
      await tester.pump(const Duration(milliseconds: 301));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      controller.reply('late');
      await tester.pumpAndSettle();
      expect(search.hasFocus, isFalse);
      expect(find.text('late result'), findsNothing);
    },
  );
}

class _History extends SearchHistoryStore {
  @override
  Future<List<String>> load(String accountId) async => ['History fixture'];
}

class _Controller extends AnimeController {
  final pending = <String, Completer<List<AnimeSubject>>>{};

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: AnimeHomeFeed.fromJson({'hero': <String, dynamic>{}}),
  );

  @override
  Future<List<AnimeSubject>> search(
    String keyword, {
    SubjectContentType? scope,
  }) {
    return (pending[keyword] = Completer<List<AnimeSubject>>()).future;
  }

  void reply(String keyword) {
    pending[keyword]!.complete([
      AnimeSubject.fromJson({'id': 1, 'title': '$keyword result'}),
    ]);
  }
}

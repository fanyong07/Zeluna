import 'dart:async';

import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_playback_resolver.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUp(RulePlaybackSourceRepository.clearRuntimeCaches);
  tearDown(RulePlaybackSourceRepository.clearRuntimeCaches);

  for (final ready in [0, 1, 2, 3]) {
    testWidgets(
      'a sibling ready in this turn prevents speculative refills ($ready)',
      (tester) async {
        final search = _Search(List.generate(19, _fixture));
        final quick = search.source().linesForEpisodeMode(
          _subject,
          _episode,
          startup: RuleStartupProgress(),
        );
        await tester.pump();
        expect(search.active, [0, 1, 2, 3]);
        for (var i = 0; i < 4; i++) {
          search.reply(i, i == ready ? search.ready(i) : null);
        }
        await tester.pump();
        expect((await quick).single.providerId, search.rules[ready].id);
        expect(search.started, [0, 1, 2, 3]);
        expect(search.active, isEmpty);
      },
    );
  }

  testWidgets(
    'a late peer with a sub-second hit still wins in the original quick deadline',
    (tester) async {
      final search = _Search(List.generate(19, _fixture));
      final quick = search.source().linesForEpisodeMode(
        _subject,
        _episode,
        startup: RuleStartupProgress(),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 6500));
      expect(search.active, [4, 5, 6, 7]);
      await tester.pump(const Duration(milliseconds: 470));
      search.reply(7, search.ready(7));
      await tester.pump();
      expect((await quick).single.providerId, search.rules[7].id);
      expect(search.active, isEmpty);
    },
  );

  for (final phase in ['miss', 'verification', 'deadline']) {
    testWidgets('cancelling on a $phase snapshot starts no more work', (
      tester,
    ) async {
      final search = _Search(List.generate(19, _fixture));
      final token = RulePlaybackCancellationToken();
      final verify = phase == 'verification';
      final updates = <PlaybackLineLookupUpdate>[];
      search
          .source()
          .lineUpdatesForEpisode(_subject, _episode, cancellationToken: token)
          .listen((update) {
            updates.add(update);
            if (!verify ||
                update.phase == PlaybackLineLookupPhase.verification) {
              token.cancel();
            }
          });
      await tester.pump();
      expect(search.active, hasLength(6));
      if (phase == 'deadline') {
        await tester.pump(const Duration(seconds: 10));
      } else {
        search.reply(0, verify ? search.ready(0) : null);
        await tester.pump(Duration.zero);
        if (verify) {
          expect(search.calls.last.verify, isTrue);
          search.reply(0, search.ready(0));
          await tester.pump(Duration.zero);
        }
      }
      await tester.pump(Duration.zero);
      expect(updates, isNotEmpty);
      expect(token.isCancelled, isTrue);
      expect(search.active, isEmpty);
      expect(search.calls, hasLength(verify ? 7 : 6));
    });
  }
}

class _Search extends RulePlaybackResolver {
  _Search(this.rules);
  final List<RulePlugin> rules;
  final calls =
      <
        ({
          int index,
          int episodeId,
          bool verify,
          RulePlaybackCancellationToken token,
          Completer<List<PlaybackLine>> result,
        })
      >[];

  RulePlaybackSourceRepository source() => RulePlaybackSourceRepository(
    repository: RulePluginRepository(extraRules: rules),
    ruleState: RulePluginState(
      installedIds: {for (final rule in rules) rule.id},
      enabledIds: {for (final rule in rules) rule.id},
      customRules: rules,
      approvedPermissionDigests: {
        for (final rule in rules)
          rule.id: rule.effectiveManifest.permissionDigest,
      },
    ),
    resolver: this,
  );

  @override
  Future<List<PlaybackLine>> resolveRule({
    required RulePlugin rule,
    required AnimeSubject subject,
    required AnimeEpisode episode,
    bool verifyPlayable = true,
    RulePlaybackCancellationToken? cancellationToken,
  }) {
    final done = Completer<List<PlaybackLine>>();
    calls.add((
      index: int.parse(rule.id.split('-').last),
      episodeId: episode.id,
      verify: verifyPlayable,
      token: cancellationToken!,
      result: done,
    ));
    return done.future;
  }

  PlaybackLine ready(int i, {bool verified = true}) => PlaybackLine(
    id: 'line-$i',
    episodeId: _episode.id,
    providerId: rules[i].id,
    providerName: rules[i].name,
    title: _episode.title,
    quality: '1080P',
    format: 'hls',
    available: true,
    clientVerified: verified,
    url: 'https://c$i.example.org/5.m3u8',
  );
  void reply(int i, [PlaybackLine? line]) {
    calls.lastWhere((call) => call.index == i).result.complete([?line]);
  }

  Iterable<int> get active => calls
      .where((c) => !c.result.isCompleted && !c.token.isCancelled)
      .map((c) => c.index);
  Iterable<int> get started => calls.map((c) => c.index);
}

RulePlugin _fixture(int i) => RulePlugin(
  id: 'custom:series:source-$i',
  name: 'Series fixture (${i.toString().padLeft(3, '0')})',
  groupId: 'group',
  managedInternal: true,
  version: '1.0',
  source: RuleSourceKind.tvbox,
  contentType: RuleContentType.series,
  engine: 'tvbox-json-api',
  updatedAt: DateTime.utc(2026, 7, 13),
  qualityScore: 80,
  tags: const [],
  baseUrl: 'https://fixture.example.org/s/$i',
  searchUrl: 'https://fixture.example.org/s/$i',
  searchable: true,
  quickSearch: true,
  filterable: false,
);

const _subject = AnimeSubject(
  id: 1,
  source: 'tmdb:tv:7',
  stableKey: 'v1|tmdb:tv:7',
  title: 'Series fixture',
  originalTitle: 'Series fixture',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: '2026-01-01',
  platform: 'TV',
  language: '日语',
  region: '日本',
  status: '全10集',
  categories: [],
  tags: [],
  totalEpisodes: 10,
);
const _episode = AnimeEpisode(
  id: 105,
  subjectId: 1,
  number: 5,
  title: '第五集',
  airdate: '2026-01-05',
  duration: '46:00',
  description: '',
);

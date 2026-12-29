import 'dart:convert';
import 'dart:io';

import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  test('fallback episode sources and catalog aliases remain distinct', () {
    AnimeSubject item(
      int id, {
      int? alias,
      List<int> more = const [],
      String source = 'local',
    }) => AnimeSubject.fromJson({
      'id': id,
      'legacyId': alias,
      'legacyIds': more,
      'stableKey': 'fixture-$id',
      'source': source,
    });
    final base = item(1, alias: 2, more: [3, 4]);
    for (final prior in [
      item(2),
      item(4, source: ' LOCAL '),
      item(9, alias: 1),
      item(10, alias: 3),
      item(11, more: [2, 22]),
      item(12, more: [4, 33]),
    ]) {
      expect(sameSubjectIdentity(base, prior), isTrue);
      expect(sameSubjectIdentity(prior, base), isTrue);
    }
    expect(sameSubjectIdentity(item(13), item(14)), isFalse);
    expect(sameSubjectIdentity(base, item(4, source: 'other')), isFalse);
    final recycled = base.copyWith(stableKey: 'unrelated');
    expect(sameSubjectIdentity(base, recycled), isFalse);
    expect(sameSubjectIdentity(recycled, base), isFalse);
    final legacy = AnimeSubject.fromJson({'id': 1, 'source': 'local'});
    expect(sameSubjectIdentity(base, legacy), isTrue);
    expect(sameSubjectIdentity(legacy, base), isTrue);
    final episode = AnimeEpisode.fromJson({
      'subjectId': 1,
      'number': 2,
      'stableKey': ' ',
    });
    expect(episode.identityKey(subjectKey: '   '), episode.identityKey());
    expect(
      episode.identityKey(subjectKey: ' a '),
      episode.identityKey(subjectKey: 'a'),
    );
    expect(
      episode.identityKey(subjectKey: 'a'),
      isNot(episode.identityKey(subjectKey: 'b')),
    );
  });

  test('out of range values clamp, invalid danmaku numbers use defaults', () {
    const defaults = DanmakuSettings();
    final migrated = DanmakuSettings.fromJson({
      'opacity': double.nan,
      'fontSize': double.infinity,
      'displayArea': -1,
      'speed': '1.5',
      'timeOffsetSeconds': 20,
      'maxOnScreen': 7.0,
      'enabled': false,
      'blockTop': true,
      'blockKeywords': 'one，two\nthree',
    });
    expect(
      migrated.toJson(),
      defaults
          .copyWith(
            displayArea: .25,
            timeOffsetSeconds: 10,
            enabled: false,
            blockTop: true,
            blockKeywords: ['one', 'two', 'three'],
          )
          .toJson(),
    );
  });

  test('omitted and null settings preserve constructor defaults', () {
    void verify(
      Map<String, dynamic> defaults,
      Map<String, dynamic> Function(Map<String, dynamic>) read,
    ) {
      for (final input in <Map<String, dynamic>>[
        {},
        {for (final name in defaults.keys) name: null},
        {
          'unknownInNewerClient': {'name': 'retain defaults'},
        },
      ]) {
        expect(read(input), defaults);
      }
    }

    verify(
      const AppearanceSettings().toJson(),
      (row) => AppearanceSettings.fromJson(row).toJson(),
    );
    verify(
      const UserProfileSettings().toJson(),
      (row) => UserProfileSettings.fromJson(row).toJson(),
    );
    verify(
      const HomePreferences().toJson(),
      (row) => HomePreferences.fromJson(row).toJson(),
    );
    verify(
      const MiscSettings().toJson(),
      (row) => MiscSettings.fromJson(row).toJson(),
    );
    verify(
      const ExternalServiceSettings().toJson(),
      (row) => ExternalServiceSettings.fromJson(row).toJson(),
    );
    verify(
      const PlaybackSettings().toJson(),
      (row) => PlaybackSettings.fromJson(row).toJson(),
    );
    verify(
      const DanmakuSettings().toJson(),
      (row) => DanmakuSettings.fromJson(row).toJson(),
    );
  });

  test(
    'explicit disabled switches, malformed types, and retired options remain distinct',
    () {
      final old = ExternalServiceSettings.fromJson({
        'tmdbEnabled': false,
        'watchHubEnabled': true,
        'playbackBackendEndpoint': '  https://library.example/user/  ',
        'allowInsecurePlaybackBackend': true,
      });
      expect(old.tmdbEnabled, isFalse);
      expect(old.watchHubEnabled, isFalse);
      expect(old.playbackBackendSelfHosted, isTrue);
      expect(old.playbackBackendEndpoint, 'https://library.example/user/');
      expect(old.allowInsecurePlaybackBackend, isTrue);
      final standard = ExternalServiceSettings.fromJson({
        'playbackBackendEndpoint': '  ',
        'allowInsecurePlaybackBackend': 'obsolete',
      });
      expect(standard.playbackBackendSelfHosted, isFalse);
      expect(standard.allowInsecurePlaybackBackend, isFalse);
      expect(standard.playbackBackendEndpoint, defaultPlaybackBackendEndpoint);
      expect(
        () => ExternalServiceSettings.fromJson({'tmdbEnabled': 'false'}),
        throwsA(isA<TypeError>()),
      );
      expect(
        () => PlaybackSettings.fromJson({'speed': '2.0'}),
        throwsA(isA<TypeError>()),
      );
      expect(PlaybackSettings.fromJson({'autoSkipEd': 1}).autoSkipEd, isFalse);
      expect(
        MiscSettings.fromJson({
          'bangumiAutoSyncProgress': 1,
        }).bangumiAutoSyncProgress,
        isFalse,
      );
    },
  );

  test(
    'restoring legacy Hive rows preserves IDs, metadata, and local skip precedence',
    () async {
      final root = await Directory.systemTemp.createTemp('zeluna-model-test-');
      Hive.init(root.path);
      addTearDown(() async {
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });
      var box = await Hive.openBox<dynamic>('models');
      await box.putAll({
        'subject': {
          'id': '9007199254740993',
          'legacyId': '-9007199254740993',
          'legacyIds': ['22', 22, 42.6, 'not-an-id'],
          'tags': [
            null,
            {'name': 'tag', 'count': '4', 'imageUrl': '  '},
          ],
          'categories': [
            {'name': 'category', 'count': 2.6, 'imageUrl': '  a  '},
          ],
          'source': 'local',
          'stableKey': 'fixture-identity',
        },
        'playback': {
          'superResolutionProfile': 'balanced',
          'superResolutionCustomShaders': ' first，second,\nthird ',
          'skipIntroSeconds': 501,
          'skipOutroSeconds': 701,
          'autoSwitchLine': false,
          'shortcutMute': false,
          'subjectSkipTimings': {
            'fixture-identity': {'introStartSeconds': 3, 'introSeconds': 501},
          },
        },
      });
      await box.close();
      box = await Hive.openBox<dynamic>('models');
      Map<String, dynamic> read(String key) =>
          (box.get(key) as Map).cast<String, dynamic>();
      final subject = AnimeSubject.fromJson(read('subject'));
      expect(subject.id, 9007199254740993);
      expect(subject.legacyId, -9007199254740993);
      expect(subject.legacyIds, [22, 43]);
      expect(subject.tags.single, isA<AnimeTag>());
      expect(subject.categories.single, isA<AnimeCategory>());
      expect(subject.tags.single.toJson(), {
        'name': 'tag',
        'count': 4,
        'imageUrl': null,
      });
      expect(subject.categories.single.toJson(), {
        'name': 'category',
        'count': 3,
        'imageUrl': 'a',
      });
      expect(subject.toJson()['id'], '9007199254740993');
      expect(subject.toJson()['legacyId'], '-9007199254740993');
      final settings = PlaybackSettings.fromJson(read('playback'));
      expect(settings.superResolutionTier, 'balance');
      expect(settings.superResolutionCustomShaders, [
        'first',
        'second',
        'third',
      ]);
      expect(settings.skipIntroSeconds, 300);
      expect(settings.skipOutroSeconds, 300);
      expect(settings.effectiveSkipFor(subject.identityKey).introSeconds, 501);
      expect(settings.autoSwitchLine, isFalse);
      expect(settings.shortcutMute, isFalse);
      final migrated = {
        'subject': subject.toJson(),
        'playback': settings.toJson(),
      };
      await box.putAll(migrated);
      await box.close();
      box = await Hive.openBox<dynamic>('models');
      expect(
        jsonEncode(AnimeSubject.fromJson(read('subject')).toJson()),
        jsonEncode(migrated['subject']),
      );
      expect(
        jsonEncode(PlaybackSettings.fromJson(read('playback')).toJson()),
        jsonEncode(migrated['playback']),
      );
    },
  );
}

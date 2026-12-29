import 'dart:async';
import 'dart:convert';

import 'package:anime/src/core/identity/stable_identity.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/library/library_controller.dart';
import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/library/bangumi_sync_service.dart';
import 'package:anime/src/settings/bangumi_sync_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _credential = BangumiAccessCredential(
  token: 'mock-personal-token-for-offline-tests',
);
http.Response _json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
Map<String, Object> _watching(int id, int watched) => {
  'ep_status': watched,
  'updated_at': '2026-03-07T13:10:00Z',
  'subject': {'id': id, 'name_cn': '作品$id', 'eps': 12},
};
BangumiMetadataRepository _repo(
  MockClientHandler handler, {
  Future<void> Function(BangumiAccessCredential)? reject,
}) => BangumiMetadataRepository(
  client: MockClient(handler),
  accessCredentialProvider: () async => _credential,
  onAccessTokenRejected: reject,
);
AnimeSubject _subject(int id) =>
    AnimeSubject.fromJson({'id': id, 'title': '作品$id'});
AnimeEpisode _ep(int id, int number, {int subject = 1}) => AnimeEpisode(
  id: id,
  number: number,
  subjectId: subject,
  title: '',
  airdate: null,
  duration: '',
  description: '',
);
LibraryEntry _entry(int id, {AnimeEpisode? ep, int pos = 0}) => LibraryEntry(
  subject: _subject(id),
  episode: ep,
  positionSeconds: pos,
  durationSeconds: 100,
  updatedAt: DateTime(2026),
);

ProviderContainer _container(BangumiMetadataRepository repo) {
  final container = ProviderContainer(
    overrides: [
      animeControllerProvider.overrideWith(() => _TestLibrary(autoSync: true)),
      bangumiMetadataRepositoryProvider.overrideWithValue(repo),
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  test(
    'season-scoped synthetic IDs are resolved, never sent as official IDs',
    () async {
      final calls = <String>[];
      final container = _container(
        _repo((req) async {
          calls.add(req.url.path);
          return _json({'data': []});
        }),
      );
      await container.read(animeControllerProvider.future);
      final service = container.read(bangumiSyncServiceProvider);
      final key = stableEpisodeKey(
        subjectKey: 'bangumi:1',
        normalizedNumber: 'season:2:episode:1',
      );
      final episode = AnimeEpisode.fromJson({
        ..._ep(stableInt63(key), 39).toJson(),
        'stableKey': key,
        'seasonNumber': 2,
        'seasonEpisodeNumber': 1,
      });
      expect(
        await service.syncEpisodeWatchedIfEnabled(
          enabled: true,
          subject: _subject(1),
          episode: episode,
        ),
        false,
      );
      expect(calls, ['/v0/episodes']);
      expect(
        await service.syncEpisodeWatchedIfEnabled(
          enabled: true,
          subject: _subject(2),
          episode: _ep(72, 4),
        ),
        false,
      );
      expect(calls, ['/v0/episodes']);
    },
  );

  TestWidgetsFlutterBinding.ensureInitialized();
  test('misc opt-in round trips without changing legacy defaults', () {
    final old = MiscSettings.fromJson({'keepScreenOn': false});
    expect(old.bangumiAutoSyncProgress, false);
    final settings = old.copyWith(bangumiAutoSyncProgress: true);
    expect(
      MiscSettings.fromJson(settings.toJson()).bangumiAutoSyncProgress,
      true,
    );
    expect(
      settings.copyWith(wifiOnlyCache: false).bangumiAutoSyncProgress,
      true,
    );
    expect(settings.keepScreenOn, false);
  });

  test(
    'authenticated collection gets /me and follows page offsets, preserving subject and progress',
    () async {
      final paths = <String>[];
      final repository = _repo((req) async {
        paths.add(req.url.path);
        expect(req.url.origin, 'https://api.bgm.tv');
        expect(req.method, 'GET');
        expect(req.headers['authorization'], 'Bearer ${_credential.token}');
        if (req.url.path == '/v0/me') return _json({'username': 'sample'});
        final offset = paths.length - 2;
        expect(req.url.queryParameters, {
          'subject_type': '2',
          'type': '3',
          'limit': '1',
          'offset': '$offset',
        });
        return _json({
          'data': [_watching(offset + 1, offset + 3)],
          'total': 2,
        });
      });
      final items = await repository.fetchWatchingCollection(limit: 1);
      expect(paths, [
        '/v0/me',
        '/v0/users/sample/collections',
        '/v0/users/sample/collections',
      ]);
      expect(items.map((e) => e.subject.identityKey), [
        'bangumi:1',
        'bangumi:2',
      ]);
      expect(items.first.subject.title, '作品1');
      expect(items.first.subject.totalEpisodes, 12);
      expect(items.first.updatedAt, DateTime.utc(2026, 3, 7, 13, 10));
      expect(items.map((e) => e.watchedEpisodes), [3, 4]);
    },
  );

  for (final username in [null, 'sample']) {
    test(
      '401 on ${username == null ? '/me' : 'collection'} rejects the personal token without anonymous retry',
      () async {
        final paths = <String>[];
        final rejected = <String>[];
        final repo = _repo((req) async {
          paths.add(req.url.path);
          return http.Response('', 401);
        }, reject: (credential) async => rejected.add(credential.token));
        await expectLater(
          repo.fetchWatchingCollection(username: username),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              'Bangumi 令牌无效或已过期，请重新验证',
            ),
          ),
        );
        expect(
          await repo.markEpisodeWatched(subjectId: 1, episodeId: 72),
          false,
        );
        expect(paths, [
          username == null ? '/v0/me' : '/v0/users/sample/collections',
        ]);
        expect(rejected, [_credential.token]);
      },
    );
  }

  for (final status in [400, 404]) {
    test('$status follows once, then retries the same episode', () async {
      final calls = <(String, String, int)>[];
      final repo = _repo((req) async {
        expect(req.url.origin, 'https://api.bgm.tv');
        expect(req.headers['authorization'], 'Bearer ${_credential.token}');
        expect(req.headers['content-type'], contains('application/json'));
        calls.add((
          req.method,
          req.url.path,
          jsonDecode(req.body)['type'] as int,
        ));
        return http.Response('', calls.length == 1 ? status : 204);
      });
      expect(await repo.markEpisodeWatched(subjectId: 1, episodeId: 72), true);
      expect(calls, [
        ('PUT', '/v0/users/-/collections/-/episodes/72', 2),
        ('POST', '/v0/users/-/collections/1', 3),
        ('PUT', '/v0/users/-/collections/-/episodes/72', 2),
      ]);
    });
  }

  test(
    'rate limit, rejected token and network errors are non-throwing for writes',
    () async {
      var calls = 0;
      final limited = _repo((_) async {
        calls++;
        return http.Response('', 429, headers: {'retry-after': '30'});
      });
      for (var i = 0; i < 2; i++) {
        expect(
          await limited.markEpisodeWatched(subjectId: 1, episodeId: 88),
          false,
        );
      }
      expect(calls, 1);
      var rejected = 0;
      final denied = _repo(
        (req) async => http.Response('', req.method == 'PUT' ? 404 : 401),
        reject: (_) async => rejected++,
      );
      expect(
        await denied.markEpisodeWatched(subjectId: 1, episodeId: 88),
        false,
      );
      expect(rejected, 1);
      final offline = _repo((_) async => throw http.ClientException('offline'));
      expect(
        await offline.markEpisodeWatched(subjectId: 1, episodeId: 88),
        false,
      );
    },
  );

  test(
    'build-time metadata credentials alone never authorize private reads or writes',
    () async {
      final repo = BangumiMetadataRepository(
        publicMetadataToken: 'mock-public-token',
        client: MockClient((_) async => fail('no private request allowed')),
      );
      await expectLater(repo.fetchWatchingCollection(), throwsFormatException);
      expect(await repo.markEpisodeWatched(subjectId: 1, episodeId: 72), false);
      final invalid = _repo(
        (_) async => _json({
          'data': [
            {'ep_status': 5},
          ],
        }),
      );
      await expectLater(
        invalid.fetchWatchingCollection(username: 'sample'),
        throwsFormatException,
      );
    },
  );

  test(
    'outbound sync honors opt-in and identity, coalesces overlapping events, retries a failure',
    () async {
      final requests = <String>[];
      final release = Completer<void>();
      final container = _container(
        _repo((req) async {
          requests.add(req.url.path);
          await release.future;
          return http.Response('', requests.length == 1 ? 503 : 204);
        }),
      );
      await container.read(animeControllerProvider.future);
      final service = container.read(bangumiSyncServiceProvider);
      Future<bool> sync({
        bool enabled = true,
        AnimeSubject? subject,
        int id = 72,
      }) => service.syncEpisodeWatchedIfEnabled(
        enabled: enabled,
        subject: subject ?? _subject(1),
        episode: _ep(id, 4),
      );
      expect(await sync(enabled: false), false);
      expect(await sync(subject: _subject(1).copyWith(source: 'local')), false);
      expect(await sync(subject: _subject(0)), false);
      expect(await sync(id: -4), false);
      expect(requests, isEmpty);
      final first = sync();
      final overlap = sync();
      release.complete();
      expect(await Future.wait([first, overlap]), [false, false]);
      expect(await sync(), true);
      expect(await sync(), false);
      expect(requests, List.filled(2, '/v0/users/-/collections/-/episodes/72'));
    },
  );

  test(
    'catalogue-generated IDs resolve to official episode IDs; missing numbers never mark another episode',
    () async {
      final calls = <String>[];
      final container = _container(
        _repo((req) async {
          calls.add(req.url.path);
          if (req.method == 'GET') {
            return _json({
              'data': [
                {'id': 72, 'ep': 4},
              ],
            });
          }
          return http.Response('', 204);
        }),
      );
      await container.read(animeControllerProvider.future);
      final service = container.read(bangumiSyncServiceProvider);
      Future<bool> sync(int id, int number) =>
          service.syncEpisodeWatchedIfEnabled(
            enabled: true,
            subject: _subject(1),
            episode: _ep(id, number),
          );
      final localId = stableInt63(
        stableEpisodeKey(subjectKey: 'bangumi:1', normalizedNumber: 4),
      );
      expect(await sync(localId, 4), true);
      expect(await sync(72, 4), false);
      expect(await sync(1005, 5), false);
      expect(calls, [
        '/v0/episodes',
        '/v0/users/-/collections/-/episodes/72',
        '/v0/episodes',
      ]);
    },
  );

  group('watching import ownership', () {
    for (final (label, id, watched, override) in [
      ('fractional subject', 3.2, 3, <String, Object>{}),
      ('fractional progress', 3, 2.5, <String, Object>{}),
      ('hexadecimal subject', '0x03', 3, <String, Object>{}),
      ('hexadecimal progress', 3, '0x03', <String, Object>{}),
      ('inconsistent reference', 3, 3, {'subject_id': 4}),
      ('wrong subject type', 3, 3, {'subject_type': 1}),
      ('not watching', 3, 3, {'type': 2}),
    ]) {
      test('reject $label before applying any rows', () async {
        final container = _container(
          _repo((req) async {
            if (req.url.path == '/v0/me') return _json({'username': 'sample'});
            final first = req.url.queryParameters['offset'] == '0';
            return _json({
              'total': 2,
              'data': [
                if (first)
                  _watching(4, 1)
                else
                  {
                    'subject': {'id': id, 'name_cn': '作品3'},
                    'ep_status': watched,
                    ...override,
                  },
              ],
            });
          }),
        );
        await container.read(animeControllerProvider.future);
        Object? error;
        try {
          await container
              .read(bangumiSyncServiceProvider)
              .importWatchingToLibrary();
        } on FormatException catch (e) {
          error = e;
        }
        final state = container.read(animeControllerProvider).requireValue;
        expect(state.following.map((e) => e.subject.id), [1]);
        expect(
          state.history.singleWhere((e) => e.subject.id == 3).positionSeconds,
          50,
        );
        expect(error, isA<FormatException>());
      });
    }
    test('whole identifiers and progress including zero are valid', () async {
      final repo = _repo(
        (_) async => _json({
          'data': [
            {
              'subject': {'id': 3.0, 'name_cn': '作品3'},
              'subject_id': '3',
              'ep_status': '3',
              'type': 3,
              'subject_type': 2,
            },
            {
              'subject': {'id': '4', 'name_cn': '作品4'},
              'ep_status': 0.0,
            },
          ],
        }),
      );
      final items = await repo.fetchWatchingCollection(username: 'sample');
      expect(items.map((item) => (item.subject.id, item.watchedEpisodes)), [
        (3, 3),
        (4, 0),
      ]);
    });
  });

  group('watched sync ownership', () {
    const enabled = MiscSettings(bangumiAutoSyncProgress: true);
    final local = _ep(1004, 4);
    final part = _ep(1027, 27).withSeasonMetadata(season: 2, local: 2);
    for (final (label, target, row, valid) in [
      ('fractional sort', local, {'id': 72, 'sort': 3.5, 'ep': 3.5}, false),
      ('fractional episode id', local, {'id': 72.2, 'ep': 4}, false),
      (
        'fractional subject id',
        local,
        {'id': 72, 'subject_id': 1.2, 'ep': 4},
        false,
      ),
      (
        'fractional local number',
        part,
        {'id': 72, 'sort': 27, 'ep': 1.5},
        false,
      ),
      ('special', local, {'id': 72, 'sort': 4, 'type': 1}, false),
      ('non-decimal id', local, {'id': '0x48', 'ep': 4}, false),
      ('broken sort', local, {'id': 72, 'sort': '3.5', 'ep': 4}, false),
      (
        'broken subject',
        local,
        {'id': 72, 'subject_id': '0x01', 'ep': 4},
        false,
      ),
      ('foreign subject', local, {'id': 72, 'subject_id': 2, 'ep': 4}, false),
      ('wrong part number', part, {'id': 72, 'sort': 27, 'ep': 1}, false),
      ('local is not absolute', part, {'id': 72, 'sort': 2, 'ep': 2}, false),
      (
        'whole doubles',
        local,
        {'id': 72.0, 'subject_id': 1.0, 'sort': 4.0, 'ep': 4.0},
        true,
      ),
      ('unspecified local zero', local, {'id': 72, 'sort': 4, 'ep': 0}, true),
      ('whole strings', local, {'id': '72', 'ep': '4'}, true),
      ('absolute and local', part, {'id': 72, 'sort': 27, 'ep': 2}, true),
    ]) {
      test('resolve $label', () async {
        final calls = <String>[];
        final container = _container(
          _repo((request) async {
            calls.add('${request.method} ${request.url.path}');
            if (request.method == 'GET') {
              return _json({
                'data': [row],
              });
            }
            return http.Response('', 204);
          }),
        );
        await container.read(animeControllerProvider.future);
        await container
            .read(animeControllerProvider.notifier)
            .updateMisc(enabled);
        final sent = await container
            .read(bangumiSyncServiceProvider)
            .syncEpisodeWatchedIfEnabled(
              enabled: true,
              subject: _subject(1),
              episode: target,
            );
        expect(calls, [
          'GET /v0/episodes',
          if (valid) 'PUT /v0/users/-/collections/-/episodes/72',
        ]);
        expect(sent, valid);
      });
    }

    test('air dates without an ID are readable but never writable', () async {
      final calls = <String>[];
      final repo = _repo((req) async {
        calls.add(req.method);
        if (req.method != 'GET') return http.Response('', 204);
        return _json({
          'data': [
            {'ep': 4, 'airdate': '2026-03-03'},
            {'id': 0, 'sort': 5, 'ep': 0, 'airdate': '2026-03-04'},
            {'id': 72.2, 'sort': 6},
          ],
        });
      });
      final episodes = await repo.episodesForSubject(_subject(1));
      expect(episodes.map((e) => (e.id, e.number, e.airdate)), [
        (0, 4, '2026-03-03'),
        (0, 5, '2026-03-04'),
      ]);
      final container = _container(repo);
      await container.read(animeControllerProvider.future);
      for (final episode in [...episodes, local]) {
        expect(
          await container
              .read(bangumiSyncServiceProvider)
              .syncEpisodeWatchedIfEnabled(
                enabled: true,
                subject: _subject(1),
                episode: episode,
              ),
          isFalse,
        );
      }
      expect(calls, ['GET', 'GET']);
    });

    for (final (label, subject, episode) in [
      ('subject', _subject(1).copyWith(stableKey: 'bangumi:2'), _ep(72, 4)),
      (
        'episode',
        _subject(1),
        AnimeEpisode.fromJson({
          ..._ep(72, 4).toJson(),
          'stableKey': 'bangumi:1:episode:73',
        }),
      ),
      (
        'episode owner',
        _subject(1),
        AnimeEpisode.fromJson({
          ..._ep(72, 4).toJson(),
          'stableKey': 'bangumi:2:episode:72',
        }),
      ),
    ]) {
      test('ignore contradictory official $label keys', () async {
        final calls = <String>[];
        final container = _container(
          _repo((req) async {
            calls.add(req.method);
            return req.method == 'GET'
                ? _json({
                    'data': [
                      {'id': 72, 'ep': 4},
                    ],
                  })
                : http.Response('', 204);
          }),
        );
        await container.read(animeControllerProvider.future);
        final sent = await container
            .read(bangumiSyncServiceProvider)
            .syncEpisodeWatchedIfEnabled(
              enabled: true,
              subject: subject,
              episode: episode,
            );
        expect(calls, isEmpty);
        expect(sent, isFalse);
      });
    }

    test('the real switch overrides a stale enabled argument', () async {
      var requests = 0;
      final container = _container(
        _repo((_) async {
          requests++;
          return _json({'data': []});
        }),
      );
      await container.read(animeControllerProvider.future);
      await container
          .read(animeControllerProvider.notifier)
          .updateMisc(const MiscSettings());
      expect(
        await container
            .read(bangumiSyncServiceProvider)
            .syncEpisodeWatchedIfEnabled(
              enabled: true,
              subject: _subject(1),
              episode: local,
            ),
        isFalse,
      );
      expect(requests, 0);
    });

    test('no personal credential means no automatic lookups', () async {
      var requests = 0;
      final repo = BangumiMetadataRepository(
        publicMetadataToken: 'mock-public',
        accessCredentialProvider: () async => null,
        client: MockClient((_) async {
          requests++;
          return _json({'data': []});
        }),
      );
      final container = _container(repo);
      await container.read(animeControllerProvider.future);
      expect(
        await container
            .read(bangumiSyncServiceProvider)
            .syncEpisodeWatchedIfEnabled(
              enabled: true,
              subject: _subject(1),
              episode: local,
            ),
        isFalse,
      );
      expect(requests, 0);
    });

    for (final (id, number) in [(72, 5), (73, 4)]) {
      test('refuse conflicting alternatives $id/$number', () async {
        final requests = <String>[];
        final container = _container(
          _repo((request) async {
            requests.add(request.method);
            if (request.method != 'GET') return http.Response('', 204);
            return _json({
              'data': [
                {'id': 72, 'ep': 4},
                {'id': id, 'ep': number},
              ],
            });
          }),
        );
        await container.read(animeControllerProvider.future);
        expect(
          await container
              .read(bangumiSyncServiceProvider)
              .syncEpisodeWatchedIfEnabled(
                enabled: true,
                subject: _subject(1),
                episode: local,
              ),
          isFalse,
        );
        expect(requests, ['GET']);
      });
    }

    for (final (label, others, valid) in [
      (
        'exact repeated row',
        [
          {'id': 72, 'ep': 4},
        ],
        true,
      ),
      (
        'subject collision',
        [
          {'id': 72, 'subject_id': 2, 'ep': 5},
        ],
        false,
      ),
      (
        'ambiguous chain',
        [
          {'id': 73, 'ep': 4},
          {'id': 73, 'ep': 5},
        ],
        false,
      ),
    ]) {
      test('across pages $label', () async {
        final calls = <String>[];
        final container = _container(
          _repo((req) async {
            calls.add(req.method);
            if (req.method != 'GET') return http.Response('', 204);
            return _json({
              'total': 1 + others.length,
              'data': req.url.queryParameters['offset'] == '0'
                  ? [
                      {'id': 72, 'ep': 4},
                    ]
                  : others,
            });
          }),
        );
        await container.read(animeControllerProvider.future);
        final sent = await container
            .read(bangumiSyncServiceProvider)
            .syncEpisodeWatchedIfEnabled(
              enabled: true,
              subject: _subject(1),
              episode: local,
            );
        expect(calls, ['GET', 'GET', if (valid) 'PUT']);
        expect(sent, valid);
      });
    }

    for (final change in ['reset token', 're-enable']) {
      test(
        'new intent can finish before old lookup returns after $change',
        () async {
          final waiting = Completer<void>();
          final release = Completer<void>();
          final calls = <String>[];
          final repo = _repo((req) async {
            calls.add(req.method);
            if (req.method != 'GET') return http.Response('', 204);
            if (!waiting.isCompleted) {
              waiting.complete();
              await release.future;
            }
            return _json({
              'data': [
                {'id': 72, 'ep': 4},
              ],
            });
          });
          final container = _container(repo);
          await container.read(animeControllerProvider.future);
          Future<bool> sync() => container
              .read(bangumiSyncServiceProvider)
              .syncEpisodeWatchedIfEnabled(
                enabled: true,
                subject: _subject(1),
                episode: local,
              );
          final old = sync();
          await waiting.future.timeout(const Duration(seconds: 3));
          if (change == 'reset token') {
            repo.resetAccessTokenState();
          } else {
            final owner = container.read(animeControllerProvider.notifier);
            await owner.updateMisc(const MiscSettings());
            await owner.updateMisc(enabled);
          }
          final fresh = await sync().timeout(const Duration(seconds: 3));
          release.complete();
          expect(await old, isFalse);
          expect(fresh, isTrue);
          expect(calls, ['GET', 'GET', 'PUT']);
          expect(await sync(), isFalse);
          repo.resetAccessTokenState();
          expect(await sync(), isTrue);
        },
      );
    }

    for (final change in [
      'disable',
      'switch',
      're-enable',
      'switch back',
      'reset token',
    ]) {
      for (final stage in [
        'lookup',
        'next page',
        'credential',
        'mark',
        'follow',
      ]) {
        test('$change during $stage', () async {
          final waiting = Completer<void>();
          final release = Completer<void>();
          final requests = <String>[];
          Future<void> pause() {
            waiting.complete();
            return release.future;
          }

          final lookup = stage == 'lookup' || stage == 'next page';
          final repo = BangumiMetadataRepository(
            accessCredentialProvider: () async {
              if (stage == 'credential' && !waiting.isCompleted) await pause();
              return _credential;
            },
            client: MockClient((request) async {
              requests.add(request.method);
              if (request.method == 'GET') {
                if (!waiting.isCompleted) await pause();
                final next = request.url.queryParameters['offset'] != '0';
                return _json({
                  'total': stage == 'next page' ? 2 : 1,
                  'data': [
                    {'id': next ? 73 : 72, 'ep': next ? 5 : 4},
                  ],
                });
              }
              if (request.method == 'PUT' &&
                  requests.length == 1 &&
                  (stage == 'mark' || stage == 'follow')) {
                if (stage == 'mark') await pause();
                return http.Response('', 404);
              }
              if (request.method == 'POST' && stage == 'follow') {
                await pause();
              }
              return http.Response('', 204);
            }),
          );
          final container = _container(repo);
          await container.read(animeControllerProvider.future);
          final owner =
              container.read(animeControllerProvider.notifier) as _TestLibrary;
          await owner.updateMisc(enabled);
          final work = container
              .read(bangumiSyncServiceProvider)
              .syncEpisodeWatchedIfEnabled(
                enabled: true,
                subject: _subject(1),
                episode: lookup ? local : _ep(72, 4),
              );
          await waiting.future.timeout(const Duration(seconds: 3));
          final before = requests.toList();
          await container.pump();
          if (change.startsWith('switch')) {
            owner.switchAccount();
            if (change == 'switch back') owner.switchAccount(toGuest: true);
          } else if (change == 'reset token') {
            repo.resetAccessTokenState();
          } else {
            await owner.updateMisc(const MiscSettings());
            if (change == 're-enable') await owner.updateMisc(enabled);
          }
          release.complete();
          final sent = await work;
          expect(
            requests,
            before,
            reason: 'no follow-up after the owner or permission changes',
          );
          expect(sent, isFalse);
          if (change == 're-enable' || change == 'switch back') {
            final fresh = await container
                .read(bangumiSyncServiceProvider)
                .syncEpisodeWatchedIfEnabled(
                  enabled: true,
                  subject: _subject(1),
                  episode: lookup ? local : _ep(72, 4),
                );
            expect(fresh, isTrue);
            expect(requests.last, 'PUT');
          }
        });
      }
    }
  });

  test(
    'an unpublished account cannot import from the visible account',
    () async {
      var requests = 0;
      final container = _container(
        _repo((req) async {
          requests++;
          return req.url.path == '/v0/me'
              ? _json({'username': 'sample'})
              : _json({
                  'data': [_watching(4, 1)],
                });
        }),
      );
      await container.read(animeControllerProvider.future);
      final controller =
          container.read(animeControllerProvider.notifier) as _TestLibrary;
      controller.isAccountViewCurrent = false;
      await expectLater(
        container.read(bangumiSyncServiceProvider).importWatchingToLibrary(),
        throwsA(isA<AccountException>()),
      );
      expect(requests, 0);
      expect(
        container.read(animeControllerProvider).requireValue.following,
        hasLength(1),
      );
    },
  );

  test('unpublished accounts cannot send automatic watched progress', () async {
    var requests = 0;
    final container = _container(
      _repo((req) async {
        requests++;
        return http.Response('', 204);
      }),
    );
    await container.read(animeControllerProvider.future);
    final controller =
        container.read(animeControllerProvider.notifier) as _TestLibrary;
    controller.isAccountViewCurrent = false;
    final sent = await container
        .read(bangumiSyncServiceProvider)
        .syncEpisodeWatchedIfEnabled(
          enabled: true,
          subject: _subject(1),
          episode: _ep(72, 1),
        );
    expect(sent, isFalse);
    expect(requests, 0);
  });

  test(
    'import is idempotent, completes a partial episode, and never rewinds local history',
    () async {
      final repo = _repo(
        (req) async => req.url.path == '/v0/me'
            ? _json({'username': 'sample'})
            : _json({
                'data': [
                  _watching(1, 4),
                  _watching(2, 8),
                  _watching(3, 3),
                  _watching(4, 0),
                ],
              }),
      );
      final container = _container(repo);
      await container.read(animeControllerProvider.future);
      final service = container.read(bangumiSyncServiceProvider);
      final imported = await service.importWatchingToLibrary();
      expect(
        (
          imported.totalFetched,
          imported.newlyFollowed,
          imported.progressUpdated,
        ),
        (4, 3, 2),
      );
      final state = container.read(animeControllerProvider).requireValue;
      expect(state.following.map((e) => e.subject.id).toSet(), {1, 2, 3, 4});
      final history = {
        for (final entry in state.history) entry.subject.id: entry,
      };
      expect(history.containsKey(1), false);
      final progress = state.following.singleWhere((e) => e.subject.id == 1);
      expect((progress.episode!.number, progress.episode!.id), (4, -4));
      expect(history[3]!.updatedAt, DateTime(2026));
      expect(
        (history[2]!.episode!.number, history[2]!.positionSeconds),
        (9, 43),
      );
      expect((history[3]!.episode!.id, history[3]!.positionSeconds), (93, 0));
      expect(history.containsKey(4), false);
      final again = await service.importWatchingToLibrary();
      expect((again.newlyFollowed, again.progressUpdated), (0, 0));
    },
  );

  testWidgets(
    'personal token binding, import summary, switch and clear are usable offline',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      final calls = <String>[];
      final client = MockClient((req) async {
        expect(req.headers['authorization'], 'Bearer ${_credential.token}');
        calls.add(req.url.path);
        return req.url.path == '/v0/me'
            ? _json({'username': 'sample', 'id': 123})
            : _json({
                'data': [_watching(4, 3)],
              });
      });
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(720, 1000);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            animeControllerProvider.overrideWith(_TestLibrary.new),
            bangumiMetadataHttpClientProvider.overrideWithValue(client),
            bangumiBuiltInAccessTokenProvider.overrideWithValue(
              'mock-build-time-token',
            ),
          ],
          child: const MaterialApp(home: BangumiSyncPage()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('未绑定'), findsOneWidget);
      final input = find.byType(TextField);
      expect(tester.widget<TextField>(input).obscureText, true);
      await tester.enterText(input, _credential.token);
      await tester.tap(find.text('验证并保存'));
      await tester.pumpAndSettle();
      expect(find.text('已绑定：sample'), findsOneWidget);
      expect(tester.widget<TextField>(input).controller!.text, isEmpty);
      await tester.tap(
        find.byKey(const ValueKey('bangumiImportWatchingButton')),
      );
      await tester.pumpAndSettle();
      expect(find.text('共读取 1 部在看，新增追番 1 部，更新进度 1 部'), findsOneWidget);
      final toggle = find.byKey(const ValueKey('bangumiAutoSyncSwitch'));
      expect(tester.widget<SwitchListTile>(toggle).value, false);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(toggle).value, true);
      await tester.tap(find.text('清除令牌'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('清除'));
      await tester.pumpAndSettle();
      expect(find.text('未绑定'), findsOneWidget);
      expect(calls, ['/v0/me', '/v0/me', '/v0/users/sample/collections']);
      expect(tester.takeException(), isNull);
    },
  );
}

class _TestLibrary extends AnimeController {
  _TestLibrary({this.autoSync = false});
  final bool autoSync;
  @override
  int accountContextVersion = 0;

  @override
  bool isAccountContextCurrent(int version) => version == accountContextVersion;

  void switchAccount({bool toGuest = false}) {
    ref.read(bangumiMetadataRepositoryProvider).resetAccessTokenState();
    accountContextVersion++;
    state = AsyncData(
      state.requireValue.copyWith(
        accountSession: LocalAccountSession(
          current: toGuest
              ? null
              : LocalAccount(
                  id: 'next',
                  email: '',
                  nickname: 'next',
                  createdAt: DateTime(2026),
                  lastLoginAt: DateTime(2026),
                ),
        ),
      ),
    );
  }

  @override
  bool isAccountViewCurrent = true;
  @override
  Future<AnimeState> build() async {
    final store = _TestStore();
    await store.putAll({
      'following': [_entry(1).toJson()],
      'history': [
        _entry(2, ep: _ep(92, 9, subject: 2), pos: 43).toJson(),
        _entry(3, ep: _ep(93, 3, subject: 3), pos: 50).toJson(),
      ],
    });
    _library = LibraryController(
      storage: store,
      publishSnapshot: (snapshot) => state = AsyncData(
        state.requireValue.copyWith(
          following: snapshot.following,
          history: snapshot.history,
        ),
      ),
    );
    ref.onDispose(_library.dispose);
    final initial = await _library.loadForAccount(
      accountId: null,
      contextVersion: 0,
    );
    return AnimeState(
      homeFeed: AnimeHomeFeed.fromJson({'hero': _subject(1).toJson()}),
      misc: MiscSettings(bangumiAutoSyncProgress: autoSync),
      following: initial.following,
      history: initial.history,
    );
  }

  late final LibraryController _library;

  @override
  Future<(int, int)> importWatching(
    Iterable<(AnimeSubject, int)> rows,
    int version,
  ) => _library.importWatching(rows, version);

  @override
  Future<void> updateMisc(MiscSettings settings) async =>
      state = AsyncData(state.requireValue.copyWith(misc: settings));
}

class _TestStore implements BatchStore {
  final _rows = <String, Object?>{};
  @override
  Object? get(String key) => _rows[key];
  @override
  Future<void> putAll(Map<String, Object?> values) async =>
      _rows.addAll(values);
}

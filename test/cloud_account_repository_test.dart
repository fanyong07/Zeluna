import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/accounts/cloud_account_repository.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/sync/cloud_sync_transport.dart';
import 'package:anime/src/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final canRead in [true, false]) {
    test('late logout keeps a replacement login, readable=$canRead', () async {
      final store = _MemoryTokenStore()..value = 'first';
      final client = MockClient((request) async {
        expect(request.url.path, endsWith('/logout'));
        expect(request.headers['authorization'], 'Bearer first');
        store.value = 'replacement';
        store.readable = canRead;
        return http.Response('', 204);
      });
      final repo = CloudAccountRepository(
        client: client,
        baseUrl: 'https://api.example',
        tokenStore: store,
      );
      addTearDown(client.close);
      addTearDown(repo.close);
      if (canRead) {
        await repo.logout();
      } else {
        await expectLater(repo.logout(), throwsA(isA<AccountException>()));
      }
      expect(store.value, 'replacement');
    });
  }

  test(
    'a stale local account cannot sign out a different verified owner',
    () async {
      final store = _MemoryTokenStore()..value = 'fixture-b';
      final calls = <String>[];
      final client = MockClient((request) async {
        calls.add(request.url.pathSegments.last);
        return http.Response(
          jsonEncode({
            'user': {'id': 'b', 'email': 'b@example.invalid', 'nickname': 'B'},
          }),
          200,
        );
      });
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        tokenStore: store,
        client: client,
        baseUrl: 'https://example.invalid',
      );
      addTearDown(repo.close);
      repo.selectLocalAccount('a');
      await expectLater(repo.logout(), throwsA(isA<AccountException>()));
      expect(calls, ['me']);
      expect(store.value, 'fixture-b');
      expect(await repo.officialDanmakuToken('a'), isNull);
    },
  );

  test(
    'a recovered but unidentified login cannot be reported as signed out',
    () async {
      final store = _MemoryTokenStore()
        ..value = 'fixture'
        ..missFirstRead = true;
      final client = MockClient((_) async => http.Response('{}', 204));
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        tokenStore: store,
        client: client,
        baseUrl: 'https://example.invalid',
      );
      addTearDown(repo.close);
      await expectLater(repo.logout(), throwsA(isA<AccountException>()));
      expect(store.value, isNotNull);
      await repo.logout();
      expect(store.value, isNull);
    },
  );

  test(
    'a late retry rejection cannot retire the next successful rotation',
    () async {
      final tokens = _MemoryCredentialStore(
        const CloudAccountCredentials(
          accessToken: 'old',
          refreshToken: 'initial',
        ),
      );
      const user = {
        'id': 'a',
        'email': 'a@example.invalid',
        'nickname': 'user',
      };
      final retry = Completer<void>();
      final release = Completer<void>();
      var rotations = 0;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/me')) {
          return http.Response(jsonEncode({'user': user}), 200);
        }
        if (request.url.path.endsWith('/refresh')) {
          rotations++;
          return http.Response(
            jsonEncode({
              'user': user,
              'access_token': 'access-$rotations',
              'refresh_token': 'renewal-$rotations',
              'session': {'session_id': 'session-$rotations'},
            }),
            200,
          );
        }
        expect(request.url.path, endsWith('/pull'));
        final access = request.headers['authorization'];
        if (access == 'Bearer access-2') {
          return http.Response(
            '{"records":[],"next_revision":2,"has_more":false}',
            200,
          );
        }
        if (access == 'Bearer access-1' &&
            request.url.queryParameters['after_revision'] == '0') {
          retry.complete();
          await release.future;
        }
        return http.Response('{}', 401);
      });
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        client: client,
        tokenStore: tokens,
        baseUrl: 'https://example.invalid',
      );
      addTearDown(repo.close);
      expect((await repo.restoreSession(null))?.id, 'a');
      repo.selectLocalAccount('a');
      final first = expectLater(
        repo.pull(afterRevision: 0),
        throwsA(isA<CloudSyncException>()),
      );
      await retry.future.timeout(const Duration(seconds: 3));
      try {
        expect((await repo.pull(afterRevision: 1)).nextRevision, 2);
      } finally {
        release.complete();
      }
      await first;
      expect(rotations, 2);
      expect(tokens.credentials?.accessToken, 'access-2');
      expect(await repo.officialDanmakuToken('a'), 'access-2');
    },
  );

  for (final nextOwner in ['a', 'b']) {
    test('refresh checks owner $nextOwner before replaying a write', () async {
      final tokens = _MemoryCredentialStore(
        CloudAccountCredentials(
          accessToken: 'original',
          refreshToken: 'refresh-$nextOwner',
        ),
      );
      final writes = <String>[];
      final client = MockClient((request) async {
        final auth = request.headers['authorization'];
        final owner = auth == 'Bearer rotated' ? nextOwner : 'a';
        if (request.url.path.endsWith('/me')) {
          return http.Response(
            jsonEncode({
              'user': {
                'id': owner,
                'email': '$owner@example.invalid',
                'nickname': owner,
              },
            }),
            200,
          );
        }
        if (request.url.path.endsWith('/refresh')) {
          return http.Response(
            jsonEncode({'access_token': 'rotated', 'refresh_token': 'next'}),
            200,
          );
        }
        expect(request.url.path, endsWith('/push'));
        writes.add(owner);
        return http.Response('{}', auth == 'Bearer original' ? 401 : 503);
      });
      final repo = CloudAccountRepository(
        client: client,
        baseUrl: 'https://api.example',
        tokenStore: tokens,
      );
      addTearDown(client.close);
      addTearDown(repo.close);
      expect((await repo.restoreSession(null))?.id, 'a');
      repo.selectLocalAccount('a');
      await expectLater(
        repo.push([
          CloudSyncMutation.appearance(
            mutationId: 'sync:v1:rotation:000000000002',
            settings: const AppearanceSettings(reduceMotion: true),
          ),
        ]),
        throwsA(isA<CloudSyncException>()),
      );
      expect(writes, nextOwner == 'a' ? ['a', 'a'] : ['a']);
      expect(
        tokens.credentials?.accessToken,
        nextOwner == 'a' ? 'rotated' : 'original',
      );
    });
  }

  test('a delayed logout cannot retire a new login', () async {
    final tokens = _MemoryTokenStore()..value = 'old';
    final started = Completer<void>();
    final release = Completer<void>();
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/logout')) {
        started.complete();
        await release.future;
        return http.Response('', 204);
      }
      return http.Response(
        jsonEncode({
          'access_token': 'new',
          'user': {'id': '42', 'email': 'new@example.com', 'nickname': 'New'},
        }),
        200,
      );
    });
    final repo = CloudAccountRepository(
      client: client,
      baseUrl: 'https://api.example',
      tokenStore: tokens,
    );
    addTearDown(client.close);
    addTearDown(repo.close);
    final logout = repo.logout();
    await started.future;
    await repo.login(email: 'new@example.com', password: 'password-123');
    release.complete();
    await logout;
    expect(tokens.value, 'new');
  });

  for (final phase in ['late401', 'refresh200', 'refresh401', 'late200']) {
    test(
      'retired sync request cannot use or mutate a new login ($phase)',
      () async {
        final credentials = _MemoryCredentialStore(
          const CloudAccountCredentials(
            accessToken: 'old-access',
            refreshToken: 'old-refresh',
            sessionId: 'old',
          ),
        );
        final started = Completer<void>();
        final release = Completer<void>();
        final attempts = <String?>[];
        final client = MockClient((request) async {
          if (request.url.path.endsWith('/login')) {
            return http.Response(
              jsonEncode({
                'access_token': 'new-access',
                'refresh_token': 'new-refresh',
                'session': {'session_id': 'new'},
                'user': {
                  'id': '42',
                  'email': 'new@example.com',
                  'nickname': 'New',
                },
              }),
              200,
            );
          }
          if (request.url.path.endsWith('/refresh')) {
            started.complete();
            await release.future;
            return phase == 'refresh200'
                ? http.Response(
                    jsonEncode({
                      'access_token': 'old-replacement',
                      'refresh_token': 'old-replacement-refresh',
                      'session': {'session_id': 'old'},
                    }),
                    200,
                  )
                : http.Response('{}', 401);
          }
          attempts.add(request.headers['Authorization']);
          if (phase.startsWith('late') && attempts.length == 1) {
            started.complete();
            await release.future;
          }
          if (phase == 'late200') {
            return http.Response(
              jsonEncode({'records': [], 'next_revision': 0}),
              200,
            );
          }
          return http.Response('{}', 401);
        });
        final repository = CloudAccountRepository(
          client: client,
          baseUrl: 'https://api.example',
          tokenStore: credentials,
        );
        addTearDown(client.close);
        addTearDown(repository.close);
        final old = repository.pull(afterRevision: 0);
        await started.future;
        await repository.login(
          email: 'new@example.com',
          password: 'password-123',
        );
        release.complete();
        await expectLater(old, throwsA(isA<CloudSyncException>()));
        expect(attempts, ['Bearer old-access']);
        expect(credentials.credentials?.sessionId, 'new');
        expect(credentials.credentials?.accessToken, 'new-access');
      },
    );
  }

  test(
    'a rejected alternative login leaves the active session intact',
    () async {
      final tokens = _MemoryTokenStore()..value = 'current';
      final client = MockClient((_) async => http.Response('{}', 401));
      final repo = CloudAccountRepository(
        client: client,
        baseUrl: 'https://api.example',
        tokenStore: tokens,
      );
      addTearDown(client.close);
      addTearDown(repo.close);
      await expectLater(
        repo.login(email: 'other@example.com', password: 'password-123'),
        throwsA(isA<AccountException>()),
      );
      expect(tokens.value, 'current');
    },
  );

  test('a nested base path preserves auth, sync and danmaku routes', () async {
    final store = _MemoryTokenStore()..value = 'fixture';
    final calls = <String>[];
    final codes = <Object?>[];
    final client = MockClient((request) async {
      calls.add('${request.method} ${request.url.path}');
      if (request.url.path.endsWith('/code')) {
        codes.add(jsonDecode(request.body));
        return http.Response('', 204);
      }
      if (request.url.path.endsWith('/pull')) {
        expect(request.url.queryParameters, {
          'after_revision': '8',
          'limit': '27',
        });
        return http.Response('[]', 200);
      }
      if (request.url.path.endsWith('/profile')) {
        return http.Response(
          jsonEncode({
            'user': {
              'id': '10',
              'email': ' EXAMPLE@EXAMPLE.COM ',
              'nickname': ' label ',
              'created_at': 0,
              'updated_at': 2.0008,
            },
          }),
          200,
        );
      }
      return http.Response('[]', 200);
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example/site%20one//v2/',
      client: client,
      tokenStore: store,
    );
    addTearDown(repository.close);
    await repository.requestRegistrationCode(' TEST@EXAMPLE.COM ');
    await repository.requestPasswordResetCode(' TEST@EXAMPLE.COM ');
    final user = await repository.updateNickname(' label ');
    expect(user.email, 'example@example.com');
    expect(user.nickname, 'label');
    expect(user.createdAt, DateTime.fromMillisecondsSinceEpoch(0, isUtc: true));
    expect(
      user.lastLoginAt,
      DateTime.fromMillisecondsSinceEpoch(2001, isUtc: true),
    );
    await repository.deleteDanmaku('zeluna-22');
    await expectLater(
      repository.pull(afterRevision: 8, limit: 27),
      throwsA(isA<CloudSyncProtocolException>()),
    );
    expect(calls, [
      'POST /site%20one/v2/api/v1/auth/code',
      'POST /site%20one/v2/api/v1/auth/code',
      'PATCH /site%20one/v2/api/v1/auth/profile',
      'DELETE /site%20one/v2/api/v3/danmaku/22',
      'GET /site%20one/v2/api/v1/sync/pull',
    ]);
    expect(codes, [
      {'email': 'test@example.com', 'purpose': 'register'},
      {'email': 'test@example.com', 'purpose': 'reset_password'},
    ]);
  });

  test(
    'ordinary empty replies and strict sync replies keep their own schema',
    () async {
      final store = _MemoryTokenStore()..value = 'fixture';
      var input = <int>[];
      final client = MockClient(
        (request) async => http.Response.bytes(input, 200),
      );
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: store,
      );
      addTearDown(repository.close);
      for (final text in ['', 'null', '[]', '7', '"not a map"']) {
        input = utf8.encode(text);
        await repository.requestRegistrationCode('user@example.com');
        await expectLater(
          repository.pull(afterRevision: 0),
          throwsA(isA<CloudSyncProtocolException>()),
        );
      }
      for (final bytes in [
        utf8.encode('{'),
        [255],
      ]) {
        input = bytes;
        await expectLater(
          repository.requestRegistrationCode('user@example.com'),
          throwsA(isA<AccountException>()),
        );
        await expectLater(
          repository.pull(afterRevision: 0),
          throwsA(isA<CloudSyncProtocolException>()),
        );
      }
    },
  );

  test(
    'a legacy fallback cannot transfer an old queue after an account switch',
    () async {
      final tokens = _MemoryTokenStore()..value = 'one';
      var calls = 0;
      final client = MockClient((request) async {
        calls++;
        tokens.value = 'two';
        return http.Response('', 404);
      });
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );
      final entry = LibraryEntry(
        subject: AnimeSubject.fromJson({'id': 2, 'title': 'Work'}),
        episode: AnimeEpisode.fromJson({
          'id': 3,
          'subjectId': 2,
          'number': 30,
          'seasonNumber': 2,
        }),
        updatedAt: DateTime.utc(2026),
        positionSeconds: 24,
        durationSeconds: 72,
      );
      await expectLater(
        repo.push([
          CloudSyncMutation.playbackPosition(
            mutationId: 'switch-device-episode-1',
            entry: entry,
          ),
        ]),
        throwsA(isA<CloudSyncUnavailableException>()),
      );
      expect(calls, 1);
      expect(tokens.value, 'two');
    },
  );

  for (final supports in [false, true]) {
    test(
      'negotiated episode context preserves v1 shape and operation identity (supported=$supports)',
      () async {
        const id = 'sync:v1:test-client:000000000057';
        final entry = LibraryEntry(
          subject: AnimeSubject.fromJson({'title': 'Series', 'id': 30}),
          episode: AnimeEpisode.fromJson({
            'id': 87,
            'subjectId': 30,
            'number': 39,
            'seasonNumber': 2,
            'seasonEpisodeNumber': 1,
          }),
          updatedAt: DateTime.utc(2026, 2),
          positionSeconds: 72,
          durationSeconds: 600,
          watchStage: EpisodeWatchStage.watching,
          previousEpisodes: {
            'other': EpisodeCheckpoint(60, 600, null, DateTime.utc(2026, 1)),
          },
        );
        final mutation = CloudSyncMutation.fromJson(
          CloudSyncMutation.playbackPosition(
            mutationId: id,
            entry: entry,
          ).toJson(),
        );
        final calls = <String>[];
        final client = MockClient((request) async {
          final name = request.url.pathSegments.last;
          calls.add(name);
          final body = jsonDecode(request.body);
          final row = body['mutations'].single;
          expect(row['mutationId'], id);
          expect(row['schemaVersion'], 1);
          expect(row.containsKey('episodeContext'), isFalse);
          expect(
            row['payload']['episode'].containsKey('seasonNumber'),
            isFalse,
          );
          expect(request.body, isNot(contains('previousEpisodes')));
          if (name == 'push-context') {
            expect(body['episodeContexts'][id], {
              'seasonNumber': 2,
              'seasonEpisodeNumber': 1,
              'watchStage': 'watching',
            });
            if (!supports) return http.Response('', 404);
          } else {
            expect(body.keys, ['mutations']);
          }
          return http.Response(
            jsonEncode({'acknowledged': [], 'next_revision': 0}),
            200,
          );
        });
        addTearDown(client.close);
        final repo = CloudAccountRepository(
          baseUrl: 'https://api.example',
          client: client,
          tokenStore: _MemoryTokenStore()..value = 'test',
        );
        await repo.push([mutation]);
        expect(calls, supports ? ['push-context'] : ['push-context', 'push']);
      },
    );
  }

  test(
    'cloud sync advertises byte-limited pages and treats 413 as a split signal',
    () async {
      final client = MockClient((request) async {
        expect(request.headers['X-Zeluna-Sync'], 'bounded-v1');
        if (request.method == 'POST') return http.Response('', 413);
        return http.Response(
          jsonEncode({'records': [], 'next_revision': 7, 'has_more': false}),
          200,
        );
      });
      final repo = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: _MemoryTokenStore()..value = 'test',
      );
      addTearDown(client.close);
      expect((await repo.pull(afterRevision: 7)).nextRevision, 7);
      final op = CloudSyncMutation.appearance(
        mutationId: 'sync:v1:local-test:00000001',
        settings: const AppearanceSettings(),
      );
      await expectLater(repo.push([op]), throwsA(isA<CloudSyncPageTooLarge>()));
    },
  );

  test(
    'sync retries oversized pull pages at the same cursor and original byte limit',
    () async {
      final tokens = _MemoryTokenStore()..value = 'session-token';
      final limits = <int>[];
      final client = MockClient.streaming((request, bodyStream) async {
        expect(request.url.path, '/api/v1/sync/pull');
        expect(request.url.queryParameters['after_revision'], '7');
        final size = int.parse(request.url.queryParameters['limit']!);
        limits.add(size);
        if (size == 200) {
          return http.StreamedResponse(
            const Stream.empty(),
            200,
            contentLength: accountBackendDefaultMaxResponseBytes + 1,
          );
        }
        if (size == 100) {
          return http.StreamedResponse(
            Stream.value(
              List.filled(accountBackendDefaultMaxResponseBytes + 1, 0),
            ),
            200,
          );
        }
        return http.StreamedResponse(
          Stream.value(
            utf8.encode(
              jsonEncode({
                'records': [],
                'next_revision': 7,
                'has_more': false,
              }),
            ),
          ),
          200,
        );
      });
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );
      final controller = SyncController(
        isContextCurrent: (_) => true,
        cloudTransport: repo,
        storage: _SyncTestStorage(),
        readLocalSnapshot: () => const SyncLocalSnapshot(),
        applyRecord: (_) async => fail('no record should be applied'),
      );
      addTearDown(controller.dispose);
      controller.loadForAccount(accountId: 'a', contextVersion: 1);
      await controller.settle();
      expect(limits, [200, 100, 50]);
      expect(controller.status.phase, SyncPhase.synced);
    },
  );

  test(
    'registration uses cloud API and stores only the returned token',
    () async {
      final tokens = _MemoryTokenStore();
      late Map<String, dynamic> sent;
      final client = MockClient((request) async {
        expect(
          request.url.toString(),
          'https://api.example/api/v1/auth/register',
        );
        expect(request.method, 'POST');
        sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'access_token': 'server-token',
            'user': {
              'id': '42',
              'email': 'user@example.com',
              'nickname': '星野',
              'created_at': 1767225600,
              'updated_at': 1767225601,
            },
          }),
          201,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      final account = await repository.register(
        email: 'USER@example.com ',
        nickname: '星野',
        password: 'password-123',
        verificationCode: '123456',
      );

      expect(sent['email'], 'user@example.com');
      expect(sent['code'], '123456');
      expect(account.id, '42');
      expect(account.cloudAuthenticated, isTrue);
      expect(tokens.value, 'server-token');
    },
  );

  test('expired cloud session clears the secure token', () async {
    final tokens = _MemoryTokenStore()..value = 'expired-token';
    final client = MockClient((request) async {
      expect(request.headers['Authorization'], 'Bearer expired-token');
      return http.Response.bytes(
        utf8.encode(jsonEncode({'detail': '登录状态已失效，请重新登录'})),
        401,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    final restored = await repository.restoreSession(null);

    expect(restored, isNull);
    expect(tokens.value, isNull);
  });

  test('password verification uses separate URL path segments', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient((request) async {
      expect(
        request.url.toString(),
        'https://api.example/api/v1/auth/password/verify',
      );
      expect(request.method, 'POST');
      expect(request.headers['Authorization'], 'Bearer session-token');
      return http.Response('', 204);
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    await repository.verifyPassword('password-123');
  });

  test('logged-in account can publish and delete official danmaku', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final requests = <http.Request>[];
    final client = MockClient((request) async {
      requests.add(request);
      expect(request.headers['Authorization'], 'Bearer session-token');
      if (request.method == 'POST') {
        expect(request.url.toString(), 'https://api.example/api/v3/danmaku');
        expect(jsonDecode(request.body), {
          'subject_key': 'bangumi:400602',
          'episode_key': 'episode:v2:first',
          'time_seconds': 12.5,
          'mode': 'scroll',
          'color': 0xFFFFFF,
          'text': '新弹幕',
        });
        return http.Response(
          jsonEncode({
            'id': '42',
            'subject_key': 'bangumi:400602',
            'episode_key': 'episode:v2:first',
            'time_seconds': 12.5,
            'mode': 'scroll',
            'color': 0xFFFFFF,
            'text': '新弹幕',
            'created_at': 1,
            'author': {'display_name': '星野', 'is_mine': true},
          }),
          201,
          headers: {'content-type': 'application/json'},
        );
      }
      expect(request.method, 'DELETE');
      expect(request.url.toString(), 'https://api.example/api/v3/danmaku/42');
      return http.Response('', 204);
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    final comment = await repository.createDanmaku(
      subjectKey: 'bangumi:400602',
      episodeKey: 'episode:v2:first',
      time: const Duration(milliseconds: 12500),
      mode: DanmakuMode.scroll,
      color: 0xFFFFFF,
      text: '新弹幕',
    );
    expect(comment.id, 'zeluna-42');
    expect(comment.authorName, '星野');
    expect(comment.isMine, isTrue);

    await repository.deleteDanmaku(comment.id);
    expect(requests, hasLength(2));
  });

  test(
    'password reset uses email code and clears no unrelated token',
    () async {
      final tokens = _MemoryTokenStore()..value = 'other-session-token';
      final requests = <http.Request>[];
      final client = MockClient((request) async {
        requests.add(request);
        return http.Response(
          '{}',
          request.url.path.endsWith('/code') ? 202 : 200,
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      await repository.requestPasswordResetCode('USER@example.com ');
      await repository.resetPassword(
        email: 'USER@example.com ',
        verificationCode: '123456',
        newPassword: 'new-password-123',
      );

      expect(requests, hasLength(2));
      expect(requests.first.url.path, '/api/v1/auth/code');
      expect(jsonDecode(requests.first.body), {
        'email': 'user@example.com',
        'purpose': 'reset_password',
      });
      expect(requests.last.url.path, '/api/v1/auth/password/reset');
      expect(jsonDecode(requests.last.body), {
        'email': 'user@example.com',
        'code': '123456',
        'new_password': 'new-password-123',
      });
      expect(tokens.value, 'other-session-token');
    },
  );

  test('temporary restore failure keeps the cached cloud account', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient((request) async {
      return http.Response(
        jsonEncode({'detail': '服务正在维护'}),
        503,
        headers: {'content-type': 'application/json'},
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );
    final cached = LocalAccount(
      id: 'cloud-1',
      email: 'user@example.com',
      nickname: '星野',
      createdAt: DateTime.utc(2026),
      lastLoginAt: DateTime.utc(2026),
      cloudAuthenticated: true,
    );

    expect(await repository.restoreSession(cached), same(cached));
    expect(tokens.value, 'session-token');
  });

  test('account requests never follow redirects with credentials', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient((request) async {
      expect(request.followRedirects, isFalse);
      expect(request.headers['Authorization'], 'Bearer session-token');
      return http.Response(
        '',
        302,
        headers: {'location': 'http://attacker.example/collect'},
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    expect(await repository.restoreSession(null), isNull);
    expect(tokens.value, 'session-token');
  });

  test('session restore keeps the ordinary account response limit', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient.streaming((request, bodyStream) async {
      expect(request.url.path, '/api/v1/auth/me');
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        200,
        contentLength: accountBackendDefaultMaxResponseBytes + 1,
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );
    final cached = LocalAccount(
      id: 'cloud-1',
      email: 'user@example.com',
      nickname: '星野',
      createdAt: DateTime.utc(2026),
      lastLoginAt: DateTime.utc(2026),
      cloudAuthenticated: true,
    );

    expect(await repository.restoreSession(cached), same(cached));
    expect(tokens.value, 'session-token');
  });

  test('cloud account cache never stores password material', () async {
    final root = await Directory.systemTemp.createTemp('cloud-account-cache-');
    Hive.init(root.path);
    final box = await Hive.openBox<dynamic>('cloud-account-cache');
    addTearDown(() async {
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });
    final now = DateTime.utc(2026);
    final account = LocalAccount(
      id: 'cloud-1',
      email: 'user@example.com',
      nickname: '星野',
      createdAt: now,
      lastLoginAt: now,
      cloudAuthenticated: true,
    );
    final repository = LocalAccountRepository(box);

    await repository.rememberCloudAccount(account);

    final raw = Map<String, dynamic>.from(box.get('account.cloud-1') as Map);
    expect(raw['authSource'], 'cloud');
    expect(raw, isNot(contains('passwordHash')));
    expect(raw, isNot(contains('passwordSalt')));
  });

  test(
    'account export is authenticated, bounded, and preserves token',
    () async {
      final tokens = _MemoryTokenStore()..value = 'session-token';
      final client = MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/api/v1/auth/privacy/export');
        expect(request.headers['Authorization'], 'Bearer session-token');
        return http.Response(
          jsonEncode({
            'schema_version': 1,
            'account': {'id': '42', 'email': 'user@example.com'},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      final exported = await repository.exportAccountData();

      expect(jsonDecode(utf8.decode(exported))['schema_version'], 1);
      expect(tokens.value, 'session-token');
    },
  );

  test('account export rejects an oversized declared response', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient.streaming((request, bodyStream) async {
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        200,
        contentLength: accountBackendExportMaxResponseBytes + 1,
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    await expectLater(
      repository.exportAccountData(),
      throwsA(isA<AccountException>()),
    );
  });

  test(
    'pending deletion login exposes only the cancellable deadline',
    () async {
      final tokens = _MemoryTokenStore();
      final dueAt = DateTime.utc(2026, 8, 9, 12);
      final client = MockClient((request) async {
        expect(request.url.path, '/api/v1/auth/login');
        return http.Response(
          jsonEncode({
            'detail': {
              'code': 'account_deletion_pending',
              'message': '账号处于删除冷静期，可在截止前撤销',
              'deletion_due_at': dueAt.millisecondsSinceEpoch / 1000,
            },
          }),
          423,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      await expectLater(
        repository.login(email: 'user@example.com', password: 'password-123'),
        throwsA(
          isA<AccountDeletionPendingException>()
              .having((error) => error.canCancel, 'canCancel', isTrue)
              .having((error) => error.dueAt, 'dueAt', dueAt),
        ),
      );
      expect(tokens.value, isNull);
    },
  );

  test('finalizing deletion login is not offered as cancellable', () async {
    final dueAt = DateTime.utc(2026, 8, 2, 12);
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode({
          'detail': {
            'code': 'account_deletion_finalizing',
            'message': '删除冷静期已经结束，正在完成账号删除',
            'deletion_due_at': dueAt.millisecondsSinceEpoch / 1000,
          },
        }),
        410,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: _MemoryTokenStore(),
    );

    await expectLater(
      repository.login(email: 'user@example.com', password: 'password-123'),
      throwsA(
        isA<AccountDeletionPendingException>()
            .having((error) => error.canCancel, 'canCancel', isFalse)
            .having((error) => error.dueAt, 'dueAt', dueAt),
      ),
    );
  });
  test(
    'deletion request is authenticated, timed, and clears the token',
    () async {
      final tokens = _MemoryTokenStore()..value = 'session-token';
      final requestedAt = DateTime.utc(2026, 8, 2, 12);
      final dueAt = requestedAt.add(const Duration(days: 7));
      final client = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/v1/auth/privacy/deletion');
        expect(request.headers['Authorization'], 'Bearer session-token');
        expect(jsonDecode(request.body)['password'], 'password-123');
        return http.Response(
          jsonEncode({
            'status': 'pending',
            'deletion_requested_at': requestedAt.millisecondsSinceEpoch / 1000,
            'deletion_due_at': dueAt.millisecondsSinceEpoch / 1000,
          }),
          202,
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      final schedule = await repository.requestAccountDeletion('password-123');

      expect(schedule.requestedAt, requestedAt);
      expect(schedule.dueAt, dueAt);
      expect(tokens.value, isNull);
    },
  );

  test(
    'deletion cancellation uses credentials without a bearer token',
    () async {
      final tokens = _MemoryTokenStore();
      final client = MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/v1/auth/privacy/deletion/cancel');
        expect(request.headers['Authorization'], isNull);
        expect(jsonDecode(request.body), {
          'email': 'user@example.com',
          'password': 'password-123',
        });
        return http.Response('', 204);
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      await repository.cancelAccountDeletion(
        email: 'USER@example.com',
        password: 'password-123',
      );
    },
  );

  test('session restore signs out a frozen account', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final client = MockClient(
      (request) async => http.Response(
        jsonEncode({
          'detail': {
            'code': 'account_deletion_pending',
            'message': '账号处于删除冷静期，可在截止前撤销',
            'deletion_due_at':
                DateTime.utc(2026, 8, 9).millisecondsSinceEpoch / 1000,
          },
        }),
        423,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    );
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );
    final cached = LocalAccount(
      id: 'cloud-1',
      email: 'user@example.com',
      nickname: '星野',
      createdAt: DateTime.utc(2026),
      lastLoginAt: DateTime.utc(2026),
      cloudAuthenticated: true,
    );

    expect(await repository.restoreSession(cached), isNull);
    expect(tokens.value, isNull);
  });

  test(
    'playback push uses strict v1 fields without local skip rules',
    () async {
      final tokens = _MemoryTokenStore()..value = 'session-token';
      final mutation = CloudSyncMutation.playbackSettings(
        mutationId: 'sync:v1:device-a:00000002',
        settings: const PlaybackSettings(
          autoSkipOp: true,
          superResolutionTier: 'balance',
        ),
      );
      final client = MockClient((request) async {
        final payload =
            jsonDecode(request.body)['mutations'][0]['payload'] as Map;
        expect(payload['superResolutionProfile'], 'balance');
        expect(payload.containsKey('superResolutionTier'), isFalse);
        expect(payload.containsKey('superResolutionMode'), isFalse);
        expect(
          payload.keys.where(
            (key) => key.toString().toLowerCase().contains('skip'),
          ),
          isEmpty,
        );
        return http.Response(
          jsonEncode({'acknowledged': [], 'next_revision': 0}),
          200,
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );
      await repository.push([mutation]);
    },
  );

  test('cloud sync push reuses secure account authentication', () async {
    final tokens = _MemoryTokenStore()..value = 'session-token';
    final mutation = CloudSyncMutation.appearance(
      mutationId: 'sync:v1:device-a:00000001',
      settings: const AppearanceSettings(compactMode: true),
    );
    final client = MockClient((request) async {
      expect(request.method, 'POST');
      expect(request.url.path, '/api/v1/sync/push');
      expect(request.headers['Authorization'], 'Bearer session-token');
      const public = {
        'followSystem': false,
        'darkMode': true,
        'compactMode': true,
        'reduceMotion': false,
      };
      expect(
        mutation.toJson()['payload'],
        const AppearanceSettings(compactMode: true).toJson(),
      );
      expect(jsonDecode(request.body), {
        'mutations': [
          {...mutation.toJson(), 'payload': public},
        ],
      });
      return http.Response(
        jsonEncode({
          'acknowledged': [
            {
              'type': 'settings_appearance',
              'record_id': 'settings:appearance',
              'schema_version': 1,
              'payload': public,
              'deleted': false,
              'client_mutation_id': mutation.mutationId,
              'server_revision': 7,
            },
          ],
          'next_revision': 7,
        }),
        200,
      );
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    final result = await repository.push([mutation]);

    expect(result.nextRevision, 7);
    expect(
      result.acknowledged.single.type,
      CloudSyncRecordType.appearanceSettings,
    );
    expect(result.acknowledged.single.payload['compactMode'], isTrue);
    const local = AppearanceSettings(pureBlackOled: true, tintedSurfaces: true);
    expect(
      result.acknowledged.single.appearanceSettingsOver(local),
      local.copyWith(compactMode: true),
    );
    expect(tokens.value, 'session-token');
  });

  test(
    'cloud sync pull uses an incremental cursor and strips unknown data',
    () async {
      final tokens = _MemoryTokenStore()..value = 'session-token';
      final client = MockClient((request) async {
        expect(request.method, 'GET');
        expect(request.url.path, '/api/v1/sync/pull');
        expect(request.url.queryParameters, {
          'after_revision': '11',
          'limit': '200',
        });
        return http.Response(
          jsonEncode({
            'records': [
              {
                'type': 'settings_appearance',
                'record_id': 'settings:appearance',
                'schema_version': 1,
                'payload': {
                  ...const AppearanceSettings(reduceMotion: true).toJson(),
                  'cookie': 'must-not-enter-client-state',
                },
                'deleted': false,
                'client_mutation_id': 'sync:v1:device-b:00000001',
                'server_revision': 12,
              },
            ],
            'next_revision': 12,
          }),
          200,
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      final result = await repository.pull(afterRevision: 11);

      expect(result.nextRevision, 12);
      expect(result.records.single.payload['reduceMotion'], isTrue);
      expect(result.records.single.payload, isNot(contains('cookie')));
    },
  );

  test(
    'cloud sync expiration clears the shared secure token and stops auth',
    () async {
      final tokens = _MemoryTokenStore()..value = 'expired-token';
      final client = MockClient(
        (_) async => http.Response(jsonEncode({'detail': 'expired'}), 401),
      );
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      await expectLater(
        repository.pull(afterRevision: 0),
        throwsA(isA<CloudSyncAuthenticationException>()),
      );
      await Future<void>.delayed(Duration.zero);
      expect(tokens.value, isNull);
    },
  );

  test(
    'concurrent expired requests share one refresh and retry once',
    () async {
      final tokens = _MemoryCredentialStore(
        const CloudAccountCredentials(
          accessToken: 'expired-access',
          refreshToken: 'refresh-before-rotation',
          sessionId: 'session-1',
          deviceId: 'device-1',
        ),
      );
      var refreshCalls = 0;
      var expiredCalls = 0;
      var freshCalls = 0;
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/me')) {
          if (request.headers['Authorization'] == 'Bearer expired-access') {
            expiredCalls++;
            return http.Response(jsonEncode({'detail': 'expired'}), 401);
          }
          freshCalls++;
          return http.Response(
            jsonEncode({
              'user': {
                'id': '42',
                'email': 'user@example.com',
                'nickname': 'user',
                'created_at': 1767225600,
                'updated_at': 1767225601,
              },
            }),
            200,
          );
        }
        expect(request.url.path, '/api/v1/auth/refresh');
        refreshCalls++;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(jsonDecode(request.body), {
          'refresh_token': 'refresh-before-rotation',
        });
        return http.Response(
          jsonEncode({
            'access_token': 'fresh-access',
            'refresh_token': 'fresh-refresh',
            'session': {
              'session_id': 'session-1',
              'device_id': 'device-1',
              'device_name': 'Windows',
              'platform': 'windows',
              'access_expires_at': 1767226500,
              'refresh_expires_at': 1769818500,
            },
          }),
          200,
        );
      });
      addTearDown(client.close);
      final repository = CloudAccountRepository(
        baseUrl: 'https://api.example',
        client: client,
        tokenStore: tokens,
      );

      final restored = await Future.wait([
        repository.restoreSession(null),
        repository.restoreSession(null),
      ]);

      expect(restored, everyElement(isA<LocalAccount>()));
      expect(expiredCalls, 2);
      expect(freshCalls, 2);
      expect(refreshCalls, 1);
      expect(tokens.credentials?.accessToken, 'fresh-access');
      expect(tokens.credentials?.refreshToken, 'fresh-refresh');
    },
  );

  test('refresh failure clears secure credentials and never loops', () async {
    final tokens = _MemoryCredentialStore(
      const CloudAccountCredentials(
        accessToken: 'expired-access',
        refreshToken: 'refresh-token',
      ),
    );
    var refreshCalls = 0;
    final client = MockClient((request) async {
      if (request.url.path.endsWith('/me')) {
        return http.Response(jsonEncode({'detail': 'expired'}), 401);
      }
      refreshCalls++;
      return http.Response(jsonEncode({'detail': 'refresh expired'}), 401);
    });
    addTearDown(client.close);
    final repository = CloudAccountRepository(
      baseUrl: 'https://api.example',
      client: client,
      tokenStore: tokens,
    );

    expect(await repository.restoreSession(null), isNull);
    expect(refreshCalls, 1);
    expect(tokens.credentials, isNull);
  });
}

class _MemoryTokenStore implements CloudAccountTokenStore {
  String? value;
  bool readable = true;

  @override
  Future<void> delete() async => value = null;

  @override
  Future<String?> read() async {
    if (!missFirstRead) return readable ? value : null;
    missFirstRead = false;
    return null;
  }

  bool missFirstRead = false;

  @override
  Future<void> write(String token) async => value = token;
}

class _MemoryCredentialStore
    implements CloudAccountTokenStore, CloudAccountCredentialStore {
  _MemoryCredentialStore(this.credentials);

  CloudAccountCredentials? credentials;

  @override
  Future<String?> read() async => credentials?.accessToken;

  @override
  Future<void> write(String token) async {
    credentials = CloudAccountCredentials(accessToken: token);
  }

  @override
  Future<void> delete() async => credentials = null;

  @override
  Future<CloudAccountCredentials?> readCredentials() async => credentials;

  @override
  Future<void> writeCredentials(CloudAccountCredentials value) async {
    credentials = value;
  }
}

class _SyncTestStorage implements ValueStore {
  final values = <String, Object?>{
    'account.a.syncState.v1': {
      'schemaVersion': 1,
      'cursor': 7,
      'counter': 0,
      'migrated': true,
      'queue': [],
      'receipts': [],
    },
  };
  @override
  Object? get(String key) => values[key];
  @override
  Future<void> put(String key, Object? value) async {
    values[key] = value;
  }
}

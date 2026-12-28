import 'dart:async';
import 'dart:convert';

import 'package:anime/src/core/network/network_security.dart';
import 'package:anime/src/data/bangumi_metadata_repository.dart';
import 'package:anime/src/data/zeluna_backend_catalog_repository.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/rules/bundled_community_subscriptions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

const _base = 'https://backend.example';
const _official = NetworkServiceKind.officialPlaybackBackend;
const _hosted = NetworkServiceKind.selfHostedPlaybackBackend;

http.StreamedResponse _body({int code = 200}) => http.StreamedResponse(
  Stream.value(utf8.encode('[{"stable_id":"tmdb:tv:17","title":"真探"}]')),
  code,
);

class _Peer extends http.BaseClient {
  _Peer(this.reply);
  final Future<http.StreamedResponse> Function(int) reply;
  final requests = <http.BaseRequest>[];
  final aborted = <int>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    final index = requests.length;
    if (request is http.AbortableRequest) {
      unawaited(request.abortTrigger?.then((_) => aborted.add(index)));
    }
    return reply(index);
  }

  http.Client client([NetworkServiceKind kind = _official]) => PolicyHttpClient(
    inner: this,
    policy: NetworkRequestPolicy.forService(kind),
  );

  Future<int?> search({
    NetworkServiceKind kind = _official,
    Duration? budget,
  }) async {
    final repo = ZelunaBackendCatalogRepository(
      baseUrl: _base,
      client: client(kind),
      service: kind,
      requestTimeout: budget,
    );
    try {
      return (await repo.search('真探')).single.id;
    } on StateError {
      return null;
    }
  }
}

void main() {
  testWidgets(
    'verified chapters abort a stalled official read before its spare',
    (tester) async {
      final stuck = Completer<http.StreamedResponse>();
      final peer = _Peer((_) => stuck.future);
      final direct = _Peer(
        (_) async => http.StreamedResponse(
          Stream.value(
            utf8.encode(
              '{"id":293049,"type":2,"eps":[{"type":0,"sort":1,"id":938052}]}',
            ),
          ),
          200,
        ),
      );
      final bgm = BangumiMetadataRepository(
        client: direct.client(NetworkServiceKind.metadataApi),
      );
      addTearDown(bgm.close);
      final repo = ZelunaBackendCatalogRepository(
        baseUrl: _base,
        client: peer.client(),
      );
      final card = AnimeSubject.fromJson({
        'id': 293049,
        'title': '番剧',
        'totalEpisodes': 1,
      });
      final result = repo.detail(card, bangumi: bgm);
      await tester.pump(const Duration(seconds: 1));
      expect(direct.requests, hasLength(1));
      expect((await result)!.episodes.single.id, 938052);
      expect(peer.aborted, [1]);
      await tester.pump(const Duration(seconds: 4));
      expect(peer.requests, hasLength(1));
      stuck.completeError(http.ClientException('late close'));
      await tester.pump();
    },
  );

  testWidgets('a throttled body cannot open a second request', (tester) async {
    final partial = StreamController<List<int>>();
    final peer = _Peer(
      (_) async => http.StreamedResponse(
        partial.stream,
        429,
        headers: {'retry-after': '4'},
      ),
    );
    final result = peer.search();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    unawaited(partial.close());
    await tester.pump(const Duration(seconds: 5));
    expect(await result, isNull);
    expect(peer.requests, hasLength(1));
  });

  testWidgets('successful primary cancels an unfinished extra transfer', (
    tester,
  ) async {
    final first = Completer<http.StreamedResponse>();
    final extra = Completer<http.StreamedResponse>();
    final peer = _Peer((i) => i == 1 ? first.future : extra.future);
    final result = peer.search();
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    first.complete(_body());
    await tester.pump();
    expect(await result, 17);
    expect(peer.aborted, [2]);
    extra.completeError(http.RequestAbortedException());
    await tester.pump();
  });
  for (final stall in ['headers', 'body', 'reset']) {
    testWidgets(
      'public search outlives a stalled $stall within original budget',
      (tester) async {
        final silent = Completer<http.StreamedResponse>();
        final partial = StreamController<List<int>>();
        final peer = _Peer((i) async {
          if (i == 2) return _body();
          if (stall == 'reset') throw http.ClientException('reset');
          if (stall == 'body') {
            return http.StreamedResponse(partial.stream, 200);
          }
          return silent.future;
        });
        int? id;
        final pending = peer.search().then((v) => id = v);
        await tester.pump();
        await tester.pump(const Duration(seconds: 4));
        final visible = id;
        await tester.pump(const Duration(seconds: 5));
        await pending;
        if (stall == 'headers') {
          silent.completeError(http.ClientException('late close'));
        }
        if (stall == 'body') unawaited(partial.close());
        await tester.pump();
        expect(visible, 17);
        expect(peer.requests, hasLength(2));
        expect(peer.requests.first.url, peer.requests.last.url);
        expect(
          peer.requests.every((r) => !r.followRedirects && r.method == 'GET'),
          isTrue,
        );
        if (stall != 'reset') expect(peer.aborted, [1]);
      },
    );
  }

  testWidgets(
    'a secondary reset or 503 cannot interrupt a recovering primary',
    (tester) async {
      for (final error in [false, true]) {
        final original = Completer<http.StreamedResponse>();
        final peer = _Peer((i) async {
          if (i == 1) return original.future;
          if (error) throw http.ClientException('unavailable');
          return _body(code: 503);
        });
        final result = peer.search();
        await tester.pump(const Duration(seconds: 4));
        original.complete(_body());
        await tester.pump();
        expect(await result, 17);
        expect(peer.requests, hasLength(2));
      }
    },
  );

  testWidgets(
    'deadline aborts all in-flight readers without multiplying the budget',
    (tester) async {
      final peer = _Peer((_) => Completer<http.StreamedResponse>().future);
      final result = peer.search();
      await tester.pump(const Duration(seconds: 8));
      expect(await result, isNull);
      expect(peer.requests, hasLength(2));
      expect(peer.aborted, unorderedEquals([1, 2]));
      await tester.pump(const Duration(seconds: 20));
      expect(peer.requests, hasLength(2));
    },
  );

  testWidgets(
    'stuck public rule bootstrap gets a second read with identical Accept',
    (tester) async {
      final peer = _Peer(
        (i) async => i == 1
            ? Completer<http.StreamedResponse>().future
            : _body(code: 404),
      );
      final result = BundledCommunitySubscriptionRepository(
        client: peer.client(),
      ).loadSeed(backendBaseUrl: _base);
      await tester.pump(const Duration(seconds: 6));
      expect((await result).isEmpty, isTrue);
      expect(peer.requests, hasLength(2));
      expect(
        peer.requests.every((r) => r.headers['Accept'] == 'application/json'),
        isTrue,
      );
      expect(peer.aborted, contains(1));
      await tester.pump(const Duration(seconds: 20));
    },
  );

  test(
    'ordinary, denied, malformed and rate limited requests never multiply',
    () async {
      for (final code in [200, 401, 403, 429, 503, 302, 413]) {
        final peer = _Peer((_) async => _body(code: code));
        final result = peer.search();
        if (code == 302) {
          await expectLater(result, throwsA(isA<NetworkSecurityException>()));
        } else {
          expect(await result, code == 200 ? 17 : null);
        }
        expect(peer.requests, hasLength(1));
      }
      final invalid = _Peer(
        (_) async => http.StreamedResponse(Stream.value([123]), 200),
      );
      await expectLater(invalid.search(), throwsA(isA<FormatException>()));
      expect(invalid.requests, hasLength(1));
    },
  );
  testWidgets('private and short requests never multiply', (tester) async {
    for (final kind in [_hosted, _official]) {
      final peer = _Peer((_) => Completer<http.StreamedResponse>().future);
      final result = peer.search(
        kind: kind,
        budget: kind == _hosted ? null : const Duration(milliseconds: 500),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 8));
      expect(await result, isNull);
      expect(peer.requests, hasLength(1));
      await tester.pump(const Duration(seconds: 20));
    }
  });
}

import 'dart:async';
import 'dart:io';

import 'package:anime/src/data/anime_controller.dart';
import 'package:anime/src/data/playback_source_repository.dart';
import 'package:anime/src/data/playback_prefetch_cache.dart';
import 'package:anime/src/rules/rule_playback_cancellation.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

const playerTestSubject = AnimeSubject(
  id: -9001,
  title: 'Fullscreen integration fixture',
  originalTitle: '',
  summary: '',
  coverUrl: null,
  bannerUrl: null,
  date: null,
  platform: 'local',
  language: '',
  region: '',
  status: '',
  categories: [],
  tags: [],
  totalEpisodes: 2,
  source: 'direct',
);
const playerTestEpisode = AnimeEpisode(
  id: -9002,
  subjectId: -9001,
  number: 1,
  title: 'Local video',
  airdate: null,
  duration: '180',
  description: '',
);

const playerTestSecondEpisode = AnimeEpisode(
  id: -9003,
  subjectId: -9001,
  number: 2,
  title: 'Second generated video',
  airdate: null,
  duration: '180',
  description: '',
);

class IsolatedPlayerTestAccount extends AnimeController {
  IsolatedPlayerTestAccount({
    this.mediaBase,
    this.autoSwitchLine = false,
    this.mediaFormat = 'avi',
  });
  final String mediaFormat;
  final bool autoSwitchLine;
  final Uri? mediaBase;

  @override
  NextEpisodeWarmupBundle? prefetchedWarmupBundleForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    Duration minValidity = const Duration(seconds: 60),
  }) => null;

  @override
  Future<void> prefetchPlaybackForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    String? preferredProviderId,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async {}

  PlaybackLine lineFor(AnimeEpisode episode, {bool backup = false}) {
    final provider = backup ? 'backup' : 'primary';
    return PlaybackLine(
      id: 'integration:${episode.id}:$provider',
      episodeId: episode.id,
      providerId: 'integration:$provider',
      providerName: 'Loopback $provider',
      title: 'Generated episode ${episode.number}',
      quality: 'Original',
      format: mediaFormat,
      url: mediaBase!
          .resolve('/episode-${episode.number}-$provider.$mediaFormat')
          .toString(),
      available: true,
      clientVerified: true,
    );
  }

  @override
  Future<List<PlaybackLine>> linesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async => [lineFor(episode), lineFor(episode, backup: true)];

  @override
  Stream<PlaybackLineLookupUpdate> lineUpdatesForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    RulePlaybackCancellationToken? cancellationToken,
  }) async* {
    yield PlaybackLineLookupUpdate(
      lines: await linesForEpisode(
        subject,
        episode,
        cancellationToken: cancellationToken,
      ),
      completedRules: 1,
      totalRules: 1,
      phase: PlaybackLineLookupPhase.complete,
    );
  }

  @override
  Future<PlaybackLine> verifyPlaybackLine(
    PlaybackLine line, {
    bool enrichMetadata = true,
    bool forceRefresh = false,
    RulePlaybackCancellationToken? cancellationToken,
  }) async => line;

  @override
  Future<List<PlaybackLine>> prepareSingleBackupForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required PlaybackLine currentLine,
    RulePlaybackCancellationToken? cancellationToken,
  }) async => [lineFor(episode, backup: true)];

  final danmakuRequests = <int>[];
  void enableDanmaku() {
    state = AsyncData(
      state.requireValue.copyWith(
        danmaku: const DanmakuSettings(enabled: true),
      ),
    );
  }

  var firstFrames = 0;
  int? lastDecodedEpisode;
  Duration latestPosition = Duration.zero;

  @override
  Future<AnimeState> build() async => AnimeState(
    homeFeed: const AnimeHomeFeed(
      hero: playerTestSubject,
      recent: [],
      recommended: [],
      index: [],
      categories: [],
      tags: [],
    ),
    settings: PlaybackSettings(
      rememberLine: false,
      autoNext: false,
      autoSwitchLine: autoSwitchLine,
    ),
    danmaku: const DanmakuSettings(enabled: false),
  );

  @override
  String? rememberedPlaybackProvider(AnimeSubject subject) => null;

  @override
  Future<DanmakuTimeline> danmakuTimelineForEpisode(
    AnimeSubject subject,
    AnimeEpisode episode, {
    bool forceRefresh = false,
  }) async {
    danmakuRequests.add(episode.id);
    return DanmakuTimeline(
      comments: [
        for (var second = 0; second < 90; second++)
          DanmakuComment(
            id: '${episode.id}:$second',
            provider: 'test-fixture',
            time: Duration(seconds: second),
            mode: DanmakuMode.scroll,
            color: 0xFFFFFFFF,
            text: '自动弹幕第${episode.number}集',
          ),
      ],
    );
  }

  @override
  Future<void> recordRecommendationFirstFrame(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {
    lastDecodedEpisode = episode.id;
    firstFrames++;
  }

  @override
  Future<void> recordRecommendationEffectiveWatch(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {}

  @override
  Future<void> recordRecommendationCompleted(
    AnimeSubject subject,
    AnimeEpisode episode, {
    int? expectedAccountContextVersion,
  }) async {}

  @override
  Future<void> updatePlaybackProgress(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required Duration position,
    required Duration duration,
    int? expectedAccountContextVersion,
  }) async {
    latestPosition = position;
  }
}

// Exposes only the generated clip on loopback, never a directory or user data.
// Range requests and media decoding are real; catalogue discovery is isolated.
class LoopbackPlayerVideo {
  LoopbackPlayerVideo(this.server, this.format);
  final String format;
  final HttpServer server;
  final requests = <Map<String, Object?>>[];
  Uri get baseUri => Uri.parse('http://127.0.0.1:${server.port}');

  final _release = Completer<void>();
  bool primaryBlocked = false;
  bool _blockRequested = false;

  /// With paced delivery the test can wait for real playback before cutting
  /// the connection. A fixed byte count can stall the initial decoder open.
  void suspendPrimary() => _blockRequested = true;

  static Future<LoopbackPlayerVideo> start(
    File clip, {
    int? stallPrimaryAt,
    bool pacePrimary = false,
  }) async {
    assert(!pacePrimary || stallPrimaryAt == null);
    final fixture = LoopbackPlayerVideo(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      clip.path.endsWith('.mp4') ? 'mp4' : 'avi',
    );
    final size = await clip.length();
    fixture.server.listen((request) async {
      final response = request.response;
      try {
        if (!RegExp(
              r'^/episode-[12]-(primary|backup)\.(avi|mp4)$',
            ).hasMatch(request.uri.path) ||
            !request.uri.path.endsWith('.${fixture.format}') ||
            !['GET', 'HEAD'].contains(request.method)) {
          response.statusCode = HttpStatus.notFound;
          await response.close();
          return;
        }
        var start = 0;
        var end = size - 1;
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range);
          if (match == null) {
            throw const FormatException('Unsupported fixture range');
          }
          start = int.parse(match[1]!);
          if (match[2]!.isNotEmpty) end = int.parse(match[2]!);
          if (end >= size) end = size - 1;
          if (start > end || start >= size) {
            throw const FormatException('Invalid fixture range');
          }
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$size',
          );
        }
        response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        response.headers.contentType = ContentType(
          'video',
          fixture.format == 'mp4' ? 'mp4' : 'x-msvideo',
        );
        response.contentLength = end - start + 1;
        fixture.requests.add({
          'path': request.uri.path,
          'range': range,
          'status': response.statusCode,
        });
        if (request.method == 'GET') {
          // Allow AVI index range reads at the end. Only withhold the primary
          // media body; the backup serves the same complete, seekable clip.
          final primaryBody =
              request.uri.path.endsWith('-primary.${fixture.format}') &&
              start < size - 128 * 1024;
          if (pacePrimary && primaryBody) {
            // Roughly twice the bitrate of both generated test clips. Keep
            // feeding through Android surface initialization and any reseek.
            await for (final chunk in clip.openRead(start, end + 1)) {
              if (fixture._release.isCompleted) return;
              if (fixture._blockRequested) {
                fixture.primaryBlocked = true;
                await fixture._release.future;
                return;
              }
              response.add(chunk);
              await response.flush();
              await Future<void>.delayed(
                Duration(microseconds: chunk.length * 1000000 ~/ (176 * 1024)),
              );
            }
            await response.close();
            return;
          }
          if (stallPrimaryAt != null && primaryBody && end >= stallPrimaryAt) {
            if (start < stallPrimaryAt) {
              await response.addStream(clip.openRead(start, stallPrimaryAt));
              await response.flush();
            }
            fixture.primaryBlocked = true;
            await fixture._release.future;
            return;
          }
          await response.addStream(clip.openRead(start, end + 1));
        }
        await response.close();
      } on FormatException {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$size');
        await response.close();
      } on HttpException {
        // Switching media cancels an in-flight response, as a normal player does.
      } on SocketException {
        // Decoder stop/dispose can close the connection before the clip finishes.
      }
    });
    return fixture;
  }

  Future<void> close() async {
    if (!_release.isCompleted) _release.complete();
    await server.close(force: true);
  }
}

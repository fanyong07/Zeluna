import 'dart:convert';
import 'dart:io';

import 'package:anime/src/data/media_download_backend.dart';
import 'package:anime/src/data/media_download_result.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:anime/src/data/media_download_storage_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _CountingControl extends MediaDownloadControl {
  int registrations = 0;
  @override
  Future<MediaDownloadStopReason> get whenStopped {
    registrations++;
    return super.whenStopped;
  }
}

void main() {
  late Directory root;
  setUp(
    () async => root = await Directory.systemTemp.createTemp('z-integrity-'),
  );
  tearDown(() async => root.delete(recursive: true));

  if (const bool.fromEnvironment('ZELUNA_DOWNLOAD_BENCH')) {
    test('benchmark HLS package startup verification', () async {
      final path = root.path;
      for (var i = 0; i < 400; i++) {
        await File('$path/$i.ts').writeAsBytes([i & 255, 0]);
      }
      Future<int> serial() async {
        var bytes = 0;
        await for (final entry in root.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entry is File) bytes += await entry.length();
        }
        return bytes;
      }

      Future<int> bounded() async {
        var bytes = 0;
        final files = <File>[];
        Future<void> measure() async {
          for (final count in await Future.wait(
            files.map((file) => file.length()),
          )) {
            bytes += count;
          }
          files.clear();
        }

        await for (final entry in root.list(
          recursive: true,
          followLinks: false,
        )) {
          if (entry is File) files.add(entry);
          if (files.length == 16) await measure();
        }
        await measure();
        return bytes;
      }

      final methods = [serial, bounded, () => downloadDirectoryBytes(path)];
      final readings = List.generate(3, (_) => <int>[]);
      for (var round = 0; round < 6; round++) {
        for (var j = 0; j < 3; j++) {
          final method = (j + round) % 3;
          final watch = Stopwatch()..start();
          final length = await methods[method]();
          watch.stop();
          expect(length, 800);
          if (round > 0) readings[method].add(watch.elapsedMicroseconds);
        }
      }
      for (final reading in readings) {
        reading.sort();
      }
      // ignore: avoid_print
      print(
        '400 segment verification (microseconds): serial, bounded, isolate=$readings',
      );
    });
    test(
      'benchmark HLS checkpoint persistence without media transfers',
      () async {
        final full = <int>[];
        final compact = <int>[];
        for (var round = 0; round < 6; round++) {
          for (final checkpoint in [round.isEven, round.isOdd]) {
            final file = File('${root.path}/${round}_$checkpoint.json');
            final validators = <String, Object?>{};
            final data = {
              'version': 2,
              'fingerprint': 'x' * 64,
              'playlistValidators': {},
              'validators': validators,
            };
            final watch = Stopwatch()..start();
            if (checkpoint) {
              await writeDownloadCheckpoint(file, data);
            } else {
              await file.writeAsString(jsonEncode(data), flush: true);
              for (var i = 0; i < 400; i++) {
                validators['video:segments/segment_${i.toString().padLeft(6, '0')}.ts'] =
                    {'etag': '"revision-$i"', 'lastModified': null};
                await file.writeAsString(jsonEncode(data), flush: true);
              }
            }
            watch.stop();
            expect(jsonDecode(await file.readAsString()), data);
            if (round > 0) {
              (checkpoint ? compact : full).add(watch.elapsedMicroseconds);
            }
          }
        }
        full.sort();
        compact.sort();
        // ignore: avoid_print
        print(
          '400 HLS segment metadata writes, microseconds: v2=$full checkpoint=$compact median speedup=${full[2] / compact[2]}',
        );
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  }

  Future<MediaDownloadResult> run(
    http.Client Function() clients, {
    MediaDownloadControl? control,
    void Function(MediaDownloadProgress)? onProgress,
    String? partial,
    String? target,
    String? url,
    Map<String, String> headers = const {},
    String? etag,
    bool hls = false,
  }) =>
      IoMediaDownloadBackend(
        directoryProvider: () async => root,
        availableBytesProvider: (_) async => null,
        clientFactory: clients,
      ).download(
        request: MediaDownloadRequest(
          taskId: 'one',
          url:
              url ??
              (hls
                  ? 'https://media.example/movie.m3u8'
                  : 'https://media.example/movie.mp4'),
          title: 'One',
          headers: headers,
          targetPath: target,
          format: hls ? 'HLS' : 'MP4',
          temporaryPath: partial,
          etag: etag,
        ),
        control: control ?? MediaDownloadControl(),
        onProgress: onProgress ?? (_) {},
      );

  const hiddenPlaylist = '\ufeff \n#EXTM3U\n#EXTINF:5,\npart.ts\n';
  test('a split playlist cannot replace a completed movie', () async {
    final bytes = utf8.encode(hiddenPlaylist);
    final saved = File('${root.path}/One_one.mp4');
    await saved.writeAsBytes([1, 2, 3]);
    final result = await run(
      () => MockClient.streaming(
        (_, _) async => http.StreamedResponse(
          Stream.fromIterable(bytes.map((byte) => [byte])),
          200,
          contentLength: bytes.length,
          headers: {'content-type': 'video/mp4'},
        ),
      ),
    );
    expect(result.outcome, MediaDownloadOutcome.unsupported);
    expect(await saved.readAsBytes(), [1, 2, 3]);
  });

  for (final status in [206, 416]) {
    test('HLS cannot complete a file after a $status resume', () async {
      final bytes = utf8.encode(hiddenPlaylist);
      final count = status == 416 ? bytes.length : 9;
      final part = File('${root.path}/saved.part');
      await part.writeAsBytes(bytes.take(count).toList());
      final result = await run(
        () => MockClient((request) async {
          expect(request.headers['range'], 'bytes=$count-');
          return http.Response.bytes(
            bytes.skip(count).toList(),
            status,
            headers: {
              'etag': '"one"',
              'content-range': status == 416
                  ? 'bytes */$count'
                  : 'bytes $count-${bytes.length - 1}/${bytes.length}',
            },
          );
        }),
        partial: part.path,
        etag: '"one"',
      );
      expect(result.outcome, MediaDownloadOutcome.unsupported);
      expect(await part.readAsBytes(), bytes.take(count).toList());
    });
  }

  for (final hls in [false, true]) {
    for (final (status, truncated) in [
      (200, false),
      (200, true),
      (206, false),
      (416, false),
    ]) {
      test('protect partial on $status, HLS=$hls, short=$truncated', () async {
        const tag = '"revision"';
        const master = '#EXTM3U\n#EXTINF:1,\npart.ts\n#EXT-X-ENDLIST\n';
        final original = [0x47, 1, 2, 3, 4];
        final playlist = utf8.encode(
          status == 200 ? (' ' * 122) + hiddenPlaylist : hiddenPlaylist,
        );
        final saved = switch (status) {
          206 => playlist.take(9).toList(),
          416 => playlist,
          _ => original,
        };
        final control = MediaDownloadControl();
        final ranges = <(String?, String?)>[];
        final tail = ascii.encode('#EXTM3U\ninside');
        http.Client client() => MockClient.streaming((request, _) async {
          if (request.url.path.endsWith('.m3u8')) {
            return http.StreamedResponse(
              Stream.value(utf8.encode(master)),
              200,
            );
          }
          ranges.add((request.headers['range'], request.headers['if-range']));
          if (ranges.length == 1) {
            Stream<List<int>> pause() async* {
              yield original;
              control.pause();
              yield tail;
            }

            return http.StreamedResponse(pause(), 200, headers: {'etag': tag});
          }
          final retry = ranges.length == 3;
          final code = retry ? 206 : status;
          final start = saved.length;
          final body = retry
              ? tail
              : playlist.skip(code == 200 ? 0 : start).toList();
          final end = start + body.length;
          final chunks = truncated && !retry ? body.take(5) : body;
          return http.StreamedResponse(
            Stream.fromIterable(chunks.map((byte) => [byte])),
            code,
            contentLength: body.length,
            headers: {
              'etag': code == 200 ? '"new"' : tag,
              if (code == 206) 'content-range': 'bytes $start-${end - 1}/$end',
              if (code == 416) 'content-range': 'bytes */$start',
            },
          );
        });
        const segment = 'video/segments/segment_000000.ts';
        final old = File('${root.path}/One_one.${hls ? "hls/old.ts" : "mp4"}');
        await old.create(recursive: true);
        await old.writeAsBytes([9, 9]);
        final paused = await run(client, control: control, hls: hls);
        expect(paused.paused, isTrue);
        final temp = paused.temporaryPath!;
        final partial = File(hls ? '$temp/$segment.part' : temp);
        expect(await partial.readAsBytes(), original);
        if (hls && status == 200 && !truncated) {
          final hold = MediaDownloadControl();
          final again = await run(
            client,
            hls: true,
            partial: temp,
            etag: paused.etag,
            control: hold,
            onProgress: (_) => hold.pause(),
          );
          expect(again.paused, isTrue);
          expect(ranges, [(null, null)]);
        }
        // Simulate a legacy interrupted file containing part or all of a playlist.
        if (status != 200) await partial.writeAsBytes(saved);
        final result = await run(
          client,
          hls: hls,
          partial: temp,
          etag: paused.etag,
        );
        final range = ('bytes=${saved.length}-', tag);
        expect(ranges, [(null, null), range]);
        expect(
          result.outcome,
          truncated
              ? MediaDownloadOutcome.failed
              : MediaDownloadOutcome.unsupported,
        );
        expect(await old.readAsBytes(), [9, 9]);
        expect(await partial.readAsBytes(), saved);
        expect(result.bytes, saved.length);
        if (status != 200) return;
        // A marker inside a genuine video is not the start of a playlist.
        final resumed = await run(
          client,
          hls: hls,
          partial: result.temporaryPath,
          etag: result.etag,
        );
        expect(ranges, [(null, null), range, range]);
        expect(resumed.success, isTrue, reason: resumed.message);
        final file = File(hls ? '${old.parent.path}/$segment' : old.path);
        expect(await file.readAsBytes(), [...original, ...tail]);
      });
    }
  }

  const mixedUrl = 'https://media.example/movie.mp4?type=m3u8';
  final movie = [
    ...ascii.encode('\x00\x00\x00\x18ftypisom'),
    ...List<int>.filled(12, 0),
    ...ascii.encode('\x00\x00\x00\x08moov\x00\x00\x00\x08mdat'),
  ];
  for (final actualPlaylist in [true, false]) {
    test('a query hint reuses its root GET, HLS=$actualPlaylist', () async {
      final bytes = actualPlaylist
          ? utf8.encode(
              '#EXTM3U\n#EXTINF:4,\nhttps://edge.example/a.ts\n#EXT-X-ENDLIST\n',
            )
          : movie;
      var roots = 0, segments = 0;
      final result = await run(
        () => MockClient.streaming((request, _) async {
          final isRoot = request.url.toString() == mixedUrl;
          if (isRoot) {
            roots++;
          } else {
            segments++;
          }
          expect(request.headers.containsKey('authorization'), isRoot);
          final body = isRoot ? bytes : [1, 2, 3];
          return http.StreamedResponse(
            Stream.fromIterable(body.map((byte) => [byte])),
            200,
            contentLength: body.length,
            headers: {'content-type': isRoot ? 'video/mp4' : 'video/mp2t'},
            request: request,
          );
        }),
        url: mixedUrl,
        headers: const {'Authorization': 'fixture'},
      );
      expect(roots, 1);
      expect(segments, actualPlaylist ? 1 : 0);
      expect(result.success, isTrue, reason: result.message);
      if (actualPlaylist) {
        expect(result.path, endsWith('index.m3u8'));
      } else {
        expect(await File(result.path!).readAsBytes(), bytes);
      }
    });
  }

  for (final status in [200, 206, 416]) {
    test('a conflicting $status cannot promote a non-MP4 checkpoint', () async {
      final target = File('${root.path}/previous.mp4');
      final part = File('${root.path}/choice.part');
      final prior = status == 200 ? movie : [1, 2, 3];
      await target.writeAsBytes([7]);
      await part.writeAsBytes(prior);
      final result = await run(
        () => MockClient((request) async {
          expect(request.headers['range'], 'bytes=${prior.length}-');
          return http.Response.bytes(
            status == 416 ? [] : [4],
            status,
            headers: {
              'content-type': 'video/mp4',
              'etag': '"one"',
              if (status == 206) 'content-range': 'bytes 3-3/4',
              if (status == 416) 'content-range': 'bytes */3',
            },
          );
        }),
        url: mixedUrl,
        partial: part.path,
        target: target.path,
        etag: '"one"',
      );
      expect(result.outcome, MediaDownloadOutcome.unsupported);
      expect(await target.readAsBytes(), [7]);
      expect(await part.readAsBytes(), prior);
      expect(result.etag, '"one"');
    });
  }

  test(
    'an MP4 replacing a playlist cannot erase a paused HLS package',
    () async {
      final pack = await Directory('${root.path}/choice.hls.part').create();
      final segment = File('${pack.path}/completed.ts');
      await segment.writeAsBytes([2]);
      final result = await run(
        () => MockClient(
          (_) async => http.Response.bytes(
            [...movie, ...List<int>.filled(2 * 1024 * 1024, 0)],
            200,
            headers: {'content-type': 'video/mp4'},
          ),
        ),
        url: mixedUrl,
        partial: pack.path,
      );
      expect(result.outcome, MediaDownloadOutcome.unsupported);
      expect(result.temporaryPath, isNotNull);
      expect(await segment.readAsBytes(), [2]);
    },
  );

  test(
    'an HLS package reuses one loopback connection for twelve segments',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final ports = <int>{};
      var requests = 0;
      const count = 12;
      final subscription = server.listen((request) async {
        requests++;
        ports.add(request.connectionInfo!.remotePort);
        final body = request.uri.path.endsWith('.m3u8')
            ? utf8.encode(
                [
                  '#EXTM3U',
                  for (var i = 0; i < count; i++) '#EXTINF:4,\n$i.ts',
                  '#EXT-X-ENDLIST',
                ].join('\n'),
              )
            : [1, 2, 3];
        request.response.contentLength = body.length;
        request.response.headers.contentType = ContentType.binary;
        request.response.add(body);
        await request.response.close();
      });
      addTearDown(() async {
        await subscription.cancel();
        await server.close(force: true);
      });
      final result =
          await IoMediaDownloadBackend(
            directoryProvider: () async => root,
            availableBytesProvider: (_) async => null,
            clientFactory: http.Client.new,
          ).download(
            request: MediaDownloadRequest(
              taskId: 'reuse',
              url: 'http://${server.address.host}:${server.port}/index.m3u8',
              title: 'Loopback fixture',
              headers: const {},
              format: 'HLS',
            ),
            control: MediaDownloadControl(),
            onProgress: (_) {},
          );
      expect(result.success, isTrue, reason: result.message);
      expect(result.completedUnits, count);
      expect(requests, count + 1);
      expect(ports.length, 1);
    },
  );

  test('a terminal byte count is published just once', () async {
    final events = <MediaDownloadProgress>[];
    final result = await run(
      () => MockClient((_) async => http.Response.bytes([1, 2, 3], 200)),
      onProgress: events.add,
    );
    expect(result.success, isTrue);
    expect(events.where((event) => event.downloadedBytes == 3), hasLength(1));
  });

  test(
    'resume repairs an empty HLS segment without losing valid neighbors',
    () async {
      const playlist =
          '#EXTM3U\n#EXTINF:4,\na.ts\n#EXTINF:4,\nb.ts\n#EXTINF:4,\nc.ts\n#EXT-X-ENDLIST\n';
      final attempts = <String, int>{};
      http.Client client() => MockClient((request) async {
        final path = request.url.path;
        if (path.endsWith('.m3u8')) return http.Response(playlist, 200);
        final count = attempts.update(path, (v) => v + 1, ifAbsent: () => 1);
        if (path == '/c.ts' && count == 1) return http.Response('', 503);
        return http.Response.bytes([1, 2], 200);
      });
      final interrupted = await run(client, hls: true);
      expect(interrupted.completedUnits, 2);
      final temp = interrupted.temporaryPath!;
      await File('$temp/video/segments/segment_000000.ts').writeAsBytes([]);
      final resumed = await run(client, hls: true, partial: temp);
      expect(resumed.success, isTrue, reason: resumed.message);
      expect(attempts, {'/a.ts': 2, '/b.ts': 1, '/c.ts': 2});
    },
  );

  for (final hls in [false, true]) {
    for (final response in [
      (status: 206, bytes: [1, 2], range: 'bytes 0-0/2'),
      (status: 206, bytes: [1, 2], range: 'bytes 0-1/*'),
      (status: 200, bytes: <int>[], range: ''),
    ]) {
      test(
        'reject incomplete representation ${response.range} HLS=$hls',
        () async {
          final result = await run(
            () => MockClient((req) async {
              if (req.url.path.endsWith('.m3u8')) {
                return http.Response(
                  '#EXTM3U\n#EXTINF:4,\ns.ts\n#EXT-X-ENDLIST\n',
                  200,
                );
              }
              return http.Response.bytes(
                response.bytes,
                response.status,
                headers: {
                  if (response.range.isNotEmpty)
                    'content-range': response.range,
                },
              );
            }),
            hls: hls,
          );
          expect(result.outcome, MediaDownloadOutcome.failed);
          if (result.path != null) {
            expect(await File(result.path!).exists(), isFalse);
          }
        },
      );
    }
    for (final code in [206, 416]) {
      test('resume never commits another revision ($code, HLS=$hls)', () async {
        final seen = <String?>[];
        const playlist = '#EXTM3U\n#EXTINF:4,\ns.ts\n#EXT-X-ENDLIST\n';
        var first = hls;
        final etag = code == 416 ? '"A"' : null;
        http.Client client() => MockClient((request) async {
          if (request.url.path.endsWith('.m3u8')) {
            return http.Response(playlist, 200);
          }
          if (first) {
            first = false;
            return http.Response('', 503);
          }
          final range = request.headers['range'];
          seen.add(range);
          if (range == null) return http.Response.bytes([4, 5, 6, 7], 200);
          return code == 206
              ? http.Response.bytes(
                  [6, 7],
                  206,
                  headers: {'content-range': 'bytes 2-3/4'},
                )
              : http.Response(
                  '',
                  416,
                  headers: {'content-range': 'bytes */4', 'etag': '"B"'},
                );
        });
        final temp = hls
            ? (await run(client, hls: true)).temporaryPath!
            : '${root.path}/one.part';
        final segment = hls ? '$temp/video/segments/segment_000000.ts' : '';
        final partial = File(hls ? '$segment.part' : temp);
        await partial.writeAsBytes(code == 206 ? [0, 1] : [0, 1, 2, 3]);
        if (hls) {
          // Simulate a v2 interruption before segment rename.
          final f = File('$temp/download.json');
          final data = jsonDecode(await f.readAsString()) as Map;
          data['validators'] = {
            'video:segments/segment_000000.ts': {
              'etag': etag,
              'lastModified': null,
            },
          };
          await f.writeAsString(jsonEncode(data));
        }
        final result = await run(client, partial: temp, etag: etag, hls: hls);
        expect(result.success, isTrue, reason: result.message);
        final file = hls
            ? File(
                '${File(result.path!).parent.path}/video/segments/segment_000000.ts',
              )
            : File(result.path!);
        expect(await file.readAsBytes(), [4, 5, 6, 7]);
        expect(seen.last, isNull);
      });
    }
  }

  test(
    'a long stream keeps only live stop waiters and handles a late error',
    () async {
      final control = _CountingControl();
      for (var i = 0; i < 100000; i++) {
        if (await control.untilStopped(Future.value(i)) != i) {
          fail('lost chunk');
        }
      }
      final pending = control.untilStopped(
        Future<Object>.error(StateError('stale transfer')),
      );
      control.pause();
      expect(await pending, MediaDownloadStopReason.pause);
      expect(control.registrations, 0);
    },
  );

  test(
    'HLS checkpoints only unfinished segments, no listener per segment',
    () async {
      const count = 40;
      final control = _CountingControl();
      final result = await run(
        () => MockClient((req) async {
          if (req.url.path.endsWith('.m3u8')) {
            return http.Response(
              [
                '#EXTM3U',
                for (var i = 0; i < count; i++) '#EXTINF:4,\n$i.ts',
                '#EXT-X-ENDLIST',
              ].join('\n'),
              200,
            );
          }
          return http.Response.bytes(
            [1, 2, 3],
            200,
            headers: {'etag': '"one"'},
          );
        }),
        hls: true,
        control: control,
      );
      expect(result.success, isTrue, reason: result.message);
      final f = File('${File(result.path!).parent.path}/download.json');
      final data = jsonDecode(await f.readAsString()) as Map;
      expect(data['validators'], isEmpty);
      expect(control.registrations, lessThanOrEqualTo(1));
    },
  );
}

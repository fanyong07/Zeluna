// Overrides use the names generated from libmpv's C API.
// ignore_for_file: non_constant_identifier_names

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/src/models/media/media.dart';
import 'package:media_kit/src/models/playlist.dart';
import 'package:media_kit/src/player/native/player/real.dart';
import 'package:media_kit/src/player/platform_player.dart';

class _Allocator implements Allocator {
  final active = <int, int>{};
  int? failAt;
  int calls = 0;

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    if (++calls == failAt) throw StateError('allocator failure');
    final p = calloc.allocate<T>(byteCount, alignment: alignment);
    active[p.address] = byteCount;
    return p;
  }

  @override
  void free(Pointer p) {
    if (active.remove(p.address) == null) throw StateError('double free');
    calloc.free(p);
  }
}

class _Backend implements mpv.MPV {
  _Backend(this.memory);
  final Arena memory;
  int result = -1;
  final sent = <int>[];
  final aborts = <int>[];
  int destroys = 0;
  int syncProperties = 0;
  String? path;
  int playlistIndex = 0;
  int continued = 0;
  final fileOptions = <String, String>{};
  final abandoned = <(int, int, int)>[];
  void Function(Pointer<Void>)? onFlag;
  void Function(Pointer<Pointer<Int8>>)? onCommand;

  @override
  int mpv_command(Pointer<mpv.mpv_handle> ctx, Pointer<Pointer<Int8>> args) {
    onCommand?.call(args);
    return 0;
  }

  @override
  int mpv_set_property(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
    int format,
    Pointer<Void> data,
  ) {
    syncProperties++;
    if (format == mpv.mpv_format.MPV_FORMAT_NODE) {
      final headers = data.cast<mpv.mpv_node>().ref;
      if (headers.format == mpv.mpv_format.MPV_FORMAT_NODE_ARRAY) {
        final list = headers.u.list.ref;
        fileOptions[name.cast<Utf8>().toDartString()] = [
          for (var i = 0; i < list.num; i++)
            list.values[i].u.string.cast<Utf8>().toDartString(),
        ].join(',');
      }
    }
    return 0;
  }

  @override
  int mpv_get_property(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
    int format,
    Pointer<Void> data,
  ) {
    data.cast<Int64>().value = playlistIndex;
    return 0;
  }

  @override
  Pointer<Int8> mpv_get_property_string(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
  ) => path?.toNativeUtf8(allocator: memory).cast<Int8>() ?? nullptr;

  @override
  void mpv_free(Pointer<Void> value) {}

  @override
  int mpv_set_property_string(
    Pointer<mpv.mpv_handle> ctx,
    Pointer<Int8> name,
    Pointer<Int8> value,
  ) {
    fileOptions[name.cast<Utf8>().toDartString()] = value
        .cast<Utf8>()
        .toDartString();
    return 0;
  }

  @override
  int mpv_hook_continue(Pointer<mpv.mpv_handle> ctx, int id) {
    continued++;
    return 0;
  }

  @override
  void mpv_abort_async_command(Pointer<mpv.mpv_handle> ctx, int id) {
    aborts.add(id);
  }

  @override
  void mpv_terminate_destroy(Pointer<mpv.mpv_handle> ctx) {
    destroys++;
  }

  @override
  int mpv_command_async(
    Pointer<mpv.mpv_handle> ctx,
    int id,
    Pointer<Pointer<Int8>> args,
  ) {
    sent.add(id);
    return result;
  }

  @override
  int mpv_set_property_async(
    Pointer<mpv.mpv_handle> ctx,
    int id,
    Pointer<Int8> name,
    int format,
    Pointer<Void> data,
  ) {
    if (id == 0 && name.cast<Utf8>().toDartString() == 'playlist-pos') {
      abandoned.add((
        ctx.address,
        format,
        format == mpv.mpv_format.MPV_FORMAT_INT64
            ? data.cast<Int64>().value
            : 0,
      ));
    }
    if (format == mpv.mpv_format.MPV_FORMAT_FLAG) onFlag?.call(data);
    sent.add(id);
    return result;
  }

  @override
  Pointer<Int8> mpv_error_string(int error) =>
      'rejected'.toNativeUtf8(allocator: memory).cast();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Arena memory;
  late _Backend backend;
  late NativePlayer player;
  setUp(() {
    memory = Arena();
    backend = _Backend(memory);
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(42),
    );
  });
  tearDown(() => memory.releaseAll());

  Future<void> property(String name, int format, Pointer data) {
    final event = memory<mpv.mpv_event>();
    final prop = memory<mpv.mpv_event_property>();
    prop.ref.name = name.toNativeUtf8(allocator: memory).cast();
    prop.ref.format = format;
    prop.ref.data = data.cast();
    event.ref.event_id = mpv.mpv_event_id.MPV_EVENT_PROPERTY_CHANGE;
    event.ref.data = prop.cast();
    return player.dispatchEventForTesting(event);
  }

  Future<void> reply(int id, {bool command = true, int error = 0}) {
    final event = memory<mpv.mpv_event>();
    event.ref.event_id = command
        ? mpv.mpv_event_id.MPV_EVENT_COMMAND_REPLY
        : mpv.mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY;
    event.ref.reply_userdata = id;
    event.ref.error = error;
    return player.dispatchEventForTesting(event);
  }

  Future<void> load() {
    final event = memory<mpv.mpv_event>();
    final hook = memory<mpv.mpv_event_hook>();
    hook.ref.name = 'on_load'.toNativeUtf8(allocator: memory).cast();
    hook.ref.id = 7;
    event.ref.event_id = mpv.mpv_event_id.MPV_EVENT_HOOK;
    event.ref.data = hook.cast();
    return player.dispatchEventForTesting(event);
  }

  test('uninitialized raw calls never reach a null native address', () async {
    final starting = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: nullptr,
    );
    for (final call in <Future<dynamic> Function()>[
      () => starting.setProperty('x', '1', waitForInitialization: false),
      () => starting.getProperty('x', waitForInitialization: false),
      () => starting.observeProperty(
        'x',
        (_) async {},
        waitForInitialization: false,
      ),
      () => starting.unobserveProperty('x', waitForInitialization: false),
      () => starting.command(['stop'], waitForInitialization: false),
    ]) {
      await expectLater(call(), throwsStateError);
    }
    expect(backend.sent, isEmpty);
    expect(backend.fileOptions, isEmpty);
    expect(starting.observed, isEmpty);
  });

  testWidgets('rejected seek keeps EOF and the last position', (tester) async {
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(42),
    );
    player.state = player.state.copyWith(
      completed: true,
      position: const Duration(seconds: 22),
    );
    await expectLater(
      player.seek(const Duration(seconds: 5)),
      throwsStateError,
    );
    expect(player.state.completed, isTrue);
    backend.result = 0;
    final seek = expectLater(
      player.seek(const Duration(seconds: 8)),
      throwsStateError,
    );
    await tester.pump();
    await reply(backend.sent.last, error: -1);
    await seek;
    expect(player.state.completed, isTrue);
    expect(player.state.position, const Duration(seconds: 22));
    final retry = player.seek(const Duration(seconds: 3));
    await tester.pump();
    await reply(backend.sent.last);
    await retry;
    expect(player.state.completed, isFalse);
  });

  test('a failed rewind does not announce a replay', () async {
    for (final replay in [player.play, player.playOrPause]) {
      player.state = player.state.copyWith(completed: true, playing: false);
      await expectLater(replay(), throwsStateError);
      expect(player.state.completed, isTrue);
      expect(player.state.playing, isFalse);
    }
  });

  test('replay honors clip bounds without reusing a resume offset', () async {
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(async: false),
      mpv: backend,
      ctx: Pointer.fromAddress(42),
    );
    final commands = <String>[];
    backend.onCommand = (argv) => commands.add(
      '${argv[0].cast<Utf8>().toDartString()} ${argv[1].cast<Utf8>().toDartString()}',
    );
    const uri = 'https://synthetic.invalid/clip.mp4';
    final episode = Media(uri, start: const Duration(milliseconds: 2150));
    final clip = episode.copyWith(end: const Duration(seconds: 5));
    for (final media in [clip, episode]) {
      player.current = [media];
      player.state = player.state.copyWith(completed: true, playing: false);
      await player.play();
      player.state = player.state.copyWith(completed: true, playing: false);
      await player.playOrPause();
      expect(player.state.playing, isTrue);
      expect(player.state.completed, isFalse);
    }
    expect(commands, [
      'seek 2.1500',
      'seek 2.1500',
      'seek 0.0000',
      'seek 0.0000',
    ]);
  });

  testWidgets('a stuck frame and command request only one asynchronous stop', (
    tester,
  ) async {
    final worker = Completer<bool>();
    final tracking = _Allocator();
    backend.result = 0;
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(42),
      allocator: tracking,
      probe: () => worker.future,
    );
    player.state = player.state.copyWith(playing: true);
    final probe = expectLater(
      player.hasDecodedVideoFrame(),
      throwsA(isA<TimeoutException>()),
    );
    final command = expectLater(
      player.command(['set', 'wid', '0'], waitForInitialization: false),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump();
    final id = backend.sent.single;
    await tester.pump(const Duration(seconds: 16));
    await Future.wait([probe, command]);
    expect(backend.abandoned, [(42, mpv.mpv_format.MPV_FORMAT_INT64, -1)]);
    expect(player.pendingRequestCount, 2);
    await player.dispose();
    await reply(0, command: false);
    expect(player.state.playing, isFalse);
    await reply(id);
    await tester.pump();
    expect(backend.destroys, 0);
    expect(player.pendingRequestCount, 1);
    worker.complete(true);
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(backend.destroys, 1);
    expect(tracking.active, isEmpty);
  });

  test('only the matching playlist entry owns file options', () async {
    const path = 'https://synthetic.invalid/same.mp4';
    final headers = {'X-Test': 'first'};
    final first = Media(
      path,
      httpHeaders: headers,
      start: const Duration(seconds: 5),
      end: const Duration(seconds: 20),
    );
    headers['X-Test'] = 'changed';
    final second = Media(
      path,
      httpHeaders: {'X-Test': 'second'},
      start: const Duration(seconds: 30),
    );
    final guest = Media(path);
    player.current = [first, second, guest];
    backend.path = path;
    await load();
    expect(backend.fileOptions, {
      'file-local-options/http-header-fields': 'X-Test: first',
      'file-local-options/start': '5.000',
      'file-local-options/end': '20.000',
    });
    backend.fileOptions.clear();
    backend.playlistIndex = 1;
    await load();
    expect(backend.fileOptions, {
      'file-local-options/http-header-fields': 'X-Test: second',
      'file-local-options/start': '30.000',
    });
    backend.fileOptions.clear();
    for (final index in [2, -1, 3]) {
      backend.playlistIndex = index;
      await load();
      expect(backend.fileOptions, isEmpty);
    }
    backend.playlistIndex = 0;
    for (final other in [null, '', '$path?alternate']) {
      backend.path = other;
      await load();
      expect(backend.fileOptions, isEmpty);
    }
    expect(backend.continued, 8);
  });

  test(
    'a late hook cannot take options from another same-address open',
    () async {
      const uri = 'https://synthetic.invalid/late.mp4';
      final first = Media(uri, httpHeaders: {'X-Test': 'first'});
      final second = Media(uri, httpHeaders: {'X-Test': 'second'});
      player.current = [first];
      backend.path = uri;
      final gate = Completer<void>();
      player.onLoadHooks.add(() => gate.future);
      final stale = load();
      player.onLoadHooks.clear();
      player.current = [second];
      gate.complete();
      await stale;
      expect(backend.fileOptions, isEmpty);
      expect(backend.continued, 1);
      await load();
      expect(backend.fileOptions.values, ['X-Test: second']);
      expect(backend.continued, 2);
    },
  );

  test(
    'stop retires the media before a later raw load of the same path',
    () async {
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(async: false),
        mpv: backend,
        ctx: Pointer.fromAddress(42),
      );
      const uri = 'https://synthetic.invalid/stopped.mp4';
      backend.path = uri;
      player.current = [
        Media(uri, httpHeaders: {'X-Test': 'retired'}),
      ];
      await player.stop();
      await load();
      expect(backend.fileOptions, isEmpty);
      await property(
        'playlist-playing-pos',
        mpv.mpv_format.MPV_FORMAT_INT64,
        memory<Int64>()..value = 1,
      );
      expect(player.state.playlist.medias, isEmpty);
      expect(player.state.playlist.index, 0);
    },
  );

  test(
    'Windows local HLS keeps a usable base for relative playlists',
    () {
      expect(
        NativePlayer.nativeFileArgument(r'E:\下载\第 1 集.hls\index.m3u8'),
        'E:/下载/第 1 集.hls/index.m3u8',
      );
      expect(
        NativePlayer.nativeFileArgument('D:/series #1/episode.M3U8'),
        'D:/series #1/episode.M3U8',
      );
      expect(
        NativePlayer.nativeFileArgument(r'E:\QA\episode-1.mp4'),
        r'\\?\E:\QA\episode-1.mp4',
      );
      expect(
        NativePlayer.nativeFileArgument(r'\\media-server\QA\index.m3u8'),
        r'\\media-server\QA\index.m3u8',
      );
    },
    skip: !Platform.isWindows,
  );

  test(
    'Windows native long-path prefix preserves file options',
    () async {
      final item = Media(
        r'E:\QA\episode-1.mp4',
        start: const Duration(milliseconds: 15750),
      );
      player.current = [item];
      backend.path = r'\\?\E:\QA\episode-1.mp4';
      await load();
      expect(backend.fileOptions, {'file-local-options/start': '15.750'});
    },
    skip: !Platform.isWindows,
  );

  test(
    'bitrate history is bounded and headers stay with their media',
    () async {
      final cache = NativePlayer.audioBitrateCache..clear();
      addTearDown(cache.clear);
      final original = Media(
        'https://synthetic.invalid/pinned.mp4',
        extras: {'track': 12},
        httpHeaders: {'X-Test': 'value'},
      );
      Future<void> sample(Media media, double value) async {
        player.state = player.state.copyWith(playlist: Playlist([media]));
        await property(
          'audio-bitrate',
          mpv.mpv_format.MPV_FORMAT_DOUBLE,
          memory<Double>()..value = value,
        );
      }

      await sample(original, 100);
      await sample(original, 200);
      expect(player.state.audioBitrate, 100);
      for (var i = 0; i < 512; i++) {
        await sample(
          Media('https://synthetic.invalid/video-$i.mp4'),
          1000.0 + i,
        );
      }
      expect(cache, hasLength(128));
      expect(cache.containsKey(original.uri), isFalse);
      expect(cache.keys.first, 'https://synthetic.invalid/video-384.mp4');
      final reused = Media(original.uri);
      expect(reused.extras, original.extras);
      expect(reused.httpHeaders, isNull);
      expect(original.copyWith().httpHeaders, original.httpHeaders);
      expect(Media.ref.values, everyElement(isPositive));
      await sample(reused, 300);
      expect(player.state.audioBitrate, 300);
      expect(cache, hasLength(128));
    },
  );

  test(
    'rejected command and property do not leave unrepliable requests',
    () async {
      for (var i = 0; i < 5; ++i) {
        await expectLater(player.command(['stop']), throwsStateError);
        await expectLater(player.pause(), throwsStateError);
      }
      expect(backend.sent, hasLength(10));
      expect(player.pendingRequestCount, 0);
    },
  );

  test('mpv byte array stores size_t immediately after its pointer', () {
    expect(mpv.size_t, Size);
    expect(sizeOf<mpv.mpv_byte_array>(), 2 * sizeOf<IntPtr>());
    final data = memory<mpv.mpv_byte_array>();
    data.ref.data = Pointer.fromAddress(0x23);
    data.ref.size = 0x12345678;
    expect(data.cast<IntPtr>()[0], 0x23);
    expect(data.cast<IntPtr>()[1], 0x12345678);
  });

  test('a noncanonical C int flag cannot trigger a false EOF', () async {
    player.isPlayingStateChangeAllowed = true;
    final flag = memory<Int32>()..value = 257;
    await property('eof-reached', mpv.mpv_format.MPV_FORMAT_FLAG, flag);
    expect(player.state.completed, isFalse);
    flag.value = 1;
    await property('eof-reached', mpv.mpv_format.MPV_FORMAT_FLAG, flag);
    expect(player.state.completed, isTrue);
  });

  test('a video array is not a video map, even if it has keys', () async {
    final node = memory<mpv.mpv_node>();
    node.ref.format = mpv.mpv_format.MPV_FORMAT_NODE_ARRAY;
    final list = memory<mpv.mpv_node_list>();
    node.ref.u.list = list;
    list.ref.num = 1;
    list.ref.keys = memory<Pointer<Int8>>();
    list.ref.keys[0] = 'dw'.toNativeUtf8(allocator: memory).cast();
    list.ref.values = memory<mpv.mpv_node>();
    list.ref.values[0].format = mpv.mpv_format.MPV_FORMAT_INT64;
    list.ref.values[0].u.int64 = 777;
    await property('video-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    expect(player.state.videoParams.dw, isNull);
    node.ref.format = mpv.mpv_format.MPV_FORMAT_NODE_MAP;
    await property('video-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    expect(player.state.videoParams.dw, 777);
  });

  testWidgets(
    'missing native reply must release global lock and keep request',
    (tester) async {
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(),
        mpv: backend,
        ctx: Pointer.fromAddress(42),
      );
      backend.result = 0;
      var timedOut = false;
      final op = player.pause().onError<TimeoutException>((_, _) {
        timedOut = true;
      });
      await tester.pump();
      expect(backend.sent, hasLength(1));
      final requestId = backend.sent.single;
      var acquired = false;
      final next = NativePlayer.lock.synchronized(() {
        acquired = true;
      });
      await tester.pump(const Duration(minutes: 1));
      final lockReleasedBeforeReply = acquired;
      expect(player.pendingRequestCount, 1);
      expect(backend.sent, [requestId, 0]);
      await reply(requestId, command: false);
      await tester.pump();
      await Future.wait([op, next]);
      expect(player.pendingRequestCount, 0);
      expect(lockReleasedBeforeReply, isTrue);
      expect(timedOut, isTrue);
    },
  );

  test(
    'FLAG writes are full C ints and rejection releases allocations',
    () async {
      final tracking = _Allocator();
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(),
        mpv: backend,
        ctx: Pointer.fromAddress(43),
        allocator: tracking,
      );
      backend.onFlag = (flag) {
        expect(tracking.active[flag.address], sizeOf<Int32>());
        expect(flag.cast<Int32>().value, 1);
      };
      await expectLater(player.pause(), throwsStateError);
      expect(backend.sent, hasLength(1));
      expect(tracking.active, isEmpty);
      expect(player.pendingRequestCount, 0);
      expect(player.isQuarantined, isFalse);
    },
  );

  test(
    'sync calls use terminated argv without registering a pending reply',
    () async {
      final tracking = _Allocator();
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(async: false),
        mpv: backend,
        ctx: Pointer.fromAddress(43),
        allocator: tracking,
      );
      final args = List.generate(160, (i) => 'item-$i');
      backend.onCommand = (argv) {
        expect(
          tracking.active[argv.address],
          sizeOf<IntPtr>() * (args.length + 1),
        );
        expect(argv[args.length], nullptr);
        expect(argv[args.length - 1].cast<Utf8>().toDartString(), args.last);
      };
      await player.command(args);
      await player.pause();
      expect(tracking.active, isEmpty);
      expect(player.pendingRequestCount, 0);
    },
  );

  test(
    'failed partial argv allocation leaves no request or native memory',
    () async {
      final tracking = _Allocator()..failAt = 3;
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(),
        mpv: backend,
        ctx: Pointer.fromAddress(43),
        allocator: tracking,
      );
      await expectLater(
        player.command(['set', 'pause', 'yes']),
        throwsStateError,
      );
      expect(backend.sent, isEmpty);
      expect(tracking.active, isEmpty);
      expect(player.pendingRequestCount, 0);
    },
  );

  test('invalid or absent node buffers never drive union reads', () async {
    await player.dispatchEventForTesting(nullptr);
    await property('eof-reached', mpv.mpv_format.MPV_FORMAT_FLAG, nullptr);
    final node = memory<mpv.mpv_node>();
    node.ref.format = mpv.mpv_format.MPV_FORMAT_NODE_MAP;
    await property('audio-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    final list = memory<mpv.mpv_node_list>();
    node.ref.u.list = list;
    list.ref.num = 1;
    await property('video-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    list.ref.keys = memory<Pointer<Int8>>();
    list.ref.values = memory<mpv.mpv_node>();
    list.ref.num = 0x7fffffff;
    await property('audio-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    list.ref.num = 1;
    list.ref.keys[0] = 'channels'.toNativeUtf8(allocator: memory).cast();
    list.ref.values[0].format = mpv.mpv_format.MPV_FORMAT_INT64;
    list.ref.values[0].u.int64 = 2;
    await property('audio-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    expect(player.state.audioParams.channels, isNull);
    list.ref.values[0].format = mpv.mpv_format.MPV_FORMAT_STRING;
    list.ref.values[0].u.string = 'stereo'
        .toNativeUtf8(allocator: memory)
        .cast();
    await property('audio-params', mpv.mpv_format.MPV_FORMAT_NODE, node);
    expect(player.state.audioParams.channels, 'stereo');
    expect(player.state.completed, isFalse);
  });

  testWidgets('late reply retires once and a fresh instance works before it', (
    tester,
  ) async {
    final tracking = _Allocator();
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(43),
      allocator: tracking,
    );
    final destroyed = <int>[];
    player.afterNativeDestroy(() async {
      destroyed.add(1);
      throw StateError('surface cleanup failed');
    });
    player.afterNativeDestroy(() async {
      destroyed.add(2);
    });
    int? releasedHandle;
    var releases = 0;
    player.release.add(() async {
      releasedHandle = await player.handle;
      releases++;
    });
    backend.result = 0;
    final stop = expectLater(player.stop(), throwsA(isA<TimeoutException>()));
    await tester.pump();
    expect(backend.sent, hasLength(1));
    final id = backend.sent.single;
    await tester.pump(const Duration(seconds: 16));
    await stop;
    expect(player.isQuarantined, isTrue);
    expect(backend.aborts, [id]);
    expect(tracking.active, isNotEmpty);
    await expectLater(player.command(['stop']), throwsStateError);
    await player.dispose();
    expect(releases, 0);
    expect(backend.destroys, 0);
    await reply(id, command: false);
    await reply(id + 1);
    await tester.pump();
    expect(player.pendingRequestCount, 1);
    expect(tracking.active, isNotEmpty);
    final next = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(async: false),
      mpv: backend,
      ctx: Pointer.fromAddress(44),
    );
    await next.pause();
    expect(next.isQuarantined, isFalse);
    expect(backend.syncProperties, 1);
    await reply(id);
    await reply(id);
    await tester.pump();
    expect(tracking.active, isEmpty);
    expect(player.pendingRequestCount, 0);
    expect(releases, 1);
    expect(releasedHandle, 43);
    expect(backend.destroys, 0);
    expect(destroyed, isEmpty);
    await tester.pump(const Duration(seconds: 6));
    expect(destroyed, [1, 2]);
    expect(player.ctx, nullptr);
    player.afterNativeDestroy(() async {
      destroyed.add(3);
    });
    await tester.pump();
    expect(destroyed, [1, 2, 3]);
    expect(backend.destroys, 1);
  });
  testWidgets(
    'stalled frame probe relinquishes lock without invalidating its handle',
    (tester) async {
      final worker = Completer<bool>();
      var started = false;
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(),
        mpv: backend,
        ctx: Pointer.fromAddress(45),
        probe: () {
          started = true;
          return worker.future;
        },
      );
      final result = player.hasDecodedVideoFrame().then<Object>(
        (v) => v,
        onError: (Object e) => e,
      );
      await tester.pump();
      expect(started, isTrue);
      var nextAcquired = false;
      final next = NativePlayer.lock.synchronized(() {
        nextAcquired = true;
      });
      await tester.pump(const Duration(minutes: 1));
      final unlocked = nextAcquired;
      if (unlocked) {
        await player.dispose();
        await tester.pump(const Duration(seconds: 6));
        expect(player.pendingRequestCount, 1);
        expect(backend.destroys, 0);
      }
      worker.complete(true);
      await tester.pump();
      await next;
      expect(unlocked, isTrue);
      expect(await result, isA<TimeoutException>());
      expect(player.isQuarantined, isTrue);
      expect(backend.aborts, isEmpty);
      expect(player.pendingRequestCount, 0);
      await tester.pump(const Duration(seconds: 6));
      expect(backend.destroys, 1);
    },
  );
  testWidgets('release gets a live handle even without a stalled frame probe', (
    tester,
  ) async {
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(async: false),
      mpv: backend,
      ctx: Pointer.fromAddress(46),
    );
    int? released;
    var blocked = false;
    player.release.add(() async {
      released = await player.handle;
      try {
        await player.command(['stop']);
      } on AssertionError {
        blocked = true;
      }
    });
    await player.dispose();
    await tester.pump(const Duration(seconds: 6));
    expect(released, 46);
    expect(blocked, isTrue);
    expect(backend.destroys, 1);
    await expectLater(player.handle, throwsA(isA<AssertionError>()));
  });
  testWidgets(
    'a delayed video release keeps its own handle without blocking another player',
    (tester) async {
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(async: false),
        mpv: backend,
        ctx: Pointer.fromAddress(47),
      );
      final delay = Completer<void>();
      int? released;
      player.release.add(() async {
        released = await player.handle;
        await delay.future;
      });
      final retiring = player.dispose();
      await tester.pump();
      expect(released, 47);
      var acquired = false;
      final next = NativePlayer.lock.synchronized(() {
        acquired = true;
      });
      await tester.pump(const Duration(seconds: 16));
      final unlocked = acquired;
      expect(backend.destroys, 0);
      delay.complete();
      await tester.pump();
      await Future.wait([retiring, next]);
      await tester.pump(const Duration(seconds: 6));
      expect(backend.destroys, 1);
      expect(unlocked, isTrue);
    },
  );
  testWidgets('a stalled attachment only quarantines the borrowing player', (
    tester,
  ) async {
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(async: false),
      mpv: backend,
      ctx: Pointer.fromAddress(48),
    )..isVideoControllerAttached = true;
    final closing = expectLater(
      player.dispose(),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump();
    var acquired = false;
    final next = NativePlayer.lock.synchronized(() {
      acquired = true;
    });
    await tester.pump(const Duration(seconds: 20));
    expect(acquired, isTrue);
    await Future.wait([closing, next]);
    expect(backend.destroys, 0);
    expect(player.isQuarantined, isTrue);
    expect(player.pendingRequestCount, 1);
    player.videoControllerCompleter.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(backend.destroys, 1);
    expect(player.pendingRequestCount, 0);
  });

  testWidgets('a paused subscription keeps teardown local to its player', (
    tester,
  ) async {
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(async: false),
      mpv: backend,
      ctx: Pointer.fromAddress(49),
    );
    final sub = player.stream.playing.listen((_) {})..pause();
    final closing = player.dispose();
    await tester.pump();
    var acquired = false;
    final next = NativePlayer.lock.synchronized(() {
      acquired = true;
    });
    await tester.pump(const Duration(seconds: 20));
    final unlocked = acquired;
    expect(backend.destroys, 0);
    sub.resume();
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(unlocked, isTrue);
    expect(backend.destroys, 1);
    await Future.wait([closing, next]);
  });
  testWidgets('timely command and property replies cancel their deadlines', (
    tester,
  ) async {
    backend.result = 0;
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(50),
    );
    final stopping = player.stop();
    for (var i = 0; i < 3; i++) {
      await tester.pump();
      expect(backend.sent, hasLength(i + 1));
      expect(player.pendingRequestCount, 1);
      await reply(backend.sent.last);
    }
    await tester.pump();
    await stopping;
    final pausing = player.pause();
    await tester.pump();
    await reply(backend.sent.last, command: false);
    await tester.pump();
    await pausing;
    await tester.pump(const Duration(minutes: 1));
    expect(player.isQuarantined, isFalse);
    expect(player.pendingRequestCount, 0);
    expect(backend.aborts, isEmpty);
  });

  testWidgets('one handle cannot accumulate more than 128 lock-free requests', (
    tester,
  ) async {
    backend.result = 0;
    player = NativePlayer.forTesting(
      configuration: const PlayerConfiguration(),
      mpv: backend,
      ctx: Pointer.fromAddress(51),
    );
    Future<void> send() =>
        player.command(['set', 'wid', '0'], waitForInitialization: false);
    final work = List.generate(128, (_) => send());
    await expectLater(send(), throwsStateError);
    expect(backend.sent, hasLength(128));
    expect(player.pendingRequestCount, 128);
    for (final id in backend.sent.reversed) {
      await reply(id);
    }
    await tester.pump();
    await Future.wait(work);
    expect(player.pendingRequestCount, 0);
    expect(player.isQuarantined, isFalse);
  });
  group('Windows release fence', () {
    void attach() {
      player = NativePlayer.forTesting(
        configuration: const PlayerConfiguration(async: false),
        mpv: backend,
        ctx: Pointer.fromAddress(52),
      )..isVideoControllerAttached = true;
      player.videoControllerCompleter.complete();
    }

    testWidgets(
      'a failed detach keeps the handle and frees callback references',
      (tester) async {
        attach();
        var destroyed = false;
        int? second;
        player.afterNativeDestroy(() async {
          destroyed = true;
        });
        player.release.add(() => throw StateError('not dispatched'));
        player.release.add(() async {
          second = await player.handle;
        });
        player.onLoadHooks.add(() async {});
        player.onUnloadHooks.add(() async {});
        player.observed['video'] = (_) async {};
        await player.dispose();
        await tester.pump(const Duration(minutes: 1));
        expect(second, 52);
        expect(backend.destroys, 0);
        expect(destroyed, isFalse);
        expect(player.isQuarantined, isTrue);
        expect(player.release, isEmpty);
        expect(player.onLoadHooks, isEmpty);
        expect(player.onUnloadHooks, isEmpty);
        expect(player.observed, isEmpty);
        await expectLater(player.handle, throwsA(isA<AssertionError>()));
      },
    );
    for (final fails in [false, true]) {
      testWidgets('overdue detach waits for real confirmation, fails=$fails', (
        tester,
      ) async {
        attach();
        final gate = Completer<void>();
        var continued = false;
        int? id;
        player.release.add(() async {
          await gate.future;
          id = await player.handle;
          if (fails) throw StateError('detach failed');
        });
        player.release.add(() async {
          continued = true;
        });
        final closing = player.dispose();
        await tester.pump();
        await tester.pump(const Duration(seconds: 16));
        expect(continued, isTrue);
        expect(player.isQuarantined, isTrue);
        expect(backend.destroys, 0);
        await expectLater(player.handle, throwsA(isA<AssertionError>()));
        gate.complete();
        await tester.pump();
        await closing;
        expect(id, 52);
        await tester.pump(const Duration(seconds: 4));
        expect(backend.destroys, 0);
        await tester.pump(const Duration(seconds: 2));
        expect(backend.destroys, fails ? 0 : 1);
      });
    }
  }, skip: !Platform.isWindows);
}

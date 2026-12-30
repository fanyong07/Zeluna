/// This file is a part of media_kit (https://github.com/media-kit/media-kit).
///
/// Copyright © 2021 & onwards, Hitesh Kumar Saini <saini123hitesh@gmail.com>.
/// All rights reserved.
/// Use of this source code is governed by MIT license that can be found in the LICENSE file.
import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:meta/meta.dart';
import 'package:path/path.dart';
import 'package:safe_local_storage/safe_local_storage.dart';
import 'package:synchronized/synchronized.dart';
import 'package:uri_parser/uri_parser.dart';

import 'package:media_kit/ffi/ffi.dart';

import 'package:media_kit/src/models/audio_device.dart';
import 'package:media_kit/src/models/audio_params.dart';
import 'package:media_kit/src/models/media/media.dart';
import 'package:media_kit/src/models/playable.dart';
import 'package:media_kit/src/models/player_log.dart';
import 'package:media_kit/src/models/player_state.dart';
import 'package:media_kit/src/models/playlist_mode.dart';
import 'package:media_kit/src/models/playlist.dart';
import 'package:media_kit/src/models/track.dart';
import 'package:media_kit/src/models/video_params.dart';
import 'package:media_kit/src/player/native/core/fallback_bitrate_handler.dart';
import 'package:media_kit/src/player/native/core/initializer.dart';
import 'package:media_kit/src/player/native/core/native_handle.dart';
import 'package:media_kit/src/player/native/core/native_library.dart';
import 'package:media_kit/src/player/native/core/native_requests.dart';
import 'package:media_kit/src/player/native/utils/native_nodes.dart';
import 'package:media_kit/src/player/native/utils/android_asset_loader.dart';
import 'package:media_kit/src/player/native/utils/android_helper.dart';
import 'package:media_kit/src/player/native/utils/isolates.dart';
import 'package:media_kit/src/player/native/utils/native_reference_holder.dart';
import 'package:media_kit/src/player/native/utils/screenshot.dart';
import 'package:media_kit/src/player/native/utils/temp_file.dart';
import 'package:media_kit/src/player/platform_player.dart';

import 'package:media_kit/generated/libmpv/bindings.dart' as generated;

/// Initializes the native backend for package:media_kit.
void nativeEnsureInitialized({String? libmpv}) {
  AndroidHelper.ensureInitialized();
  NativeLibrary.ensureInitialized(libmpv: libmpv);
  NativeReferenceHolder.ensureInitialized((references) async {
    if (references.isEmpty) {
      return;
    }
    const tag = NativeReferenceHolder.kTag;
    print('$tag Found ${references.length} reference(s).');
    print('$tag Disposing:\n${references.map((e) => e.address).join('\n')}');

    // I can only get quit to work; [mpv_terminate_destroy] causes direct crash.
    final mpv = generated.MPV(DynamicLibrary.open(NativeLibrary.path));
    final cmd = 'quit'.toNativeUtf8();
    try {
      for (final reference in references) {
        mpv.mpv_command_string(reference.cast(), cmd.cast());
      }
    } finally {
      calloc.free(cmd);
    }
  });
}

/// {@template native_player}
///
/// NativePlayer
/// ------------
///
/// Native implementation of [PlatformPlayer].
///
/// {@endtemplate}
class NativePlayer extends PlatformPlayer {
  /// {@macro native_player}
  NativePlayer({required super.configuration})
      : mpv = generated.MPV(DynamicLibrary.open(NativeLibrary.path)) {
    _start();
  }

  Timer? _idleTimer;

  void _start() {
    void failed() {
      if (completer.isCompleted) return;
      _idleTimer = null;
      // Release startup waiters without completing an unobserved Future
      // with an error. The waiting getter checks quarantine on resumption.
      _requests.quarantine();
      completer.complete();
      if (!errorController.isClosed) {
        errorController.add(isCapacityExceeded
            ? _capacityError
            : 'Native player initialization failed');
      }
    }

    future = _create().then<void>((_) {
      // Only start the idle clock once creation, including queueing for the
      // shared lock, has finished. No command owns this readiness signal.
      _idleTimer = Timer(NativeRequests.deadline, failed);
      try {
        configuration.ready?.call();
      } catch (_) {}
    }, onError: (Object error) {
      if (error is NativeHandleUnavailable) _reservations.remove(_ticket);
      failed();
    });
  }

  @visibleForTesting
  NativePlayer.forTesting({
    required super.configuration,
    required this.mpv,
    required this.ctx,
    Allocator allocator = calloc,
    Future<bool> Function()? probe,
    bool initialize = false,
  }) {
    _allocator = allocator;
    _testProbe = probe;
    if (initialize) {
      _start();
    } else {
      completer.complete();
    }
  }

  @visibleForTesting
  Future<void> dispatchEventForTesting(Pointer<generated.mpv_event> event) =>
      _handler(event);

  @visibleForTesting
  int get pendingRequestCount => _requests.count;

  Future<bool> Function()? _testProbe;

  Allocator _allocator = calloc;
  late final _requests = NativeRequests(
    (id) => mpv.mpv_abort_async_command(ctx, id),
    onTimeout: _stopAbandonedPlayback,
    allocator: _allocator,
  );

  // A worker can keep the handle alive long after its UI has gone. Select no
  // file without waiting for the worker or issuing another synchronous call.
  // libmpv copies this property on submission. ID zero has no request waiter.
  void _stopAbandonedPlayback() {
    // Raw loadfile commands can run while the public playlist is empty.
    if (ctx == nullptr || !completer.isCompleted) return;
    try {
      final result = using(
        (arena) => mpv.mpv_set_property_async(
          ctx,
          0,
          'playlist-pos'.toNativeUtf8(allocator: arena).cast(),
          generated.mpv_format.MPV_FORMAT_INT64,
          (arena<Int64>()..value = -1).cast(),
        ),
        _allocator,
      );
      _logError(result, 'abandon playback');
    } catch (_) {
      // A dead backend must not mask the original timeout or retain the lock.
    }
  }

  /// A missing native reply prevents further use of this handle only.
  bool get isQuarantined => _requests.isQuarantined;

  // Isolate-local opaque identities cannot retain a player, controller or page.
  static final _reservations = <Object>{};
  static const _capacityError = 'Native player capacity reached';
  final _ticket = Object();
  bool _capacityExceeded = false;

  /// No handle was allocated because other players still occupy all slots.
  bool get isCapacityExceeded => _capacityExceeded;

  final _nativeDestroyed = Completer<void>();

  /// Last-resort fence for external owners (e.g. a JNI Surface) when an
  /// explicit detach failed. No access to the player is allowed in callback.
  /// A failed release must neither stop other owners nor retry a deleted ref.
  void afterNativeDestroy(Future<void> Function() callback) {
    _nativeDestroyed.future.then((_) => callback()).ignore();
  }

  void _ensureUsable({bool requireHandle = true}) {
    if (disposed) throw AssertionError('[Player] has been disposed');
    if (isQuarantined) {
      throw StateError(
          isCapacityExceeded ? _capacityError : 'Native player quarantined');
    }
    if (requireHandle && ctx == nullptr) {
      throw StateError('Native player not initialized');
    }
  }

  @override
  Future<void> get waitForPlayerInitialization async {
    _ensureUsable(requireHandle: false);
    await super.waitForPlayerInitialization;
    _ensureUsable();
  }

  @override
  Future<void> get waitForVideoControllerInitializationIfAttached {
    if (!isVideoControllerAttached || videoControllerCompleter.isCompleted) {
      return super.waitForVideoControllerInitializationIfAttached;
    }
    // Attachment can still borrow the handle. Retain it until the actual
    // controller completion even when the command waiting on it times out.
    return _requests
        .worker(() => super.waitForVideoControllerInitializationIfAttached);
  }

  // The video plugin looks up the texture by player.handle during release.
  // Only the active callback can retrieve the ID, even after a long await.
  static final _releaseScope = Object();
  final _releaseTokens = <Object>{};
  final _lateReleases = <Future<void>>[];
  bool _releaseFailed = false;

  @override
  Future<void> releaseResource(Future<void> Function() callback) async {
    final token = Object();
    _releaseTokens.add(token);
    // The Windows video output can still own the render context until its
    // callback confirms release. Generic callbacks carry no ownership tag.
    final checkOutput = Platform.isWindows && isVideoControllerAttached;
    Future<void> invoke() async {
      try {
        await runZoned(callback, zoneValues: {_releaseScope: token});
      } catch (_) {
        if (!checkOutput) rethrow;
        _requests.quarantine();
        _releaseFailed = true;
      } finally {
        _releaseTokens.remove(token);
      }
    }

    final done = invoke();
    if (!checkOutput) return done;
    return done.timeout(NativeRequests.deadline, onTimeout: () {
      // Let other callbacks run, but only an actual reply ends the borrow.
      _requests.quarantine();
      _lateReleases.add(done);
    });
  }

  Future<void> _awaitOutput() async {
    if (_lateReleases.isNotEmpty) {
      await Future.wait(_lateReleases);
      _lateReleases.clear();
    }
    if (!_releaseFailed) await Future<void>.delayed(const Duration(seconds: 5));
  }

  Future<void> _retireNative() async {
    try {
      // Detach event delivery even when an output failed to confirm release.
      // A previous event handler can still own borrowed native pointers.
      await Future.wait([Initializer(mpv).dispose(ctx), _awaitOutput()]);
      if (_releaseFailed) return;
      mpv.mpv_terminate_destroy(ctx);
      ctx = nullptr;
      _reservations.remove(_ticket);
      _nativeDestroyed.complete();
    } catch (_) {
      _requests.quarantine();
    }
  }

  /// Disposes the [Player] instance & releases the resources.
  @override
  Future<void> dispose({bool synchronized = true}) async {
    Future<void> releaseResources() async {
      await NativeReferenceHolder.instance.remove(ctx);
      try {
        await super.dispose();
      } finally {
        release.clear();
        onLoadHooks.clear();
        onUnloadHooks.clear();
        observed.clear();
        current = const <Media>[];
      }
      if (ctx == nullptr) {
        _nativeDestroyed.complete();
        return;
      }
      unawaited(_retireNative());
    }

    var ownsRetirement = false;
    Future<void> markDisposed() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      try {
        if (!isQuarantined) {
          await waitForPlayerInitialization;
          await waitForVideoControllerInitializationIfAttached;
          await stop(notify: false, synchronized: false);
        }
      } finally {
        disposed = true;
        ownsRetirement = true;
      }
    }

    try {
      // A rejected start never borrowed a handle. Its streams and callbacks
      // must not queue behind an unrelated player's pending command.
      if (synchronized && !isCapacityExceeded) {
        await lock.synchronized(markDisposed);
      } else {
        await markDisposed();
      }
    } finally {
      // A paused stream or slow texture teardown must not block another
      // player's commands. Once disposed, this handle admits only replies.
      if (ownsRetirement) {
        if (_requests.count == 0) {
          await releaseResources();
        } else {
          _requests.whenDrained(() => unawaited(releaseResources()));
        }
      }
    }
  }

  /// Opens a [Media] or [Playlist] into the [Player].
  /// Passing [play] as `true` starts the playback immediately.
  ///
  /// ```dart
  /// await player.open(Media('asset:///assets/videos/sample.mp4'));
  /// await player.open(Media('file:///C:/Users/Hitesh/Music/Sample.mp3'));
  /// await player.open(
  ///   Playlist(
  ///     [
  ///       Media('file:///C:/Users/Hitesh/Music/Sample.mp3'),
  ///       Media('file:///C:/Users/Hitesh/Video/Sample.mkv'),
  ///       Media('https://www.example.com/sample.mp4'),
  ///       Media('rtsp://www.example.com/live'),
  ///     ],
  ///   ),
  /// );
  /// ```
  ///
  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    bool synchronized = true,
  }) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      final int index;
      final List<Media> playlist = <Media>[];
      if (playable is Media) {
        index = 0;
        playlist.add(playable);
      } else if (playable is Playlist) {
        index = playable.index;
        playlist.addAll(playable.medias);
      } else {
        index = -1;
      }

      // External List<Media>:
      // ---------------------------------------------
      state = state.copyWith(playlist: Playlist(playlist, index: index));
      if (!playlistController.isClosed) {
        playlistController.add(Playlist(playlist, index: index));
      }
      // ---------------------------------------------

      // Restore original state & reset public [PlayerState] & [PlayerStream] values e.g. width=null, height=null, subtitle=['', ''] etc.
      await stop(
        open: true,
        synchronized: false,
      );

      // Until stop completes, any delayed load hook still belongs to the
      // previous playlist, even if both opens use the same address.
      current = playlist;
      // Enter paused state.
      await _setPropertyFlag('pause', true);

      if (playlist.any((media) => media.uri.startsWith('fd://'))) {
        // The fd:// scheme is used to reference content:// URIs on Android.
        // The loadlist command does not support this by default, yielding "Refusing to load potentially unsafe URL from a playlist."
        // So, we fallback to loading each file individually.
        for (int i = 0; i < playlist.length; i++) {
          await _command(
            [
              'loadfile',
              _sanitizeUri(playlist[i].uri),
              'append',
            ],
          );
        }
      } else {
        final file = await TempFile.create();
        final buffer = StringBuffer();
        for (final media in playlist) {
          buffer.writeln(_sanitizeUri(media.uri));
        }
        final list = buffer.toString();

        Future<void> removePlaylist() async {
          await file.delete_();
        }

        try {
          await file.write_(list);
          await _command(['loadlist', file.path, 'append']);
        } finally {
          if (isQuarantined) {
            // loadlist can still be reading the temporary file.
            afterNativeDestroy(removePlaylist);
          } else {
            Future<void>.delayed(const Duration(seconds: 5), removePlaylist)
                .ignore();
          }
        }
      }

      // If [play] is `true`, then exit paused state.
      if (play) {
        isPlayingStateChangeAllowed = true;
        await _setPropertyFlag('pause', false);
        state = state.copyWith(playing: true);
        if (!playingController.isClosed) {
          playingController.add(true);
        }
      }

      // Jump to the specified [index] (in both cases either [play] is `true` or `false`).
      await _setPropertyInt64('playlist-pos', index);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Stops the [Player].
  /// Unloads the current [Media] or [Playlist] from the [Player]. This method is similar to [dispose] but does not release the resources & [Player] is still usable.
  @override
  Future<void> stop({
    bool open = false,
    bool notify = true,
    bool synchronized = true,
  }) async {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      isShuffleEnabled = false;
      isPlayingStateChangeAllowed = false;
      isBufferingStateChangeAllowed = false;

      final commands = [
        ['stop'],
        ['playlist-clear'],
        ['playlist-play-index', 'none'],
      ];
      for (final command in commands) {
        await _command(command);
      }
      current = const <Media>[];

      // Reset the remaining attributes.
      state = PlayerState().copyWith(
        volume: state.volume,
        rate: state.rate,
        pitch: state.pitch,
        playlistMode: state.playlistMode,
        shuffle: isShuffleEnabled,
        audioDevice: state.audioDevice,
        audioDevices: state.audioDevices,
      );
      if (notify) {
        if (!open) {
          // Do not emit PlayerStream.playlist if invoked from [open].
          if (!playlistController.isClosed) {
            playlistController.add(Playlist([]));
          }
        }
        if (!playingController.isClosed) {
          playingController.add(false);
        }
        if (!completedController.isClosed) {
          completedController.add(false);
        }
        if (!positionController.isClosed) {
          positionController.add(Duration.zero);
        }
        if (!durationController.isClosed) {
          durationController.add(Duration.zero);
        }
        // if (!volumeController.isClosed) {
        //   volumeController.add(0.0);
        // }
        // if (!rateController.isClosed) {
        //   rateController.add(0.0);
        // }
        // if (!pitchController.isClosed) {
        //   pitchController.add(0.0);
        // }
        if (!bufferingController.isClosed) {
          bufferingController.add(false);
        }
        if (!bufferController.isClosed) {
          bufferController.add(Duration.zero);
        }
        // if (!playlistModeController.isClosed) {
        //   playlistModeController.add(PlaylistMode.none);
        // }
        if (!shuffleController.isClosed) {
          shuffleController.add(isShuffleEnabled);
        }
        // if (!audioParamsController.isClosed) {
        //   audioParamsController.add(const AudioParams());
        // }
        if (!videoParamsController.isClosed) {
          videoParamsController.add(const VideoParams());
        }
        // if (!audioBitrateController.isClosed) {
        //   audioBitrateController.add(null);
        // }
        // if (!audioDeviceController.isClosed) {
        //   audioDeviceController.add(AudioDevice.auto());
        // }
        // if (!audioDevicesController.isClosed) {
        //   audioDevicesController.add([AudioDevice.auto()]);
        // }
        if (!trackController.isClosed) {
          trackController.add(Track());
        }
        if (!tracksController.isClosed) {
          tracksController.add(Tracks());
        }
        if (!widthController.isClosed) {
          widthController.add(null);
        }
        if (!heightController.isClosed) {
          heightController.add(null);
        }
        if (!subtitleController.isClosed) {
          subtitleController.add(['', '']);
        }
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  Future<void> _resume({bool notify = true}) async {
    if (state.completed) {
      // A different first entry will load with its own file-local options.
      // Do not apply that entry's offset to the file which just ended.
      if (state.playlist.index == 0) {
        final first = current.isEmpty ? null : current.first;
        // Zeluna uses a start without an end for one-time episode resume.
        final start = first?.end == null ? null : first?.start;
        await seek(start ?? Duration.zero, synchronized: false);
      }
      // Seeking from EOF can already unpause libmpv. Explicitly resume
      // instead of toggling it back into pause at the first frame.
      await _setPropertyInt64('playlist-pos', 0);
    }
    await _setPropertyFlag('pause', false);
    if (notify) {
      state = state.copyWith(playing: true);
      if (!playingController.isClosed) {
        playingController.add(true);
      }
    }
    isPlayingStateChangeAllowed = state.playing;
  }

  /// Starts playing the [Player].
  @override
  Future<void> play({bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await _resume();
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Pauses the [Player].
  @override
  Future<void> pause({bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      state = state.copyWith(playing: false);
      if (!playingController.isClosed) {
        playingController.add(false);
      }

      isPlayingStateChangeAllowed = state.playing;
      isBufferingStateChangeAllowed = false;
      await _setPropertyFlag('pause', true);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Cycles between [play] & [pause] states of the [Player].
  @override
  Future<void> playOrPause({
    bool notify = true,
    bool synchronized = true,
  }) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      if (state.completed) {
        await _resume(notify: notify);
        return;
      }
      if (notify) {
        state = state.copyWith(
          playing: !state.playing,
        );
        if (!playingController.isClosed) {
          playingController.add(state.playing);
        }
      }

      isPlayingStateChangeAllowed = state.playing;
      isBufferingStateChangeAllowed = false;

      await _command(['cycle', 'pause']);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Appends a [Media] to the [Player]'s playlist.
  @override
  Future<void> add(Media media, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      // External List<Media>:
      // ---------------------------------------------
      // Force a new List<T> object.
      current = [...current, media];
      final playlist = state.playlist.copyWith(medias: current);
      state = state.copyWith(playlist: playlist);
      if (!playlistController.isClosed) {
        playlistController.add(playlist);
      }
      // ---------------------------------------------

      await _command(['loadfile', _sanitizeUri(media.uri), 'append']);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Removes the [Media] at specified index from the [Player]'s playlist.
  @override
  Future<void> remove(int index, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      int currentIndex = state.playlist.index;

      // If we remove the last item in the playlist while playlist mode is none or single, then playback will stop.
      // In this situation, the playlist doesn't seem to be updated, so we manually update it.
      if (currentIndex == index &&
          current.length - 1 == index &&
          [
            PlaylistMode.none,
            PlaylistMode.single,
          ].contains(state.playlistMode)) {
        currentIndex = current.length - 2 < 0 ? 0 : current.length - 2;
        current = current.sublist(0, current.length - 1);
        state = state.copyWith(
          // Allow playOrPause /w state.completed code-path to play the playlist again.
          completed: true,
          playing: false,
          playlist: state.playlist.copyWith(
            medias: current,
            index: currentIndex,
          ),
        );
        if (!playingController.isClosed) {
          playingController.add(false);
        }
        if (!completedController.isClosed) {
          completedController.add(true);
        }
        if (!playlistController.isClosed) {
          playlistController.add(state.playlist);
        }
      }
      // If we remove the last item in the playlist while playlist mode is loop, jump to the index 0.
      else if (state.playlist.index == index &&
          current.length - 1 == index &&
          state.playlistMode == PlaylistMode.loop) {
        currentIndex = 0;
        current = current.sublist(0, current.length - 1);
        state = state.copyWith(
          // Allow playOrPause /w state.completed code-path to play the playlist again.
          completed: true,
          playlist: state.playlist.copyWith(
            medias: current,
            index: 0,
          ),
        );
        if (!completedController.isClosed) {
          completedController.add(true);
        }
        if (!playlistController.isClosed) {
          playlistController.add(state.playlist);
        }
      }

      // Default
      else {
        current = [...current]; // Force a new List<T> object.
        current.removeAt(index);

        // If the current index is greater than the removed index, then the current index should be reduced by 1.
        // If the current index is equal or less than the removed index, then the current index should not be changed.
        if (state.playlist.index > index) {
          currentIndex--;
        }

        state = state.copyWith(
          playlist: state.playlist.copyWith(
            medias: current,
            index: currentIndex,
          ),
        );
        if (!playlistController.isClosed) {
          playlistController.add(state.playlist);
        }
      }

      await _command(['playlist-remove', index.toString()]);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Jumps to next [Media] in the [Player]'s playlist.
  @override
  Future<void> next({bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      // Do nothing if currently present at the first or last index & playlist mode is [PlaylistMode.none] or [PlaylistMode.single].
      if ([
            PlaylistMode.none,
            PlaylistMode.single,
          ].contains(state.playlistMode) &&
          state.playlist.index == state.playlist.medias.length - 1) {
        return;
      }

      await play(synchronized: false);
      await _command(['playlist-next']);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Jumps to previous [Media] in the [Player]'s playlist.
  @override
  Future<void> previous({bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      // Do nothing if currently present at the first or last index & playlist mode is [PlaylistMode.none] or [PlaylistMode.single].
      if ([
            PlaylistMode.none,
            PlaylistMode.single,
          ].contains(state.playlistMode) &&
          state.playlist.index == 0) {
        return;
      }

      await play(synchronized: false);
      await _command(['playlist-prev']);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Jumps to specified [Media]'s index in the [Player]'s playlist.
  @override
  Future<void> jump(int index, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await play(synchronized: false);
      await _setPropertyInt64('playlist-pos', index);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Moves the playlist [Media] at [from], so that it takes the place of the [Media] [to].
  @override
  Future<void> move(int from, int to, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      // External List<Media>:
      // ---------------------------------------------
      final map = SplayTreeMap<double, Media>.from(
        current.asMap().map((key, value) => MapEntry(key * 1.0, value)),
      );
      final item = map.remove(from * 1.0);
      if (item != null) {
        map[to - 0.5] = item;
      }
      final values = map.values.toList();
      current = values;
      final playlist = state.playlist.copyWith(medias: current);
      state = state.copyWith(playlist: playlist);
      if (!playlistController.isClosed) {
        playlistController.add(playlist);
      }

      // ---------------------------------------------

      await _command(['playlist-move', from.toString(), to.toString()]);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Seeks the currently playing [Media] in the [Player] by specified [Duration].
  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }

      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await _command([
        'seek',
        (duration.inMilliseconds / 1000).toStringAsFixed(4),
        'absolute'
      ]);

      // It is self explanatory that PlayerState.completed & PlayerStream.completed must enter the false state if seek is called. Typically after EOF.
      // https://github.com/media-kit/media-kit/issues/221
      state = state.copyWith(completed: false);
      if (!completedController.isClosed) {
        completedController.add(false);
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets playlist mode.
  @override
  Future<void> setPlaylistMode(PlaylistMode playlistMode,
      {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      switch (playlistMode) {
        case PlaylistMode.none:
          {
            await _setPropertyString('loop-file', 'no');
            await _setPropertyString('loop-playlist', 'no');
            break;
          }
        case PlaylistMode.single:
          {
            await _setPropertyString('loop-file', 'yes');
            await _setPropertyString('loop-playlist', 'no');
            break;
          }
        case PlaylistMode.loop:
          {
            await _setPropertyString('loop-file', 'no');
            await _setPropertyString('loop-playlist', 'yes');
            break;
          }
      }

      state = state.copyWith(playlistMode: playlistMode);
      if (!playlistModeController.isClosed) {
        playlistModeController.add(playlistMode);
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the playback volume of the [Player]. Defaults to `100.0`.
  @override
  Future<void> setVolume(double volume, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await _setPropertyDouble('volume', volume);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the playback rate of the [Player]. Defaults to `1.0`.
  @override
  Future<void> setRate(double rate, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      if (rate <= 0.0) {
        throw ArgumentError.value(
          rate,
          'rate',
          'Must be greater than 0.0',
        );
      }

      if (configuration.pitch) {
        // Pitch shift control is enabled.

        state = state.copyWith(rate: rate);
        if (!rateController.isClosed) {
          rateController.add(state.rate);
        }
        // Apparently, using scaletempo:scale actually controls the playback rate as intended after setting audio-pitch-correction as FALSE.
        // speed on the other hand, changes the pitch when audio-pitch-correction is set to FALSE.
        // Since, it also alters the actual [speed], the scaletempo:scale is divided by the same value of [pitch] to compensate the speed change.
        await _setPropertyFlag('audio-pitch-correction', false);
        // Divide by [state.pitch] to compensate the speed change caused by pitch shift.
        await _setPropertyString('af',
            'scaletempo:scale=${(state.rate / state.pitch).toStringAsFixed(8)}');
      } else {
        // Pitch shift control is disabled.

        state = state.copyWith(rate: rate);
        if (!rateController.isClosed) {
          rateController.add(state.rate);
        }
        await _setPropertyDouble('speed', rate);
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the relative pitch of the [Player]. Defaults to `1.0`.
  @override
  Future<void> setPitch(double pitch, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      if (configuration.pitch) {
        if (pitch <= 0.0) {
          throw ArgumentError.value(
            pitch,
            'pitch',
            'Must be greater than 0.0',
          );
        }

        // Pitch shift control is enabled.

        state = state.copyWith(pitch: pitch);
        if (!pitchController.isClosed) {
          pitchController.add(state.pitch);
        }
        // Apparently, using scaletempo:scale actually controls the playback rate as intended after setting audio-pitch-correction as FALSE.
        // speed on the other hand, changes the pitch when audio-pitch-correction is set to FALSE.
        // Since, it also alters the actual [speed], the scaletempo:scale is divided by the same value of [pitch] to compensate the speed change.
        await _setPropertyFlag('audio-pitch-correction', false);
        await _setPropertyDouble('speed', pitch);
        // Divide by [state.pitch] to compensate the speed change caused by pitch shift.
        await _setPropertyString('af',
            'scaletempo:scale=${(state.rate / state.pitch).toStringAsFixed(8)}');
      } else {
        // Pitch shift control is disabled.
        throw ArgumentError('[PlayerConfiguration.pitch] is false');
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Enables or disables shuffle for [Player]. Default is `false`.
  @override
  Future<void> setShuffle(bool shuffle, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      if (shuffle == isShuffleEnabled) {
        return;
      }

      // The playlist-(un)shuffle command causes the playlist-playing-pos event to be fired (with still unchanged playlist).
      // This flag is used to prevent an incorrect update to the public state/stream values.
      isPlaylistStateChangeAllowed = false;
      try {
        // Preserve the Media itself. Two entries can have the same path but
        // different owners, headers or playback ranges.
        final before = await _playlistSnapshot();
        final items = <int, Media>{};
        for (var i = 0; i < before.playlist.length; i++) {
          final entry = before.playlist[i];
          if (i >= current.length ||
              !_matchesMedia(current[i], entry.path) ||
              items.containsKey(entry.id)) {
            throw StateError('Native playlist identity unavailable');
          }
          items[entry.id] = current[i];
        }
        _shuffling = items;
        await _command([shuffle ? 'playlist-shuffle' : 'playlist-unshuffle'],
            strict: true);
        final after = await _playlistSnapshot();
        final medias = <Media>[];
        for (final entry in after.playlist) {
          final item = items[entry.id];
          if (item == null || !_matchesMedia(item, entry.path)) {
            throw StateError('Native playlist changed during shuffle');
          }
          medias.add(item);
        }
        isShuffleEnabled = shuffle;
        current = medias;
        final playlist = Playlist(medias, index: after.index);
        state = state.copyWith(playlist: playlist, shuffle: isShuffleEnabled);
        if (!playlistController.isClosed) {
          playlistController.add(playlist);
        }
        if (!shuffleController.isClosed) {
          shuffleController.add(isShuffleEnabled);
        }
      } finally {
        _shuffling = null;
        isPlaylistStateChangeAllowed = true;
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the current [AudioDevice] for audio output.
  ///
  /// * Currently selected [AudioDevice] can be accessed using [state.audioDevice] or [stream.audioDevice].
  /// * The list of currently available [AudioDevice]s can be obtained accessed using [state.audioDevices] or [stream.audioDevices].
  @override
  Future<void> setAudioDevice(AudioDevice audioDevice,
      {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await _setPropertyString('audio-device', audioDevice.name);
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the current [VideoTrack] for video output.
  ///
  /// * Currently selected [VideoTrack] can be accessed using [state.track.video] or [stream.track.video].
  /// * The list of currently available [VideoTrack]s can be obtained accessed using [state.tracks.video] or [stream.tracks.video].
  @override
  Future<void> setVideoTrack(VideoTrack track, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      await _setPropertyString('vid', track.id);
      state = state.copyWith(
        track: state.track.copyWith(
          video: track,
        ),
      );
      if (!trackController.isClosed) {
        trackController.add(state.track);
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the current [AudioTrack] for audio output.
  ///
  /// * Currently selected [AudioTrack] can be accessed using [state.track.audio] or [stream.track.audio].
  /// * The list of currently available [AudioTrack]s can be obtained accessed using [state.tracks.audio] or [stream.tracks.audio].
  /// * External audio track can be loaded using [AudioTrack.uri] constructor.
  ///
  /// ```dart
  /// player.setAudioTrack(
  ///   AudioTrack.uri(
  ///     'https://www.iandevlin.com/html5test/webvtt/v/upc-tobymanley.mp4',
  ///     title: 'English',
  ///     language: 'en',
  ///   ),
  /// );
  /// ```
  ///
  @override
  Future<void> setAudioTrack(AudioTrack track, {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      if (track.uri) {
        await _command(
          [
            'audio-add',
            track.id,
            'select',
            track.title ?? 'external',
            track.language ?? 'auto',
          ],
        );
        state = state.copyWith(
          track: state.track.copyWith(
            audio: track,
          ),
        );
        if (!trackController.isClosed) {
          trackController.add(state.track);
        }
      } else {
        await _setPropertyString('aid', track.id);
        state = state.copyWith(
          track: state.track.copyWith(
            audio: track,
          ),
        );
        if (!trackController.isClosed) {
          trackController.add(state.track);
        }
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Sets the current [SubtitleTrack] for subtitle output.
  ///
  /// * Currently selected [SubtitleTrack] can be accessed using [state.track.subtitle] or [stream.track.subtitle].
  /// * The list of currently available [SubtitleTrack]s can be obtained accessed using [state.tracks.subtitle] or [stream.tracks.subtitle].
  /// * External subtitle track can be loaded using [SubtitleTrack.uri] or [SubtitleTrack.data] constructor.
  ///
  /// ```dart
  /// player.setSubtitleTrack(
  ///   SubtitleTrack.uri(
  ///     'https://www.iandevlin.com/html5test/webvtt/upc-video-subtitles-en.vtt',
  ///     title: 'English',
  ///     language: 'en',
  ///   ),
  /// );
  /// ```
  ///
  @override
  Future<void> setSubtitleTrack(SubtitleTrack track,
      {bool synchronized = true}) {
    Future<void> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;

      // Reset existing Player.state.subtitle & Player.stream.subtitle.
      state = state.copyWith(
        subtitle: const PlayerState().subtitle,
      );
      if (!subtitleController.isClosed) {
        subtitleController.add(state.subtitle);
      }

      if (track.uri || track.data) {
        final String uri;
        if (track.uri) {
          uri = track.id;
        } else if (track.data) {
          // Save the subtitle data to a temporary [File].
          final temp = await TempFile.create();
          await temp.write_(track.id);
          // Delete the temporary [File] upon [dispose].
          release.add(temp.delete_);
          uri = temp.uri.toString();
        } else {
          return;
        }

        await _command(
          [
            'sub-add',
            uri,
            'select',
            track.title ?? 'external',
            track.language ?? 'auto',
          ],
        );
        state = state.copyWith(
          track: state.track.copyWith(
            subtitle: track,
          ),
        );
        if (!trackController.isClosed) {
          trackController.add(state.track);
        }
      } else {
        await _setPropertyString('sid', track.id);
        state = state.copyWith(
          track: state.track.copyWith(
            subtitle: track,
          ),
        );
        if (!trackController.isClosed) {
          trackController.add(state.track);
        }
      }
    }

    if (synchronized) {
      return lock.synchronized(function);
    } else {
      return function();
    }
  }

  /// Takes the snapshot of the current video frame & returns encoded image bytes as [Uint8List].
  ///
  /// The [format] parameter specifies the format of the image to be returned. Supported values are:
  /// * `image/jpeg`: Returns a JPEG encoded image.
  /// * `image/png`: Returns a PNG encoded image.
  /// * `null`: Returns BGRA pixel buffer.
  ///
  /// If [includeLibassSubtitles] is `true` *and* [PlayerConfiguration.libass] is `true`, then the
  /// screenshot will include the on-screen subtitles.
  @override
  Future<Uint8List?> screenshot(
      {String? format = 'image/jpeg',
      bool synchronized = true,
      bool includeLibassSubtitles = false}) async {
    if (format != null && format != 'image/jpeg' && format != 'image/png') {
      throw ArgumentError.value(
        format,
        'format',
        'Supported values are: image/jpeg, image/png, null',
      );
    }
    return _capture(_screenshot,
        format: format,
        includeLibassSubtitles: includeLibassSubtitles,
        synchronized: synchronized);
  }

  /// Local extension exposing a raw BGRA copy and its own native layout.
  Future<DecodedScreenshot?> screenshotWithLayout() => _capture(_rawScreenshot);

  /// Only real decoded-frame evidence crosses the worker boundary here.
  Future<bool> hasDecodedVideoFrame({bool synchronized = true}) =>
      _capture(_hasDecodedVideoFrame,
          synchronized: synchronized, worker: _testProbe);

  // The lock serializes ordinary commands. A stalled worker loses the lock
  // after its deadline but keeps the handle alive until exiting.
  Future<T> _capture<T>(
    T Function(_ScreenshotData) read, {
    String? format,
    bool includeLibassSubtitles = false,
    bool synchronized = true,
    Future<T> Function()? worker,
  }) {
    Future<T> function() async {
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
      _ensureUsable();
      return _requests.worker(worker ??
          () => compute(
                read,
                _ScreenshotData(ctx.address, NativeLibrary.path, format,
                    includeLibassSubtitles),
              ));
    }

    return synchronized ? lock.synchronized(function) : function();
  }

  /// Internal platform specific identifier for this [Player] instance.
  ///
  /// Since, [int] is a primitive type, it can be used to pass this [Player] instance to native code without directly depending upon this library.
  ///
  @override
  Future<int> get handle async {
    if (ctx != nullptr &&
        _releaseTokens.contains(Zone.current[_releaseScope])) {
      return ctx.address;
    }
    await waitForPlayerInitialization;
    return ctx.address;
  }

  /// Sets property for the internal libmpv instance of this [Player].
  /// Please use this method only if you know what you are doing, existing methods in [Player] implementation are suited for the most use cases.
  ///
  /// See:
  /// * https://mpv.io/manual/master/#options
  /// * https://mpv.io/manual/master/#properties
  ///
  Future<void> setProperty(
    String property,
    String value, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) {
      throw AssertionError('[Player] has been disposed');
    }

    if (waitForInitialization) {
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
    }

    _ensureUsable();
    final name = property.toNativeUtf8();
    final data = value.toNativeUtf8();
    mpv.mpv_set_property_string(
      ctx,
      name.cast(),
      data.cast(),
    );
    calloc.free(name);
    calloc.free(data);
  }

  /// Retrieves the value of a property from the internal libmpv instance of this [Player].
  /// Please use this method only if you know what you are doing, existing methods in [Player] implementation are suited for the most use cases.
  ///
  /// See:
  /// * https://mpv.io/manual/master/#options
  /// * https://mpv.io/manual/master/#properties
  ///
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) {
      throw AssertionError('[Player] has been disposed');
    }

    if (waitForInitialization) {
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
      if (disposed) {
        throw AssertionError('[Player] has been disposed');
      }
    }

    _ensureUsable();
    return _propertyString(property) ?? '';
  }

  // The caller owns the name even when mpv has no value. This is common for
  // video-pts during buffering and path during a superseded on_load hook.
  String? _propertyString(String property) {
    final name = property.toNativeUtf8(allocator: calloc);
    try {
      final value = mpv.mpv_get_property_string(ctx, name.cast());
      if (value == nullptr) return null;
      try {
        return value.cast<Utf8>().toDartString();
      } finally {
        mpv.mpv_free(value.cast());
      }
    } finally {
      calloc.free(name);
    }
  }

  /// Observes property for the internal libmpv instance of this [Player].
  /// Please use this method only if you know what you are doing, existing methods in [Player] implementation are suited for the most use cases.
  ///
  /// See:
  /// * https://mpv.io/manual/master/#options
  /// * https://mpv.io/manual/master/#properties
  ///
  Future<void> observeProperty(
    String property,
    Future<void> Function(String) listener, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) {
      throw AssertionError('[Player] has been disposed');
    }

    if (waitForInitialization) {
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
    }

    _ensureUsable();
    if (observed.containsKey(property)) {
      throw ArgumentError.value(
        property,
        'property',
        'Already observed',
      );
    }
    final reply = property.hashCode;
    observed[property] = listener;
    final name = property.toNativeUtf8();
    mpv.mpv_observe_property(
      ctx,
      reply,
      name.cast(),
      generated.mpv_format.MPV_FORMAT_NONE,
    );
    calloc.free(name);
  }

  /// Unobserves property for the internal libmpv instance of this [Player].
  /// Please use this method only if you know what you are doing, existing methods in [Player] implementation are suited for the most use cases.
  ///
  /// See:
  /// * https://mpv.io/manual/master/#options
  /// * https://mpv.io/manual/master/#properties
  ///
  Future<void> unobserveProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) {
      throw AssertionError('[Player] has been disposed');
    }

    if (waitForInitialization) {
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
    }

    _ensureUsable();
    if (!observed.containsKey(property)) {
      throw ArgumentError.value(
        property,
        'property',
        'Not observed',
      );
    }
    final reply = property.hashCode;
    observed.remove(property);
    mpv.mpv_unobserve_property(ctx, reply);
  }

  /// Invokes command for the internal libmpv instance of this [Player].
  /// Please use this method only if you know what you are doing, existing methods in [Player] implementation are suited for the most use cases.
  ///
  /// See:
  /// * https://mpv.io/manual/master/#list-of-input-commands
  ///
  Future<void> command(
    List<String> command, {
    bool waitForInitialization = true,
  }) async {
    if (disposed) {
      throw AssertionError('[Player] has been disposed');
    }

    if (waitForInitialization) {
      await waitForPlayerInitialization;
      await waitForVideoControllerInitializationIfAttached;
    }

    await _command(command, strict: true);
  }

  Future<void> _handler(Pointer<generated.mpv_event> event) async {
    if (event == nullptr || _nativeDestroyed.isCompleted) return;
    final kind = event.ref.event_id;
    if (kind == generated.mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY ||
        kind == generated.mpv_event_id.MPV_EVENT_COMMAND_REPLY) {
      if (kind == generated.mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY &&
          event.ref.reply_userdata == 0 &&
          isQuarantined) {
        if (event.ref.error >= 0) {
          state = state.copyWith(playing: false, buffering: false);
        } else {
          _logError(event.ref.error, 'abandon playback');
        }
        return;
      }
      _requests.reply(event.ref.reply_userdata, event.ref.error,
          command: kind == generated.mpv_event_id.MPV_EVENT_COMMAND_REPLY);
      return;
    }
    // A retiring handle must still acknowledge hooks so commands can finish.
    if (kind == generated.mpv_event_id.MPV_EVENT_HOOK) {
      if (event.ref.data == nullptr) return;
      final hook = event.ref.data.cast<generated.mpv_event_hook>();
      try {
        if (!disposed && !isQuarantined && completer.isCompleted) {
          await _handleHook(nativeText(hook.ref.name));
        }
      } finally {
        mpv.mpv_hook_continue(ctx, hook.ref.id);
      }
      return;
    }
    if (disposed || isQuarantined) return;
    String? propertyName;
    if (kind == generated.mpv_event_id.MPV_EVENT_PROPERTY_CHANGE) {
      if (event.ref.data == nullptr) return;
      final prop = event.ref.data.cast<generated.mpv_event_property>();
      propertyName = nativeText(prop.ref.name);
      if (propertyName == null) return;
      final format = prop.ref.format;
      final data = prop.ref.data;
      if (format != generated.mpv_format.MPV_FORMAT_NONE && data == nullptr) {
        return;
      }
      if (format == generated.mpv_format.MPV_FORMAT_FLAG) {
        final flag = data.cast<Int32>().value;
        if (flag != 0 && flag != 1) return;
      }
      if (format == generated.mpv_format.MPV_FORMAT_DOUBLE &&
          !data.cast<Double>().value.isFinite) {
        return;
      }
      if (propertyName == 'idle-active' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_FLAG) {
        await future;
        // The [Player] has entered the idle state; initialization is complete.
        if (!completer.isCompleted) {
          // Cancel in the event itself, before any ready waiter resumes.
          _idleTimer?.cancel();
          _idleTimer = null;
          completer.complete();
        }
      }
      // Following properties are unrelated to the playback lifecycle. Thus, these can be accessed before initialization is complete.
      // e.g. audio-device & audio-device-list seem to be emitted before idle-active.
      if (propertyName == 'audio-device' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final value = prop.ref.data.cast<generated.mpv_node>();
        if (value.ref.format == generated.mpv_format.MPV_FORMAT_STRING) {
          final name = nativeText(value.ref.u.string);
          if (name == null) return;
          final audioDevice = AudioDevice(name, '');
          state = state.copyWith(audioDevice: audioDevice);
          if (!audioDeviceController.isClosed) {
            audioDeviceController.add(audioDevice);
          }
        }
      }
      if (propertyName == 'audio-device-list' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final value = prop.ref.data.cast<generated.mpv_node>();
        final audioDevices = <AudioDevice>[];
        final list = nodeList(value.ref, map: false);
        if (list != null) {
          for (int i = 0; i < list.num; i++) {
            final device = scalarFields(list.values[i]);
            final name = device?.field<String>('name');
            if (name == null) continue;
            audioDevices.add(
                AudioDevice(name, device?.field<String>('description') ?? ''));
          }
          state = state.copyWith(audioDevices: audioDevices);
          if (!audioDevicesController.isClosed) {
            audioDevicesController.add(audioDevices);
          }
        }
      }
    }

    if (!completer.isCompleted) {
      // Ignore the events which are fired before the initialization.
      return;
    }

    _logError(
      event.ref.error,
      'event:${event.ref.event_id} ${event.ref.data.cast<Uint8>()}',
    );

    if (event.ref.event_id == generated.mpv_event_id.MPV_EVENT_START_FILE) {
      if (isPlayingStateChangeAllowed) {
        state = state.copyWith(
          playing: true,
          completed: false,
        );
        if (!playingController.isClosed) {
          playingController.add(true);
        }
        if (!completedController.isClosed) {
          completedController.add(false);
        }
      }
      state = state.copyWith(buffering: true);
      if (!bufferingController.isClosed) {
        bufferingController.add(true);
      }
    }
    // NOTE: Now, --keep-open=yes is used. Thus, eof-reached property is used instead of this.
    // if (event.ref.event_id == generated.mpv_event_id.MPV_EVENT_END_FILE) {
    //   // Check for mpv_end_file_reason.MPV_END_FILE_REASON_EOF before modifying state.completed.
    //   if (event.ref.data.cast<generated.mpv_event_end_file>().ref.reason == generated.mpv_end_file_reason.MPV_END_FILE_REASON_EOF) {
    //     if (isPlayingStateChangeAllowed) {
    //       state = state.copyWith(
    //         playing: false,
    //         completed: true,
    //       );
    //       if (!playingController.isClosed) {
    //         playingController.add(false);
    //       }
    //       if (!completedController.isClosed) {
    //         completedController.add(true);
    //       }
    //     }
    //   }
    // }
    if (event.ref.event_id ==
        generated.mpv_event_id.MPV_EVENT_PROPERTY_CHANGE) {
      final prop = event.ref.data.cast<generated.mpv_event_property>();
      if (propertyName == 'pause' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_FLAG) {
        final playing = prop.ref.data.cast<Int32>().value == 0;
        if (isPlayingStateChangeAllowed) {
          state = state.copyWith(playing: playing);
          if (!playingController.isClosed) {
            playingController.add(playing);
          }
        }
      }
      if (propertyName == 'core-idle' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_FLAG) {
        // Check for [isBufferingStateChangeAllowed] because `pause` causes `core-idle` to be fired.
        final buffering = prop.ref.data.cast<Int32>().value == 1;
        if (buffering) {
          if (isBufferingStateChangeAllowed) {
            state = state.copyWith(buffering: true);
            if (!bufferingController.isClosed) {
              bufferingController.add(true);
            }
          }
        } else {
          state = state.copyWith(buffering: false);
          if (!bufferingController.isClosed) {
            bufferingController.add(false);
          }
        }
        isBufferingStateChangeAllowed = true;
      }
      if (propertyName == 'paused-for-cache' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_FLAG) {
        final buffering = prop.ref.data.cast<Int32>().value == 1;
        state = state.copyWith(buffering: buffering);
        if (!bufferingController.isClosed) {
          bufferingController.add(buffering);
        }
      }
      if (propertyName == 'demuxer-cache-time' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        final buffer = Duration(
          microseconds: prop.ref.data.cast<Double>().value * 1e6 ~/ 1,
        );
        state = state.copyWith(buffer: buffer);
        if (!bufferController.isClosed) {
          bufferController.add(buffer);
        }
      }
      if (propertyName == 'cache-buffering-state' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        final bufferingPercentage = prop.ref.data.cast<Double>().value;

        state = state.copyWith(bufferingPercentage: bufferingPercentage);
        if (!bufferingPercentageController.isClosed) {
          bufferingPercentageController.add(bufferingPercentage);
        }
      }
      if (propertyName == 'time-pos' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        final position = Duration(
          microseconds: prop.ref.data.cast<Double>().value * 1e6 ~/ 1,
        );
        state = state.copyWith(position: position);
        if (!positionController.isClosed) {
          positionController.add(position);
        }
      }
      if (propertyName == 'duration' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        final duration = Duration(
          microseconds: prop.ref.data.cast<Double>().value * 1e6 ~/ 1,
        );
        state = state.copyWith(duration: duration);
        if (!durationController.isClosed) {
          durationController.add(duration);
        }
        if (state.playlist.index >= 0 &&
            state.playlist.index < state.playlist.medias.length) {
          final uri = state.playlist.medias[state.playlist.index].uri;
          if (FallbackBitrateHandler.supported(uri)) {
            final bitrate = audioBitrateCache[uri] ??
                _rememberBitrate(
                  uri,
                  await FallbackBitrateHandler.calculateBitrate(uri, duration),
                );
            state = state.copyWith(audioBitrate: bitrate);
            if (!audioBitrateController.isClosed) {
              audioBitrateController.add(bitrate);
            }
          }
        }
      }
      if (propertyName == 'playlist-playing-pos' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_INT64 &&
          prop.ref.data != nullptr &&
          isPlaylistStateChangeAllowed) {
        final index = prop.ref.data.cast<Int64>().value;
        final medias = current;

        if (index >= 0 && index < medias.length) {
          final playlist = Playlist(medias, index: index);
          state = state.copyWith(playlist: playlist);
          if (!playlistController.isClosed) {
            playlistController.add(playlist);
          }
        }
      }
      if (propertyName == 'volume' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        final volume = prop.ref.data.cast<Double>().value;
        state = state.copyWith(volume: volume);
        if (!volumeController.isClosed) {
          volumeController.add(volume);
        }
      }
      if (propertyName == 'audio-params' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final params =
            scalarFields(prop.ref.data.cast<generated.mpv_node>().ref);
        if (params == null) return;
        state = state.copyWith(
          audioParams: AudioParams(
            format: params.field<String>('format'),
            sampleRate: params.field<int>('samplerate'),
            channels: params.field<String>('channels'),
            channelCount: params.field<int>('channel-count'),
            hrChannels: params.field<String>('hr-channels'),
          ),
        );
        if (!audioParamsController.isClosed) {
          audioParamsController.add(state.audioParams);
        }
      }
      if (propertyName == 'audio-bitrate' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_DOUBLE) {
        if (state.playlist.index < state.playlist.medias.length &&
            state.playlist.index >= 0) {
          final data = prop.ref.data.cast<Double>().value;
          final uri = state.playlist.medias[state.playlist.index].uri;
          if (!FallbackBitrateHandler.supported(uri)) {
            final bitrate = _rememberBitrate(uri, data);
            if (!audioBitrateController.isClosed &&
                bitrate != state.audioBitrate) {
              audioBitrateController.add(bitrate);
              state = state.copyWith(audioBitrate: bitrate);
            }
          }
        } else {
          if (!audioBitrateController.isClosed) {
            audioBitrateController.add(null);
            state = state.copyWith(audioBitrate: null);
          }
        }
      }
      if (propertyName == 'track-list' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final value = prop.ref.data.cast<generated.mpv_node>();
        final tracks = nodeList(value.ref, map: false);
        if (tracks != null) {
          final video = [VideoTrack.auto(), VideoTrack.no()];
          final audio = [AudioTrack.auto(), AudioTrack.no()];
          final subtitle = [SubtitleTrack.auto(), SubtitleTrack.no()];

          for (int i = 0; i < tracks.num; i++) {
            final fields = scalarFields(tracks.values[i]);
            if (fields == null) continue;
            final id = fields.field<int>('id')?.toString();
            if (id == null) continue;
            final type = fields.field<String>('type');
            final title = fields.field<String>('title');
            final language = fields.field<String>('lang');
            final image = fields.field<bool>('image');
            final albumart = fields.field<bool>('albumart');
            final isDefault = fields.field<bool>('default');
            final codec = fields.field<String>('codec');
            final decoder = fields.field<String>('decoder-desc');
            final w = fields.field<int>('demux-w');
            final h = fields.field<int>('demux-h');
            final channelscount = fields.field<int>('demux-channel-count');
            final channels = fields.field<String>('demux-channels');
            final samplerate = fields.field<int>('demux-samplerate');
            final fps = fields.field<num>('demux-fps')?.toDouble();
            final bitrate = fields.field<int>('demux-bitrate');
            final rotate = fields.field<int>('demux-rotate');
            final par = fields.field<num>('demux-par')?.toDouble();
            final audiochannels = fields.field<int>('audio-channels');
            switch (type) {
              case 'video':
                video.add(
                  VideoTrack(
                    id,
                    title,
                    language,
                    image: image,
                    albumart: albumart,
                    isDefault: isDefault,
                    codec: codec,
                    decoder: decoder,
                    w: w,
                    h: h,
                    channelscount: channelscount,
                    channels: channels,
                    samplerate: samplerate,
                    fps: fps,
                    bitrate: bitrate,
                    rotate: rotate,
                    par: par,
                    audiochannels: audiochannels,
                  ),
                );
                break;
              case 'audio':
                audio.add(
                  AudioTrack(
                    id,
                    title,
                    language,
                    image: image,
                    albumart: albumart,
                    isDefault: isDefault,
                    codec: codec,
                    decoder: decoder,
                    w: w,
                    h: h,
                    channelscount: channelscount,
                    channels: channels,
                    samplerate: samplerate,
                    fps: fps,
                    bitrate: bitrate,
                    rotate: rotate,
                    par: par,
                    audiochannels: audiochannels,
                  ),
                );
                break;
              case 'sub':
                subtitle.add(
                  SubtitleTrack(
                    id,
                    title,
                    language,
                    image: image,
                    albumart: albumart,
                    isDefault: isDefault,
                    codec: codec,
                    decoder: decoder,
                    w: w,
                    h: h,
                    channelscount: channelscount,
                    channels: channels,
                    samplerate: samplerate,
                    fps: fps,
                    bitrate: bitrate,
                    rotate: rotate,
                    par: par,
                    audiochannels: audiochannels,
                  ),
                );
                break;
            }
          }

          state = state.copyWith(
            tracks: Tracks(
              video: video,
              audio: audio,
              subtitle: subtitle,
            ),
          );
          if (!tracksController.isClosed) {
            tracksController.add(state.tracks);
          }
        }
      }
      if (propertyName == 'sub-text' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final value = prop.ref.data.cast<generated.mpv_node>();
        if (value.ref.format == generated.mpv_format.MPV_FORMAT_STRING) {
          final text = nativeText(value.ref.u.string);
          if (text == null) return;
          state = state.copyWith(
            subtitle: [
              text,
              state.subtitle[1],
            ],
          );
          if (!subtitleController.isClosed) {
            subtitleController.add(state.subtitle);
          }
        }
      }
      if (propertyName == 'secondary-sub-text' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final value = prop.ref.data.cast<generated.mpv_node>();
        if (value.ref.format == generated.mpv_format.MPV_FORMAT_STRING) {
          final text = nativeText(value.ref.u.string);
          if (text == null) return;
          state = state.copyWith(
            subtitle: [
              state.subtitle[0],
              text,
            ],
          );
          if (!subtitleController.isClosed) {
            subtitleController.add(state.subtitle);
          }
        }
      }
      if (propertyName == 'eof-reached' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_FLAG) {
        final value = prop.ref.data.cast<Int32>().value == 1;
        if (value) {
          if (isPlayingStateChangeAllowed) {
            state = state.copyWith(
              playing: false,
              completed: true,
            );
            if (!playingController.isClosed) {
              playingController.add(false);
            }
            if (!completedController.isClosed) {
              completedController.add(true);
            }
          }

          state = state.copyWith(
            buffering: false,
            tracks: Tracks(),
            track: Track(),
          );
          if (!bufferingController.isClosed) {
            bufferingController.add(false);
          }
          if (!tracksController.isClosed) {
            tracksController.add(Tracks());
          }
          if (!trackController.isClosed) {
            trackController.add(Track());
          }
        }
      }
      if (propertyName == 'video-params' &&
          prop.ref.format == generated.mpv_format.MPV_FORMAT_NODE) {
        final node = prop.ref.data.cast<generated.mpv_node>().ref;
        final data = scalarFields(node);
        if (data == null) return;
        final params = VideoParams(
          pixelformat: data.field<String>('pixelformat'),
          hwPixelformat: data.field<String>('hw-pixelformat'),
          w: data.field<int>('w'),
          h: data.field<int>('h'),
          dw: data.field<int>('dw'),
          dh: data.field<int>('dh'),
          aspect: data.field<num>('aspect')?.toDouble(),
          par: data.field<num>('par')?.toDouble(),
          colormatrix: data.field<String>('colormatrix'),
          colorlevels: data.field<String>('colorlevels'),
          primaries: data.field<String>('primaries'),
          gamma: data.field<String>('gamma'),
          sigPeak: data.field<num>('sig-peak')?.toDouble(),
          light: data.field<String>('light'),
          chromaLocation: data.field<String>('chroma-location'),
          rotate: data.field<int>('rotate'),
          stereoIn: data.field<String>('stereo-in'),
          averageBpp: data.field<int>('average-bpp'),
          alpha: data.field<String>('alpha'),
        );

        state = state.copyWith(
          videoParams: params,
        );
        if (!videoParamsController.isClosed) {
          videoParamsController.add(params);
        }

        final dw = params.dw;
        final dh = params.dh;
        final rotate = params.rotate ?? 0;
        if (dw is int && dh is int) {
          final int width;
          final int height;
          if (rotate == 0 || rotate == 180) {
            width = dw;
            height = dh;
          } else {
            // width & height are swapped for 90 or 270 degrees rotation.
            width = dh;
            height = dw;
          }
          state = state.copyWith(
            width: width,
            height: height,
          );
          if (!widthController.isClosed) {
            widthController.add(width);
          }
          if (!heightController.isClosed) {
            heightController.add(height);
          }
        }
      }
      if (observed.containsKey(propertyName)) {
        if (prop.ref.format == generated.mpv_format.MPV_FORMAT_NONE) {
          final fn = observed[propertyName];
          if (fn != null) {
            final data = mpv.mpv_get_property_string(ctx, prop.ref.name);
            if (data != nullptr) {
              try {
                await fn.call(data.cast<Utf8>().toDartString());
              } catch (exception, stacktrace) {
                print(exception);
                print(stacktrace);
              }
              mpv.mpv_free(data.cast());
            }
          }
        }
      }
    }
    if (event.ref.event_id == generated.mpv_event_id.MPV_EVENT_LOG_MESSAGE) {
      if (event.ref.data == nullptr) return;
      final eventLogMessage =
          event.ref.data.cast<generated.mpv_event_log_message>().ref;
      final prefix = nativeText(eventLogMessage.prefix)?.trim();
      final level = nativeText(eventLogMessage.level)?.trim();
      final text = nativeText(eventLogMessage.text)?.trim();
      if (prefix == null || level == null || text == null) return;
      if (!logController.isClosed) {
        logController.add(
          PlayerLog(
            prefix: prefix,
            level: level,
            text: text,
          ),
        );
        // --------------------------------------------------
        // Emit error(s) based on the log messages.
        if (level == 'error') {
          if (prefix == 'file') {
            // file:// not found.
            if (!errorController.isClosed) {
              errorController.add(text);
            }
          }
          if (prefix == 'ffmpeg') {
            if (text.startsWith('tcp:')) {
              // http:// error of any kind.
              if (!errorController.isClosed) {
                errorController.add(text);
              }
            }
          }
          if (prefix == 'vd') {
            if (!errorController.isClosed) {
              errorController.add(text);
            }
          }
          if (prefix == 'ad') {
            if (!errorController.isClosed) {
              errorController.add(text);
            }
          }
          if (prefix == 'cplayer') {
            if (!errorController.isClosed) {
              errorController.add(text);
            }
          }
          if (prefix == 'stream') {
            if (!errorController.isClosed) {
              errorController.add(text);
            }
          }
        }
        // --------------------------------------------------
      }
    }
  }

  Map<int, Media>? _shuffling;

  Future<_GetPlaylistResult> _playlistSnapshot() {
    _ensureUsable();
    return _requests.worker(() => compute(
          _getPlaylist,
          _GetPlaylistData(ctx.address, NativeLibrary.path),
        ));
  }

  // Resolve both the playlist position and the exact native path. Never
  // construct a new Media from the URI, which carries no session identity.
  Media? _loadingMedia() {
    if (current.isEmpty) return null;
    return using((arena) {
      final index = arena<Int64>();
      final result = mpv.mpv_get_property(
        ctx,
        'playlist-pos'.toNativeUtf8(allocator: arena).cast(),
        generated.mpv_format.MPV_FORMAT_INT64,
        index.cast(),
      );
      if (result < 0 || index.value < 0 || index.value >= current.length) {
        return null;
      }
      final shuffle = _shuffling;
      final item = shuffle == null
          ? current[index.value]
          : shuffle[int.tryParse(
              _propertyString('playlist/${index.value}/id') ?? '')];
      final path = _propertyString('path');
      if (item == null || path == null || path.isEmpty) return null;
      return _matchesMedia(item, path) ? item : null;
    }, _allocator);
  }

  bool _matchesMedia(Media item, String path) =>
      path == item.uri || path == _sanitizeUri(item.uri);

  // File-local options expire when libmpv unloads that file. Writing a NONE
  // node to the global header option previously left the old headers intact.
  void _applyFileOptions(Media item) {
    using((arena) {
      Pointer<Int8> text(String value) =>
          value.toNativeUtf8(allocator: arena).cast();
      final headers = item.httpHeaders;
      if (headers != null && headers.isNotEmpty) {
        final value = arena<generated.mpv_node>();
        final list = arena<generated.mpv_node_list>();
        value.ref.format = generated.mpv_format.MPV_FORMAT_NODE_ARRAY;
        value.ref.u.list = list;
        list.ref.num = headers.length;
        list.ref.values = arena<generated.mpv_node>(headers.length);
        var i = 0;
        for (final header in headers.entries) {
          final entry = list.ref.values[i++];
          entry.format = generated.mpv_format.MPV_FORMAT_STRING;
          entry.u.string = text('${header.key}: ${header.value}');
        }
        _logError(
          mpv.mpv_set_property(
            ctx,
            text('file-local-options/http-header-fields'),
            generated.mpv_format.MPV_FORMAT_NODE,
            value.cast(),
          ),
          'set media headers',
        );
      }

      void position(String key, Duration? time) {
        if (time == null) return;
        _logError(
          mpv.mpv_set_property_string(
            ctx,
            text('file-local-options/$key'),
            text((time.inMilliseconds / 1000).toStringAsFixed(3)),
          ),
          'set media $key',
        );
      }

      position('start', item.start);
      position('end', item.end);
    }, _allocator);
  }

  Future<void> _handleHook(String? name) async {
    if (name != 'on_load' && name != 'on_unload') return;
    final opening = name == 'on_load';
    final hooks =
        (opening ? onLoadHooks : onUnloadHooks).toList(growable: false);
    try {
      final item = opening ? _loadingMedia() : null;
      for (final hook in hooks) {
        try {
          await hook();
        } catch (_) {
          // Optional callbacks must not prevent mpv_hook_continue.
        }
        if (disposed || isQuarantined) return;
      }
      if (item == null) return;
      if (hooks.isNotEmpty && !identical(item, _loadingMedia())) return;
      _applyFileOptions(item);
    } catch (_) {
      // Never print a media URL or header in a hook error.
      if (!errorController.isClosed) {
        errorController.add('Native media options unavailable');
      }
    }
  }

  Future<void> _create() {
    // Reserve synchronously before another start can queue for the same slot.
    final limit = configuration.nativeHandleLimit;
    if (limit != null) {
      if (_reservations.length >= limit) {
        _capacityExceeded = true;
        _requests.quarantine();
        return Future.error(StateError(_capacityError));
      }
      _reservations.add(_ticket);
    }
    return lock.synchronized(() async {
      // The options which must be set before [MPV.mpv_initialize].
      final options = <String, String>{
        // Set --vid=no by default to prevent redundant video decoding.
        // [VideoController] internally sets --vid=auto upon attachment to enable video rendering & decoding.
        if (!test) 'vid': 'no',
      };

      if (Platform.isAndroid &&
          configuration.libass &&
          configuration.libassAndroidFont != null &&
          configuration.libassAndroidFontName != null) {
        try {
          // On Android, the system fonts cannot be picked up by libass/fontconfig. This makes libass subtitle rendering fail.
          // We save the subtitle font to the application's cache directory and set `config` & `config-dir` to use it.
          final subfont = await AndroidAssetLoader.load(
            join(
              'flutter_assets',
              configuration.libassAndroidFont,
            ),
          );
          if (subfont.isNotEmpty) {
            final directory = dirname(subfont);
            // This asset is bundled as part of `package:media_kit_libs_android_video`.
            // Use it if located inside the application bundle, otherwise no worries.
            options.addAll(
              {
                'config': 'yes',
                'sub-fonts-dir': directory,
                'sub-font': configuration.libassAndroidFontName ?? '',
              },
            );
            print(subfont);
            print(directory);
          }
        } catch (exception, stacktrace) {
          print(exception);
          print(stacktrace);
        }
      }

      ctx = await Initializer(mpv).create(
        _handler,
        options: options,
      );

      // ALL:
      //
      // idle = yes
      // pause = yes
      // keep-open = yes
      // audio-display = no
      // network-timeout = 5
      // scale=bilinear
      // dscale=bilinear
      // dither=no
      // correct-downscaling=no
      // linear-downscaling=no
      // sigmoid-upscaling=no
      // hdr-compute-peak=no
      //
      // ANDROID (Physical Device OR API Level > 25):
      //
      // ao = opensles
      //
      // ANDROID (Emulator AND API Level <= 25):
      //
      // ao = null
      //
      final properties = <String, String>{
        'idle': 'yes',
        'pause': 'yes',
        'keep-open': 'yes',
        'audio-display': 'no',
        'network-timeout': '5',
        // https://github.com/mpv-player/mpv/commit/703f1588803eaa428e09c0e5547b26c0fff476a7
        // https://github.com/mpv-android/mpv-android/commit/9e5c3d8a630290fc41edb8b03aeafa3bc4c45955
        'scale': 'bilinear',
        'dscale': 'bilinear',
        'dither': 'no',
        'cache': 'yes',
        'cache-on-disk': 'yes',
        'hr-seek': 'yes',
        'hr-seek-framedrop': 'no',
        'correct-downscaling': 'no',
        'linear-downscaling': 'no',
        'sigmoid-upscaling': 'no',
        'hdr-compute-peak': 'no',
        if (AndroidHelper.isPhysicalDevice || AndroidHelper.APILevel > 25)
          'ao': 'opensles'
        // Disable audio output on older Android emulators with API Level < 25.
        // OpenSL ES audio output seems to be broken on some of these.
        else if (AndroidHelper.isEmulator && AndroidHelper.APILevel <= 25)
          'ao': 'null',
        'subs-fallback': 'yes',
        'subs-with-matching-audio': 'yes',
      };
      // Other properties based on [PlayerConfiguration].
      properties.addAll(
        {
          if (!configuration.osc) ...{
            'osc': 'no',
            'osd-level': '0',
          },
          'title': configuration.title,
          'demuxer-max-bytes': configuration.bufferSize.toString(),
          'demuxer-max-back-bytes': configuration.bufferSize.toString(),
          if (configuration.vo != null) 'vo': '${configuration.vo}',
          'demuxer-lavf-o': [
            'seg_max_retry=5',
            'strict=experimental',
            'allowed_extensions=ALL',
            'protocol_whitelist=[${configuration.protocolWhitelist.join(',')}]'
          ].join(','),
          'sub-ass': configuration.libass ? 'yes' : 'no',
          'sub-visibility': configuration.libass ? 'yes' : 'no',
          'secondary-sub-visibility': configuration.libass ? 'yes' : 'no',
        },
      );

      if (test) {
        properties['vo'] = 'null';
        properties['ao'] = 'null';
      }

      await Future.wait(properties.entries
          .map((entry) => _setPropertyString(entry.key, entry.value)));

      if (configuration.muted) {
        await _setPropertyDouble('volume', 0);

        state = state.copyWith(volume: 0.0);
        if (!volumeController.isClosed) {
          volumeController.add(0.0);
        }
      }

      // Observe the properties to update the state & feed event stream.
      <String, int>{
        'pause': generated.mpv_format.MPV_FORMAT_FLAG,
        'time-pos': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'duration': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'playlist-playing-pos': generated.mpv_format.MPV_FORMAT_INT64,
        'volume': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'speed': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'core-idle': generated.mpv_format.MPV_FORMAT_FLAG,
        'paused-for-cache': generated.mpv_format.MPV_FORMAT_FLAG,
        'demuxer-cache-time': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'cache-buffering-state': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'audio-params': generated.mpv_format.MPV_FORMAT_NODE,
        'audio-bitrate': generated.mpv_format.MPV_FORMAT_DOUBLE,
        'audio-device': generated.mpv_format.MPV_FORMAT_NODE,
        'audio-device-list': generated.mpv_format.MPV_FORMAT_NODE,
        'video-params': generated.mpv_format.MPV_FORMAT_NODE,
        'track-list': generated.mpv_format.MPV_FORMAT_NODE,
        'eof-reached': generated.mpv_format.MPV_FORMAT_FLAG,
        'idle-active': generated.mpv_format.MPV_FORMAT_FLAG,
        'sub-text': generated.mpv_format.MPV_FORMAT_NODE,
        'secondary-sub-text': generated.mpv_format.MPV_FORMAT_NODE,
      }.forEach(
        (property, format) {
          final reply = property.hashCode;
          final name = property.toNativeUtf8(allocator: calloc);
          try {
            final result =
                mpv.mpv_observe_property(ctx, reply, name.cast(), format);
            if (property == 'idle-active' && result < 0) {
              throw StateError('Native player idle observer rejected');
            }
          } finally {
            calloc.free(name);
          }
        },
      );

      // https://github.com/mpv-player/mpv/blob/e1727553f164181265f71a20106fbd5e34fa08b0/libmpv/client.h#L1410-L1419
      final levels = {
        MPVLogLevel.error: 'error',
        MPVLogLevel.warn: 'warn',
        MPVLogLevel.info: 'info',
        MPVLogLevel.v: 'v',
        MPVLogLevel.debug: 'debug',
        MPVLogLevel.trace: 'trace',
      };
      final level = levels[configuration.logLevel];
      if (level != null) {
        final min = level.toNativeUtf8();
        mpv.mpv_request_log_messages(ctx, min.cast());
        calloc.free(min);
      }

      // Add libmpv hooks for supporting custom HTTP headers in [Media].
      final load = 'on_load'.toNativeUtf8();
      final unload = 'on_unload'.toNativeUtf8();
      mpv.mpv_hook_add(ctx, 0, load.cast(), 0);
      mpv.mpv_hook_add(ctx, 0, unload.cast(), 0);
      calloc.free(load);
      calloc.free(unload);

      await NativeReferenceHolder.instance.add(ctx);
    });
  }

  /// Adds an error to the [Player.stream.error].
  void _logError(int code, String? text) {
    if (code < 0 && !logController.isClosed) {
      final message =
          nativeText(mpv.mpv_error_string(code)) ?? 'mpv error $code';
      logController.add(
        PlayerLog(
          prefix: 'media_kit',
          level: 'error',
          text: 'error: $message $text',
        ),
      );
    }
  }

  Future<void> _setProperty(
    String name,
    int format,
    Pointer<Void> Function(Arena) encode,
  ) async {
    _ensureUsable();
    final result = await _requests.run(
      command: false,
      asynchronous: configuration.async,
      send: (arena, id) {
        final key = name.toNativeUtf8(allocator: arena).cast<Int8>();
        final data = encode(arena);
        return configuration.async
            ? mpv.mpv_set_property_async(ctx, id, key, format, data)
            : mpv.mpv_set_property(ctx, key, format, data);
      },
    );
    _logError(result, '_setProperty($name, $format)');
    // Initialization includes optional settings that vary by libmpv build.
    if (result < 0 &&
        completer.isCompleted &&
        (name == 'pause' || name == 'playlist-pos')) {
      throw StateError('Native $name failed ($result)');
    }
  }

  Future<void> _setPropertyFlag(String name, bool value) => _setProperty(
        name,
        generated.mpv_format.MPV_FORMAT_FLAG,
        (arena) => (arena<Int32>()..value = value ? 1 : 0).cast(),
      );

  Future<void> _setPropertyDouble(String name, double value) => _setProperty(
        name,
        generated.mpv_format.MPV_FORMAT_DOUBLE,
        (arena) => (arena<Double>()..value = value).cast(),
      );

  Future<void> _setPropertyInt64(String name, int value) => _setProperty(
        name,
        generated.mpv_format.MPV_FORMAT_INT64,
        (arena) => (arena<Int64>()..value = value).cast(),
      );

  Future<void> _setPropertyString(String name, String value) => _setProperty(
        name,
        generated.mpv_format.MPV_FORMAT_STRING,
        (arena) => (arena<Pointer<Utf8>>()
              ..value = value.toNativeUtf8(allocator: arena))
            .cast(),
      );

  Future<void> _command(List<String> args, {bool strict = false}) async {
    _ensureUsable();
    if (args.isEmpty) throw ArgumentError('Empty native command');
    final operation = args.first;
    final result = await _requests.run(
      command: true,
      asynchronous: configuration.async,
      send: (arena, id) {
        final argv = arena<Pointer<Int8>>(args.length + 1);
        for (var i = 0; i < args.length; i++) {
          argv[i] = args[i].toNativeUtf8(allocator: arena).cast();
        }
        argv[args.length] = nullptr;
        return configuration.async
            ? mpv.mpv_command_async(ctx, id, argv)
            : mpv.mpv_command(ctx, argv);
      },
    );
    // Arguments can include signed media URLs. Only log the operation.
    _logError(result, '_command($operation)');
    if (result < 0 &&
        (strict ||
            const {'stop', 'loadfile', 'loadlist', 'seek'}
                .contains(operation))) {
      throw StateError('Native $operation failed ($result)');
    }
  }

  // FFmpeg resolves the children of a local HLS playlist relative to the
  // playlist path. Windows extended syntax (\\?\) makes it lose the drive
  // when joining video/index.m3u8. Keep normal drive paths for these opens.
  @visibleForTesting
  static String nativeFileArgument(String path) {
    if (Platform.isWindows &&
        RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) &&
        path.toLowerCase().endsWith('.m3u8')) {
      return path.replaceAll('\\', '/');
    }
    return addPrefix(path);
  }

  String _sanitizeUri(String uri) {
    // Append \\?\ prefix on Windows to support long file paths.
    final parser = URIParser(uri);
    switch (parser.type) {
      case URIType.file:
        return nativeFileArgument(parser.file!.path);
      case URIType.directory:
        return addPrefix(parser.directory!.path);
      case URIType.network:
        return parser.uri!.toString();
      default:
        return uri;
    }
  }

  /// Generated libmpv C API bindings.
  final generated.MPV mpv;

  /// [Pointer] to [generated.mpv_handle] of this instance.
  Pointer<generated.mpv_handle> ctx = nullptr;

  /// The [Future] to wait for [_create] completion.
  /// This is used to prevent signaling [completer] (from [PlatformPlayer]) before [_create] completes in any hypothetical situation (because `idle-active` may fire before it).
  Future<void>? future;

  /// Whether the [Player] has been disposed. This is used to prevent accessing dangling [ctx] after [dispose].
  bool disposed = false;

  /// A flag to keep track of [setShuffle] calls.
  bool isShuffleEnabled = false;

  /// A flag to prevent changes to [state.playing] due to `loadfile` commands in [open].
  ///
  /// By default, `MPV_EVENT_START_FILE` is fired when a new media source is loaded.
  /// This event modifies the [state.playing] & [stream.playing] to `true`.
  ///
  /// However, the [Player] is in paused state before the media source is loaded.
  /// Thus, [state.playing] should not be changed, unless the user explicitly calls [play] or [playOrPause].
  ///
  /// We set [isPlayingStateChangeAllowed] to `false` at the start of [open] to prevent this unwanted change & set it to `true` at the end of [open].
  /// While [isPlayingStateChangeAllowed] is `false`, any change to [state.playing] & [stream.playing] is ignored.
  bool isPlayingStateChangeAllowed = false;

  /// A flag to prevent changes to [state.buffering] due to `pause` causing `core-idle` to be `true`.
  ///
  /// This is used to prevent [state.buffering] being set to `true` when [pause] or [playOrPause] is called.
  bool isBufferingStateChangeAllowed = true;

  /// A flag to prevent changes to the [state.playlist] due to `playlist-shuffle` or `playlist-unshuffle` in [setShuffle].
  ///
  /// This is used to prevent a duplicate update by the `playlist-playing-pos` event.
  bool isPlaylistStateChangeAllowed = true;

  /// Current loaded [Media] queue.
  List<Media> current = <Media>[];

  /// Currently observed properties through [observeProperty].
  final HashMap<String, Future<void> Function(String)> observed =
      HashMap<String, Future<void> Function(String)>();

  /// The methods which must execute synchronously before playback of a source can begin.
  final List<Future<void> Function()> onLoadHooks = [];

  /// The methods which must execute synchronously before playback of a source can end.
  final List<Future<void> Function()> onUnloadHooks = [];

  /// Synchronization & mutual exclusion between methods of this class.
  static final Lock lock = Lock();

  /// Keep the first reading per normalized Media.uri, independently of
  /// Media's live metadata. Insertion order lets us drop old addresses.
  static final Map<String, double> audioBitrateCache = {};

  static double _rememberBitrate(String uri, double value) {
    final cached = audioBitrateCache[uri];
    if (cached != null) return cached;
    if (audioBitrateCache.length >= 128) {
      audioBitrateCache.remove(audioBitrateCache.keys.first);
    }
    return audioBitrateCache[uri] = value;
  }

  /// Whether the [NativePlayer] is initialized for unit-testing.
  @visibleForTesting
  static bool test = false;
}

// --------------------------------------------------

class _ScreenshotData {
  final int ctx;
  final String lib;
  final String? format;
  final bool includeLibassSubtitles;

  const _ScreenshotData(
    this.ctx,
    this.lib,
    this.format,
    this.includeLibassSubtitles,
  );
}

T? _captureResult<T>(
  _ScreenshotData data,
  T Function(Pointer<generated.mpv_node>) read,
) {
  final mpv = generated.MPV(DynamicLibrary.open(data.lib));
  final ctx = Pointer<generated.mpv_handle>.fromAddress(data.ctx);
  return withScreenshotResult<T>(
    includeLibassSubtitles: data.includeLibassSubtitles,
    command: (args, result) => mpv.mpv_command_ret(ctx, args, result),
    freeNodeContents: mpv.mpv_free_node_contents,
    readResult: read,
  );
}

bool _hasDecodedVideoFrame(_ScreenshotData data) =>
    _captureResult(data, hasDecodedScreenshotFrame) ?? false;

DecodedScreenshot? _rawScreenshot(_ScreenshotData data) =>
    _captureResult<DecodedScreenshot?>(data, copyDecodedScreenshot);

Uint8List? _screenshot(_ScreenshotData data) {
  final format = data.format;
  if (format == null) return _rawScreenshot(data)?.bytes;
  return _captureResult<Uint8List?>(
      data, (node) => encodeDecodedScreenshot(node, format));
}

class _GetPlaylistData {
  final int ctx;
  final String lib;

  const _GetPlaylistData(
    this.ctx,
    this.lib,
  );
}

class _GetPlaylistResult {
  final int index;
  final List<({int id, String path})> playlist;

  const _GetPlaylistResult(
    this.index,
    this.playlist,
  );
}

_GetPlaylistResult _getPlaylist(_GetPlaylistData data) {
  // ---------
  final mpv = generated.MPV(DynamicLibrary.open(data.lib));
  final ctx = Pointer<generated.mpv_handle>.fromAddress(data.ctx);
  // ---------

  final name = 'playlist'.toNativeUtf8(allocator: calloc);
  final value = calloc<generated.mpv_node>();
  var succeeded = false;
  try {
    succeeded = mpv.mpv_get_property(
          ctx,
          name.cast(),
          generated.mpv_format.MPV_FORMAT_NODE,
          value.cast(),
        ) >=
        0;
    final list = succeeded ? nodeList(value.ref, map: false) : null;
    if (list == null) throw StateError('Native playlist unavailable');
    int index = -1;
    final playlist = <({int id, String path})>[];
    for (int i = 0; i < list.num; i++) {
      final fields = scalarFields(list.values[i]);
      final id = fields?.field<int>('id');
      final filename = fields?.field<String>('filename');
      if (id == null || filename == null) {
        throw StateError('Invalid native playlist entry');
      }
      if (fields?.field<bool>('playing') == true) index = i;
      playlist.add((id: id, path: filename));
    }
    return _GetPlaylistResult(index, playlist);
  } finally {
    if (succeeded) mpv.mpv_free_node_contents(value);
    calloc.free(name);
    calloc.free(value);
  }
}

// --------------------------------------------------

// Browser regression checks. Run with the same local server as the subtitle QA:
// flutter build web --no-pub --no-web-resources-cdn -o build/web-frame-qa -t tool/web_stream_player_smoke.dart
// python -m http.server 8765 --bind 127.0.0.1 --directory build/web-frame-qa
// Open the local page. Automation can assert the title WEB_FRAME_QA_PASS.
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:anime/src/player/web_stream_player.dart';
import 'package:flutter/widgets.dart';
import 'package:web/web.dart' as web;

import '../test/fixtures/subtitle_video_fixture.dart';

@JS('HTMLVideoElement.prototype')
external JSObject get _videoApi;

web.HTMLVideoElement? get _video =>
    web.document.querySelector('video') as web.HTMLVideoElement?;

void _check(bool value, String reason) {
  if (!value) throw StateError(reason);
}

Future<void> _until(bool Function() condition, String reason) async {
  final elapsed = Stopwatch()..start();
  while (!condition()) {
    _check(elapsed.elapsed < const Duration(seconds: 6), reason);
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

class _Playback {
  final controller = WebStreamPlayerController();
  var ready = 0;
  var errors = 0;
  var ended = 0;
  Duration? position;

  _Playback(String url, {bool paused = false, int resume = 0}) {
    runApp(
      Directionality(
        textDirection: TextDirection.ltr,
        child: WebStreamPlayer(
          url: url,
          controller: controller,
          playing: !paused,
          position: Duration(seconds: resume),
          volume: 0,
          onReady: () => ready++,
          onPosition: (value) => position = value,
          onError: () => errors++,
          onEnded: () => ended++,
        ),
      ),
    );
  }

  bool get noFrame => ready == 0 && position == null && ended == 0;
}

// A valid, silent WAV has a running media clock and no video frames.
String _audioOnly() {
  const samples = 4800;
  final bytes = Uint8List(44 + samples)..fillRange(44, 44 + samples, 128);
  final wave = ByteData.sublistView(bytes);
  bytes.setAll(0, 'RIFF'.codeUnits);
  bytes.setAll(8, 'WAVEfmt '.codeUnits);
  bytes.setAll(36, 'data'.codeUnits);
  wave
    ..setUint32(4, samples + 36, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, 8000, Endian.little)
    ..setUint32(28, 8000, Endian.little)
    ..setUint16(32, 1, Endian.little)
    ..setUint16(34, 8, Endian.little)
    ..setUint32(40, samples, Endian.little);
  return Uri.dataFromBytes(bytes, mimeType: 'audio/wav').toString();
}

Future<void> _checkPlayback() async {
  final paused = _Playback(subtitleVideoDataUri, paused: true, resume: 7);
  await _until(() => paused.ready == 1 && _video != null, 'paused first frame');
  _check(_video!.paused && _video!.videoWidth > 0, 'paused video frame');
  _check((_video!.currentTime - 7).abs() < .05, 'resume at saved time');
  paused.controller.play();
  await _until(() => (paused.position?.inMilliseconds ?? 0) > 7000, 'resume');
  paused.controller.seek(const Duration(seconds: 12));
  await _until(() => paused.ended == 1, 'normal end');
  _check(paused.ready == 1 && paused.errors == 0, 'one first frame');

  final audio = _Playback(_audioOnly());
  await _until(() => audio.errors == 1, 'reject audio-only response');
  _check(audio.noFrame, 'audio must not advance progress or the episode');
}

Future<void> _checkLateFrames(JSFunction request) async {
  // Delay delivery of real compositor callbacks, including a callback that
  // has already been queued when the source is replaced or the page closes.
  final queued = <VoidCallback>[];
  _videoApi['requestVideoFrameCallback'] =
      ((web.HTMLVideoElement element, JSFunction callback) {
        return request.callAsFunction(
          element,
          ((JSNumber time, JSObject data) {
            queued.add(() => callback.callAsFunction(element, time, data));
          }).toJS,
        );
      }).toJSCaptureThis;
  final old = _Playback(subtitleVideoDataUri);
  await _until(
    () => queued.length == 1 && _video!.currentTime > .35,
    'first frame held',
  );
  _check(old.noFrame, 'clock alone must not prove a frame');
  final element = _video;
  final current = _Playback('$subtitleVideoDataUri#t=0');
  await _until(() => queued.length == 2, 'replacement frame');
  _check(identical(_video, element), 'same element reused on replacement');
  queued.first();
  _check(old.noFrame && current.noFrame, 'old callback ignored');
  queued.last();
  await _until(() => current.position != null, 'current frame and progress');
  _check(current.ready == 1 && current.errors == 0, 'one valid callback');

  final early = _Playback(subtitleVideoDataUri);
  await _until(() => queued.length == 3, 'pre-end frame');
  early.controller.seek(const Duration(seconds: 12));
  await _until(() => early.errors == 1, 'end before a frame');
  queued[2]();
  _check(early.noFrame, 'failed source remains failed');

  queued.clear();
  final disposed = _Playback('$subtitleVideoDataUri#t=0');
  await _until(() => queued.isNotEmpty, 'frame before disposal');
  runApp(const SizedBox.shrink());
  await _until(() => _video == null, 'detached video');
  queued.last();
  _check(
    disposed.noFrame && disposed.errors == 0,
    'no callback after disposal',
  );
}

Future<void> main() async {
  final request = _videoApi['requestVideoFrameCallback'];
  String result;
  try {
    await _checkPlayback();
    if (request != null && request.isA<JSFunction>()) {
      await _checkLateFrames(request as JSFunction);
      _videoApi['requestVideoFrameCallback'] = null;
      await _checkPlayback();
    }
    web.document.title = 'WEB_FRAME_QA_PASS';
    result = 'PASS · video / resume / audio rejection / frame lifecycle';
  } catch (error) {
    web.document.title = 'WEB_FRAME_QA_FAIL';
    result = 'FAIL · $error';
  } finally {
    _videoApi['requestVideoFrameCallback'] = request;
  }
  runApp(Center(child: Text(result, textDirection: TextDirection.ltr)));
}

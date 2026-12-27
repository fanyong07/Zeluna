import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import '../sources/proxy_session_headers.dart';

bool get supportsWebStreamPlayer => true;

bool shouldUseWebStreamPlayer(String url) => url.startsWith('http');

class WebStreamPlayerController {
  _WebStreamPlayerState? _state;

  void play() => _state?._playFromUserGesture();

  void pause() => _state?._pauseFromUserGesture();

  void seek(Duration position) => _state?._seekFromUserGesture(position);

  void _attach(_WebStreamPlayerState state) => _state = state;

  void _detach(_WebStreamPlayerState state) {
    if (identical(_state, state)) _state = null;
  }
}

class WebStreamPlayer extends StatefulWidget {
  const WebStreamPlayer({
    super.key,
    required this.url,
    required this.playing,
    required this.volume,
    required this.position,
    this.rate = 1,
    this.headers = const {},
    this.controller,
    this.forceHls = false,
    this.onReady,
    this.onError,
    this.onPosition,
    this.onDuration,
    this.onPlaying,
    this.onEnded,
  });

  final String url;
  final bool playing;
  final double volume;
  final Duration position;
  final double rate;
  final Map<String, String> headers;
  final WebStreamPlayerController? controller;
  final bool forceHls;

  /// The active source has produced its first video frame.
  final VoidCallback? onReady;
  final VoidCallback? onError;
  final ValueChanged<Duration>? onPosition;
  final ValueChanged<Duration>? onDuration;
  final ValueChanged<bool>? onPlaying;
  final VoidCallback? onEnded;

  @override
  State<WebStreamPlayer> createState() => _WebStreamPlayerState();
}

class _WebStreamPlayerState extends State<WebStreamPlayer> {
  // Kept in web/vendor so the first HLS playback never waits on a third-party
  // CDN. web/index.html preloads the same version during application startup.
  static const _hlsScriptAsset = 'vendor/hls-1.5.18.min.js';
  static Completer<void>? _hlsScript;

  late final web.HTMLVideoElement _video;
  late final web.HTMLButtonElement _nativePlayButton;
  JSObject? _hls;
  JSFunction? _hlsErrorHandler;
  var _loadSerial = 0;
  var _sourceSerial = -1;
  var _ready = false;
  var _isHls = false;
  Duration? _pendingSeek;
  int? _frameRequest;
  Timer? _loadTimeout;
  final _subscriptions = <StreamSubscription<web.Event>>[];

  @override
  void initState() {
    super.initState();
    widget.controller?._attach(this);
    _video = web.HTMLVideoElement()
      ..autoplay = false
      ..controls = false
      ..playsInline = true
      ..preload = 'auto';
    _video.volume = widget.volume.clamp(0, 1);
    // load() resets playbackRate to defaultPlaybackRate in browsers.
    _video.defaultPlaybackRate = _safePlaybackRate(widget.rate);
    _video.playbackRate = _safePlaybackRate(widget.rate);
    _video
      ..removeAttribute('controls')
      ..setAttribute(
        'controlsList',
        'nodownload noplaybackrate noremoteplayback',
      )
      ..setAttribute('disablepictureinpicture', 'true')
      ..setAttribute('disableremoteplayback', 'true');
    _video.style
      ..width = '100%'
      ..height = '100%'
      ..backgroundColor = 'black'
      ..objectFit = 'contain'
      ..pointerEvents = 'none';
    _nativePlayButton = web.HTMLButtonElement()
      ..type = 'button'
      ..textContent = '▶';
    _nativePlayButton
      ..setAttribute('aria-label', '播放视频')
      ..setAttribute('title', '播放视频')
      ..setAttribute(
        'onclick',
        'event.stopPropagation();'
            'this.previousElementSibling.play().catch(function(){});',
      );
    _nativePlayButton.style
      ..position = 'absolute'
      ..left = '50%'
      ..top = '50%'
      ..transform = 'translate(-50%, -50%)'
      ..width = '72px'
      ..height = '72px'
      ..border = '1px solid rgba(255,255,255,.7)'
      ..borderRadius = '50%'
      ..backgroundColor = 'rgba(0,0,0,.72)'
      ..color = 'white'
      ..fontSize = '30px'
      ..cursor = 'pointer'
      ..pointerEvents = 'auto'
      ..zIndex = '2';
    _bindEvents();
    unawaited(_load(widget.url));
  }

  @override
  void didUpdateWidget(covariant WebStreamPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller?._detach(this);
      widget.controller?._attach(this);
    }
    _video.volume = widget.volume.clamp(0, 1);
    if (oldWidget.rate != widget.rate) {
      _video.defaultPlaybackRate = _safePlaybackRate(widget.rate);
      _video.playbackRate = _safePlaybackRate(widget.rate);
    }
    if (oldWidget.url != widget.url ||
        !mapEquals(oldWidget.headers, widget.headers) ||
        oldWidget.forceHls != widget.forceHls) {
      unawaited(_load(widget.url));
      return;
    }
    if (widget.playing != oldWidget.playing) {
      if (widget.playing) {
        unawaited(_playIfAllowed());
      } else {
        _video.pause();
      }
    }
    if (oldWidget.position != widget.position &&
        (_pendingSeek != null ||
            (widget.position.inMilliseconds / 1000 - _video.currentTime).abs() >
                1.5)) {
      _seekFromUserGesture(widget.position);
    }
  }

  @override
  void dispose() {
    _loadSerial++;
    _loadTimeout?.cancel();
    widget.controller?._detach(this);
    _cancelFirstFrame();
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    _destroyHls();
    _video.pause();
    _video.removeAttribute('src');
    _video.load();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // A per-source factory would keep a strong reference to every old video
    // in Flutter's global registry, even after its page was disposed.
    return HtmlElementView.fromTagName(
      tagName: 'div',
      onElementCreated: (element) {
        if (!mounted) return;
        final host = element as web.HTMLDivElement;
        host.style
          ..position = 'relative'
          ..width = '100%'
          ..height = '100%'
          ..overflow = 'hidden'
          ..backgroundColor = 'black'
          ..pointerEvents = 'none';
        host
          ..appendChild(_video)
          ..appendChild(_nativePlayButton);
      },
    );
  }

  void _bindEvents() {
    void listen(Stream<web.Event> events, VoidCallback action) {
      _subscriptions.add(
        events.listen((_) {
          if (_isActiveLoad(_sourceSerial)) action();
        }),
      );
    }

    listen(_video.onLoadedMetadata, () {
      final target = _pendingSeek;
      if (target != null) _seekFromUserGesture(target);
    });
    listen(_video.onLoadedData, _tryReady);
    listen(_video.onCanPlay, () {
      // A complete file with audio alone can keep its clock alive for hours.
      // Adaptive streams may append audio before video, so keep waiting there.
      if (!_ready &&
          !_isHls &&
          !_video.seeking &&
          _video.readyState >= web.HTMLMediaElement.HAVE_FUTURE_DATA &&
          _video.duration.isFinite &&
          _video.videoWidth == 0 &&
          _video.videoHeight == 0) {
        _reportLoadError(_sourceSerial);
        return;
      }
      _tryReady();
    });
    listen(_video.onSeeked, _tryReady);
    listen(_video.onTimeUpdate, () {
      if (!_ready) return;
      final position = _video.currentTime;
      if (position.isFinite && position >= 0) {
        widget.onPosition?.call(
          Duration(milliseconds: (position * 1000).round()),
        );
      }
    });
    listen(_video.onError, () {
      if (_video.error != null) _reportLoadError(_sourceSerial);
    });
    listen(_video.onPlay, () {
      if (_video.paused) return;
      _nativePlayButton.style.display = 'none';
      widget.onPlaying?.call(true);
    });
    listen(_video.onPause, () {
      if (!_video.paused) return;
      _nativePlayButton.style.display = 'block';
      widget.onPlaying?.call(false);
    });
    listen(_video.onEnded, () {
      if (!_video.ended) return;
      if (_ready) {
        widget.onEnded?.call();
      } else {
        // An audio-only response must not advance the episode or its history.
        _reportLoadError(_sourceSerial);
      }
    });
  }

  void _watchFirstFrame() {
    if (_pendingSeek != null) return;
    final request = _video.getProperty<JSAny?>(
      'requestVideoFrameCallback'.toJS,
    );
    if (request == null || !request.isA<JSFunction>()) return;
    final serial = _sourceSerial;
    try {
      late final int id;
      id = _video.requestVideoFrameCallback(
        ((num _, JSAny? _) {
          // Cancellation cannot retract a callback already queued by the engine.
          if (!_isActiveLoad(serial) || id != _frameRequest) return;
          _frameRequest = null;
          _tryReady();
        }).toJS,
      );
      _frameRequest = id;
    } catch (_) {
      // Some embedded browsers expose a method that throws NotSupportedError.
      // Keep the loaded-data fallback available.
      _frameRequest = null;
    }
  }

  void _cancelFirstFrame() {
    final id = _frameRequest;
    if (id == null) return;
    _frameRequest = null;
    try {
      _video.cancelVideoFrameCallback(id);
    } catch (_) {
      // Partial implementations can lack cancellation. The ID is invalidated.
    }
  }

  void _tryReady() {
    // A media clock or canplay event alone also works for audio. On older
    // browsers require current frame data and real video dimensions.
    if (_ready ||
        _frameRequest != null ||
        _pendingSeek != null ||
        _video.ended ||
        _video.seeking ||
        _video.readyState < web.HTMLMediaElement.HAVE_CURRENT_DATA ||
        _video.videoWidth <= 0 ||
        _video.videoHeight <= 0) {
      return;
    }
    _loadTimeout?.cancel();
    _loadTimeout = null;
    _ready = true;
    widget.onReady?.call();
    // An autoplay denial can precede the frame. The page ignores pauses
    // during a source reset, so reconcile actual state once ready.
    if (widget.playing && _video.paused) widget.onPlaying?.call(false);
    final duration = _video.duration;
    if (duration.isFinite && duration >= 0) {
      widget.onDuration?.call(
        Duration(milliseconds: (duration * 1000).round()),
      );
    }
  }

  Future<void> _load(String url) async {
    final serial = ++_loadSerial;
    final headers = Map<String, String>.of(widget.headers);
    final forceHls = widget.forceHls;
    _ready = false;
    _sourceSerial = -1;
    _pendingSeek = widget.position > Duration.zero ? widget.position : null;
    _nativePlayButton.style.display = 'block';
    _cancelFirstFrame();
    _loadTimeout?.cancel();
    _loadTimeout = Timer(
      // The page performs a seven-second soft fallback when another line is
      // available. Keep the mounted player alive long enough for a valid but
      // slow HLS source to download its first complete segment.
      const Duration(seconds: 27),
      () => _reportLoadError(serial),
    );
    _destroyHls();
    _video.pause();
    _video.removeAttribute('src');
    _video.load();

    final lower = url.toLowerCase();
    final usesProxy = _usesMediaProxy(url);
    final session = await _createProxySession(url, headers);
    if (!_isActiveLoad(serial)) return;
    if (usesProxy && headers.isNotEmpty && session == null) {
      _reportLoadError(serial);
      return;
    }
    final playbackUrl = _mediaProxyUrl(url, session);
    _isHls =
        forceHls ||
        RegExp(r'\.m3u8(?:$|[?#])').hasMatch(lower) ||
        lower.contains('type=m3u8') ||
        lower.contains('format=m3u8');
    if (_isHls) {
      try {
        await _ensureHlsScript();
        if (!_isActiveLoad(serial)) return;
        if (_isHlsSupported()) {
          final hls = _hls = _newHls();
          _attachHlsErrorHandler(hls, serial);
          hls.callMethod('loadSource'.toJS, playbackUrl.toJS);
          hls.callMethod('attachMedia'.toJS, _video);
        }
      } catch (_) {
        if (!_isActiveLoad(serial)) return;
        _destroyHls();
        // Fall back to native HLS below for Safari-like browsers.
      }
      if (_hls == null &&
          _video.canPlayType('application/vnd.apple.mpegurl').isEmpty) {
        _reportLoadError(serial);
        return;
      }
    }

    if (!_isActiveLoad(serial)) return;
    _sourceSerial = serial;
    if (_hls == null) {
      _video.src = playbackUrl;
      _video.load();
    }
    _watchFirstFrame();
    if (widget.playing) await _playIfAllowed();
  }

  Future<void> _playIfAllowed() async {
    final serial = _sourceSerial;
    if (!_isActiveLoad(serial)) return;
    try {
      await _video.play().toDart;
    } catch (_) {
      // Browsers commonly reject autoplay with audio after the asynchronous
      // source lookup has consumed the original user gesture. That is not a
      // broken media URL: keep the video mounted and let the user press play.
      if (_isActiveLoad(serial) && _ready && _video.paused) {
        widget.onPlaying?.call(false);
      }
    }
  }

  void _playFromUserGesture() {
    unawaited(_playIfAllowed());
  }

  void _pauseFromUserGesture() {
    _video.pause();
  }

  void _seekFromUserGesture(Duration position) {
    if (_video.readyState < web.HTMLMediaElement.HAVE_METADATA) {
      _pendingSeek = position;
      return;
    }
    _pendingSeek = null;
    _video.currentTime = position.inMilliseconds / 1000;
    if (!_ready && _isActiveLoad(_sourceSerial)) {
      _cancelFirstFrame();
      _watchFirstFrame();
    }
  }

  Future<void> _ensureHlsScript() {
    final existing = _hlsScript;
    if (existing != null) return existing.future;
    final completer = Completer<void>();
    _hlsScript = completer;

    if (_hlsGlobalExists()) {
      completer.complete();
      return completer.future;
    }

    final script = web.HTMLScriptElement()
      ..src = _hlsScriptAsset
      ..async = true;
    script.setAttribute('data-anime-hls', 'true');
    final timeout = Timer(const Duration(seconds: 10), () {
      if (completer.isCompleted) return;
      if (identical(_hlsScript, completer)) _hlsScript = null;
      script.remove();
      completer.completeError(StateError('hls.js load timed out'));
    });
    script.onLoad.first.then((_) {
      if (!completer.isCompleted) {
        timeout.cancel();
        if (_hlsGlobalExists()) {
          completer.complete();
        } else {
          if (identical(_hlsScript, completer)) _hlsScript = null;
          script.remove();
          completer.completeError(StateError('hls.js did not initialize'));
        }
      }
    });
    script.onError.first.then((_) {
      if (!completer.isCompleted) {
        timeout.cancel();
        if (identical(_hlsScript, completer)) _hlsScript = null;
        script.remove();
        completer.completeError(StateError('hls.js failed to load'));
      }
    });
    web.document.head?.appendChild(script);
    return completer.future;
  }

  bool _hlsGlobalExists() {
    return _hlsConstructor() != null;
  }

  bool _isHlsSupported() {
    final constructor = _hlsConstructor();
    if (constructor == null) return false;
    final function = constructor.getProperty<JSAny?>('isSupported'.toJS);
    if (function == null || !function.isA<JSFunction>()) return false;
    final result = (function as JSFunction).callAsFunction(constructor);
    return result == true.toJS;
  }

  JSObject _newHls() {
    final constructor = _hlsConstructor();
    if (constructor == null) throw StateError('hls.js is unavailable');
    final options = JSObject()
      ..setProperty('enableWorker'.toJS, true.toJS)
      ..setProperty('lowLatencyMode'.toJS, true.toJS)
      // The local media proxy already streams upstream bytes. Let hls.js
      // transmux large TS fragments incrementally instead of waiting for the
      // complete response before it can append the first playable data.
      ..setProperty('progressive'.toJS, true.toJS)
      ..setProperty('capLevelToPlayerSize'.toJS, true.toJS);
    return constructor.callAsConstructor<JSObject>(options);
  }

  JSFunction? _hlsConstructor() {
    final value = web.window.getProperty<JSAny?>('Hls'.toJS);
    if (value == null || !value.isA<JSFunction>()) return null;
    return value as JSFunction;
  }

  JSAny? _hlsErrorEvent() {
    final constructor = _hlsConstructor();
    if (constructor == null) return null;
    final events = constructor.getProperty<JSAny?>('Events'.toJS);
    if (events == null || !events.isA<JSObject>()) return null;
    return (events as JSObject).getProperty<JSAny?>('ERROR'.toJS);
  }

  void _attachHlsErrorHandler(JSObject hls, int serial) {
    final callback = ((JSAny? _, JSAny? data) {
      if (!mounted ||
          serial != _loadSerial ||
          data == null ||
          !data.isA<JSObject>()) {
        return;
      }
      final fatal = (data as JSObject).getProperty<JSAny?>('fatal'.toJS);
      if (fatal == true.toJS) _reportLoadError(serial);
    }).toJS;
    _hlsErrorHandler = callback;
    final errorEvent = _hlsErrorEvent();
    if (errorEvent == null) {
      _hlsErrorHandler = null;
      throw StateError('hls.js error event is unavailable');
    }
    hls.callMethod('on'.toJS, errorEvent, callback);
  }

  Future<String?> _createProxySession(
    String url,
    Map<String, String> headers,
  ) async {
    if (headers.isEmpty || !_usesMediaProxy(url)) return null;
    try {
      final sessionHeaders = sanitizeProxySessionHeaders(headers);
      final response = await http
          .post(
            Uri.base.resolve('/media-proxy/session'),
            headers: const {'Content-Type': 'application/json'},
            body: jsonEncode({'url': url, 'headers': sessionHeaders}),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final decoded = jsonDecode(response.body);
      if (decoded is! Map) return null;
      final token = decoded['token']?.toString().trim() ?? '';
      return token.isEmpty ? null : token;
    } catch (_) {
      return null;
    }
  }

  bool _usesMediaProxy(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !uri.hasScheme ||
        !uri.hasAuthority ||
        (uri.scheme.toLowerCase() != 'http' &&
            uri.scheme.toLowerCase() != 'https')) {
      return false;
    }
    final current = Uri.tryParse(web.window.location.href);
    return current == null ||
        uri.scheme.toLowerCase() != current.scheme.toLowerCase() ||
        uri.host.toLowerCase() != current.host.toLowerCase() ||
        uri.port != current.port;
  }

  String _mediaProxyUrl(String url, String? session) {
    if (!_usesMediaProxy(url)) return url;
    final query = <String, String>{'url': url};
    if (session != null) query['session'] = session;
    return Uri(path: '/media-proxy', queryParameters: query).toString();
  }

  bool _isActiveLoad(int serial) {
    return mounted && serial == _loadSerial;
  }

  void _reportLoadError(int serial) {
    if (!_isActiveLoad(serial)) return;
    _loadSerial++;
    _loadTimeout?.cancel();
    _loadTimeout = null;
    _sourceSerial = -1;
    _cancelFirstFrame();
    _destroyHls();
    _video.pause();
    widget.onError?.call();
  }

  void _destroyHls() {
    final hls = _hls;
    if (hls != null) {
      final errorHandler = _hlsErrorHandler;
      final errorEvent = _hlsErrorEvent();
      if (errorHandler != null && errorEvent != null) {
        try {
          hls.callMethod('off'.toJS, errorEvent, errorHandler);
        } catch (_) {
          // The player may already have torn down itself after a fatal error.
        }
      }
      try {
        hls.callMethod('destroy'.toJS);
      } catch (_) {
        // Keep disposal idempotent even if hls.js is partially initialized.
      }
      _hls = null;
    }
    _hlsErrorHandler = null;
  }
}

double _safePlaybackRate(double value) {
  if (!value.isFinite || value <= 0) return 1;
  return value.clamp(0.25, 4).toDouble();
}

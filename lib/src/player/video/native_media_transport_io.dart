import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';

import '../../core/network/media_request_headers.dart';
import '../../core/network/network_http_client.dart';
import '../../core/network/network_security.dart';
import '../../playback/verified_vod_manifests.dart';
import '../../rules/rule_http_policy.dart';
import 'hls_ad_cleaner.dart';
import 'hls_timeline.dart';
import 'media_transport_failure.dart';
import 'segment_backoff.dart';
import 'verified_media_range.dart';

part 'public_hls_read_ahead.dart';
part 'public_media_worker.dart';
part 'public_media_relay.dart';
part 'public_mp4_index.dart';

/// Native FFmpeg networking can disagree with the verified Dart media probe.
/// Android and Windows share its TLS/DNS path through a per-open local relay.
/// The capability URL and upstream credentials exist only for this open.
class NativeMediaTransport {
  final _indexes = _Mp4Indexes();
  bool get reusedMp4Index => _worker?.stats.reusedMp4Index ?? false;
  void prepareNextIndex(String url, Map<String, String> headers) {
    if (_disposed || !Platform.isWindows) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    unawaited(_indexes.prepare(uri, effectiveMediaRequestHeaders(headers)));
  }

  void cancelNextIndex() => _indexes.cancel();
  NativeMediaBridge? _bridge;
  _PublicMediaWorker? _worker;
  bool get usesPublicWorker => _worker != null;
  bool get receivingMedia => _worker?.stats.receiving ?? false;
  void updateBufferedAhead(Duration ahead) =>
      _worker?.updateBufferedAhead(ahead);
  int get deliveredKiB => _worker?.stats.deliveredKiB ?? 0;
  bool? get firstSegmentRanged => _worker?.stats.firstRange;
  int get segmentsServed => _worker?.stats.served ?? 0;
  int get segmentsPrepared => _worker?.stats.prepared ?? 0;
  int get reusedManifests => _worker?.stats.reusedManifests ?? 0;
  int get manifestReconnects => _worker?.stats.manifestReconnects ?? 0;
  bool get repeatedRootServed => _worker?.stats.repeatedRootServed ?? false;
  int get segmentRetries => _worker?.stats.retries ?? 0;
  int get segmentRecoveries => _worker?.stats.recovered ?? 0;
  int get resumedRanges => _worker?.stats.resumedRanges ?? 0;
  int get verifiedBreaks =>
      _worker?.stats.verifiedBreaks ?? _bridge?._verifiedBreaks ?? 0;
  int _generation = 0;
  bool _disposed = false;

  static bool _requiresLocalBridge(Map<String, String> headers) {
    for (final key in headers.keys) {
      final lower = key.toLowerCase();
      if (lower == 'cookie' || lower == 'authorization') {
        final value = headers[key]?.trim() ?? '';
        if (value.isNotEmpty) return true;
      }
    }
    return false;
  }

  static bool _hasOriginOrSensitiveHeader(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.value.trim().isEmpty) continue;
      final lower = entry.key.toLowerCase();
      if (lower == 'origin' || isSensitiveNetworkHeader(entry.key)) {
        return true;
      }
    }
    return false;
  }

  // A small set of public catalogues needs the same Origin for the playlist
  // and its children. Only the worker may send it upstream. Never attach it
  // to a loopback request or pass through arbitrary custom headers.
  static bool _publicPageHeaders(Uri source, Map<String, String> headers) {
    if (!source.isScheme('https') ||
        source.userInfo.isNotEmpty ||
        source.hasQuery ||
        source.hasFragment) {
      return false;
    }
    final values = <String, String>{};
    for (final entry in headers.entries) {
      final key = entry.key.toLowerCase();
      if (!const {
            'origin',
            'referer',
            'accept',
            'accept-language',
            'user-agent',
          }.contains(key) ||
          values.containsKey(key)) {
        return false;
      }
      values[key] = entry.value;
    }
    final page = Uri.tryParse(values['referer'] ?? '');
    return page != null &&
        page.isScheme('https') &&
        page.host.isNotEmpty &&
        page.userInfo.isEmpty &&
        !page.hasQuery &&
        !page.hasFragment &&
        page.origin == values['origin'];
  }

  static bool _isHlsResource(Uri uri, String format) {
    final upperFormat = format.trim().toUpperCase();
    if (upperFormat == 'DASH') return false;
    final path = uri.path.toLowerCase();
    if (path.endsWith('.mpd')) return false;
    // Cleaned server playlists have a separate, opt-in segment relay.
    if (path.contains('/api/v3/playlist/')) return false;
    return upperFormat == 'HLS' ||
        upperFormat == 'M3U8' ||
        path.endsWith('.m3u8');
  }

  static Map<String, String> _directMediaHeaders(Map<String, String> headers) {
    final safe = <String, String>{};
    for (final entry in headers.entries) {
      final lower = entry.key.toLowerCase();
      if (lower == 'origin' ||
          lower == 'host' ||
          isSensitiveNetworkHeader(entry.key)) {
        continue;
      }
      safe[entry.key] = entry.value;
    }
    return safe;
  }

  Future<Media> prepare(
    String resource, {
    required Map<String, String> headers,
    String format = '',
    bool publicHttpOnly = false,
    Uri? privateLibraryOrigin,
    bool forceLocalBridge = false,
    bool cleanHlsManifest = true,
    bool readAheadPublicHls = false,
    bool serverVerified = false,
    bool recoverPublicMp4 = false,
    VerifiedVodManifests? verifiedVod,
    bool fromStart = false,
    Duration resumePosition = Duration.zero,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    if (_disposed) throw StateError('Media transport is disposed.');
    cancelNextIndex();
    final generation = ++_generation;
    final previous = _bridge;
    final worker = _worker;
    _bridge = null;
    _worker = null;
    await previous?.dispose();
    await worker?.dispose();
    final uri = Uri.tryParse(resource);
    final effectiveHeaders = effectiveMediaRequestHeaders(headers);
    final supportedPlatform = Platform.isAndroid || Platform.isWindows;
    final isHttp =
        uri != null &&
        const {'http', 'https'}.contains(uri.scheme.toLowerCase());
    final isDash =
        format.trim().toUpperCase() == 'DASH' ||
        (uri != null && uri.path.toLowerCase().endsWith('.mpd'));
    // A private stream uses the credential-aware relay. The optional Windows
    // worker below only receives public requests and safe headers.
    final fullRelay =
        privateLibraryOrigin != null ||
        (supportedPlatform &&
            isHttp &&
            !isDash &&
            (forceLocalBridge || _requiresLocalBridge(effectiveHeaders)));
    // The server returns a no-store playlist, not the media. Keep the
    // server's cuts and fetch its segments with the same bounded Windows
    // reader. Never hand these signed roots to the manifest cache.
    final serverPlaylist =
        serverVerified &&
        readAheadPublicHls &&
        Platform.isWindows &&
        isHttp &&
        uri.isScheme('https') &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        !isDash &&
        uri.path.startsWith('/api/v3/playlist/') &&
        uri.pathSegments.last.isNotEmpty;
    final manifestOnlyRelay =
        !fullRelay &&
        cleanHlsManifest &&
        supportedPlatform &&
        isHttp &&
        (serverPlaylist || _isHlsResource(uri, format)) &&
        !_hasOriginOrSensitiveHeader(effectiveHeaders);
    final pageRelay =
        !fullRelay &&
        cleanHlsManifest &&
        readAheadPublicHls &&
        serverVerified &&
        Platform.isWindows &&
        isHttp &&
        (serverPlaylist || _isHlsResource(uri, format)) &&
        _publicPageHeaders(uri, effectiveHeaders);
    if (_disposed || generation != _generation) {
      throw StateError('Media open was replaced.');
    }
    final publicMp4 =
        recoverPublicMp4 &&
        Platform.isWindows &&
        !fullRelay &&
        isHttp &&
        !isDash &&
        uri.userInfo.isEmpty &&
        !manifestOnlyRelay &&
        !_hasOriginOrSensitiveHeader(effectiveHeaders) &&
        (format.trim().toLowerCase() == 'mp4' ||
            uri.path.toLowerCase().endsWith('.mp4'));
    if (pageRelay ||
        publicMp4 ||
        manifestOnlyRelay && readAheadPublicHls && Platform.isWindows) {
      final session = await _PublicMediaWorker.start(
        uri,
        pageRelay ? effectiveHeaders : _directMediaHeaders(effectiveHeaders),
        publicHttpOnly,
        mp4: publicMp4,
        resumePosition: resumePosition,
        indexes: _indexes,
        verifiedVod: pageRelay || publicMp4 || publicHttpOnly || serverPlaylist
            ? null
            : verifiedVod?.move(uri, effectiveHeaders, fromStart: fromStart),
        onFailure: onFailure,
      );
      if (_disposed || generation != _generation) {
        await session?.dispose();
        throw StateError('Media open was replaced.');
      }
      if (session != null) {
        _worker = session;
        return Media(
          session.uri.toString(),
          httpHeaders: pageRelay
              ? const {}
              : _directMediaHeaders(effectiveHeaders),
        );
      }
    }
    if (!fullRelay && !manifestOnlyRelay) {
      return Media(resource, httpHeaders: effectiveHeaders);
    }
    if (uri == null) throw const FormatException('Invalid media URL.');
    final bridge = await NativeMediaBridge.start(
      uri,
      headers: effectiveHeaders,
      playlist:
          manifestOnlyRelay ||
          const {'HLS', 'M3U8'}.contains(format.trim().toUpperCase()),
      manifestOnly: manifestOnlyRelay,
      publicHttpOnly: publicHttpOnly,
      privateLibraryOrigin: privateLibraryOrigin,
      onFailure: onFailure,
    );
    if (_disposed || generation != _generation) {
      await bridge.dispose();
      throw StateError('Media open was replaced.');
    }
    _bridge = bridge;
    if (manifestOnlyRelay) {
      // No credentials are present; forward non-sensitive headers (User-Agent,
      // Referer) so mpv includes them when fetching direct public .ts segments.
      return Media(
        bridge.uri.toString(),
        httpHeaders: _directMediaHeaders(effectiveHeaders),
      );
    }
    // Never send source credentials to the local HTTP listener.
    return Media(bridge.uri.toString());
  }

  Future<void> dispose() async {
    _disposed = true;
    _indexes.dispose();
    _generation++;
    final bridge = _bridge;
    final worker = _worker;
    _bridge = null;
    _worker = null;
    await bridge?.dispose();
    await worker?.dispose();
  }
}

/// A fixed-capability, loopback-only relay. No arbitrary URL query parameter,
/// directory, cache, account endpoint or public listener is exposed.
class NativeMediaBridge {
  NativeMediaBridge._(
    this._server,
    this._policy,
    this._clientFactory,
    this._onFailure,
    this._privateLibraryOrigin,
    this._originalFileOnly,
    this._manifestOnly,
    this._readAhead,
    this._recoverPublicMp4,
  );

  static const maxPlaylistBytes = 4 * 1024 * 1024;
  static const maxResources = 16384;
  static const maxConcurrentRequests = 12;
  static const _idleTimeout = Duration(seconds: 30);
  final HttpServer _server;
  final bool _originalFileOnly;
  final bool _manifestOnly;
  final bool _readAhead;
  final bool _recoverPublicMp4;
  final Uri? _privateLibraryOrigin;
  _Mp4Opening? _mp4Opening;
  bool _pausePrefetch = false;
  final _healthyBuffer = Stopwatch();
  _Resource? _followingSegment;

  /// Only the decoder knows how much of the programme is already playable.
  /// This hint expires automatically if it pauses or stops sending progress.
  void updateBufferedAhead(Duration ahead) {
    if (ahead >= const Duration(seconds: 40)) {
      _healthyBuffer
        ..reset()
        ..start();
    } else {
      _healthyBuffer.stop();
    }
  }

  int _lateSegments = 0;
  int _readySegments = 0;
  int _verifiedBreaks = 0;
  VerifiedVodManifests? _verifiedVod;
  ({List<int> bytes, String? range})? _openingPlaylist;
  SendPort? _segmentEvents;
  bool _firstSegment = true;
  Duration _resumePosition = Duration.zero;
  int _delivered = 0;
  int _reported = 0;
  final _deliveryInterval = Stopwatch();
  final _readTrialCooldown = Stopwatch();
  final _pending = <_Resource, _AheadRead>{};
  // mpv can request the same VOD twice. Never repeat calibration or change
  // the clock on a second read of an identical manifest within this open.
  ({Digest key, Future<String> result})? _timeline;
  final _backoff = SegmentBackoff();
  int _deferredDenials = 0;
  final void Function(MediaTransportFailure)? _onFailure;

  void _reportTransferError(_Resource resource, Object error) {
    final resume = error is _ResumeHttpFailure ? error : null;
    _reportFailure(
      resource,
      MediaTransportFailure(
        resume == null ? _failureKind(error) : MediaTransportFailureKind.http,
        manifest: resource.playlist || resource.uri.path.endsWith('.m3u8'),
        status: resume?.status,
      ),
      retryAfter: resume?.retryAfter,
    );
  }

  void _reportFailure(
    _Resource resource,
    MediaTransportFailure failure, {
    String? retryAfter,
  }) {
    if (_disposed) return;
    if (resource.segment) {
      _backoff.record(resource.uri, failure, retryAfter: retryAfter);
      // A missing segment affects one point in the film. Wait for a
      // successful ordinary read before resuming the bounded queue. A
      // rejected origin also needs its own cooldown and successful read.
      if (_backoff.isBlocked(resource.uri)) {
        failure = failure.asBlockedSegment();
      }
      _pausePrefetch = true;
      for (final queued in _pending.values) {
        _dropAhead(queued);
      }
      _pending.clear();
    }
    try {
      _onFailure?.call(failure);
    } catch (_) {
      /* Observation cannot break playback. */
    }
  }

  final NetworkRequestPolicy _policy;
  final http.Client Function()? _clientFactory;
  final String _token = base64UrlEncode(
    List.generate(32, (_) => Random.secure().nextInt(256)),
  ).replaceAll('=', '');
  final _resources = <String, _Resource>{};
  final _resourceIds = <String, String>{};
  final _transfers = <_Transfer>{};
  // One lease per active transfer; only completely consumed responses return
  // to this per-open pool. A cancelled request never closes a peer's socket.
  final _idleClients = <http.Client>[];
  bool _disposed = false;
  late final Uri uri;

  /// [clientFactory] replaces only the wire for deterministic tests; URL and
  /// credential policies, redirect handling and byte limits stay enabled.
  static Future<NativeMediaBridge> start(
    Uri source, {
    Duration resumePosition = Duration.zero,
    Map<String, String> headers = const {},
    bool playlist = false,
    bool manifestOnly = false,
    bool readAheadPublicHls = false,
    bool recoverPublicMp4 = false,
    bool publicHttpOnly = false,
    Uri? privateLibraryOrigin,
    http.Client Function()? clientFactory,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    if (privateLibraryOrigin != null && publicHttpOnly) {
      throw const NetworkSecurityException('Incompatible media trust policy.');
    }
    if (manifestOnly && privateLibraryOrigin != null) {
      throw const NetworkSecurityException(
        'Private media libraries cannot use manifest-only mode.',
      );
    }
    final pageRelay =
        readAheadPublicHls &&
        NativeMediaTransport._publicPageHeaders(source, headers);
    if ((readAheadPublicHls || recoverPublicMp4) &&
        (!Platform.isWindows ||
            privateLibraryOrigin != null ||
            source.userInfo.isNotEmpty ||
            !pageRelay &&
                NativeMediaTransport._hasOriginOrSensitiveHeader(headers) ||
            readAheadPublicHls != manifestOnly ||
            (recoverPublicMp4 && (playlist || manifestOnly)))) {
      throw const NetworkSecurityException('Incompatible public media policy.');
    }
    final policy = privateLibraryOrigin != null
        ? NetworkRequestPolicy.privateMediaLibrary(
            origin: privateLibraryOrigin,
            maxResponseBytes: mediaDownloadMaxResponseBytes,
            requestTimeout: _idleTimeout,
            httpsOnly: false,
            allowCrossOriginPublicRedirect: true,
            rejectRedirects: false,
          )
        : NetworkRequestPolicy(
            service: NetworkServiceKind.mediaResource,
            httpsOnly: false,
            allowPrivateNetwork: false,
            maxResponseBytes: mediaDownloadMaxResponseBytes,
            requestTimeout: _idleTimeout,
            // A validated HTTPS hostname may resolve through a device VPN. This
            // does not relax publicHttpOnly's literal-IP or cleartext restrictions.
            allowSyntheticDns: true,
            allowLiteralBenchmarkAddress: !publicHttpOnly,
            rejectRedirects: false,
          );
    policy.ensureUriAllowed(source);
    final safeHeaders = privateLibraryOrigin == null
        ? Map<String, String>.from(headers)
        : headersForNetworkRedirect(privateLibraryOrigin, source, headers);
    policy.ensureHeadersAllowed(source, safeHeaders);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.idleTimeout = _idleTimeout;
    final bridge = NativeMediaBridge._(
      server,
      policy,
      clientFactory,
      onFailure,
      privateLibraryOrigin,
      privateLibraryOrigin != null,
      // Direct child requests would lose Origin. Route every URI through
      // this open's checked client without changing its request identity.
      manifestOnly && !pageRelay,
      readAheadPublicHls,
      recoverPublicMp4,
    );
    bridge._resumePosition = resumePosition;
    bridge.uri = bridge._register(
      source,
      safeHeaders,
      playlist: playlist || manifestOnly,
    );
    server.listen(bridge._handle, onError: (Object _) {});
    return bridge;
  }

  Uri _register(
    Uri target,
    Map<String, String> headers, {
    bool playlist = false,
    bool segment = false,
    String? occurrence,
  }) {
    if (_manifestOnly && !playlist && !(_readAhead && segment)) {
      throw const NetworkSecurityException(
        'Manifest-only bridge does not proxy media segments.',
      );
    }
    final origin = _privateLibraryOrigin;
    final safeHeaders = origin == null
        ? Map<String, String>.from(headers)
        : headersForNetworkRedirect(origin, target, headers);
    _policy.ensureUriAllowed(target);
    _policy.ensureHeadersAllowed(target, safeHeaders);
    final sorted = safeHeaders.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final key = jsonEncode([
      target.toString(),
      playlist,
      segment,
      occurrence,
      {for (final entry in sorted) entry.key: entry.value},
    ]);
    var id = _resourceIds[key];
    if (id == null) {
      if (_resources.length >= maxResources) {
        throw const NetworkSecurityException('Media resource limit reached.');
      }
      id = segment
          ? '${_resources.length}.ts'
          : '${_resources.length}${playlist || target.path.toLowerCase().endsWith('.m3u8') ? '.m3u8' : ''}';
      _resourceIds[key] = id;
      _resources[id] = _Resource(
        target,
        Map.unmodifiable(safeHeaders),
        playlist,
        segment,
      );
    }
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: _server.port,
      pathSegments: [_token, id],
    );
  }

  Future<void> _handle(HttpRequest request) async {
    // Handle peer disconnects even while waiting for upstream headers.
    unawaited(request.response.done.then<void>((_) {}, onError: (Object _) {}));
    final parts = request.uri.pathSegments;
    final resource =
        parts.length == 2 && parts.first == _token && !request.uri.hasQuery
        ? _resources[parts.last]
        : null;
    if (_disposed ||
        resource == null ||
        !const {'GET', 'HEAD'}.contains(request.method) ||
        request.headers.value('origin') != null ||
        request.headers.value('host') != '127.0.0.1:${_server.port}') {
      await _reject(request, 404);
      return;
    }
    if (_transfers.length + _deferredDenials >= maxConcurrentRequests) {
      await _reject(request, 503);
      return;
    }
    if (resource.segment && _backoff.isBlocked(resource.uri)) {
      // Do not let the decoder skip hundreds of segments or issue new
      // upstream requests while a rejected origin is cooling down. A new
      // source has its own bridge and never waits on this timer.
      _deferredDenials++;
      try {
        await Future<void>.delayed(const Duration(seconds: 2));
        if (!_disposed) await _reject(request, 403);
      } finally {
        _deferredDenials--;
      }
      return;
    }
    final range = request.headers.value('range');
    final index =
        request.method == 'GET' &&
            request.uri.path == uri.path &&
            request.headers.value('if-range') == null
        ? _mp4Opening
        : null;
    if (index != null) {
      try {
        if (index.serve(request, range)) {
          await request.response.close();
          return;
        }
      } catch (_) {
        await _reject(request, 502);
        return;
      }
    }
    final opening = _openingPlaylist;
    _openingPlaylist = null;
    // Windows mpv probes the root, then immediately asks for it again in
    // the HLS demuxer. Only repeat the exact, already rewritten public VOD
    // root once, on the next request, within this open's handoff window.
    final rootRead =
        resource.playlist &&
        request.uri.path == uri.path &&
        request.method == 'GET' &&
        (range == null || range == 'bytes=0-') &&
        request.headers.value('if-range') == null;
    if (opening != null &&
        rootRead &&
        opening.range == range &&
        _verifiedVod?.expired == false) {
      try {
        _respondWithPlaylist(request.response, opening.bytes);
        await request.response.close();
        _segmentEvents?.send('repeat');
      } catch (_) {}
      return;
    }
    if (resource.segment &&
        request.method == 'GET' &&
        (range == null || range == 'bytes=0-') &&
        request.headers.value('if-range') == null) {
      await _serveSegment(request, resource, range);
      return;
    }
    final transfer = _Transfer(_leaseClient(), _releaseClient);
    var upstreamComplete = false;
    _transfers.add(transfer);
    unawaited(
      request.response.done.then<void>(
        (_) => transfer.cancel(),
        onError: (Object _) => transfer.cancel(),
      ),
    );
    try {
      var target = resource.uri;
      var headers = Map<String, String>.from(resource.headers);
      Future<void> sendPlaylist(
        String text, {
        Uri? first,
        bool verified = false,
      }) async {
        final rewritten = await _rewritePlaylist(
          text,
          target,
          headers,
          parts.last,
          opening: first,
        );
        final bytes = utf8.encode(rewritten);
        if (verified &&
            rootRead &&
            bytes.length <= 256 * 1024 &&
            _verifiedVod?.expired == false &&
            !_disposed) {
          _openingPlaylist = (bytes: bytes, range: range);
        }
        _respondWithPlaylist(request.response, bytes);
      }

      // The capability, method, origin, header and resource checks above
      // still apply. All descendants go through normal cleaning and policy.
      if (resource.playlist && request.method == 'GET') {
        final text = _verifiedVod?.take(target, headers);
        if (text != null) {
          request.response.headers.set('cache-control', 'no-store');
          await transfer.finish(reusable: true);
          if (_disposed || transfer.cancelled) return;
          await sendPlaylist(
            text,
            first: _verifiedVod?.takeOpeningSegment(),
            verified: true,
          );
          _segmentEvents?.send('manifest');
          return;
        }
      }
      final isPlaylistTarget =
          resource.playlist || target.path.toLowerCase().endsWith('.m3u8');
      // Ask for identity encoding only for binary byte-range transfers so
      // HLS playlists can still benefit from transparent gzip compression.
      if (!isPlaylistTarget) {
        headers.removeWhere(
          (name, _) => name.toLowerCase() == 'accept-encoding',
        );
        headers['Accept-Encoding'] = 'identity';
      }
      if (!isPlaylistTarget && range != null) {
        if (!RegExp(r'^bytes=(?:\d+-\d*|-\d+)$').hasMatch(range)) {
          await _reject(request, 416);
          return;
        }
        headers['Range'] = range;
        final ifRange = request.headers.value('if-range');
        if (ifRange != null) headers['If-Range'] = ifRange;
      }
      late http.StreamedResponse response;
      var redirected = false;
      for (var redirects = 0; ; redirects++) {
        if (transfer.cancelled) return;
        Future<http.StreamedResponse> send() => transfer.client.send(
          http.Request(request.method, target)..headers.addAll(headers),
        );
        final sent = Stopwatch()..start();
        try {
          response = await send();
        } catch (error) {
          // A connection can disappear before the first response header.
          // Do not hand a 502 straight to the demuxer, which would tear
          // down the entire episode. Never replay a response, a redirect,
          // a signed request, or a failed certificate or policy check.
          if (!_readAhead ||
              !resource.playlist ||
              request.method != 'GET' ||
              redirected ||
              _disposed ||
              transfer.cancelled ||
              sent.elapsed >= const Duration(seconds: 8) ||
              _failureKind(error) != MediaTransportFailureKind.connection ||
              !VerifiedVodManifests.isPlainPlaylist(target, headers) ||
              _backoff.isBlocked(target)) {
            rethrow;
          }
          _segmentEvents?.send('manifest_reconnect');
          response = await send();
        }
        transfer.reader = StreamIterator(response.stream);
        if (transfer.cancelled) {
          await transfer.reader!.cancel();
          return;
        }
        if (!const {301, 302, 303, 307, 308}.contains(response.statusCode)) {
          break;
        }
        final location = response.headers['location'];
        if (redirects >= 5 || location == null || location.isEmpty) {
          throw const NetworkSecurityException('Media redirect limit reached.');
        }
        await transfer.reader!.cancel();
        final next = target.resolve(location);
        redirected = true;
        headers = _childHeaders(target, next, headers);
        _policy.ensureUriAllowed(next);
        _policy.ensureHeadersAllowed(next, headers);
        target = next;
      }
      final reader = transfer.reader!;
      request.response.headers.set('cache-control', 'no-store');
      if (response.statusCode != 200 && response.statusCode != 206) {
        final failure = MediaTransportFailure(
          MediaTransportFailureKind.http,
          manifest: resource.playlist || resource.uri.path.endsWith('.m3u8'),
          status: response.statusCode,
        );
        _reportFailure(
          resource,
          failure,
          retryAfter: response.headers['retry-after'],
        );
        await _reject(request, response.statusCode == 416 ? 416 : 502);
        return;
      }
      if (request.method == 'HEAD') {
        request.response.statusCode = response.statusCode;
        _copyMediaHeaders(response, request.response);
        // HEAD has no body. Do not reuse a connection with unexpected bytes.
        upstreamComplete = !await reader.moveNext().timeout(_idleTimeout);
        return;
      }
      final prefix = <int>[];
      while (prefix.length < 16 &&
          await reader.moveNext().timeout(_idleTimeout)) {
        prefix.addAll(reader.current);
      }
      final textPrefix = utf8
          .decode(prefix.take(64).toList(), allowMalformed: true)
          .replaceFirst('\uFEFF', '')
          .trimLeft();
      final hls = textPrefix.startsWith('#EXTM3U');
      if (hls) {
        final bytes = <int>[...prefix];
        if (bytes.length > maxPlaylistBytes) {
          throw const FormatException('Playlist too large.');
        }
        while (await reader.moveNext().timeout(_idleTimeout)) {
          if (bytes.length + reader.current.length > maxPlaylistBytes) {
            throw const FormatException('Playlist too large.');
          }
          bytes.addAll(reader.current);
        }
        // The entire playlist is local now. A same-origin signature probe
        // can use this warm connection instead of opening a new TLS session
        // while the playlist request waits for the result.
        if (_manifestOnly || _readAhead) {
          await transfer.finish(reusable: true);
          if (_disposed || transfer.cancelled) return;
        }
        await sendPlaylist(
          utf8.decode(bytes).replaceFirst('\uFEFF', ''),
          verified:
              rootRead &&
              !redirected &&
              _verifiedVod?.confirmFreshRoot(target, response, bytes) == true,
        );
      } else {
        if (resource.playlist || (_manifestOnly && !resource.segment)) {
          throw const FormatException('Expected HLS playlist.');
        }
        request.response.statusCode = response.statusCode;
        _copyMediaHeaders(response, request.response);
        if (_recoverPublicMp4) {
          final media = _streamPublicMedia(
            transfer,
            target,
            headers,
            response,
            [prefix],
            compareFile:
                !redirected &&
                request.headers.value('if-range') == null &&
                VerifiedVodManifests.isPlainResource(target, resource.headers),
          );
          await request.response.addStream(
            !redirected && index != null
                ? index.observe(media, target, response, range)
                : media,
          );
        } else if (_originalFileOnly) {
          // The client controls the pace for large originals; don't enqueue
          // the whole file into the loopback socket's output buffer.
          Stream<List<int>> chunks() async* {
            yield prefix;
            while (!transfer.cancelled &&
                await reader.moveNext().timeout(_idleTimeout)) {
              yield reader.current;
            }
          }

          await request.response.addStream(chunks());
        } else {
          request.response.add(prefix);
          await request.response.flush();
          while (await reader.moveNext().timeout(_idleTimeout)) {
            if (transfer.cancelled) return;
            request.response.add(reader.current);
          }
        }
      }
      upstreamComplete = true;
    } catch (error) {
      if (!transfer.cancelled) _reportTransferError(resource, error);
      // Runtime exceptions may contain signed URLs. Return a generic status only.
      try {
        request.response.statusCode = 502;
      } catch (_) {}
    } finally {
      await transfer.finish(reusable: upstreamComplete);
      _transfers.remove(transfer);
      try {
        await request.response.close();
      } catch (_) {}
    }
  }

  static void _respondWithPlaylist(HttpResponse response, List<int> bytes) {
    response.statusCode = 200;
    response.headers.set('cache-control', 'no-store');
    response.headers.contentType = ContentType(
      'application',
      'vnd.apple.mpegurl',
    );
    // A chunked manifest can cause FFmpeg to reconnect several times on
    // its natural EOF. Send the length of our rewritten UTF-8 bytes.
    response.contentLength = bytes.length;
    response.add(bytes);
  }

  static MediaTransportFailureKind _failureKind(Object error) =>
      switch (error) {
        TimeoutException() => MediaTransportFailureKind.timeout,
        // dart:io reports a socket EOF before the handshake as this exact
        // exception, with no TLS diagnostic. An untouched segment may try
        // once on a new, fully verified connection. Fail closed for every
        // certificate error, protocol error or unknown TLS diagnostic.
        HandshakeException(
          message: 'Connection terminated during handshake',
          osError: null,
        ) =>
          MediaTransportFailureKind.connection,
        TlsException() => MediaTransportFailureKind.tls,
        NetworkSecurityException() => MediaTransportFailureKind.policy,
        SocketException() ||
        HttpException() ||
        http.ClientException() => MediaTransportFailureKind.connection,
        FormatException() => MediaTransportFailureKind.manifest,
        _ => MediaTransportFailureKind.unknown,
      };

  http.Client _leaseClient() {
    if (_idleClients.isNotEmpty) return _idleClients.removeLast();
    final wire = _clientFactory?.call();
    return wire == null
        ? createNetworkHttpClient(_policy)
        : PolicyHttpClient(inner: wire, policy: _policy);
  }

  void _releaseClient(http.Client client, bool reusable) {
    if (!_disposed && reusable && _idleClients.length < maxConcurrentRequests) {
      _idleClients.add(client);
    } else {
      client.close();
    }
  }

  Future<String> _rewritePlaylist(
    String text,
    Uri base,
    Map<String, String> headers,
    String playlistId, {
    Uri? opening,
  }) async {
    final alreadyCleaned = base.path.toLowerCase().contains(
      '/api/v3/playlist/',
    );
    var cleaned = text;
    if (!alreadyCleaned && !(_readAhead && !_manifestOnly)) {
      final result =
          _manifestOnly &&
              !NativeMediaTransport._hasOriginOrSensitiveHeader(headers)
          ? await cleanVerifiedHlsPlaylist(
              text,
              baseUri: base,
              prefixDigest: (target) {
                final digest = _publicSegmentDigest(base, target, headers);
                final first = opening;
                opening = null;
                if (first != null &&
                    _readAhead &&
                    _firstSegment &&
                    !_disposed &&
                    !_pausePrefetch &&
                    _transfers.length < maxConcurrentRequests &&
                    _supportsReadAhead(text, base)) {
                  final local = _register(
                    first,
                    _childHeaders(base, first, headers),
                    segment: true,
                    occurrence: '$playlistId:0',
                  );
                  final resource = _resources[local.pathSegments.last]!;
                  // Windows libmpv asks for the complete TS via bytes=0-.
                  // Ordinary range, cancellation and memory bounds still apply.
                  _queueAhead(resource, 'bytes=0-');
                }
                return digest;
              },
            )
          : cleanHlsPlaylist(text, baseUri: base);
      cleaned = result.playlist;
      if (_readAhead &&
          _manifestOnly &&
          result.report.groupsCut > 0 &&
          result.report.verifiedBreaks == 0 &&
          cleaned.length <= 512 * 1024 &&
          // Same-origin timestamp reads retain the exact Accept value, even
          // when a format-specific Accept precludes sharing a probe cache.
          VerifiedVodManifests.isPlainPlaylist(
            base,
            withoutRuleHeader(headers, 'Accept'),
          )) {
        // Another rendition may use identical relative paths and durations
        // but point at a different video clock. Share only the exact request.
        final key = sha256.convert(
          utf8.encode(jsonEncode([base.toString(), headers, cleaned])),
        );
        final saved = _timeline;
        if (saved != null && saved.key == key) {
          cleaned = await saved.result;
        } else if (saved == null) {
          final original = cleaned;
          final aligned = alignVodTimeline(
            original,
            base: base,
            readPrefix: (uri) => _publicSegmentPrefix(base, uri, headers),
          ).onError((_, _) => original);
          _timeline = (key: key, result: aligned);
          cleaned = await aligned;
        }
      }
      if (result.report.verifiedBreaks > _verifiedBreaks) {
        _verifiedBreaks = result.report.verifiedBreaks;
        _segmentEvents?.send(_verifiedBreaks);
      }
    }
    final sequential = _readAhead && _supportsReadAhead(cleaned, base);
    final resumeIndex =
        sequential && _firstSegment && _resumePosition > Duration.zero
        ? _resumeSegmentIndex(cleaned, _resumePosition)
        : null;
    _Resource? openingSegment;
    _Resource? previous;
    var sequence = 0;
    var nextIsPlaylist = false;
    String child(String value, {required bool playlist, bool segment = false}) {
      final target = base.resolve(value);
      if (_manifestOnly && !playlist && !segment) {
        _policy.ensureUriAllowed(target);
        return target.toString();
      }
      final registered = _register(
        target,
        _childHeaders(base, target, headers),
        playlist: playlist,
        segment: segment,
        // Repeated URIs are legal. Link occurrences, never shared URLs.
        // Reopening the same VOD playlist reuses the same bounded slots.
        occurrence: segment ? '$playlistId:${sequence++}' : null,
      );
      if (segment) {
        final current = _resources[registered.pathSegments.last]!;
        if (sequence == 1) {
          openingSegment = current;
          current.resumeLead = null;
        } else if (sequence - 1 == resumeIndex) {
          openingSegment?.resumeLead = previous;
        }
        previous?.next = current;
        current.next = null;
        previous = current;
      }
      return registered.toString();
    }

    return cleaned
        .split('\n')
        .map((line) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) return line;
          if (!trimmed.startsWith('#')) {
            final value = child(
              trimmed,
              playlist: nextIsPlaylist,
              segment: sequential && !nextIsPlaylist,
            );
            nextIsPlaylist = false;
            return value;
          }
          if (trimmed.startsWith('#EXT-X-STREAM-INF:')) nextIsPlaylist = true;
          final playlistAttribute = RegExp(
            r'^#EXT-X-(?:MEDIA|I-FRAME-STREAM-INF|RENDITION-REPORT):',
          ).hasMatch(trimmed);
          return line.replaceAllMapped(
            RegExp(r'URI="([^"]+)"'),
            (m) => 'URI="${child(m[1]!, playlist: playlistAttribute)}"',
          );
        })
        .join('\n');
  }

  // One small range per candidate, in parallel. Keep the original group on
  // missing bytes, redirects, a slow response or a change of representation.
  Future<String?> _publicSegmentDigest(
    Uri base,
    Uri target,
    Map<String, String> headers,
  ) async {
    final bytes = await _publicSegmentPrefix(base, target, headers);
    return bytes == null ? null : sha256.convert(bytes).toString();
  }

  Future<List<int>?> _publicSegmentPrefix(
    Uri base,
    Uri target,
    Map<String, String> headers,
  ) async {
    if (_disposed ||
        !_manifestOnly ||
        _transfers.length >= maxConcurrentRequests ||
        !target.isScheme('https') ||
        target.origin != base.origin ||
        target.userInfo.isNotEmpty) {
      return null;
    }
    final transfer = _Transfer(_leaseClient(), _releaseClient);
    _transfers.add(transfer);
    var consumed = false;
    Future<List<int>?> read() async {
      final request = http.Request('GET', target)
        ..headers.addAll(_childHeaders(base, target, headers))
        ..headers['Accept-Encoding'] = 'identity'
        ..headers['Range'] = 'bytes=0-${hlsSignatureBytes - 1}';
      final response = await transfer.client.send(request);
      final reader = transfer.reader = StreamIterator(response.stream);
      if (_disposed || transfer.cancelled) {
        await reader.cancel();
        return null;
      }
      final interval = response.headers['content-range'] ?? '';
      const start = 'bytes 0-${hlsSignatureBytes - 1}/';
      final length = interval.startsWith(start)
          ? int.tryParse(interval.substring(start.length))
          : null;
      if (response.statusCode != 206 ||
          response.request?.url != target ||
          response.contentLength != hlsSignatureBytes ||
          response.headers.containsKey('content-encoding') ||
          length == null ||
          length < hlsSignatureBytes ||
          interval != '$start$length') {
        return null;
      }
      final bytes = <int>[];
      while (await reader.moveNext()) {
        if (_disposed ||
            transfer.cancelled ||
            bytes.length + reader.current.length > hlsSignatureBytes) {
          return null;
        }
        bytes.addAll(reader.current);
      }
      if (bytes.length != hlsSignatureBytes) return null;
      consumed = true;
      return bytes;
    }

    try {
      // The first probe can reuse the manifest connection. A second insert
      // in a film can still need its own TLS handshake. These probes run in
      // parallel and share a single short startup window, never one per cut.
      return await read().timeout(const Duration(milliseconds: 3500));
    } catch (_) {
      await transfer.cancel();
      return null;
    } finally {
      _transfers.remove(transfer);
      await transfer.finish(reusable: consumed);
    }
  }

  static Map<String, String> _childHeaders(
    Uri from,
    Uri to,
    Map<String, String> headers,
  ) => ruleChildHeaders(from, to, headersForNetworkRedirect(from, to, headers));

  static void _copyMediaHeaders(
    http.StreamedResponse source,
    HttpResponse target,
  ) {
    for (final name in const [
      'content-type',
      'content-range',
      'accept-ranges',
    ]) {
      final value = source.headers[name];
      if (value != null) target.headers.set(name, value);
    }
    if (!source.headers.containsKey('content-encoding') &&
        source.contentLength != null) {
      target.contentLength = source.contentLength!;
    }
  }

  static Future<void> _reject(HttpRequest request, int status) async {
    try {
      request.response.statusCode = status;
      request.response.headers.set('cache-control', 'no-store');
      await request.response.close();
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _resources.clear();
    _resourceIds.clear();
    _openingPlaylist = null;
    _verifiedVod = null;
    _timeline = null;
    for (final read in _pending.values) {
      read.expiry?.cancel();
    }
    _pending.clear();
    for (final client in _idleClients) {
      client.close();
    }
    _idleClients.clear();
    await Future.wait(_transfers.toList().map((transfer) => transfer.cancel()));
    await _server.close(force: true);
  }
}

class _Resource {
  _Resource(this.uri, this.headers, this.playlist, this.segment);
  final Uri uri;
  final Map<String, String> headers;
  final bool playlist;
  final bool segment;
  _Resource? next;
  _Resource? resumeLead;
}

class _Transfer {
  _Transfer(this.client, this._release);
  http.Client client;
  final void Function(http.Client, bool) _release;
  StreamIterator<List<int>>? reader;
  bool cancelled = false;
  bool _finished = false;

  // Keep the decoder's existing cancellation handle. Both leases belong to
  // this bridge. The losing lease is closed immediately by the caller.
  void exchangeReader(_Transfer other) {
    assert(!_finished && !other._finished);
    final previousClient = client;
    final previousReader = reader;
    client = other.client;
    reader = other.reader;
    other.client = previousClient;
    other.reader = previousReader;
  }

  Future<void> cancel() async {
    // response.done can arrive after a successful lease was handed back. It
    // must not close that lease once a later transfer has acquired it.
    if (_finished) return;
    cancelled = true;
    await finish(reusable: false);
  }

  Future<void> finish({required bool reusable}) async {
    if (_finished) return;
    _finished = true;
    try {
      await reader?.cancel();
    } catch (_) {
      reusable = false;
    }
    _release(client, reusable && !cancelled);
  }
}

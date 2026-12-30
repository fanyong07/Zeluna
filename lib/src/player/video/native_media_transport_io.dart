import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:media_kit/media_kit.dart';

import '../../core/network/media_byte_range.dart';
import '../../core/network/media_request_headers.dart';
import '../../core/network/network_http_client.dart';
import '../../core/network/network_security.dart';
import '../../playback/verified_vod_manifests.dart';
import '../../rules/rule_http_policy.dart';
import '../playback_budget.dart';
import '../playback_line_display.dart' show publicWorkerResumeBuffer;
import '../../domain/hls_playlist.dart';
import 'hls_ad_cleaner.dart';
import 'hls_timeline.dart';
import 'media_transport_failure.dart';
import 'offline_playlist_io.dart';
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
  // The old relay belongs to the stopped open, not to the next lookup. A
  // failure to find a replacement must not leave its local capability live.
  Future<void> stopForSwitch(Future<void> Function() stop) async {
    final owner = _generation;
    try {
      await stop();
    } finally {
      if (owner == _generation && !_disposed) {
        ++_generation;
        await _retireCurrent();
      }
    }
  }

  Future<void> _retireCurrent() async {
    final bridge = _bridge;
    final worker = _worker;
    _bridge = null;
    _worker = null;
    await bridge?.dispose();
    await worker?.dispose();
  }

  final _indexes = _Mp4Indexes();
  _NextOpening? _nextOpening;
  int get openingBytes => _worker?.stats.openingBytes ?? 0;
  bool get preparedHls =>
      _worker?.stats.hlsReadyUntil?.isAfter(DateTime.now()) == true ||
      (Platform.isAndroid &&
          (_bridge?._verifiedVod?.leadSeconds ?? 0) >
              publicWorkerResumeBuffer.inSeconds);
  void prepareNextOpening(
    Object owner,
    String url,
    Map<String, String> headers, {
    required bool publicHttpOnly,
    VerifiedVodManifests? verifiedVod,
  }) {
    if (_disposed || !Platform.isWindows) return;
    cancelNextOpening();
    final source = Uri.tryParse(url);
    if (source == null) return;
    final hls = verifiedVod != null;
    if (hls ? !verifiedVod.supportsOpening : !_canOpenFile(source)) return;
    final effective = effectiveMediaRequestHeaders(
      headers,
      catalogHls:
          publicHttpOnly && verifiedVod?.identity.publicHttpOnly == true,
    );
    final key = _Mp4Indexes.key(source, effective);
    if (key == null) return;
    final plan = verifiedVod?.move(
      source,
      effective,
      fromStart: true,
      publicHttpOnly: publicHttpOnly,
    );
    if (hls && plan == null) return;
    final next = _nextOpening = _NextOpening(
      owner,
      key,
      publicHttpOnly,
      plan?.identity,
    );
    next.worker = _PublicMediaWorker.start(
      source,
      effective,
      publicHttpOnly,
      mp4: !hls,
      prime: true,
      resumePosition: Duration.zero,
      indexes: _indexes,
      verifiedVod: plan,
      onFailure: next.report,
    );
    next.expiry = Timer(_AheadRead.idle, cancelNextOpening);
  }

  void cancelNextOpening() {
    final next = _nextOpening;
    _nextOpening = null;
    if (next != null) unawaited(next.cancel());
  }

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
  // Bind the notification to the worker that actually owns this media.
  void Function()? get hlsCorrection => _worker?.reportHlsCorrection;
  int get pendingIndexKiB {
    final stats = _worker?.stats;
    if (stats == null) return 0;
    return max(0, stats.indexKiB - stats.deliveredKiB);
  }

  bool get receivingMedia => _worker?.stats.receiving ?? false;
  void updateBufferedAhead(Duration ahead) =>
      _worker?.updateBufferedAhead(ahead);
  int get deliveredKiB =>
      _worker?.stats.deliveredKiB ?? _bridge?.deliveredKiB ?? 0;
  bool? get firstSegmentRanged => _worker?.stats.firstRange;
  int get segmentsServed =>
      _worker?.stats.served ?? _bridge?.deliveries.served ?? 0;
  int get segmentsPrepared => _worker?.stats.prepared ?? 0;
  int get reusedManifests =>
      _worker?.stats.reusedManifests ?? _bridge?._reusedManifests ?? 0;
  int get manifestReconnects => _worker?.stats.manifestReconnects ?? 0;
  bool get repeatedRootServed =>
      _worker?.stats.repeatedRootServed ??
      _bridge?._repeatedRootServed ??
      false;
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

  // The route was verified as MP4 before this call. Domestic CDNs often
  // serve it from an opaque path. An explicit playlist still wins.
  static bool _canOpenFile(Uri source) {
    final path = source.path.toLowerCase();
    return !path.endsWith('.mpd') &&
        !path.endsWith('.m3u8') &&
        !path.endsWith('.m3u');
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
    void Function(VerifiedHlsOrder)? onVariantOrder,
    Object? openingOwner,
    bool fromStart = false,
    bool reuseOpeningConnection = false,
    Duration resumePosition = Duration.zero,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    if (_disposed) throw StateError('Media transport is disposed.');
    cancelNextIndex();
    final generation = ++_generation;
    await _retireCurrent();
    final uri = Uri.tryParse(resource);
    if (uri != null && uri.isScheme('file') && !publicHttpOnly) {
      await checkOfflinePlaylist(uri);
    }
    final effectiveHeaders = effectiveMediaRequestHeaders(
      headers,
      catalogHls:
          publicHttpOnly && verifiedVod?.identity.publicHttpOnly == true,
    );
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
    _PublicMediaWorker? prepared;
    final next = _nextOpening;
    if (next != null &&
        (next.vod == null
            ? publicMp4
            : manifestOnlyRelay &&
                  readAheadPublicHls &&
                  !serverPlaylist &&
                  identical(next.vod, verifiedVod?.identity)) &&
        fromStart &&
        resumePosition == Duration.zero &&
        identical(next.owner, openingOwner) &&
        next.publicHttpOnly == publicHttpOnly &&
        _Mp4Indexes.key(uri, effectiveHeaders) == next.key) {
      _nextOpening = null;
      next.expiry.cancel();
      prepared = await next.worker;
      // Ready describes the original bind, not the lifetime of the reader.
      // Never hand an exited reader's loopback address to a later open.
      if (prepared != null && prepared.hasExited) {
        await prepared.dispose();
        prepared = null;
      }
      if (_disposed || generation != _generation) {
        await prepared?.dispose();
        throw StateError('Media open was replaced.');
      }
      if (prepared != null) next.onFailure = onFailure;
    } else {
      cancelNextOpening();
    }
    final liveActionReader =
        Platform.isAndroid &&
        manifestOnlyRelay &&
        readAheadPublicHls &&
        VerifiedVodManifests.isPlainPlaylist(uri, effectiveHeaders);
    if (pageRelay ||
        publicMp4 ||
        liveActionReader ||
        manifestOnlyRelay && readAheadPublicHls && Platform.isWindows) {
      final session =
          prepared ??
          await _PublicMediaWorker.start(
            uri,
            pageRelay
                ? effectiveHeaders
                : _directMediaHeaders(effectiveHeaders),
            publicHttpOnly,
            mp4: publicMp4,
            resumePosition: resumePosition,
            indexes: _indexes,
            verifiedVod: pageRelay || publicMp4 || serverPlaylist
                ? null
                : verifiedVod?.move(
                    uri,
                    effectiveHeaders,
                    fromStart: fromStart,
                    publicHttpOnly: publicHttpOnly,
                  ),
            onVariantOrder: onVariantOrder,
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
      reuseOpeningConnection:
          Platform.isAndroid &&
          reuseOpeningConnection &&
          fromStart &&
          resumePosition == Duration.zero,
      publicHttpOnly: publicHttpOnly,
      privateLibraryOrigin: privateLibraryOrigin,
      verifiedVod: verifiedVod,
      onVariantOrder: onVariantOrder,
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
    final next = _nextOpening;
    _nextOpening = null;
    final cancelling = next?.cancel();
    _generation++;
    await _retireCurrent();
    await cancelling;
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
  _Mp4Stream? _mp4Stream;
  int _fileRequests = 0;
  Future<void> Function()? _joinOpening;
  bool _openingDenied = false;
  MediaTransportFailureKind? _pauseReason;
  bool get _pausePrefetch => _pauseReason != null;
  bool _hadHlsCorrection = false;
  void reportHlsCorrection() {
    if (_manifestOnly && _readAhead && _privateLibraryOrigin == null) {
      _hadHlsCorrection = true;
    }
  }

  final _healthyBuffer = Stopwatch();
  final _prefetchDenials = <String, MediaTransportFailure>{};
  final deliveries = HlsDeliveryStats();

  /// Only the decoder knows how much of the programme is already playable.
  /// This hint expires automatically if it pauses or stops sending progress.
  void updateBufferedAhead(Duration ahead) {
    if (ahead >= healthyPlaybackReserve) {
      _healthyBuffer
        ..reset()
        ..start();
    } else {
      _healthyBuffer.stop();
    }
  }

  int _verifiedBreaks = 0;
  // At most two metadata checks, private to this worker and its one
  // exact media playlist. No segment bytes survive digest calculation.
  Map<Uri, _OpeningProof>? _openingProofs;
  VerifiedVodManifests? _verifiedVod;
  Timer? _handoffExpiry;
  int _reusedManifests = 0;
  bool _repeatedRootServed = false;
  void Function(VerifiedHlsOrder)? _onVariantOrder;
  bool _prefersFirst = false;
  ({List<int> bytes, String? range})? _openingPlaylist;
  SendPort? _segmentEvents;
  bool _firstSegment = true;
  Duration _resumePosition = Duration.zero;
  int get deliveredKiB => _delivered ~/ 1024;
  int _delivered = 0;
  int _reported = 0;
  final _deliveryInterval = Stopwatch();
  final _readTrialCooldown = Stopwatch();
  final _pending = <_Resource, _AheadRead>{};
  _HlsCursor? _singleTrack;
  ({
    _Resource resource,
    String? range,
    http.StreamedResponse response,
    Stopwatch since,
    Timer expiry,
  })?
  _recent;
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
      if (!_pausePrefetch ||
          _pauseReason == MediaTransportFailureKind.connection) {
        _pauseReason = failure.kind;
      }
      _forgetRecent();
      for (final queued in _pending.values) {
        _dropAhead(queued);
      }
      _pending.clear();
    }
    _notifyFailure(failure);
  }

  // Do not let the decoder skip hundreds of segments while a rejected
  // origin cools down. A new source has its own bridge and timer.
  Future<void> _deferSegment(HttpRequest request) async {
    _deferredDenials++;
    try {
      await Future<void>.delayed(const Duration(seconds: 2));
      if (!_disposed) await _reject(request, 403);
    } finally {
      _deferredDenials--;
    }
  }

  void _notifyFailure(MediaTransportFailure failure) {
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
  final _resourceIds = <(String, bool, bool, String?, String), String>{};
  (Map<String, String>, String)? _lastHeaders;
  late final _localPrefix = 'http://127.0.0.1:${_server.port}/$_token/';
  _AheadRead? _openingFile;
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
    bool primeMp4 = false,
    bool primeHls = false,
    bool liveActionReader = false,
    bool reuseOpeningConnection = false,
    bool publicHttpOnly = false,
    Uri? privateLibraryOrigin,
    VerifiedVodManifests? verifiedVod,
    void Function(VerifiedHlsOrder)? onVariantOrder,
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
    final androidHls =
        Platform.isAndroid &&
        liveActionReader &&
        readAheadPublicHls &&
        !primeHls &&
        !recoverPublicMp4 &&
        !pageRelay &&
        VerifiedVodManifests.isPlainPlaylist(source, headers);
    if ((readAheadPublicHls || recoverPublicMp4) &&
        (!Platform.isWindows && !androidHls ||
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
    // An Android handoff carries manifests and, for a verified long opening,
    // the exact first URL. Only a decoder GET can start the media transfer.
    if (manifestOnly &&
        !readAheadPublicHls &&
        verifiedVod != null &&
        (verifiedVod.bodyExpiry != null ||
            verifiedVod.identity.selectionOnly)) {
      bridge._verifiedVod = verifiedVod.move(
        source,
        safeHeaders,
        fromStart:
            reuseOpeningConnection &&
            publicHttpOnly &&
            resumePosition == Duration.zero &&
            verifiedVod.hasVerifiedRendition &&
            verifiedVod.leadSeconds > publicWorkerResumeBuffer.inSeconds,
        publicHttpOnly: publicHttpOnly,
      );
      bridge._onVariantOrder = onVariantOrder;
      if (bridge._verifiedVod?.bodyExpiry case final expiry?) {
        // A direct segment stream may never ask this bridge for another URI.
        bridge._handoffExpiry = Timer(expiry.difference(DateTime.now()), () {
          bridge._verifiedVod = null;
          bridge._openingPlaylist = null;
        });
      }
    }
    final root = bridge._register(
      source,
      safeHeaders,
      playlist: playlist || manifestOnly,
    );
    bridge.uri = Uri.parse('${bridge._localPrefix}$root');
    if (primeHls &&
        readAheadPublicHls &&
        !pageRelay &&
        resumePosition == Duration.zero &&
        verifiedVod?.supportsOpening == true) {
      final plan = verifiedVod?.move(
        source,
        safeHeaders,
        fromStart: true,
        publicHttpOnly: publicHttpOnly,
      );
      if (plan != null) {
        bridge._verifiedVod = plan;
        unawaited(
          bridge
              ._prepareHlsOpening(source, root, safeHeaders, plan)
              .onError((_, _) {}),
        );
      }
    }
    if (primeMp4 &&
        recoverPublicMp4 &&
        resumePosition == Duration.zero &&
        NativeMediaTransport._canOpenFile(source) &&
        VerifiedVodManifests.isPlainResource(source, safeHeaders)) {
      final transfer = _Transfer(bridge);
      final read = bridge._openingFile = _AheadRead(transfer, 'bytes=0-');
      read.ready = read.start(
        bridge._resources[root]!,
        policy,
        openingFile: true,
      );
      read.expiry = Timer(_AheadRead.idle, () {
        if (bridge._openingFile == read) {
          bridge._openingFile = null;
          bridge._dropAhead(read);
        }
      });
    }
    server.listen(bridge._handle, onError: (Object _) {});
    return bridge;
  }

  // Only the generated decimal ID and media extension join the local prefix.
  // The upstream URL and headers never enter the path returned to the decoder.
  String _register(
    Uri target,
    Map<String, String> headers, {
    bool playlist = false,
    _HlsCursor? track,
    bool relayedSegment = false,
    String? occurrence,
    Uri? verifiedOpening,
  }) {
    final segment = track != null;
    final first =
        verifiedOpening == target &&
        occurrence != null &&
        VerifiedVodManifests.isPlainResource(target, headers);
    if (_manifestOnly && !playlist && !(segment && (_readAhead || first))) {
      throw const NetworkSecurityException(
        'Manifest-only bridge does not proxy media segments.',
      );
    }
    final origin = _privateLibraryOrigin;
    final safeHeaders = origin == null
        ? headers
        : headersForNetworkRedirect(origin, target, headers);
    _policy.ensureUriAllowed(target);
    _policy.ensureHeadersAllowed(target, safeHeaders);
    final (values, signature) = _headerSnapshot(safeHeaders);
    // A single file can be both an init map and a ranged media segment.
    // Keep their demand roles separate even for identical URLs and headers.
    final media = segment || relayedSegment;
    final key = (target.toString(), playlist, media, occurrence, signature);
    var id = _resourceIds[key];
    if (id == null) {
      if (_resources.length >= maxResources) {
        throw const NetworkSecurityException('Media resource limit reached.');
      }
      id = segment
          ? '${_resources.length}.ts'
          : '${_resources.length}${playlist || target.path.toLowerCase().endsWith('.m3u8') ? '.m3u8' : ''}';
      _resourceIds[key] = id;
      _resources[id] = _Resource(target, values, playlist, track, media);
    }
    return id;
  }

  // Reuse an immutable snapshot only after each child's policy checks.
  // Exact, case-sensitive equality preserves the original request identity.
  (Map<String, String>, String) _headerSnapshot(Map<String, String> headers) {
    final saved = _lastHeaders;
    if (saved != null &&
        headers.length == saved.$1.length &&
        headers.entries.every((e) => saved.$1[e.key] == e.value)) {
      return saved;
    }
    final keys = headers.keys.toList()..sort();
    return _lastHeaders = (
      Map<String, String>.unmodifiable(headers),
      jsonEncode({for (final name in keys) name: headers[name]}),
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
    final join = _joinOpening;
    if (join != null) {
      await join();
      _joinOpening = null;
      if (_disposed) return;
    }
    if (resource.track?.missingOpening == true) return _deferSegment(request);
    final checkDenial = resource.segment || _openingDenied;
    final denial = checkDenial
        ? _prefetchDenials.remove(resource.uri.origin)
        : null;
    if (checkDenial && _backoff.isBlocked(resource.uri)) {
      // Speculative denials immediately suspend traffic. Only a real
      // decoder request should turn one into a visible playback failure.
      if (denial != null) {
        _notifyFailure(denial.manifest ? denial : denial.asBlockedSegment());
        final status = denial.status ?? 403;
        await _reject(request, status >= 400 && status < 500 ? status : 502);
        return;
      }
      if (resource.playlist) return _reject(request, 403);
      return _deferSegment(request);
    }
    final range = request.headers.value('range');
    final unconditional =
        request.method == 'GET' &&
        !const [
          HttpHeaders.ifRangeHeader,
          HttpHeaders.ifNoneMatchHeader,
          HttpHeaders.ifModifiedSinceHeader,
          HttpHeaders.ifMatchHeader,
          HttpHeaders.ifUnmodifiedSinceHeader,
        ].any((name) => request.headers[name] != null);
    if (_recoverPublicMp4 && ++_fileRequests == 3) {
      _segmentEvents?.send((indexKiB: 0));
    }
    final candidate = _mp4Stream;
    _Mp4Stream? trailer, continued;
    if (candidate != null) {
      if (!unconditional || request.uri.path != uri.path) {
        candidate.discard();
      } else if (!candidate.requested &&
          range == 'bytes=${candidate.offsets.trailer}-') {
        candidate.requested = true;
        trailer = candidate;
      } else if (candidate.ready &&
          candidate.verified &&
          range == 'bytes=${candidate.offsets.payload}-') {
        if (await candidate.take()) continued = candidate;
        if (_disposed) return;
        if (continued == null &&
            _transfers.length + _deferredDenials >= maxConcurrentRequests) {
          return _reject(request, 503);
        }
      } else {
        candidate.discard();
      }
    }
    final index =
        continued == null &&
            request.method == 'GET' &&
            request.uri.path == uri.path &&
            request.headers.value('if-range') == null
        ? _mp4Opening
        : null;
    if (index != null) {
      try {
        if (index.serve(request, range)) {
          trailer?.discard();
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
    // mpv can probe the root, then immediately ask for it again in
    // the HLS demuxer. Only repeat the exact, already rewritten public VOD
    // root once, on the next request, within this open's handoff window.
    final entire = unconditional && (range == null || range == 'bytes=0-');
    if (resource.playlist &&
        _verifiedVod != null &&
        (!entire || _verifiedVod!.expired)) {
      for (final check in _openingProofs?.values ?? const <_OpeningProof>[]) {
        check.discard();
      }
      _openingProofs = null;
      if (_verifiedVod!.supportsOpening ||
          _verifiedVod!.bodyExpiry != null ||
          _verifiedVod!.expired) {
        _verifiedVod = null;
        _pending.removeWhere((_, read) {
          if (read.opening) _dropAhead(read);
          return read.opening;
        });
      }
    }
    final rootRead =
        resource.playlist && request.uri.path == uri.path && entire;
    if (opening != null &&
        rootRead &&
        opening.range == range &&
        _verifiedVod?.expired == false) {
      try {
        _respondWithPlaylist(request.response, opening.bytes);
        await request.response.close();
        _repeatedRootServed = true;
        _segmentEvents?.send('repeat');
      } catch (_) {}
      return;
    }
    if (!entire || resource.playlist) {
      _singleTrack = null;
      _forgetRecent();
    }
    if (resource.track != null && entire) {
      await _serveSegment(request, resource, range);
      return;
    }
    // A HEAD, conditional or partial read supersedes the opening. Never
    // hand a previous prefix to a later, apparently matching request.
    if (_pending[resource]?.opening == true) {
      _dropAhead(_pending.remove(resource)!);
    }
    final transfer = continued?.transfer ?? _Transfer(this);
    var watchingIndex = false;
    var upstreamComplete = false;
    _Mp4Stream? initial;
    Future<void> stop() async {
      if (initial?.park() != true) await transfer.cancel();
    }

    request.response.done.whenComplete(stop).ignore();
    try {
      var target = resource.uri;
      var headers = Map<String, String>.from(resource.headers);
      Future<void> sendPlaylist(
        String text, {
        Uri? first,
        bool verified = false,
      }) async {
        final knownMedia =
            verified &&
            _verifiedVod?.supportsOpening == true &&
            text.contains('#EXTINF:') &&
            !text.contains('#EXT-X-DISCONTINUITY');
        resource.cursor.coversReserve = knownMedia;
        final rewritten = await _rewritePlaylist(
          text,
          target,
          headers,
          parts.last,
          opening: first,
        );
        if (knownMedia) _singleTrack = resource.cursor;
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
      if (resource.playlist && entire) {
        final text = _verifiedVod?.take(target, headers);
        if (text != null) {
          request.response.headers.set('cache-control', 'no-store');
          await transfer.finish(reusable: true);
          if (transfer.cancelled) return;
          await sendPlaylist(
            text,
            first: _verifiedVod?.takeOpeningSegment(),
            verified: true,
          );
          _reusedManifests++;
          _segmentEvents?.send('manifest');
          return;
        }
        // A fresh root must never inherit a pending child of the old master.
        if (rootRead && !_readAhead && _verifiedVod?.bodyExpiry != null) {
          _verifiedVod = null;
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
      // Adopt the same unconditional opening GET once. A seek, HEAD or
      // conditional request must not inherit a buffered response.
      final lead = _openingFile;
      _openingFile = null;
      http.StreamedResponse? live = continued?.origin;
      var openingBytes = 0;
      if (lead != null) {
        lead.expiry?.cancel();
        if (unconditional &&
            request.uri.path == uri.path &&
            range == lead.range) {
          openingBytes = lead.prefix.fold<int>(0, (n, part) => n + part.length);
          lead.claim();
          // Claiming stops prefetch at the next chunk. A stalled response
          // must not lend its full idle timeout to the new episode.
          live = await lead.ready.timeout(
            _Transfer.openingGrace,
            onTimeout: () => null,
          );
          if (live != null && !transfer.cancelled) {
            transfer.exchangeReader(lead.transfer);
          }
        }
        _dropAhead(lead);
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
          response = live ?? await send();
        } catch (error) {
          // A connection can disappear before the first response header.
          // Do not hand a 502 straight to the demuxer, which would tear
          // down the entire episode. Never replay a response, a redirect,
          // a signed request, or a failed certificate or policy check.
          if (!_readAhead ||
              !resource.playlist ||
              request.method != 'GET' ||
              redirected ||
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
        final status = response.statusCode;
        if (status == 200 || status == 206) {
          if (live == null && transfer.attach(response) == null) return;
          break;
        }
        // A redirect reuses this client. Release the unconsumed response
        // before the next hop. An HTTP rejection keeps its original status.
        final close = response.stream.listen(null).cancel();
        if (!const {301, 302, 303, 307, 308}.contains(status)) {
          close.ignore();
          if (transfer.cancelled) return;
          _reportFailure(
            resource,
            MediaTransportFailure(
              MediaTransportFailureKind.http,
              manifest:
                  resource.playlist || resource.uri.path.endsWith('.m3u8'),
              status: status,
            ),
            retryAfter: response.headers['retry-after'],
          );
          await _reject(request, status == 416 ? 416 : 502);
          return;
        }
        await close;
        if (transfer.cancelled) return;
        final location = response.headers['location'];
        if (redirects >= 5 || location == null || location.isEmpty) {
          throw const NetworkSecurityException('Media redirect limit reached.');
        }
        final next = target.resolve(location);
        live = null;
        redirected = true;
        headers = _childHeaders(target, next, headers);
        _policy.ensureUriAllowed(next);
        _policy.ensureHeadersAllowed(next, headers);
        target = next;
      }
      final reader = transfer.reader!;
      request.response.headers.set('cache-control', 'no-store');
      if (request.method == 'HEAD') {
        request.response.statusCode = response.statusCode;
        _copyMediaHeaders(response, request.response);
        // HEAD has no body. Do not reuse a connection with unexpected bytes.
        upstreamComplete = !await reader.moveNext().timeout(_idleTimeout);
        return;
      }
      final prefix = <int>[];
      final prepared = continued != null
          ? [continued.remainder]
          : live == null
          ? null
          : lead?.prefix;
      if (prepared != null && prepared.isNotEmpty) {
        // Sniff a few bytes. Keep the body in its original typed chunks.
        for (final part in prepared) {
          prefix.addAll(part.take(64 - prefix.length));
          if (prefix.length >= 64) break;
        }
        if (continued == null) {
          _segmentEvents?.send((openingBytes: openingBytes));
        }
      }
      while (prefix.length < 16 &&
          await reader.moveNext().timeout(_idleTimeout)) {
        prefix.addAll(reader.current);
        if (prepared?.isNotEmpty == true) prepared!.add(reader.current);
      }
      final textPrefix = utf8
          .decode(prefix.take(64).toList(), allowMalformed: true)
          .replaceFirst('\uFEFF', '')
          .trimLeft();
      final hls = continued == null && textPrefix.startsWith('#EXTM3U');
      if (hls) {
        final bytes = <int>[
          if (prepared?.isNotEmpty == true)
            for (final chunk in prepared!) ...chunk
          else
            ...prefix,
        ];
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
          if (transfer.cancelled) return;
        }
        final plan = rootRead && !redirected ? _verifiedVod : null;
        final original = utf8.decode(bytes).replaceFirst('\uFEFF', '');
        final selected = plan?.selectVariants(target, headers, bytes, original);
        if (rootRead) {
          final first = selected != null && plan!.identity.preferFirst;
          if (_prefersFirst != first) {
            _prefersFirst = first;
            await _applyVariantOrder(VerifiedHlsOrder(first));
            if (transfer.cancelled) return;
          }
        }
        await sendPlaylist(
          selected ?? original,
          verified: plan?.confirmFreshRoot(target, response, bytes) == true,
        );
      } else {
        if (resource.playlist || (_manifestOnly && !resource.segment)) {
          throw const FormatException('Expected HLS playlist.');
        }
        request.response.statusCode = response.statusCode;
        _copyMediaHeaders(response, request.response);
        if (_recoverPublicMp4) {
          if (continued != null) {
            // The original 206 started at zero. Only the loopback response
            // skips the MP4 boxes. Resume offsets below remain absolute.
            final first = continued.offsets.payload;
            final total = continued.entity.total;
            request.response
              ..contentLength = total - first
              ..headers.set(
                'content-range',
                'bytes $first-${total - 1}/$total',
              );
          } else if (!redirected &&
              _fileRequests == 1 &&
              unconditional &&
              range == 'bytes=0-' &&
              _resumePosition == Duration.zero &&
              request.uri.path == uri.path &&
              NativeMediaTransport._canOpenFile(target) &&
              VerifiedVodManifests.isPlainResource(target, resource.headers)) {
            _mp4Stream = initial = _Mp4Stream.capture(
              this,
              transfer,
              target,
              response,
              prefix,
            );
          }
          if (_fileRequests == 2 &&
              !redirected &&
              unconditional &&
              request.uri.path == uri.path &&
              _resumePosition == Duration.zero &&
              (response.contentLength ?? 0) > _Mp4Index.maxLength &&
              _Mp4Index.eligible(response, target) &&
              VerifiedVodManifests.canStageBody(response) &&
              VerifiedMediaRange.parse(response)?.isIndexTail(range, prefix) ==
                  true) {
            watchingIndex = true;
            _segmentEvents?.send((indexKiB: response.contentLength! ~/ 1024));
          }

          Stream<List<int>> observe(Stream<List<int>> body) {
            final seen = index?.observe(body, target, response, range) ?? body;
            return trailer?.watchIndex(seen, target, response, prefix) ?? seen;
          }

          final media = _streamPublicMedia(
            transfer,
            target,
            headers,
            response,
            prepared?.isNotEmpty == true ? prepared! : [prefix],
            handoff: initial,
            handoffOffset: continued?.offsets.payload ?? 0,
            compareFile:
                !redirected &&
                request.headers.value('if-range') == null &&
                VerifiedVodManifests.isPlainResource(target, resource.headers),
          );
          await request.response.addStream(
            !redirected ? observe(media) : media,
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
          // Only demanded media may delay the silent-open check. A key,
          // init map, subtitle or HTTP 200 error page is not playback.
          final payload =
              resource.segment &&
              RegExp(
                r'^(?:video/|audio/|application/octet-stream(?:[ ;]|$))',
                caseSensitive: false,
              ).hasMatch(response.headers['content-type'] ?? '');
          request.response.add(prefix);
          if (payload && !transfer.cancelled) _recordDelivery(prefix.length);
          await request.response.flush();
          while (await reader.moveNext().timeout(_idleTimeout)) {
            if (transfer.cancelled) return;
            request.response.add(reader.current);
            if (payload) _recordDelivery(reader.current.length);
          }
        }
      }
      upstreamComplete = true;
    } catch (error) {
      if (!transfer.cancelled && initial?.park() != true) {
        _reportTransferError(resource, error);
      }
      // Runtime exceptions may contain signed URLs. Return a generic status only.
      try {
        request.response.statusCode = 502;
      } catch (_) {}
    } finally {
      if (watchingIndex) _segmentEvents?.send((indexKiB: 0));
      if (trailer != null && !trailer.verified) trailer.discard();
      if (initial?.park() == true) {
        initial!.ready = true;
      } else {
        await transfer.finish(reusable: upstreamComplete);
        _transfers.remove(transfer);
      }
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
    final cursor = _resources[playlistId]!.cursor;
    final alreadyCleaned = base.path.toLowerCase().contains(
      '/api/v3/playlist/',
    );
    final proofs = opening == null ? null : _openingProofs;
    if (opening != null) _openingProofs = null;
    final demand = _readAhead ? null : opening;
    var warmed = false;
    var cleaned = text;
    if (!alreadyCleaned && !(_readAhead && !_manifestOnly)) {
      final result =
          _manifestOnly &&
              !NativeMediaTransport._hasOriginOrSensitiveHeader(headers)
          ? await cleanVerifiedHlsPlaylist(
              text,
              baseUri: base,
              prefixDigest: (target) {
                final check = proofs?[target];
                if (check != null) {
                  return check.take().then(
                    (digest) =>
                        digest != null ||
                            _disposed ||
                            _backoff.isBlocked(target)
                        ? digest
                        : _publicSegmentDigest(base, target, headers),
                  );
                }
                // Connection reuse is independent of the cleaner's decision
                // to keep or remove the verified group.
                final digest = _publicSegmentDigest(
                  base,
                  target,
                  headers,
                  onReusable: demand != null && demand != target
                      ? () => warmed = true
                      : null,
                );
                final first = opening;
                opening = null;
                if (first != null &&
                    _readAhead &&
                    cursor.first &&
                    !_disposed &&
                    !_pausePrefetch &&
                    _transfers.length < maxConcurrentRequests &&
                    _supportsReadAhead(text, base)) {
                  final local = _register(
                    first,
                    _childHeaders(base, first, headers),
                    track: cursor,
                    occurrence: '$playlistId:0',
                  );
                  final resource = _resources[local]!;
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
    var firstOnly =
        warmed &&
        demand != null &&
        demand.origin == base.origin &&
        _idleClients.isNotEmpty &&
        _verifiedVod?.expired == false &&
        !_disposed;
    // A finite Origin relay also serves MAP and BYTERANGE playlists. Their
    // demand reads share backoff and delivery tracking, never speculation.
    final media =
        sequential ||
        (_readAhead &&
            !_manifestOnly &&
            cleaned.contains('#EXT-X-ENDLIST') &&
            cleaned.contains('#EXTINF:'));
    final resumeIndex =
        sequential && cursor.first && _resumePosition > Duration.zero
        ? _resumeSegmentIndex(cleaned, _resumePosition)
        : null;
    _Resource? openingSegment;
    _Resource? previous;
    var sequence = 0;
    var nextIsPlaylist = false;
    const variant = '#EXT-X-STREAM-INF:';
    late final multipleVariants =
        _readAhead && cleaned.lastIndexOf(variant) > cleaned.indexOf(variant);
    late final separateTracks =
        !cursor.singleRendition ||
        multipleVariants ||
        cleaned.contains('#EXT-X-MEDIA:');
    final canPair =
        sequential &&
        !separateTracks &&
        !text.contains('#EXT-X-DISCONTINUITY') &&
        _verifiedVod == null;
    var longPart = false;
    String child(String value, {required bool playlist, bool segment = false}) {
      final target = base.resolve(value);
      if (_manifestOnly && !playlist && !segment) {
        if (firstOnly) {
          firstOnly = false;
          if (target == demand &&
              VerifiedVodManifests.isPlainResource(target, headers)) {
            final id = _register(
              target,
              _childHeaders(base, target, headers),
              track: cursor,
              occurrence: '$playlistId:0',
              verifiedOpening: demand,
            );
            cursor.opening = _resources[id]!;
            return '$_localPrefix$id';
          }
        }
        _policy.ensureUriAllowed(target);
        return target.toString();
      }
      final linked = segment && sequential;
      final registered = _register(
        target,
        _childHeaders(base, target, headers),
        playlist: playlist,
        track: linked ? cursor : null,
        relayedSegment: segment && !sequential,
        // Repeated URIs are legal. Link occurrences, never shared URLs.
        // Reopening the same VOD playlist reuses the same bounded slots.
        occurrence: linked ? '$playlistId:${sequence++}' : null,
      );
      if (playlist && separateTracks) {
        final child = _resources[registered]!.cursor;
        child.singleRendition = false;
        if (multipleVariants && child.first) child.waitForSelection = true;
      }
      if (linked) {
        final current = _resources[registered]!;
        current.longPart = longPart;
        longPart = false;
        if (sequence == 1) {
          cursor.opening = openingSegment = current;
          current.resumeLead = null;
        } else if (sequence - 1 == resumeIndex) {
          openingSegment?.resumeLead = previous;
        }
        previous?.next = current;
        current.next = null;
        previous = current;
      }
      return '$_localPrefix$registered';
    }

    return cleaned
        .split('\n')
        .map((line) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) return line;
          if ((canPair || cursor.coversReserve) &&
              trimmed.startsWith('#EXTINF:')) {
            final enough =
                (hlsSegmentSeconds(trimmed) ?? 0) >
                publicWorkerResumeBuffer.inSeconds;
            cursor.coversReserve = cursor.coversReserve && enough;
            longPart = canPair && enough;
          }
          if (!trimmed.startsWith('#')) {
            final value = child(
              trimmed,
              playlist: nextIsPlaylist,
              segment: media && !nextIsPlaylist,
            );
            nextIsPlaylist = false;
            return value;
          }
          if (trimmed.startsWith('#EXT-X-STREAM-INF:')) nextIsPlaylist = true;
          if (!line.contains('URI="')) return line;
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
    Map<String, String> headers, {
    _OpeningProof? staging,
    void Function()? onReusable,
  }) async {
    final bytes = await _publicSegmentPrefix(
      base,
      target,
      headers,
      staging: staging,
      onReusable: onReusable,
    );
    return bytes == null ? null : sha256.convert(bytes).toString();
  }

  Future<List<int>?> _publicSegmentPrefix(
    Uri base,
    Uri target,
    Map<String, String> headers, {
    _OpeningProof? staging,
    void Function()? onReusable,
  }) async {
    if (_disposed ||
        !_manifestOnly ||
        _transfers.length >= maxConcurrentRequests ||
        !target.isScheme('https') ||
        target.origin != base.origin ||
        target.userInfo.isNotEmpty) {
      return null;
    }
    final transfer = _Transfer(this);
    staging?.active = transfer;
    var consumed = false;
    Future<List<int>?> read() async {
      final request = http.Request('GET', target)
        ..headers.addAll(_childHeaders(base, target, headers))
        ..headers['Accept-Encoding'] = 'identity'
        ..headers['Range'] = 'bytes=0-${hlsSignatureBytes - 1}';
      final response = await transfer.client.send(request);
      final reader = transfer.attach(response);
      if (reader == null) return null;
      if (staging != null &&
          (_openingRejected(target, response, manifest: false) ||
              !VerifiedVodManifests.canStageBody(response))) {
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
        if (transfer.cancelled ||
            bytes.length + reader.current.length > hlsSignatureBytes) {
          return null;
        }
        if (staging != null && reader.current.isNotEmpty) {
          transfer.openingByte();
        }
        bytes.addAll(reader.current);
      }
      if (bytes.length != hlsSignatureBytes) return null;
      consumed =
          response.persistentConnection &&
          response.headers['connection']?.toLowerCase() != 'close';
      if (consumed) onReusable?.call();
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
      staging?.active = null;
      _transfers.remove(transfer);
      await transfer.finish(reusable: consumed);
    }
  }

  static Map<String, String> _childHeaders(
    Uri from,
    Uri to,
    Map<String, String> headers,
  ) => ruleChildHeaders(from, to, headersForNetworkRedirect(from, to, headers));

  static const _mediaHeaders = [
    'content-type',
    'content-range',
    'accept-ranges',
  ];

  static void _copyMediaHeaders(
    http.StreamedResponse source,
    HttpResponse target,
  ) {
    for (final name in _mediaHeaders) {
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

  // A worker must give the current player a chance to set its file-local
  // option before FFmpeg sees the master. Never wait on a suspended UI.
  Future<void> _applyVariantOrder(VerifiedHlsOrder order) async {
    final parent = _segmentEvents;
    if (parent == null) {
      _onVariantOrder?.call(order);
      return;
    }
    final reply = ReceivePort();
    try {
      parent.send((order, reply.sendPort));
      await reply.first.timeout(VerifiedHlsOrder.budget, onTimeout: () => null);
    } finally {
      reply.close();
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _resources.clear();
    _resourceIds.clear();
    _lastHeaders = null;
    _openingPlaylist = null;
    _mp4Stream?.discard();
    _openingFile?.expiry?.cancel();
    _openingFile = null;
    _handoffExpiry?.cancel();
    _verifiedVod = null;
    _forgetRecent();
    _onVariantOrder = null;
    _timeline = null;
    _openingProofs = null;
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
  _Resource(this.uri, this.headers, this.playlist, this.track, this.segment);
  final Uri uri;
  final Map<String, String> headers;
  final bool playlist;
  // Allocated only for a playlist. Every occurrence of a media segment
  // links back to the single cursor of its own rendition.
  late final cursor = _HlsCursor();
  final _HlsCursor? track;
  final bool segment;
  _Resource? next;
  _Resource? resumeLead;
  bool longPart = false;
}

class _Transfer {
  _Transfer(this._bridge) : client = _bridge._leaseClient() {
    _bridge._transfers.add(this);
  }

  final NativeMediaBridge _bridge;
  http.Client client;
  StreamIterator<List<int>>? reader;
  bool _disconnected = false;
  bool _finished = false;

  bool get cancelled => _disconnected || _bridge._disposed;

  // Do not subscribe just to cancel a speculative or restricted success.
  // If it was never claimed, its private lease will be closed without a read.
  StreamIterator<List<int>>? attach(http.StreamedResponse response) {
    if (_finished || cancelled) return null;
    return reader = StreamIterator(response.stream);
  }

  // Let a speculative read finish only if bytes are actually arriving.
  // The decoder must never inherit its eight-second idle timeout.
  static const openingGrace = Duration(milliseconds: 120);
  Stopwatch? _openingProgress;
  void openingByte() => (_openingProgress ??= Stopwatch())
    ..reset()
    ..start();
  Future<void> joinOpening<T>(Future<T> ready) async {
    final progress = _openingProgress;
    if (progress == null || progress.elapsed >= openingGrace) return;
    try {
      await ready.timeout(openingGrace);
    } on TimeoutException {
      // The caller abandons this transfer and starts ordinary demand I/O.
    }
  }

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

  Future<void> cancel() {
    // A disconnect still stops an HLS retry after the failed lease was
    // returned. Only the first finish can release or close that lease.
    _disconnected = true;
    return finish(reusable: false);
  }

  Future<void> finish({required bool reusable}) async {
    if (_finished) return;
    _finished = true;
    try {
      await reader?.cancel();
    } catch (_) {
      reusable = false;
    }
    _bridge._releaseClient(client, reusable);
  }
}

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart' show parseHttpDate;

import '../domain/hls_playlist.dart';
import '../player/video/hls_ad_cleaner.dart' show openingBreakChecks;

/// Sent only after the current native request has matched the verified master.
/// A delayed worker message must never set an option on a replacement open.
final class VerifiedHlsOrder {
  VerifiedHlsOrder(this._first) : _until = DateTime.now().add(budget);
  static const budget = Duration(milliseconds: 150);
  final DateTime _until;
  final bool _first;

  void apply({required bool current, required void Function(bool) update}) {
    if (current && _until.isAfter(DateTime.now())) update(_first);
  }
}

/// A recent-episode entry can outlive its eight-second manifest handoff.
/// Retain only digests and the verified first segment duration. A new open
/// must fetch the root and any child again. This allows the demuxer's
/// immediate duplicate request to share that new response, never an old one.
final class VerifiedVodRoot {
  VerifiedVodRoot._(
    Uri root,
    Map<String, String> headers,
    List<int> bytes, {
    this.publicHttpOnly = false,
    this.openingSeconds = 0,
    Digest? child,
    Set<int> rejected = const {},
    DateTime? until,
    (int, int)? preferred,
  }) : _child = child,
       _preferred = preferred,
       _rejected = rejected,
       _until = until,
       _request = _key(root, headers),
       _body = sha256.convert(bytes);

  final bool publicHttpOnly;
  final Digest _request;
  final Digest _body;
  final double openingSeconds;
  final Digest? _child;
  final Set<int> _rejected;
  final DateTime? _until;
  final (int, int)? _preferred;
  bool get preferFirst => _preferred != null;
  bool get selectionOnly => preferFirst || _rejected.isNotEmpty;

  // No playlist text, URL, media bytes or request headers survive the probe.
  // A selection is a few line indices bound to the *original* master bytes.
  // In particular a no-store response is still fetched on every open.
  static VerifiedVodRoot? forSelection(
    Uri root,
    Map<String, String> headers,
    List<int> bytes,
    Set<int> rejected, {
    required Duration validFor,
    (int, int)? preferred,
  }) {
    if (rejected.isEmpty && preferred == null ||
        !VerifiedVodManifests.isPlainResource(root, {
          for (final e in headers.entries)
            if (e.key.toLowerCase() != 'accept') e.key: e.value,
        })) {
      return null;
    }
    return VerifiedVodRoot._(
      root,
      headers,
      bytes,
      rejected: Set.unmodifiable(rejected),
      preferred: preferred,
      until: DateTime.now().add(validFor),
    );
  }

  static Digest _key(Uri root, Map<String, String> headers) =>
      sha256.convert(utf8.encode(jsonEncode([root.toString(), headers])));

  VerifiedVodManifests? recheck(Uri root, Map<String, String> headers) {
    if (_until?.isAfter(DateTime.now()) == false ||
        _key(root, headers) != _request) {
      return null;
    }
    return VerifiedVodManifests._(
      Map.unmodifiable(headers),
      {},
      DateTime.now().add(VerifiedVodManifests.lifetime),
      null,
      identity: this,
      recheck: root,
    );
  }
}

/// A complete, uncredentialed VOD response can go directly from a successful
/// probe to its own native open. This object is never part of PlaybackLine,
/// the probe cache, a log, or storage. It contains no media or key bytes.
final class VerifiedVodManifests {
  VerifiedVodManifests._(
    this._headers,
    this._manifests,
    this._expires,
    this._openingSegment, {
    required this.identity,
    Uri? recheck,
    double leadSeconds = 0,
  }) : _recheck = recheck,
       _leadSeconds = leadSeconds;

  static const lifetime = Duration(seconds: 8);
  static const _maxBytes = 256 * 1024;
  final VerifiedVodRoot identity;
  Uri? _recheck;
  final Map<String, String> _headers;
  final Map<Uri, String> _manifests;
  final DateTime _expires;
  final double _leadSeconds;
  Uri? _openingSegment;

  bool get expired => !DateTime.now().isBefore(_expires);
  DateTime? get bodyExpiry => _manifests.isEmpty ? null : _expires;

  // A scheduling hint for the native demuxer only. Unlike supportsOpening,
  // this never authorizes the bridge to read a media segment in advance.
  double get leadSeconds => expired || _manifests.isEmpty ? 0 : _leadSeconds;

  // A master and its sole verified child, before either is consumed.
  bool get hasVerifiedRendition =>
      !identity.selectionOnly && _manifests.length == 2 && leadSeconds > 0;

  bool get supportsOpening => identity.openingSeconds > 0 && !expired;
  DateTime? get openingExpiry => opening == null ? null : _expires;

  /// A digest outlives a probe body. Reacquire the exact single-rendition
  /// VOD (including its child) or let the decoder perform an ordinary open.
  /// No next-episode URL or body is stored in the digest.
  Future<VerifiedVodManifests?> refreshForOpening(
    Future<http.StreamedResponse> Function(Uri, Map<String, String>) fetch,
    void Function() onProgress,
  ) async {
    if (!supportsOpening) return null;
    final root = _recheck;
    if (root == null) return _openingSegment == null ? null : this;
    final fresh = <Uri, String>{};
    var left = _maxBytes;
    Future<String?> load(Uri uri, Digest digest) async {
      if (expired || !_plainUrl(uri) || uri.origin != root.origin) return null;
      final sample = await fetch(uri, _headers);
      if ((sample.contentLength ?? 0) > left || !canStageBody(sample)) {
        return null;
      }
      final body = <int>[];
      await for (final bytes in sample.stream) {
        if (bytes.length > left || expired) return null;
        if (bytes.isNotEmpty) onProgress();
        left -= bytes.length;
        body.addAll(bytes);
      }
      if (!_completeResponse(uri, _headers, sample, body.length) ||
          sha256.convert(body) != digest) {
        return null;
      }
      final text = fresh[uri] = utf8.decode(body);
      final first = const LineSplitter()
          .convert(text)
          .map((s) => s.trim())
          .firstWhere((s) => s.isNotEmpty && !s.startsWith('#'));
      return first;
    }

    final head = await load(root, identity._body);
    if (head == null) return null;
    final child = identity._child;
    final media = child == null ? root : root.resolve(head);
    final first = child == null ? head : await load(media, child);
    if (first == null || expired) return null;
    return VerifiedVodManifests._(
      _headers,
      fresh,
      _expires,
      media.resolve(first),
      identity: identity,
    );
  }

  ({Uri media, Uri first, String text})? get opening {
    if (!supportsOpening || _openingSegment == null || _manifests.isEmpty) {
      return null;
    }
    final media = _manifests.keys.last;
    return (media: media, first: _openingSegment!, text: _manifests[media]!);
  }

  bool get openingConsumed =>
      supportsOpening &&
      _recheck == null &&
      _manifests.isEmpty &&
      _openingSegment == null;

  /// Transfer ownership before spawning a worker. Isolate.spawn copies its
  /// argument, so leaving a second copy in the caller could allow a replay.
  VerifiedVodManifests? move(
    Uri root,
    Map<String, String> headers, {
    bool fromStart = false,
    bool publicHttpOnly = false,
  }) {
    if (identity.publicHttpOnly != publicHttpOnly ||
        expired ||
        (_recheck ?? _manifests.keys.firstOrNull) != root ||
        !mapEquals(headers, _headers)) {
      return null;
    }
    final copy = VerifiedVodManifests._(
      _headers,
      Map.of(_manifests),
      _expires,
      fromStart ? _openingSegment : null,
      identity: identity,
      recheck: _recheck,
      leadSeconds: leadSeconds,
    );
    _manifests.clear();
    _recheck = null;
    _openingSegment = null;
    return copy;
  }

  /// Drop only the failed STREAM-INF and URI pairs, before the ordinary
  /// redirect, origin and segment rewrites. Keep audio, captions, comments
  /// and untested alternate renditions in their original order.
  String? selectVariants(
    Uri root,
    Map<String, String> headers,
    List<int> bytes,
    String text,
  ) {
    if (!identity.selectionOnly ||
        expired ||
        root != _recheck ||
        identity._until?.isAfter(DateTime.now()) != true ||
        !mapEquals(headers, _headers) ||
        sha256.convert(bytes) != identity._body) {
      return null;
    }
    final lines = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    // Only on a peak/resolution conflict, put the verified pair first.
    // Never cap the bitrate or discard another working rendition.
    final preferred = identity._preferred;
    final first = preferred == null
        ? -1
        : lines.indexWhere(
            (s) => s.trimLeft().startsWith('#EXT-X-STREAM-INF:'),
          );
    return [
      for (var i = 0; i < lines.length; i++) ...[
        if (i == first && preferred != null) ...[
          lines[preferred.$1],
          lines[preferred.$2],
        ],
        if (!identity._rejected.contains(i) &&
            i != preferred?.$1 &&
            i != preferred?.$2)
          lines[i],
      ],
    ].join('\n');
  }

  bool confirmFreshRoot(
    Uri uri,
    http.StreamedResponse response,
    List<int> bytes,
  ) {
    if (identity.selectionOnly) return false;
    final expected = _recheck;
    _recheck = null;
    return expected == uri &&
        !expired &&
        bytes.length <= _maxBytes &&
        _completeResponse(uri, _headers, response, bytes.length) &&
        sha256.convert(bytes) == identity._body;
  }

  /// Only a fresh start that consumed the exact media manifest may overlap
  /// the opening segment with an independent interstitial check.
  Uri? takeOpeningSegment() {
    if (expired || _manifests.isNotEmpty) return null;
    final segment = _openingSegment;
    _openingSegment = null;
    return segment;
  }

  String? take(Uri target, Map<String, String> headers) {
    if (expired || !mapEquals(headers, _headers)) return null;
    return _manifests.remove(target);
  }

  /// A master requires a single verified rendition, even if only the master
  /// can be reused.
  /// Fail closed on any uncertainty. The player will request its own copy.
  static VerifiedVodManifests? fromProbe({
    required Uri root,
    required Map<String, String> headers,
    required DateTime started,
    required http.StreamedResponse response,
    required List<int> bytes,
    bool publicHttpOnly = false,
    Uri? verifiedSegment,
    VerifiedVodRoot? fallback,
    ({Uri uri, http.StreamedResponse response, List<int> bytes})? child,
  }) {
    final expires = started.add(lifetime);
    if (!expires.isAfter(DateTime.now()) ||
        !isPlainPlaylist(root, headers) ||
        bytes.length + (child?.bytes.length ?? 0) > _maxBytes) {
      return null;
    }
    final manifests = <Uri, String>{};
    Uri? opening;
    var canPrime = false;
    var firstSeconds = 0.0;
    bool add(
      Uri uri,
      http.StreamedResponse sample,
      List<int> body,
      Uri? variant,
    ) {
      if (!_plainUrl(uri) ||
          uri.origin != root.origin ||
          !_completeResponse(uri, headers, sample, body.length)) {
        return false;
      }
      var text = utf8.decode(body);
      if (variant != null && fallback != null) {
        // Validate even references dropped from the view for this decoder.
        // The original status, headers and byte length were checked above.
        if (fallback.preferFirst) return false;
        final original = const LineSplitter().convert(text);
        for (final i in fallback._rejected) {
          if (i < 0 || i >= original.length) return false;
          final line = original[i].trim();
          if (line.startsWith('#EXT-X-STREAM-INF:') && !line.contains('URI=')) {
            continue;
          }
          if (line.isEmpty || line.startsWith('#')) return false;
          final target = uri.resolve(line);
          if (!_plainUrl(target) ||
              target.origin != root.origin ||
              target == variant) {
            return false;
          }
        }
        final filtered = fallback
            .recheck(uri, headers)
            ?.selectVariants(uri, headers, body, text);
        if (filtered == null) return false;
        text = filtered;
      }
      final lines = const LineSplitter().convert(text.trim());
      if (lines.isEmpty || lines.first != '#EXTM3U') return false;
      var entries = 0;
      var tags = 0;
      var discardMedia = false;
      for (final raw in lines.skip(1)) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#')) {
          if (line.contains('URI=')) return false;
          if (variant != null && line.startsWith('#EXT-X-STREAM-INF:') ||
              variant == null && line.startsWith('#EXTINF:')) {
            if (variant == null && tags == 0 && entries == 0) {
              firstSeconds = hlsSegmentSeconds(line) ?? 0;
            }
            tags++;
            continue;
          }
          if (line.startsWith('#EXT-X-VERSION:')) continue;
          if (variant != null ||
              !(line.startsWith('#EXT-X-MEDIA-SEQUENCE:') ||
                  line.startsWith('#EXT-X-TARGETDURATION:') ||
                  line == '#EXT-X-PLAYLIST-TYPE:VOD' ||
                  line == '#EXT-X-DISCONTINUITY' ||
                  line == '#EXT-X-ENDLIST')) {
            return false;
          }
          continue;
        }
        final target = uri.resolve(line);
        if (!_publicUrl(target) ||
            target.origin != root.origin ||
            variant != null && target != variant) {
          return false;
        }
        if (target.hasQuery) {
          if (variant != null ||
              target.query.isEmpty ||
              !target.path.toLowerCase().endsWith('.ts')) {
            return false;
          }
          discardMedia = true;
        }
        if (variant == null &&
            entries == 0 &&
            target == verifiedSegment &&
            target.path.toLowerCase().endsWith('.ts')) {
          opening = target;
        }
        entries++;
      }
      if (tags == 0 ||
          tags != entries ||
          (variant != null ? entries != 1 : lines.last != '#EXT-X-ENDLIST')) {
        return false;
      }
      if (discardMedia) {
        // Android may replay only the original public master. Validate the
        // entire child above but keep neither its body, digest nor first URL.
        if (!publicHttpOnly ||
            kIsWeb ||
            defaultTargetPlatform != TargetPlatform.android ||
            fallback != null ||
            uri != child?.uri ||
            !uri.path.endsWith('.m3u8') ||
            opening == null ||
            manifests[root]?.contains('?') != false ||
            headers.values.any((value) => value.contains('?'))) {
          return false;
        }
        opening = null;
        return true;
      }
      if (variant == null) {
        canPrime =
            (firstSeconds * Duration.microsecondsPerSecond).isFinite &&
            firstSeconds > 0 &&
            opening != null &&
            fallback == null &&
            entries > 1 &&
            entries <= 4096 &&
            openingBreakChecks(text, uri) != null;
      }
      manifests[uri] = text;
      return true;
    }

    try {
      if (!add(root, response, bytes, child?.uri)) return null;
      if (child != null &&
          (child.uri == root ||
              !add(child.uri, child.response, child.bytes, null))) {
        return null;
      }
      return VerifiedVodManifests._(
        Map.unmodifiable(headers),
        manifests,
        expires,
        opening,
        leadSeconds: opening != null && fallback == null ? firstSeconds : 0,
        identity: VerifiedVodRoot._(
          root,
          headers,
          bytes,
          publicHttpOnly: publicHttpOnly,
          openingSeconds: canPrime ? firstSeconds : 0,
          child: canPrime && child != null ? sha256.convert(child.bytes) : null,
        ),
      );
    } on FormatException {
      return null;
    } on ArgumentError {
      // A noncanonical URI disables this optional optimization only.
      return null;
    }
  }

  /// A public playlist GET without request credentials or query parameters.
  /// This alone does not qualify a response for reuse.
  static bool isPlainPlaylist(Uri uri, Map<String, String> headers) =>
      uri.path.endsWith('.m3u8') && isPlainResource(uri, headers);

  static bool isPlainResource(Uri uri, Map<String, String> headers) =>
      _plainUrl(uri) && _publicHeaders(headers);

  static bool _plainUrl(Uri uri) => !uri.hasQuery && _publicUrl(uri);

  static bool _publicUrl(Uri uri) =>
      uri.isScheme('https') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment &&
      !uri.path.toLowerCase().contains('/api/v3/playlist/');

  static bool _publicHeaders(Map<String, String> headers) {
    for (final entry in headers.entries) {
      switch (entry.key.toLowerCase()) {
        case 'user-agent':
        case 'accept-language':
          break;
        case 'accept':
          if (entry.value != '*/*') return false;
        case 'referer':
          final uri = Uri.tryParse(entry.value);
          if (uri == null || !_plainUrl(uri)) return false;
        default:
          return false;
      }
    }
    return true;
  }

  // Keep the body only if the complete one-shot handoff fits inside
  // the response's freshness window. Unknown directives fail closed.
  static bool _fresh(Map<String, String> h) {
    final control = h['cache-control']?.toLowerCase();
    if (control == null || control == 'public') {
      return !h.containsKey('expires') && !h.containsKey('age');
    }
    int? seconds;
    for (final directive in control.split(',')) {
      final item = directive.trim();
      if (item == 'public') continue;
      final value = RegExp(r'^max-age=(\d{1,9})$').firstMatch(item);
      if (value == null || seconds != null) return false;
      seconds = int.parse(value[1]!);
    }
    final age = h['age'] ?? '0';
    if (seconds == null ||
        !RegExp(r'^\d{1,9}$').hasMatch(age) ||
        int.parse(age) + lifetime.inSeconds >= seconds) {
      return false;
    }
    try {
      final now = DateTime.now().toUtc();
      final date = parseHttpDate(h['date'] ?? '');
      final through = now.add(lifetime);
      return !date.isAfter(now.add(const Duration(seconds: 5))) &&
          date.add(Duration(seconds: seconds)).isAfter(through) &&
          (!h.containsKey('expires') ||
              parseHttpDate(h['expires']!).isAfter(through));
    } on FormatException {
      return false;
    }
  }

  static bool canStageBody(http.StreamedResponse response) =>
      const {200, 206}.contains(response.statusCode) &&
      // HTTP clients normalize response names. Reject ambiguous maps rather
      // than overlooking a differently-cased restriction.
      !response.headers.keys.any((n) => n != n.toLowerCase()) &&
      !const [
        'set-cookie',
        'vary',
        'content-encoding',
        'pragma',
        'www-authenticate',
        'location',
      ].any(response.headers.containsKey) &&
      _fresh(response.headers);

  static bool _completeResponse(
    Uri uri,
    Map<String, String> headers,
    http.StreamedResponse response,
    int bytes,
  ) {
    final request = response.request;
    if (request == null ||
        request.url != uri ||
        request.method != 'GET' ||
        response.isRedirect ||
        bytes <= 0 ||
        response.contentLength != null && response.contentLength != bytes) {
      return false;
    }
    final actual = {
      for (final e in request.headers.entries)
        if (e.key.toLowerCase() != 'range') e.key.toLowerCase(): e.value,
    };
    if (!mapEquals(actual, {
      for (final e in headers.entries) e.key.toLowerCase(): e.value,
    })) {
      return false;
    }
    final h = response.headers;
    if (!canStageBody(response)) return false;
    if (response.statusCode == 200) return !h.containsKey('content-range');
    return response.statusCode == 206 &&
        h['content-range'] == 'bytes 0-${bytes - 1}/$bytes';
  }
}

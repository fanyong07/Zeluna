import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// A recent-episode entry can outlive its eight-second manifest handoff.
/// Retain only digests of its request and verified VOD root. A new open
/// must fetch the root and any child again. This allows the demuxer's
/// immediate duplicate request to share that new response, never an old one.
final class VerifiedVodRoot {
  VerifiedVodRoot._(Uri root, Map<String, String> headers, List<int> bytes)
    : _request = _key(root, headers),
      _body = sha256.convert(bytes);

  final Digest _request;
  final Digest _body;

  static Digest _key(Uri root, Map<String, String> headers) =>
      sha256.convert(utf8.encode(jsonEncode([root.toString(), headers])));

  VerifiedVodManifests? recheck(Uri root, Map<String, String> headers) {
    if (_key(root, headers) != _request) return null;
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
  }) : _recheck = recheck;

  static const lifetime = Duration(seconds: 8);
  static const _maxBytes = 256 * 1024;
  final VerifiedVodRoot identity;
  Uri? _recheck;
  final Map<String, String> _headers;
  final Map<Uri, String> _manifests;
  final DateTime _expires;
  Uri? _openingSegment;

  bool get expired => !DateTime.now().isBefore(_expires);

  /// Transfer ownership before spawning a worker. Isolate.spawn copies its
  /// argument, so leaving a second copy in the caller could allow a replay.
  VerifiedVodManifests? move(
    Uri root,
    Map<String, String> headers, {
    bool fromStart = false,
  }) {
    if (expired ||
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
    );
    _manifests.clear();
    _recheck = null;
    _openingSegment = null;
    return copy;
  }

  bool confirmFreshRoot(
    Uri uri,
    http.StreamedResponse response,
    List<int> bytes,
  ) {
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

  /// A master is eligible only together with its single verified rendition.
  /// Fail closed on any uncertainty. The player will request its own copy.
  static VerifiedVodManifests? fromProbe({
    required Uri root,
    required Map<String, String> headers,
    required DateTime started,
    required http.StreamedResponse response,
    required List<int> bytes,
    Uri? verifiedSegment,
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
      final text = utf8.decode(body);
      final lines = const LineSplitter().convert(text.trim());
      if (lines.isEmpty || lines.first != '#EXTM3U') return false;
      var entries = 0;
      var tags = 0;
      for (final raw in lines.skip(1)) {
        final line = raw.trim();
        if (line.isEmpty) continue;
        if (line.startsWith('#')) {
          if (line.contains('URI=')) return false;
          if (variant != null && line.startsWith('#EXT-X-STREAM-INF:') ||
              variant == null && line.startsWith('#EXTINF:')) {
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
        if (!_plainUrl(target) ||
            target.origin != root.origin ||
            variant != null && target != variant) {
          return false;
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
        identity: VerifiedVodRoot._(root, headers, bytes),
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

  static bool _plainUrl(Uri uri) =>
      uri.isScheme('https') &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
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
    // Respect any explicit cache restrictions, including unknown directives.
    if (const [
          'set-cookie',
          'vary',
          'content-encoding',
          'expires',
          'pragma',
          'age',
          'www-authenticate',
          'location',
        ].any(h.containsKey) ||
        h.containsKey('cache-control') &&
            h['cache-control']?.toLowerCase() != 'public') {
      return false;
    }
    if (response.statusCode == 200) return !h.containsKey('content-range');
    return response.statusCode == 206 &&
        h['content-range'] == 'bytes 0-${bytes - 1}/$bytes';
  }
}

import '../core/identity/stable_identity.dart';
import '../domain/anime_models.dart';
import '../sources/media_library_adapter.dart';

/// Facts about the current row, never a substitute for validating request
/// identity, access policy, freshness, or a successful device check.
extension PlaybackRouteFacts on PlaybackLine {
  bool get hasRouteUrl => url?.trim().isNotEmpty == true;
  bool get availableWithUrl => available && hasRouteUrl;
  bool get needsDeviceCheck =>
      !clientVerified && (requiresClientProbe || cacheState == 'stale');

  // Some providers fill in a chapter page URL as well as a resolver.
  // It must not become a selectable or copyable media URL.
  bool get isChapterResolution =>
      clientResolver != null ||
      diagnosticStatus == PlaybackDiscoveryStatus.clientResolverRequired;
}

/// Opaque and short-lived. Never use a logged or persistent key for a live
/// request: signed queries, all header values and the transport policy matter.
final class PlaybackRequestKey {
  PlaybackRequestKey._(this._identity, Map<String, String> headers)
    : _headers = _normalized(headers);

  final Object _identity;
  final Map<Object, String> _headers;

  static Map<Object, String> _normalized(Map<String, String> headers) {
    if (headers.isEmpty) return const {};
    final result = {
      for (final h in headers.entries) h.key.toLowerCase(): h.value,
    };
    // If both X and x are present, the transport can use the last entry.
    // Keep the original spelling and order in this ambiguous case.
    return result.length == headers.length
        ? result
        : {
            for (final (index, entry) in headers.entries.indexed)
              (index, entry.key): entry.value,
          };
  }

  @override
  bool operator ==(Object other) =>
      other is PlaybackRequestKey &&
      _identity == other._identity &&
      _headers.length == other._headers.length &&
      _headers.entries.every((h) => other._headers[h.key] == h.value);

  @override
  int get hashCode => _headers.isEmpty
      ? _identity.hashCode
      : Object.hash(
          _identity,
          Object.hashAllUnordered(
            _headers.entries.map((h) => Object.hash(h.key, h.value)),
          ),
        );
}

/// Distinct source cards can retry the same media. Private libraries attach
/// credentials when opening, so their requests never alias public URLs.
Object _mediaContext(PlaybackLine line) {
  final url = line.url?.trim() ?? '';
  final task = line.clientResolver;
  final origin = task != null
      ? (
          playbackSourceSlot(line),
          task.pageUrl,
          task.referer,
          task.ruleId,
          task.userAgent,
          task.pageHosts.join(','),
          task.mediaHosts.join(','),
        )
      : line is MediaLibraryPlaybackLine || url.isEmpty
      ? rejectedPlaybackProbeKey(line) ?? playbackSourceSlot(line)
      : null;
  return (line.episodeId, origin, url, line.publicHttpOnly);
}

PlaybackRequestKey playbackMediaRequestKey(PlaybackLine line) =>
    PlaybackRequestKey._(_mediaContext(line), line.headers);

bool playbackRepeatsMediaRequest(PlaybackLine first, PlaybackLine second) =>
    identical(first, second) ||
    (_mediaContext(first) == _mediaContext(second) &&
        samePlaybackLineHeaders(first.headers, second.headers));

bool playbackRequestFailed(PlaybackLine line, Set<PlaybackRequestKey> failed) =>
    failed.isNotEmpty && failed.contains(playbackMediaRequestKey(line));

/// Keep original ids for bookmarks and visible names. They are scoped to
/// the supplier and episode, not globally unique media identifiers.
Object playbackSourceSlot(PlaybackLine line) => (
  line.episodeId,
  line.providerId,
  line.sourceInventoryId,
  line.sourceName,
  line.id,
  line.animeMirror,
  line is MediaLibraryPlaybackLine,
);

Object playbackRouteKey(PlaybackLine line) => (
  playbackSourceSlot(line),
  line.queryLocation,
  playbackMediaRequestKey(line),
);

bool samePlaybackRoute(PlaybackLine? left, PlaybackLine? right) =>
    left != null &&
    right != null &&
    (identical(left, right) ||
        (left.id == right.id &&
            left.queryLocation == right.queryLocation &&
            playbackSourceSlot(left) == playbackSourceSlot(right) &&
            playbackRepeatsMediaRequest(left, right)));

/// Inventory may coalesce aliases from one source, but its verification
/// status cannot be borrowed by a different source or trust context.
Object playbackInventoryKey(PlaybackLine line) {
  if (line is MediaLibraryPlaybackLine || !line.hasRouteUrl) {
    return playbackRouteKey(line);
  }
  return (
    line.providerId,
    line.sourceName,
    line.animeMirror,
    line.queryLocation,
    _registeredRoute(line),
    playbackMediaRequestKey(line),
    line.serverVerified,
    line.clientVerified,
    line.requiresClientProbe,
  );
}

Object? _registeredRoute(PlaybackLine line) =>
    line.sourceInventoryId.isEmpty ? null : (line.sourceInventoryId, line.id);

final _urlDigests = Expando<String>();

/// A probe updates verification, not the identity of the submitted request.
/// Rejected clips may intentionally omit their URL. Only the transient digest
/// remains on that result. The URL itself is immutable, the headers may vary.
Object playbackProbeKey(PlaybackLine line) {
  if (line.clientResolver != null) return playbackRouteKey(line);
  final rejected = rejectedPlaybackProbeKey(line);
  if (rejected != null) return rejected;
  final digest = _urlDigests[line] ??= stableDigest(line.url ?? '');
  return PlaybackRequestKey._((
    playbackSourceSlot(line),
    line.queryLocation,
    digest,
  ), line.headers);
}

// Retain only the existing opaque probe key, not a removed media URL.
// A retryable failure keeps its URL and can still be upgraded.
final _rejectedProbes = Expando<Object>();

Object? rejectedPlaybackProbeKey(PlaybackLine? line) =>
    line != null && line.url == null ? _rejectedProbes[line] : null;

bool rememberPlaybackRejection(PlaybackLine submitted, PlaybackLine result) {
  if (result.available ||
      result.url != null ||
      !submitted.hasRouteUrl ||
      playbackSourceSlot(submitted) != playbackSourceSlot(result)) {
    return false;
  }
  _rejectedProbes[result] = playbackProbeKey(submitted);
  return true;
}

/// A pending chapter has no final URL or response headers yet. Permit this
/// one transition within the same supplier, never between resolved siblings.
bool isPendingPlaybackResolver(PlaybackLine line) =>
    line.clientResolver != null && !line.hasRouteUrl;

bool _resolves(PlaybackLine before, PlaybackLine after) =>
    isPendingPlaybackResolver(before) &&
    after.hasRouteUrl &&
    playbackSourceSlot(before) == playbackSourceSlot(after);

List<PlaybackLine> upsertPlaybackLine(
  Iterable<PlaybackLine> lines,
  PlaybackLine replacement,
) {
  final result = <PlaybackLine>[];
  var replaced = false;
  for (final line in lines) {
    if (samePlaybackRoute(line, replacement) || _resolves(line, replacement)) {
      if (!replaced) result.add(replacement);
      replaced = true;
    } else {
      result.add(line);
    }
  }
  if (!replaced) result.add(replacement);
  return List<PlaybackLine>.unmodifiable(result);
}

bool samePlaybackLineHeaders(
  Map<String, String> left,
  Map<String, String> right,
) {
  if (identical(left, right)) return true;
  if (left.length != right.length) return false;
  // Equal spelling and iteration order need no copies. Otherwise compare
  // normalized snapshots, including the order of ambiguous duplicate names.
  final names = right.keys.iterator;
  for (final name in left.keys) {
    if (!names.moveNext() || name != names.current) {
      return PlaybackRequestKey._(0, left) == PlaybackRequestKey._(0, right);
    }
    if (left[name] != right[name]) return false;
  }
  return true;
}

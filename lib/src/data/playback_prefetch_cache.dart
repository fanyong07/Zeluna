import '../domain/anime_models.dart';
import '../playback/playback_request_identity.dart';

/// Keeps a small, short-lived copy of backend playback results so a detail-page
/// prefetch can be handed directly to the player without another HTTP roundtrip.
class PlaybackPrefetchCache {
  PlaybackPrefetchCache({
    this.ttl = const Duration(seconds: 90),
    this.maxEntries = 64,
    DateTime Function()? now,
  }) : assert(ttl > Duration.zero),
       assert(maxEntries > 0),
       _now = now ?? DateTime.now;

  final Duration ttl;
  final int maxEntries;
  final DateTime Function() _now;
  final Map<String, _PlaybackPrefetchEntry> _entries =
      <String, _PlaybackPrefetchEntry>{};

  List<PlaybackLine>? read(
    String key, {
    Duration minValidity = const Duration(seconds: 15),
  }) {
    final now = _now();
    _removeExpiredEntries(now);
    final entry = _entries[key];
    if (entry == null) return null;
    // A warmup needs a longer window than immediate playback. Only evict
    // truly expired lines; a caller's safety margin applies to this read only.
    final lines = entry.lines
        .where((line) => line.expiresAt?.isAfter(now) ?? true)
        .toList(growable: false);
    if (lines.isEmpty) {
      _entries.remove(key);
      return null;
    }
    if (lines.length != entry.lines.length) {
      _entries[key] = _PlaybackPrefetchEntry(
        lines: List<PlaybackLine>.unmodifiable(lines),
        expiresAt: entry.expiresAt,
      );
    }
    final threshold = now.add(minValidity);
    final usable = lines.where(
      (line) => line.expiresAt?.isAfter(threshold) ?? true,
    );
    final result = List<PlaybackLine>.unmodifiable(usable);
    return result.isEmpty ? null : result;
  }

  void write(String key, Iterable<PlaybackLine> lines, {Duration? ttl}) {
    final now = _now();
    final reusable = lines
        .where((line) => _isReusable(line, now))
        .toList(growable: false);
    if (reusable.isEmpty) {
      _entries.remove(key);
      return;
    }
    _removeExpiredEntries(now);
    // Reinsert existing keys so eviction follows recent write order.
    _entries.remove(key);
    while (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = _PlaybackPrefetchEntry(
      lines: List<PlaybackLine>.unmodifiable(reusable),
      expiresAt: now.add(ttl ?? this.ttl),
    );
  }

  void clear() => _entries.clear();

  void removePrefix(String prefix) =>
      _entries.removeWhere((key, _) => key.startsWith(prefix));

  void removeWhere(String key, bool Function(PlaybackLine) reject) {
    final entry = _entries[key];
    if (entry == null) return;
    final kept = entry.lines.where((line) => !reject(line)).toList();
    if (kept.length == entry.lines.length) return;
    if (kept.isEmpty) {
      _entries.remove(key);
    } else {
      _entries[key] = _PlaybackPrefetchEntry(
        lines: List.unmodifiable(kept),
        expiresAt: entry.expiresAt,
      );
    }
  }

  void remove(String key) => _entries.remove(key);

  int get length => _entries.length;

  void _removeExpiredEntries(DateTime now) {
    _entries.removeWhere((_, entry) => !entry.expiresAt.isAfter(now));
  }

  static bool _isReusable(PlaybackLine line, DateTime now) {
    final expiresAt = line.expiresAt;
    if (expiresAt != null && !expiresAt.isAfter(now)) {
      return false;
    }
    final rawUrl = line.url?.trim() ?? '';
    if (rawUrl.isEmpty) {
      // Preserve an explicit chapter task alongside direct media. It still
      // needs the scoped resolver and a device probe, never direct playback.
      return line.clientResolver != null &&
          line.publicHttpOnly &&
          line.requiresClientProbe &&
          !line.available &&
          !line.serverVerified &&
          !line.clientVerified;
    }
    final uri = Uri.tryParse(rawUrl);
    if (uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }
    return line.available ||
        line.serverVerified ||
        line.clientVerified ||
        line.requiresClientProbe;
  }
}

class _PlaybackPrefetchEntry {
  const _PlaybackPrefetchEntry({required this.lines, required this.expiresAt});

  final List<PlaybackLine> lines;
  final DateTime expiresAt;
}

/// A short-lived, verified route set prepared for an upcoming episode.
///
/// Unlike persistent provider memory, this bundle may contain ephemeral media
/// URLs and therefore must only live in the bounded runtime cache below.
final class NextEpisodeWarmupBundle {
  NextEpisodeWarmupBundle._({
    required this.episodeIdentity,
    required this.primary,
    required List<PlaybackLine> fallbacks,
    required this.preferredProviderId,
    required this.preparedAt,
    required this.cacheUntil,
    required this.earliestExpiry,
  }) : fallbacks = List<PlaybackLine>.unmodifiable(fallbacks),
       allLines = List<PlaybackLine>.unmodifiable(<PlaybackLine>[
         primary,
         ...fallbacks,
       ]);

  final String episodeIdentity;
  final PlaybackLine primary;
  final List<PlaybackLine> fallbacks;
  final String? preferredProviderId;
  final DateTime preparedAt;
  final DateTime cacheUntil;
  final DateTime? earliestExpiry;
  final List<PlaybackLine> allLines;

  PlaybackLine? get fallback => fallbacks.isEmpty ? null : fallbacks.first;
}

/// Stores a verified primary and at most one verified fallback per episode.
///
/// Reads apply both the cache TTL and the caller's expected minimum route
/// validity. If the original primary becomes stale while its fallback remains
/// fresh, the fallback is promoted instead of turning the whole entry into a
/// miss.
final class NextEpisodeWarmupCache {
  NextEpisodeWarmupCache({
    this.ttl = const Duration(minutes: 45),
    this.maxEntries = 8,
    DateTime Function()? now,
  }) : assert(ttl > Duration.zero),
       assert(maxEntries > 0),
       _now = now ?? DateTime.now;

  final Duration ttl;
  final int maxEntries;
  final DateTime Function() _now;
  final _entries = <String, NextEpisodeWarmupBundle>{};

  NextEpisodeWarmupBundle? read(
    String key, {
    Duration minValidity = Duration.zero,
  }) {
    assert(minValidity >= Duration.zero);
    final now = _now();
    _removeExpiredEntries(now);
    final bundle = _entries[key];
    if (bundle == null) return null;
    // Only time can change the eligibility of these verified rows.
    final firstExpiry = bundle.earliestExpiry;
    if (firstExpiry == null || firstExpiry.isAfter(now.add(minValidity))) {
      return bundle;
    }
    // At most two routes. A strict preflight may temporarily exclude a
    // still-playable route, so only persist the promotion after real expiry.
    final expired = !firstExpiry.isAfter(now);
    final threshold = expired ? now : now.add(minValidity);
    final valid = bundle.allLines
        .where((line) => line.expiresAt?.isAfter(threshold) ?? true)
        .firstOrNull;
    if (valid == null) {
      if (expired) _entries.remove(key);
      return null;
    }
    final fresh = _bundle(
      episodeIdentity: bundle.episodeIdentity,
      lines: [valid],
      preferredProviderId: bundle.preferredProviderId,
      preparedAt: bundle.preparedAt,
      cacheUntil: bundle.cacheUntil,
    );
    if (expired) _entries[key] = fresh;
    return valid.expiresAt?.isAfter(now.add(minValidity)) == false
        ? null
        : fresh;
  }

  NextEpisodeWarmupBundle? write(
    String key, {
    required String episodeIdentity,
    required PlaybackLine primary,
    Iterable<PlaybackLine> fallbacks = const <PlaybackLine>[],
    String? preferredProviderId,
    DateTime? preparedAt,
    Duration? ttl,
  }) {
    final now = _now();
    final identity = episodeIdentity.trim();
    final reusable = <PlaybackLine>[];
    for (final line in [primary, ...fallbacks]) {
      if (line.episodeId != primary.episodeId ||
          !isVerifiedReusable(line, now)) {
        continue;
      }
      if (reusable.isNotEmpty &&
          playbackRepeatsMediaRequest(reusable.first, line)) {
        continue;
      }
      reusable.add(line);
      if (reusable.length == 2) break;
    }
    if (identity.isEmpty || reusable.isEmpty) {
      _entries.remove(key);
      return null;
    }
    final effectivePreparedAt = preparedAt ?? now;
    final expiresAt = effectivePreparedAt.add(ttl ?? this.ttl);
    if (!expiresAt.isAfter(now)) {
      _entries.remove(key);
      return null;
    }
    final bundle = _bundle(
      episodeIdentity: identity,
      lines: reusable,
      preferredProviderId: preferredProviderId,
      preparedAt: effectivePreparedAt,
      cacheUntil: expiresAt,
    );
    _removeExpiredEntries(now);
    _entries.remove(key);
    while (_entries.length >= maxEntries) {
      _entries.remove(_entries.keys.first);
    }
    _entries[key] = bundle;
    return bundle;
  }

  void removeWhere(String key, bool Function(PlaybackLine) reject) {
    final entry = _entries[key];
    if (entry == null) return;
    final kept = entry.allLines.where((line) => !reject(line)).toList();
    if (kept.length == entry.allLines.length) return;
    if (kept.isEmpty) {
      _entries.remove(key);
    } else {
      _entries[key] = _bundle(
        episodeIdentity: entry.episodeIdentity,
        lines: kept,
        preferredProviderId: entry.preferredProviderId,
        preparedAt: entry.preparedAt,
        cacheUntil: entry.cacheUntil,
      );
    }
  }

  void remove(String key) => _entries.remove(key);

  void clear() => _entries.clear();

  void removePrefix(String prefix) =>
      _entries.removeWhere((key, _) => key.startsWith(prefix));

  int get length => _entries.length;

  void _removeExpiredEntries(DateTime now) {
    _entries.removeWhere((_, entry) => !entry.cacheUntil.isAfter(now));
  }

  /// A stale server hit requires a new device check. Its URL remains in
  /// the inventory, but neither the cache nor the fast path may autoplay it.
  static bool isVerifiedReusable(PlaybackLine line, DateTime minExpiry) {
    if (!line.available ||
        (!line.clientVerified &&
            (!line.serverVerified ||
                line.requiresClientProbe ||
                line.cacheState == 'stale')) ||
        line.expiresAt?.isAfter(minExpiry) == false) {
      return false;
    }
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    return uri != null &&
        uri.host.isNotEmpty &&
        (uri.scheme == 'http' || uri.scheme == 'https');
  }

  static NextEpisodeWarmupBundle _bundle({
    required String episodeIdentity,
    required List<PlaybackLine> lines,
    required String? preferredProviderId,
    required DateTime preparedAt,
    required DateTime cacheUntil,
  }) {
    final expiries = lines.map((line) => line.expiresAt).whereType<DateTime>();
    DateTime? earliestExpiry;
    for (final expiry in expiries) {
      if (earliestExpiry == null || expiry.isBefore(earliestExpiry)) {
        earliestExpiry = expiry;
      }
    }
    final preferred = preferredProviderId?.trim();
    return NextEpisodeWarmupBundle._(
      episodeIdentity: episodeIdentity,
      primary: lines.first,
      fallbacks: lines.skip(1).take(1).toList(growable: false),
      preferredProviderId: preferred == null || preferred.isEmpty
          ? null
          : preferred,
      preparedAt: preparedAt,
      cacheUntil: cacheUntil,
      earliestExpiry: earliestExpiry,
    );
  }
}

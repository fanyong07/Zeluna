import 'dart:collection';

import '../core/identity/stable_identity.dart';
import '../player/skip/skip_segment.dart';
import 'client_media_resolver.dart';
import 'content_classification.dart';
import 'reviewed_hls.dart';
import 'route_ad_risk.dart';

/// Hive stores integers as doubles. Older readers already accept decimal
/// strings for IDs. Keep small IDs numeric, and keep HTTP payloads typed.
Object storedMediaId(int value) =>
    value > 9007199254740991 || value < -9007199254740991
    ? value.toString()
    : value;

enum AnimeHomeTab {
  recent('最近更新'),
  recommended('推荐'),
  browse('片库');

  const AnimeHomeTab(this.label);
  final String label;
}

class AnimeSubject {
  const AnimeSubject({
    required this.id,
    required this.title,
    required this.originalTitle,
    this.searchAliases = const [],
    this.restrictedContent = false,
    this.animation,
    required this.summary,
    required this.coverUrl,
    required this.bannerUrl,
    required this.date,
    required this.platform,
    required this.language,
    required this.region,
    required this.status,
    required this.categories,
    required this.tags,
    required this.totalEpisodes,
    this.ratingScore,
    this.ratingRank,
    this.ratingTotal,
    this.source = 'bangumi',
    this.stableKey,
    this.legacyId,
    this.legacyIds = const [],
  });

  final int id;
  final String title;
  final String originalTitle;
  // Response-only search evidence. Keep library and playback data unchanged.
  final List<String> searchAliases;

  /// An explicit catalogue type. Older library rows still use their labels.
  final bool? animation;
  final String summary;
  final String? coverUrl;
  final String? bannerUrl;
  final String? date;
  final String platform;
  final String language;
  final String region;
  final String status;
  final List<AnimeCategory> categories;
  final List<AnimeTag> tags;
  final int totalEpisodes;
  final double? ratingScore;
  final int? ratingRank;
  final int? ratingTotal;
  final String source;
  final String? stableKey;
  final int? legacyId;
  final List<int> legacyIds;

  /// Keep positive evidence that may disappear when translating or trimming
  /// tags. Old local and synced records must also be checked on read.
  final bool restrictedContent;
  static final _classification = Expando<bool>();
  bool get isRestricted => _classification[this] ??= _classify();

  bool _classify() {
    if (restrictedContent || ContentClassification.knownEdition(identityKey)) {
      return true;
    }
    final labels = [
      platform,
      for (final c in categories) c.name,
      for (final t in tags) t.name,
    ];
    return ContentClassification.pairedTitles(title, originalTitle, labels) ||
        ContentClassification.labels(
          labels,
          titles: [
            title,
            if (title != originalTitle) originalTitle,
            ...searchAliases,
          ],
        ) ||
        ContentClassification.summary(summary);
  }

  String get identityKey {
    return _blankToNull(stableKey) ??
        stableSubjectKey(source: source, identifier: id);
  }

  String get year {
    final value = date;
    if (value == null || value.length < 4) return '未知';
    return value.substring(0, 4);
  }

  String get subtitle {
    final tags = categories
        .map((item) => tmdbGenreLabel(item.name))
        .where((name) => name.isNotEmpty)
        .take(3)
        .toList(growable: false);
    final normalizedYear = year.trim();
    return [
      if (normalizedYear.isNotEmpty && normalizedYear != '未知') normalizedYear,
      ...tags,
    ].join('/');
  }

  AnimeSubject copyWith({
    String? title,
    bool? restrictedContent,
    String? originalTitle,
    bool? animation,
    String? summary,
    String? status,
    List<AnimeCategory>? categories,
    List<AnimeTag>? tags,
    int? totalEpisodes,
    String? source,
    String? stableKey,
    int? legacyId,
    List<int>? legacyIds,
  }) {
    return AnimeSubject(
      id: id,
      title: title ?? this.title,
      originalTitle: originalTitle ?? this.originalTitle,
      searchAliases: searchAliases,
      restrictedContent: isRestricted || restrictedContent == true,
      animation:
          animation ??
          (source == null || source == this.source ? this.animation : null),
      summary: summary ?? this.summary,
      coverUrl: coverUrl,
      bannerUrl: bannerUrl,
      date: date,
      platform: platform,
      language: language,
      region: region,
      status: status ?? this.status,
      categories: categories ?? this.categories,
      tags: tags ?? this.tags,
      totalEpisodes: totalEpisodes ?? this.totalEpisodes,
      ratingScore: ratingScore,
      ratingRank: ratingRank,
      ratingTotal: ratingTotal,
      source: source ?? this.source,
      stableKey: stableKey ?? this.stableKey,
      legacyId: legacyId ?? this.legacyId,
      legacyIds: legacyIds ?? this.legacyIds,
    );
  }

  Map<String, dynamic> toJson() => {
    'id': storedMediaId(id),
    'title': title,
    'originalTitle': originalTitle,
    if (isRestricted) 'restrictedContent': true,
    if (animation != null) 'animation': animation,
    'summary': summary,
    'coverUrl': coverUrl,
    'bannerUrl': bannerUrl,
    'date': date,
    'platform': platform,
    'language': language,
    'region': region,
    'status': status,
    'categories': categories.map((item) => item.toJson()).toList(),
    'tags': tags.map((item) => item.toJson()).toList(),
    'totalEpisodes': totalEpisodes,
    'ratingScore': ratingScore,
    'ratingRank': ratingRank,
    'ratingTotal': ratingTotal,
    'source': source,
    'stableKey': identityKey,
    if (legacyId != null) 'legacyId': storedMediaId(legacyId!),
    if (legacyIds.isNotEmpty)
      'legacyIds': legacyIds.map(storedMediaId).toList(growable: false),
  };

  factory AnimeSubject.fromJson(Map<String, dynamic> json) {
    // Older cache formats can use plain strings instead of named facets.
    List<T> facets<T>(Object? values, T Function(Map<String, dynamic>) parse) =>
        values is List
        ? [
            for (final value in values)
              if (value is String)
                parse({'name': value})
              else if (value is Map)
                parse(value.cast<String, dynamic>()),
          ]
        : const [];
    return AnimeSubject(
      id: _intFromJson(json['id']),
      title: json['title']?.toString() ?? '',
      originalTitle: json['originalTitle']?.toString() ?? '',
      restrictedContent: ContentClassification.metadata(json),
      animation: json['animation'] is bool ? json['animation'] as bool : null,
      summary: json['summary']?.toString() ?? '',
      coverUrl: _blankToNull(json['coverUrl']),
      bannerUrl: _blankToNull(json['bannerUrl']),
      date: _blankToNull(json['date']),
      platform: json['platform']?.toString() ?? 'TV',
      language: json['language']?.toString() ?? '日语',
      region: json['region']?.toString() ?? '日本',
      status: json['status']?.toString() ?? '',
      categories: facets(json['categories'], AnimeCategory.fromJson),
      tags: facets(json['tags'], AnimeTag.fromJson),
      totalEpisodes: _intFromJson(json['totalEpisodes']),
      ratingScore: (json['ratingScore'] as num?)?.toDouble(),
      ratingRank: _nullableIntFromJson(json['ratingRank']),
      ratingTotal: _nullableIntFromJson(json['ratingTotal']),
      source: json['source']?.toString() ?? 'bangumi',
      stableKey: _blankToNull(json['stableKey']),
      legacyId: _nullableIntFromJson(json['legacyId']),
      legacyIds: _intListFromJson(json['legacyIds']),
    );
  }
}

bool sameSubjectIdentity(AnimeSubject first, AnimeSubject second) {
  if (first.identityKey == second.identityKey) return true;
  if (first.source.trim().toLowerCase() != second.source.trim().toLowerCase()) {
    return false;
  }
  // A reused number cannot override two conflicting work keys. Older rows
  // without a key and explicit aliases after a renumbering remain readable.
  if (first.id == second.id) {
    return _blankToNull(first.stableKey) == null ||
        _blankToNull(second.stableKey) == null;
  }
  final ids = {first.id, ?first.legacyId, ...first.legacyIds};
  return ids.contains(second.id) ||
      ids.contains(second.legacyId) ||
      second.legacyIds.any(ids.contains);
}

class AnimeEpisode {
  const AnimeEpisode({
    required this.id,
    required this.subjectId,
    required this.number,
    required this.title,
    required this.airdate,
    required this.duration,
    required this.description,
    this.thumbnailUrl,
    this.stableKey,
    this.legacyId,
    this.seasonNumber,
    this.seasonEpisodeNumber,
  });

  final int id;
  final int subjectId;
  final int number;
  final String title;
  final String? airdate;
  final String duration;
  final String description;
  final String? thumbnailUrl;
  final String? stableKey;
  final int? legacyId;

  /// Optional subtitle matching metadata; never renumbers stable identities.
  final int? seasonNumber;
  final int? seasonEpisodeNumber;

  String identityKey({String? subjectKey}) {
    return _blankToNull(stableKey) ??
        stableEpisodeKey(
          subjectKey: _blankToNull(subjectKey) ?? 'legacy-subject:$subjectId',
          normalizedNumber: number,
        );
  }

  /// Local records must distinguish seasons even on providers that reuse
  /// episode ids. Keep the original identity for the legacy wire protocol.
  String scopedKey({required String subjectKey}) {
    final key = identityKey(subjectKey: subjectKey);
    final season = seasonNumber;
    if (season == null || season <= 0) return key;
    return 'season:$season|${seasonEpisodeNumber ?? 0}|$key';
  }

  // TMDB TV supplies minutes. Bangumi can label minutes with m or min. The
  // same numeric text in a user playlist can be seconds. Derive the unit
  // from the catalogue identity, retaining the exact raw value for sync.
  static final _tmdbTvEpisode = RegExp(
    '^$stableIdentityVersion'
    r'\|tmdb:tv:\d+\|episode:',
  );
  static final _bangumiEpisode = RegExp(
    '^(?:bangumi:[1-9][0-9]*:episode:|$stableIdentityVersion'
    r'\|bangumi:[1-9][0-9]*\|episode:)[1-9][0-9]*$',
  );
  static final _explicitMinutes = RegExp(
    r'^([1-9]\d{0,2})\s*m(?:in)?$',
    caseSensitive: false,
  );
  String get catalogRuntime {
    if (duration.isEmpty || duration.contains(':')) return duration;
    final key = stableKey ?? '';
    final text = duration.trim();
    final value = _tmdbTvEpisode.hasMatch(key)
        ? text
        : _bangumiEpisode.hasMatch(key)
        ? _explicitMinutes.firstMatch(text)?.group(1)
        : null;
    final minutes = value == null ? null : int.tryParse(value, radix: 10);
    if (minutes == null || minutes <= 0 || minutes > 180) return duration;
    final remainder = (minutes % 60).toString().padLeft(2, '0');
    return '0${minutes ~/ 60}:$remainder:00';
  }

  /// The number shown to viewers. Bangumi can expose a series-wide `sort`
  /// together with a part-local `ep`. Playback keeps [number] as the stable
  /// source number, while the UI should show the local number when it exists.
  int get displayNumber =>
      seasonEpisodeNumber != null && seasonEpisodeNumber! > 0
      ? seasonEpisodeNumber!
      : number;

  String get displayTitle =>
      title.trim().isEmpty ? '第$displayNumber集' : '第$displayNumber集 $title';

  Map<String, dynamic> toJson({String? subjectKey}) => {
    'id': storedMediaId(id),
    'subjectId': storedMediaId(subjectId),
    'number': number,
    'title': title,
    'airdate': airdate,
    'duration': duration,
    'description': description,
    'thumbnailUrl': thumbnailUrl,
    'stableKey': identityKey(subjectKey: subjectKey),
    if (legacyId != null) 'legacyId': storedMediaId(legacyId!),
    if (seasonNumber != null) 'seasonNumber': seasonNumber,
    if (seasonEpisodeNumber != null) 'seasonEpisodeNumber': seasonEpisodeNumber,
  };

  /// Add lookup metadata without serializing, changing the absolute number,
  /// or synthesizing a new identity for progress and comments.
  AnimeEpisode withSeasonMetadata({int? season, int? local}) => AnimeEpisode(
    id: id,
    subjectId: subjectId,
    number: number,
    title: title,
    airdate: airdate,
    duration: duration,
    description: description,
    thumbnailUrl: thumbnailUrl,
    stableKey: stableKey,
    legacyId: legacyId,
    seasonNumber: season ?? seasonNumber,
    seasonEpisodeNumber: local ?? seasonEpisodeNumber,
  );

  factory AnimeEpisode.fromJson(Map<String, dynamic> json) {
    return AnimeEpisode(
      id: _intFromJson(json['id']),
      subjectId: _intFromJson(json['subjectId']),
      number: _intFromJson(json['number']),
      title: json['title']?.toString() ?? '',
      airdate: _blankToNull(json['airdate']),
      duration: json['duration']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      thumbnailUrl: _blankToNull(json['thumbnailUrl']),
      stableKey: _blankToNull(json['stableKey']),
      legacyId: _nullableIntFromJson(json['legacyId']),
      seasonNumber: _nullableIntFromJson(json['seasonNumber']),
      seasonEpisodeNumber: _nullableIntFromJson(json['seasonEpisodeNumber']),
    );
  }
}

/// Infer season-local lookup numbers from a complete, consecutive episode list.
/// Preserve source order, IDs and absolute progress/danmaku identity.
List<AnimeEpisode> inferSeasonEpisodeNumbers(List<AnimeEpisode> episodes) {
  if (episodes.length < 2 ||
      episodes.any((e) => e.seasonEpisodeNumber != null) ||
      (episodes.first.seasonNumber ?? 0) <= 1 ||
      episodes.map((e) => e.seasonNumber).toSet().length != 1) {
    return episodes;
  }
  final numbers = episodes.map((e) => e.number).toSet();
  if (numbers.length != episodes.length) return episodes;
  final first = numbers.reduce((a, b) => a < b ? a : b);
  final last = numbers.reduce((a, b) => a > b ? a : b);
  if (first <= 1 || last - first + 1 != numbers.length) {
    return episodes;
  }
  return [
    for (final e in episodes) e.withSeasonMetadata(local: e.number - first + 1),
  ];
}

abstract final class PlaybackStartupProfile {
  static const unknown = 'unknown';
  static const hls = 'hls';
  // Measured on the first VOD segment. The declared variant bandwidth can
  // be a placeholder shared by very different encodes.
  static const hlsLargeOpening = 'hls_large_opening';
  static const mp4FastStart = 'mp4_faststart';
  static const mp4TailMoov = 'mp4_tail_moov';
}

abstract final class PlaybackDiscoveryStatus {
  static const notQueried = 'not_queried';
  static const searching = 'searching';
  static const searchTimeout = 'search_timeout';
  static const searchError = 'search_error';
  static const searchMiss = 'search_miss';
  static const searchHitNoMatch = 'search_hit_no_match';
  static const matched = 'matched';
  static const matchedNoEpisode = 'matched_no_episode';
  static const circuitSuppressed = 'circuit_suppressed';
  static const routeUnavailable = 'route_unavailable';
  static const clientProbeRequired = 'client_probe_required';
  static const serverVerified = 'server_verified';
  static const quarantined = 'quarantined';
  static const retired = 'retired';
  static const sourceDisabled = 'source_disabled';
  static const candidateUnadmitted = 'candidate_unadmitted';
  static const compatibilityInactive = 'compatibility_inactive';
  static const unsupportedContentType = 'unsupported_content_type';
  static const clientResolverRequired = 'client_resolver_required';

  static const _inventory = {
    notQueried,
    sourceDisabled,
    candidateUnadmitted,
    compatibilityInactive,
    quarantined,
    retired,
  };
  static const _known = {
    ..._inventory,
    unsupportedContentType,
    clientResolverRequired,
    searching,
    searchTimeout,
    searchError,
    searchMiss,
    searchHitNoMatch,
    matched,
    matchedNoEpisode,
    circuitSuppressed,
    routeUnavailable,
    clientProbeRequired,
    serverVerified,
  };

  static String fromServer(Object? raw, {required bool inventory}) {
    final status = raw?.toString().trim().toLowerCase() ?? '';
    if (inventory) return _inventory.contains(status) ? status : notQueried;
    return _known.contains(status) ? status : '';
  }
}

enum ClientProbeOutcome { passed, retryable, unavailable, rejected }

// Only this private snapshot owns its backing map. An arbitrary read-only
// view supplied by a caller could still change underneath the request.
final class _ProbeHeaders extends UnmodifiableMapView<String, String> {
  _ProbeHeaders(Map<String, String> source) : super(Map.of(source));
}

// This type records a real device choice. Each instance remains the
// unique key for that probe's single handoff, including on re-selection.
final class _SelectedRenditionReceipt {}

class PlaybackLine {
  const PlaybackLine({
    required this.id,
    required this.episodeId,
    required this.providerId,
    required this.providerName,
    required this.title,
    required this.quality,
    required this.format,
    this.url,
    this.clientResolver,
    this.headers = const {},
    this.latency,
    this.probeResponseTime,
    this.probeFirstChunkTime,
    this.sizeLabel,
    this.sizeBytes,
    this.sizeEstimated = false,
    this.videoWidth,
    this.videoHeight,
    this.bitrate,
    this.codecs,
    this.isLive = false,
    this.adaptive = false,
    this.publicHttpOnly = false,
    this.serverVerified = false,
    this.requiresClientProbe = false,
    this.clientVerified = false,
    bool captionAdRisk = false,
    RouteAdRisk? captionEvidence,
    this.adFallback = false,
    this.managedLiveAction = false,
    this.seriesEpisodeCounts,
    this.vodSeconds,
    this.reviewedHls,
    this.catalogRuntime = '',
    this.startupProfile = PlaybackStartupProfile.unknown,
    this.cacheState = 'unknown',
    this.sourceErrorCategory = '',
    this.sourceName = '',
    this.sourceInventoryId = '',
    this.animeMirror = false,
    this.animeEpisodeMirror = false,
    this.animeFeatureMirror = false,
    this.animeStationPromotion = false,
    this.clientQuerySupported = false,
    this.queryLocation = '',
    this.sourceAddress = '',
    this.diagnosticStatus = '',
    this.queried,
    this.aliasesAttempted,
    this.searchHitCount,
    this.bestMatchScore,
    this.matched,
    this.episodeFound,
    this.discoveryElapsed,
    this.expiresAt,
    this.available = false,
    this.message,
  }) : captionEvidence =
           captionEvidence ??
           (captionAdRisk ? RouteAdRisk.burnedIn : RouteAdRisk.unknown);

  final String id;
  final int episodeId;
  final String providerId;
  final String providerName;
  final String title;
  final String quality;
  final String format;
  final String? url;

  /// A pending page task must be resolved and probed before native playback.
  final ClientMediaResolverDescriptor? clientResolver;
  final Map<String, String> headers;
  final Duration? latency;

  /// Client-only elapsed time from a media probe to its root response
  /// headers and first verified media payload. Neither records decoding.
  final Duration? probeResponseTime;
  final Duration? probeFirstChunkTime;
  final String? sizeLabel;
  final int? sizeBytes;
  final bool sizeEstimated;
  final int? videoWidth;
  final int? videoHeight;
  final int? bitrate;
  final String? codecs;
  final bool isLive;
  final bool adaptive;

  /// Keeps untrusted rule output on public HTTP(S) addresses during every
  /// resolver-side verification, including manifest child resources.
  final bool publicHttpOnly;
  final bool serverVerified;
  final bool requiresClientProbe;
  final bool clientVerified;

  /// The actual media response or verified HLS segment came from a known
  /// subtitle-ad origin. Keep only this local signal, never the segment URL.
  final RouteAdRisk captionEvidence;
  bool get captionAdRisk => captionEvidence != RouteAdRisk.unknown;

  /// Source policy applies even when the current media host is unfamiliar.
  /// It cannot establish that a particular video contains caption ads.
  final bool adFallback;

  /// Set by managed film and series lookups from catalogue metadata. A media
  /// host or an upstream flag alone cannot change selection policy.
  final bool managedLiveAction;

  /// Only for a completed series and a continuous, uniquely numbered release.
  final ({int catalog, int release})? seriesEpisodeCounts;

  /// Duration measured from a finite media playlist or a file, never a
  /// catalogue estimate. Different cuts can have the same episode number.
  final double? vodSeconds;
  final ReviewedHls? reviewedHls;

  /// Episode metadata from the catalogue, not a media host or a size guess.
  /// Only used when verifying whether a complete VOD is long enough.
  final String catalogRuntime;

  /// Describes whether a verified media container can reach its first frame
  /// without an extra seek. MP4 files with `moov` after `mdat` remain usable
  /// backups, but should not win first-play selection.
  final String startupProfile;
  final String cacheState;
  final String sourceErrorCategory;
  final String sourceName;

  /// Stable registered-source identity, independent of upstream route labels.
  final String sourceInventoryId;

  /// The official catalogue labels each mirror with its public tag. This
  /// family hint must never replace a tag, URL, verification or request key.
  final bool animeMirror;

  /// Only episodic entries use episode voting and series-specific labels.
  final bool animeEpisodeMirror;

  /// A movie with animation evidence keeps its own runtime and edition rules.
  final bool animeFeatureMirror;

  bool get animePlaybackMirror => animeEpisodeMirror || animeFeatureMirror;

  /// A reviewed station credit only breaks ties between comparable streams.
  /// It cannot downgrade a stronger caption finding or a viewer report.
  final bool animeStationPromotion;

  // Append families without renumbering earlier ones. An episode may omit a
  // family or return its mirrors in a different order. A-D belong to the relay.
  static const _animeFamilies = {
    'mk': 'E',
    'mi': 'F',
    'mh': 'G',
    'ec': 'H',
    'ek': 'I',
    'es': 'J',
    'fok': 'K',
    'fs': 'L',
    'ji': 'M',
    'jk': 'N',
    'wi': 'O',
    'wk': 'P',
    'ws': 'Q',
    'xi': 'R',
    'xk': 'S',
    'xs': 'T',
    'yhi': 'U',
    'yhk': 'V',
    'yhs': 'W',
    'yhw': 'X',
    'yi': 'Y',
    'yk': 'Z',
    'ys': 'AA',
    'yw': 'AB',
  };
  static final _expandedAnimeTag = RegExp(r'^([a-z]{2,3})((?:-\d{1,6}){0,4})$');

  static String? expandedAnimeLabel(String tag) {
    final match = _expandedAnimeTag.firstMatch(tag);
    if (match == null) return null;
    final family = _animeFamilies[match[1]];
    return family == null ? null : '源$family${match[2]}';
  }

  // A display name is never evidence for admitting or prioritising a route.
  static final _publicTag = RegExp(
    r'^源(?:[A-Za-z]|AA|AB|[A-Z]{2}-\d+)(?:-\d+)*$',
  );
  static bool isPublicRouteTag(String value) => _publicTag.hasMatch(value);

  final bool clientQuerySupported;

  /// Query execution location, not a promise about the device public IP.
  final String queryLocation;
  final String sourceAddress;
  final String diagnosticStatus;
  final bool? queried;
  final int? aliasesAttempted;
  final int? searchHitCount;
  final int? bestMatchScore;
  final bool? matched;
  final bool? episodeFound;
  final Duration? discoveryElapsed;
  final DateTime? expiresAt;
  final bool available;
  final String? message;

  /// Private libraries resolve a device-local request with their own policy.
  bool get acceptsPublicProbe => true;

  bool get hasFrozenHeaders =>
      identical(headers, const <String, String>{}) || headers is _ProbeHeaders;

  // An opaque observation, never indexed by URL. A display copy can consume
  // the same single handoff as its measured line. New probes get fresh keys.
  static final _probeReceipts = Expando<Object>();
  Object get probeReceipt => _probeReceipts[this] ??= Object();
  bool get selectedRendition =>
      _probeReceipts[this] is _SelectedRenditionReceipt;

  /// Enrichment cannot change the route, provider, episode, network policy,
  /// or credentials. Only terminal rejection may discard the request. A
  /// successful probe upgrades client evidence, never server verification.
  PlaybackLine withEvidence({
    bool freezeHeaders = false,
    ClientProbeOutcome? outcome,
    String? message,
    String? quality,
    String? format,
    Duration? latency,
    Duration? probeResponseTime,
    Duration? probeFirstChunkTime,
    bool replaceRendition = false,
    bool clearEstimate = false,
    String? sizeLabel,
    int? sizeBytes,
    bool? sizeEstimated,
    int? videoWidth,
    int? videoHeight,
    int? bitrate,
    String? codecs,
    bool isLive = false,
    bool adaptive = false,
    RouteAdRisk captionEvidence = RouteAdRisk.unknown,
    bool adFallback = false,
    ({int catalog, int release})? seriesEpisodeCounts,
    double? vodSeconds,
    ReviewedHls? reviewedHls,
    String? catalogRuntime,
    String? startupProfile,
    String? cacheState,
    String? sourceErrorCategory,
    bool clientQuerySupported = false,
    String? sourceAddress,
    String? diagnosticStatus,
    bool? queried,
    int? aliasesAttempted,
    int? searchHitCount,
    int? bestMatchScore,
    bool? matched,
    bool? episodeFound,
    Duration? discoveryElapsed,
    DateTime? expiresAt,
  }) {
    if (!acceptsPublicProbe) return this;
    // A terminal rejection removes its request. Only a new resolution
    // can provide a new URL, never a late success for the discarded one.
    if (outcome == ClientProbeOutcome.passed && (url?.trim().isEmpty ?? true)) {
      return this;
    }
    final rejected = outcome == ClientProbeOutcome.rejected;
    final passed = outcome == ClientProbeOutcome.passed;
    final live = isLive || this.isLive;
    final resetSize = replaceRendition || clearEstimate && this.sizeEstimated;
    final keepTimings = outcome == null && !replaceRendition;
    final result = PlaybackLine(
      id: id,
      episodeId: episodeId,
      providerId: providerId,
      providerName: providerName,
      title: title,
      quality: quality ?? this.quality,
      format: format ?? this.format,
      url: rejected ? null : url,
      clientResolver: rejected ? null : clientResolver,
      headers: freezeHeaders && !hasFrozenHeaders
          ? _ProbeHeaders(headers)
          : headers,
      latency: latency ?? this.latency,
      probeResponseTime:
          probeResponseTime ?? (keepTimings ? this.probeResponseTime : null),
      probeFirstChunkTime:
          probeFirstChunkTime ??
          (keepTimings ? this.probeFirstChunkTime : null),
      sizeLabel: sizeLabel ?? (resetSize ? null : this.sizeLabel),
      sizeBytes: sizeBytes ?? (resetSize ? null : this.sizeBytes),
      sizeEstimated: sizeEstimated ?? (!resetSize && this.sizeEstimated),
      videoWidth: videoWidth ?? (replaceRendition ? null : this.videoWidth),
      videoHeight: videoHeight ?? (replaceRendition ? null : this.videoHeight),
      bitrate: bitrate ?? (replaceRendition ? null : this.bitrate),
      codecs: codecs ?? (replaceRendition ? null : this.codecs),
      isLive: live,
      adaptive: adaptive || this.adaptive,
      publicHttpOnly: publicHttpOnly,
      serverVerified: !rejected && serverVerified,
      requiresClientProbe: outcome == null
          ? requiresClientProbe
          : outcome == ClientProbeOutcome.retryable,
      clientVerified: outcome == null ? clientVerified : passed,
      captionEvidence: this.captionEvidence.merge(captionEvidence),
      adFallback: adFallback || this.adFallback,
      managedLiveAction: managedLiveAction,
      seriesEpisodeCounts: this.seriesEpisodeCounts ?? seriesEpisodeCounts,
      reviewedHls: live || rejected
          ? null
          : reviewedHls ?? (replaceRendition ? null : this.reviewedHls),
      vodSeconds: live || rejected
          ? null
          : vodSeconds ?? (replaceRendition ? null : this.vodSeconds),
      catalogRuntime: catalogRuntime ?? this.catalogRuntime,
      startupProfile:
          startupProfile ??
          (replaceRendition
              ? PlaybackStartupProfile.unknown
              : this.startupProfile),
      cacheState: cacheState ?? this.cacheState,
      sourceErrorCategory: sourceErrorCategory ?? this.sourceErrorCategory,
      sourceName: sourceName,
      sourceInventoryId: sourceInventoryId,
      animeMirror: animeMirror,
      animeEpisodeMirror: animeEpisodeMirror,
      animeFeatureMirror: animeFeatureMirror,
      animeStationPromotion:
          animeStationPromotion &&
          !live &&
          !rejected &&
          !replaceRendition &&
          (format ?? this.format).toLowerCase() == 'mp4' &&
          sizeEstimated != true &&
          (sizeBytes == null || sizeBytes == this.sizeBytes) &&
          (vodSeconds == null ||
              RouteAdRisk.retainsAnimePromotion(
                this.sizeBytes,
                this.vodSeconds,
                vodSeconds,
              )),
      clientQuerySupported: clientQuerySupported || this.clientQuerySupported,
      queryLocation: queryLocation,
      sourceAddress: sourceAddress ?? this.sourceAddress,
      diagnosticStatus: diagnosticStatus ?? this.diagnosticStatus,
      queried: queried ?? this.queried,
      aliasesAttempted: aliasesAttempted ?? this.aliasesAttempted,
      searchHitCount: searchHitCount ?? this.searchHitCount,
      bestMatchScore: bestMatchScore ?? this.bestMatchScore,
      matched: matched ?? this.matched,
      episodeFound: episodeFound ?? this.episodeFound,
      discoveryElapsed: discoveryElapsed ?? this.discoveryElapsed,
      expiresAt: expiresAt ?? this.expiresAt,
      available: outcome == null ? available : passed,
      message: outcome == null ? this.message : message,
    );
    if (passed &&
        replaceRendition &&
        adaptive &&
        !live &&
        const {'hls', 'm3u8'}.contains(result.format.toLowerCase())) {
      _probeReceipts[result] = _SelectedRenditionReceipt();
    } else if (outcome == null &&
        !live &&
        !replaceRendition &&
        clientVerified &&
        available &&
        result.format == this.format &&
        result.cacheState != 'stale' &&
        result.expiresAt == this.expiresAt) {
      final receipt = _probeReceipts[this];
      if (receipt != null) _probeReceipts[result] = receipt;
    }
    return result;
  }
}

class DanmakuMatch {
  const DanmakuMatch({
    required this.provider,
    required this.title,
    required this.episodeTitle,
    required this.episodeId,
    this.commentCount = 0,
    this.available = false,
    this.message,
  });

  final String provider;
  final String title;
  final String episodeTitle;
  final String episodeId;
  final int commentCount;
  final bool available;
  final String? message;
}

enum DanmakuMode { scroll, bottom, top, reverse, advanced }

class DanmakuComment {
  const DanmakuComment({
    required this.id,
    required this.provider,
    required this.time,
    required this.mode,
    required this.color,
    required this.text,
    this.authorName = '',
    this.isMine = false,
  });

  final String id;
  final String provider;
  final Duration time;
  final DanmakuMode mode;
  final int color;
  final String text;
  final String authorName;
  final bool isMine;
}

class DanmakuTimeline {
  const DanmakuTimeline({this.sources = const [], this.comments = const []});

  final List<DanmakuMatch> sources;
  final List<DanmakuComment> comments;

  bool get isEmpty => comments.isEmpty;
}

class AnimeCharacter {
  const AnimeCharacter({
    required this.id,
    required this.name,
    required this.relation,
    required this.cv,
    required this.summary,
    this.imageUrl,
  });

  final int id;
  final String name;
  final String relation;
  final String cv;
  final String summary;
  final String? imageUrl;
}

class AnimeStaff {
  const AnimeStaff({
    required this.id,
    required this.name,
    required this.role,
    required this.career,
    this.imageUrl,
  });

  final int id;
  final String name;
  final String role;
  final String career;
  final String? imageUrl;
}

class AnimeRecommendation {
  const AnimeRecommendation({required this.subject, required this.relation});

  final AnimeSubject subject;
  final String relation;
}

/// TMDB genre ids in Chinese. Aggregated feeds occasionally deliver raw
/// genre ids as category names; those must never surface in the UI.
const _tmdbGenreNames = <String, String>{
  '12': '冒险',
  '14': '奇幻',
  '16': '动画',
  '18': '剧情',
  '27': '恐怖',
  '28': '动作',
  '35': '喜剧',
  '36': '历史',
  '37': '西部',
  '53': '惊悚',
  '80': '犯罪',
  '99': '纪录',
  '878': '科幻',
  '9648': '悬疑',
  '10402': '音乐',
  '10749': '爱情',
  '10751': '家庭',
  '10752': '战争',
  '10759': '动作冒险',
  '10762': '儿童',
  '10763': '新闻',
  '10764': '真人秀',
  '10765': '科幻奇幻',
  '10766': '肥皂剧',
  '10767': '脱口秀',
  '10768': '战争政治',
  '10770': '电视电影',
};

/// Human label for a category name. Numeric TMDB genre ids translate to
/// Chinese; unknown numeric ids resolve to empty so callers can drop them.
String tmdbGenreLabel(String raw) {
  final name = raw.trim();
  if (name.isEmpty) return '';
  if (RegExp(r'^\d+$').hasMatch(name)) {
    return _tmdbGenreNames[name] ?? '';
  }
  return name;
}

abstract class _CatalogFacet {
  const _CatalogFacet({required this.name, this.count = 0, this.imageUrl});

  _CatalogFacet.fromJson(Map<String, dynamic> json)
    : name = json['name']?.toString() ?? '',
      count = _intFromJson(json['count']),
      imageUrl = _blankToNull(json['imageUrl']);

  final String name;
  final int count;
  final String? imageUrl;

  Map<String, dynamic> toJson() => {
    'name': name,
    'count': count,
    'imageUrl': imageUrl,
  };
}

class AnimeCategory extends _CatalogFacet {
  const AnimeCategory({required super.name, super.count, super.imageUrl});

  AnimeCategory.fromJson(super.json) : super.fromJson();
}

class AnimeTag extends _CatalogFacet {
  const AnimeTag({required super.name, super.count, super.imageUrl});

  AnimeTag.fromJson(super.json) : super.fromJson();
}

class AnimeHomeFeed {
  const AnimeHomeFeed({
    required this.hero,
    required this.recent,
    required this.recommended,
    required this.index,
    required this.categories,
    required this.tags,
    this.seriesHighlights = const [],
    this.movieHighlights = const [],
    this.hiddenBannerSubjectKeys = const {},
    this.pinnedPicks,
  });

  final AnimeSubject hero;
  final List<AnimeSubject> recent;
  final List<AnimeSubject> recommended;
  final List<AnimeSubject> index;
  final List<AnimeCategory> categories;
  final List<AnimeTag> tags;
  final List<AnimeSubject> seriesHighlights;
  final List<AnimeSubject> movieHighlights;

  // Account-specific display state. Do not serialize it into catalog caches.
  final Set<String> hiddenBannerSubjectKeys;
  final List<AnimeSubject>? pinnedPicks;

  List<AnimeSubject> get visiblePicks =>
      pinnedPicks ?? (recommended.isEmpty ? const [] : [hero, ...recommended]);

  AnimeHomeFeed keepPicks(AnimeHomeFeed pinned) =>
      withPicks(pinned.visiblePicks, pinned.hiddenBannerSubjectKeys);

  AnimeHomeFeed withPicks(List<AnimeSubject> picks, Set<String> hidden) =>
      AnimeHomeFeed(
        hero: picks.firstOrNull ?? hero,
        recommended: picks.skip(1).toList(growable: false),
        hiddenBannerSubjectKeys: hidden,
        pinnedPicks: picks,
        recent: recent,
        index: index,
        categories: categories,
        tags: tags,
        seriesHighlights: seriesHighlights,
        movieHighlights: movieHighlights,
      );

  Map<String, dynamic> toJson() => {
    'hero': hero.toJson(),
    'recent': recent.map((item) => item.toJson()).toList(),
    'recommended': recommended.map((item) => item.toJson()).toList(),
    'index': index.map((item) => item.toJson()).toList(),
    'categories': categories.map((item) => item.toJson()).toList(),
    'tags': tags.map((item) => item.toJson()).toList(),
    'seriesHighlights': seriesHighlights.map((item) => item.toJson()).toList(),
    'movieHighlights': movieHighlights.map((item) => item.toJson()).toList(),
  };

  factory AnimeHomeFeed.fromJson(Map<String, dynamic> json) {
    final heroJson = json['hero'];
    if (heroJson is! Map) {
      throw const FormatException('home feed hero is missing');
    }
    return AnimeHomeFeed(
      hero: AnimeSubject.fromJson(heroJson.cast<String, dynamic>()),
      recent: _listFromJson(json['recent'], AnimeSubject.fromJson),
      recommended: _listFromJson(json['recommended'], AnimeSubject.fromJson),
      index: _listFromJson(json['index'], AnimeSubject.fromJson),
      categories: _listFromJson(json['categories'], AnimeCategory.fromJson),
      tags: _listFromJson(json['tags'], AnimeTag.fromJson),
      seriesHighlights: _listFromJson(
        json['seriesHighlights'],
        AnimeSubject.fromJson,
      ),
      movieHighlights: _listFromJson(
        json['movieHighlights'],
        AnimeSubject.fromJson,
      ),
    );
  }
}

class ExternalWatchLink {
  const ExternalWatchLink({
    required this.provider,
    required this.title,
    required this.url,
  });

  final String provider;
  final String title;
  final String url;
}

class AnimeDetailBundle {
  const AnimeDetailBundle({
    required this.subject,
    required this.episodes,
    required this.characters,
    required this.staff,
    required this.recommendations,
    this.watchLinks = const [],
  });

  final AnimeSubject subject;
  final List<AnimeEpisode> episodes;
  final List<AnimeCharacter> characters;
  final List<AnimeStaff> staff;
  final List<AnimeRecommendation> recommendations;
  final List<ExternalWatchLink> watchLinks;
}

/// Account version and the lifetime of its currently authorized routes.
typedef PlaybackInventoryScope = (int, Object?);

class PlaySessionRequest {
  const PlaySessionRequest({
    required this.subject,
    required this.episodes,
    required this.episode,
    this.initialLine,
    this.inventoryScope,
    this.offlineOnly = false,
    this.resumePosition,
  });

  final AnimeSubject subject;
  final List<AnimeEpisode> episodes;
  final AnimeEpisode episode;
  final PlaybackLine? initialLine;
  final PlaybackInventoryScope? inventoryScope;
  final bool offlineOnly;

  /// Navigation is asynchronous. Changing accounts retires the entire
  /// request. Changing rules retires only the prefetched online line.
  PlaySessionRequest? forInventory(PlaybackInventoryScope current) {
    final origin = inventoryScope;
    if (origin == null || origin == current) return this;
    if (origin.$1 != current.$1) return null;
    if (offlineOnly || initialLine == null) return this;
    return PlaySessionRequest(
      subject: subject,
      episodes: episodes,
      episode: episode,
      resumePosition: resumePosition,
      inventoryScope: current,
    );
  }

  /// Position to seek to once the opening episode renders its first frame.
  final Duration? resumePosition;
}

const episodeWatchedThreshold = 0.85;

/// A credits window alone cannot finish a short clip. Check the original
/// playback clock before converting to whole seconds for local storage.
bool playbackReachedEnd(
  Duration position,
  Duration duration, {
  required double ratio,
  required Duration margin,
}) {
  if (duration <= Duration.zero || position <= Duration.zero) return false;
  if (position >= duration) return true;
  final progress = position.inMicroseconds / duration.inMicroseconds;
  return progress >= ratio ||
      (progress >= episodeWatchedThreshold && duration - position <= margin);
}

/// A null stage denotes a legacy row, where 0/0 was also used for imported
/// watch counts. New first-frame records always carry an explicit stage.
enum EpisodeWatchStage { firstFrame, watching, watched, completed, imported }

/// Sparse, local-only resume data for inactive episodes of the same work.
/// Only the active episode needs the full catalogue snapshot.
final class EpisodeCheckpoint {
  const EpisodeCheckpoint(this.position, this.duration, this.stage, this.time);

  final int position;
  final int duration;
  final EpisodeWatchStage? stage;
  final DateTime time;

  bool get watched => switch (stage) {
    EpisodeWatchStage.firstFrame || EpisodeWatchStage.watching => false,
    EpisodeWatchStage.watched ||
    EpisodeWatchStage.completed ||
    EpisodeWatchStage.imported => true,
    null =>
      position == 0 ||
          (duration > 0 && position / duration >= episodeWatchedThreshold),
  };

  List<Object?> toJson() => [
    position,
    duration,
    stage?.name,
    time.microsecondsSinceEpoch,
  ];

  static EpisodeCheckpoint? tryRead(Object? row) {
    if (row case [int position, int duration, final kind, int time]) {
      if (position < 0 ||
          duration < 0 ||
          time.abs() > 8640000000000000 * 1000) {
        return null;
      }
      return EpisodeCheckpoint(
        position,
        duration,
        EpisodeWatchStage.values.where((s) => s.name == kind).firstOrNull,
        DateTime.fromMicrosecondsSinceEpoch(time),
      );
    }
    return null;
  }
}

class LibraryEntry {
  const LibraryEntry({
    required this.subject,
    required this.updatedAt,
    this.episode,
    this.note = '',
    this.positionSeconds = 0,
    this.durationSeconds = 0,
    this.watchStage,
    this.previousEpisodes = const {},
  });

  final AnimeSubject subject;
  final AnimeEpisode? episode;
  final DateTime updatedAt;
  final String note;

  /// Last playback position within [episode]; 0 means "never played" or
  /// "finished" (near-complete positions are dropped on save).
  final int positionSeconds;
  final int durationSeconds;
  final EpisodeWatchStage? watchStage;
  final Map<String, EpisodeCheckpoint> previousEpisodes;

  bool get isFirstFrameOnly => watchStage == EpisodeWatchStage.firstFrame;

  EpisodeCheckpoint get checkpoint => EpisodeCheckpoint(
    positionSeconds,
    durationSeconds,
    watchStage,
    updatedAt,
  );

  String checkpointKey(AnimeEpisode candidate) =>
      candidate.scopedKey(subjectKey: subject.identityKey);

  EpisodeCheckpoint? checkpointFor(AnimeEpisode candidate) =>
      matchesEpisode(candidate)
      ? checkpoint
      : previousEpisodes[checkpointKey(candidate)];

  Map<String, EpisodeCheckpoint> archiveFor(AnimeEpisode? target) {
    final old = episode;
    if (target != null && matchesEpisode(target)) return previousEpisodes;
    final rows = {...previousEpisodes};
    if (old != null) rows[checkpointKey(old)] = checkpoint;
    if (target != null) rows.remove(checkpointKey(target));
    return Map.unmodifiable(rows);
  }

  bool hasWatchedEpisode(AnimeEpisode candidate) {
    final exact = checkpointFor(candidate);
    if (exact != null) return exact.watched;
    // Old records and Bangumi imports describe a prefix, whereas explicit
    // first-frame records give no evidence that any skipped episode was seen.
    final last = episode;
    if (last == null ||
        (watchStage != null && watchStage != EpisodeWatchStage.imported)) {
      return false;
    }
    if (last.seasonNumber != null &&
        last.seasonNumber != candidate.seasonNumber) {
      return false;
    }
    return candidate.number < last.number ||
        (watchStage == EpisodeWatchStage.imported &&
            candidate.number == last.number);
  }

  /// A provider may replace a temporary episode id with its official id.
  bool matchesEpisode(AnimeEpisode candidate) {
    final stored = episode;
    if (stored == null) return false;
    final key = subject.identityKey;
    final id = stored.identityKey(subjectKey: key);
    if (id != candidate.identityKey(subjectKey: key)) return false;
    // A provider key can be reused across seasons. Once scoped, a checkpoint
    // belongs to that exact slot, including the season-only legacy slot.
    if (stored.seasonNumber != null) {
      return stored.seasonNumber == candidate.seasonNumber &&
          stored.seasonEpisodeNumber == candidate.seasonEpisodeNumber;
    }
    if (stored.seasonEpisodeNumber != null &&
        candidate.seasonEpisodeNumber != null &&
        stored.seasonEpisodeNumber != candidate.seasonEpisodeNumber) {
      return false;
    }
    if (candidate.seasonNumber == null) return true;
    // A v1 checkpoint can be enriched only before any season-specific
    // points exist for this key. Archived positions take precedence.
    if (previousEpisodes.keys.any(
      (key) => key.startsWith('season:') && key.endsWith('|$id'),
    )) {
      return false;
    }
    return stored.id == candidate.id ||
        id !=
            stableEpisodeKey(subjectKey: key, normalizedNumber: stored.number);
  }

  Duration resumePositionFor(AnimeEpisode candidate) => Duration(
    seconds: (checkpointFor(candidate)?.position ?? 0).clamp(0, 0x7fffffff),
  );

  String get title => episode == null
      ? subject.title
      : '${subject.title} · ${episode!.displayTitle}';

  /// 0..1 progress through the recorded episode, null without a usable pair.
  double? get playbackProgress {
    if (positionSeconds <= 0 || durationSeconds <= 0) return null;
    return (positionSeconds / durationSeconds).clamp(0.0, 1.0);
  }

  String get positionLabel {
    final total = Duration(seconds: positionSeconds);
    final hours = total.inHours;
    final minutes = total.inMinutes % 60;
    final seconds = total.inSeconds % 60;
    String pad(int value) => value.toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:${pad(minutes)}:${pad(seconds)}'
        : '${pad(minutes)}:${pad(seconds)}';
  }

  LibraryEntry copyWith({
    AnimeSubject? subject,
    AnimeEpisode? episode,
    DateTime? updatedAt,
    String? note,
    int? positionSeconds,
    int? durationSeconds,
    EpisodeWatchStage? watchStage,
    Map<String, EpisodeCheckpoint>? previousEpisodes,
  }) {
    return LibraryEntry(
      subject: subject ?? this.subject,
      episode: episode ?? this.episode,
      updatedAt: updatedAt ?? this.updatedAt,
      note: note ?? this.note,
      positionSeconds: positionSeconds ?? this.positionSeconds,
      durationSeconds: durationSeconds ?? this.durationSeconds,
      watchStage: watchStage ?? this.watchStage,
      previousEpisodes: previousEpisodes ?? this.previousEpisodes,
    );
  }

  Map<String, dynamic> toJson() => {
    'subject': subject.toJson(),
    'episode': episode?.toJson(subjectKey: subject.identityKey),
    'updatedAt': updatedAt.toIso8601String(),
    'note': note,
    if (positionSeconds > 0) 'positionSeconds': positionSeconds,
    if (durationSeconds > 0) 'durationSeconds': durationSeconds,
    if (watchStage != null) 'watchStage': watchStage!.name,
    if (previousEpisodes.isNotEmpty)
      'previousEpisodes': previousEpisodes.map(
        (key, value) => MapEntry(key, value.toJson()),
      ),
  };

  factory LibraryEntry.fromJson(Map<String, dynamic> json) {
    final subjectJson = json['subject'];
    final episodeJson = json['episode'];
    final previous = json['previousEpisodes'];
    return LibraryEntry(
      subject: subjectJson is Map
          ? AnimeSubject.fromJson(subjectJson.cast<String, dynamic>())
          : AnimeSubject.fromJson(const {}),
      episode: episodeJson is Map
          ? AnimeEpisode.fromJson(episodeJson.cast<String, dynamic>())
          : null,
      updatedAt:
          DateTime.tryParse(json['updatedAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      note: json['note']?.toString() ?? '',
      positionSeconds: (json['positionSeconds'] as num?)?.toInt() ?? 0,
      durationSeconds: (json['durationSeconds'] as num?)?.toInt() ?? 0,
      watchStage: EpisodeWatchStage.values
          .where((s) => s.name == json['watchStage'])
          .firstOrNull,
      previousEpisodes: previous is Map
          ? Map.unmodifiable(<String, EpisodeCheckpoint>{
              for (final row in previous.entries)
                if (row.key is String)
                  row.key as String: ?EpisodeCheckpoint.tryRead(row.value),
            })
          : const {},
    );
  }
}

class UserProfileSettings {
  const UserProfileSettings({
    this.nickname = '游客',
    this.uid = '',
    this.density = 0,
    this.coins = 0,
  });

  final String nickname;
  final String uid;
  final int density;
  final int coins;

  String get avatarText {
    final text = nickname.trim();
    return text.isEmpty
        ? 'A'
        : String.fromCharCode(text.runes.first).toUpperCase();
  }

  UserProfileSettings copyWith({
    String? nickname,
    String? uid,
    int? density,
    int? coins,
  }) {
    return UserProfileSettings(
      nickname: nickname ?? this.nickname,
      uid: uid ?? this.uid,
      density: density ?? this.density,
      coins: coins ?? this.coins,
    );
  }

  Map<String, dynamic> toJson() => {
    'nickname': nickname,
    'uid': uid,
    'density': density,
    'coins': coins,
  };

  factory UserProfileSettings.fromJson(Map<String, dynamic> json) {
    return const UserProfileSettings().copyWith(
      nickname: json['nickname']?.toString(),
      uid: json['uid']?.toString(),
      density: _nullableIntFromJson(json['density']),
      coins: _nullableIntFromJson(json['coins']),
    );
  }
}

class HomePreferences {
  const HomePreferences({
    this.defaultTab = AnimeHomeTab.recommended,
    this.personalizedRecommendations = true,
    this.preloadAnimeCovers = true,
  });

  final AnimeHomeTab defaultTab;
  final bool personalizedRecommendations;
  final bool preloadAnimeCovers;

  HomePreferences copyWith({
    AnimeHomeTab? defaultTab,
    bool? personalizedRecommendations,
    bool? preloadAnimeCovers,
  }) {
    return HomePreferences(
      defaultTab: defaultTab ?? this.defaultTab,
      personalizedRecommendations:
          personalizedRecommendations ?? this.personalizedRecommendations,
      preloadAnimeCovers: preloadAnimeCovers ?? this.preloadAnimeCovers,
    );
  }

  Map<String, dynamic> toJson() => {
    'defaultTab': defaultTab.name,
    'personalizedRecommendations': personalizedRecommendations,
    if (!preloadAnimeCovers) 'preloadAnimeCovers': false,
  };

  factory HomePreferences.fromJson(Map<String, dynamic> json) {
    final tabName = json['defaultTab']?.toString();
    return const HomePreferences().copyWith(
      defaultTab: const {'tag', 'category'}.contains(tabName)
          ? AnimeHomeTab.browse
          : AnimeHomeTab.values
                .where((item) => item.name == tabName)
                .firstOrNull,
      personalizedRecommendations: json['personalizedRecommendations'] as bool?,
      preloadAnimeCovers: json['preloadAnimeCovers'] != false,
    );
  }
}

enum ThemeAccentMode {
  monochrome,
  preset,
  custom;

  static ThemeAccentMode fromName(String? raw) {
    for (final value in values) {
      if (value.name == raw) return value;
    }
    return ThemeAccentMode.monochrome;
  }
}

class AppearanceSettings {
  const AppearanceSettings({
    this.followSystem = false,
    this.darkMode = true,
    this.pureBlackOled = false,
    this.accentMode = ThemeAccentMode.monochrome,
    this.accentColorValue = 0xFF3B82F6,
    this.tintedSurfaces = false,
    this.compactMode = false,
    this.reduceMotion = false,
  });

  final bool followSystem;
  final bool darkMode;
  final bool pureBlackOled;
  final ThemeAccentMode accentMode;
  final int accentColorValue;
  final bool tintedSurfaces;
  final bool compactMode;
  final bool reduceMotion;

  bool get isMonochrome => accentMode == ThemeAccentMode.monochrome;

  AppearanceSettings copyWith({
    bool? followSystem,
    bool? darkMode,
    bool? pureBlackOled,
    ThemeAccentMode? accentMode,
    int? accentColorValue,
    bool? tintedSurfaces,
    bool? compactMode,
    bool? reduceMotion,
  }) {
    return AppearanceSettings(
      followSystem: followSystem ?? this.followSystem,
      darkMode: darkMode ?? this.darkMode,
      pureBlackOled: pureBlackOled ?? this.pureBlackOled,
      accentMode: accentMode ?? this.accentMode,
      accentColorValue: accentColorValue ?? this.accentColorValue,
      tintedSurfaces: tintedSurfaces ?? this.tintedSurfaces,
      compactMode: compactMode ?? this.compactMode,
      reduceMotion: reduceMotion ?? this.reduceMotion,
    );
  }

  Map<String, dynamic> toJson() => {
    'followSystem': followSystem,
    'darkMode': darkMode,
    'pureBlackOled': pureBlackOled,
    'accentMode': accentMode.name,
    'accentColorValue': accentColorValue,
    'tintedSurfaces': tintedSurfaces,
    'compactMode': compactMode,
    'reduceMotion': reduceMotion,
  };

  factory AppearanceSettings.fromJson(Map<String, dynamic> json) {
    return const AppearanceSettings().copyWith(
      followSystem: json['followSystem'] as bool?,
      darkMode: json['darkMode'] as bool?,
      pureBlackOled: json['pureBlackOled'] as bool?,
      accentMode: ThemeAccentMode.fromName(json['accentMode'] as String?),
      accentColorValue: (json['accentColorValue'] as num?)?.toInt(),
      tintedSurfaces: json['tintedSurfaces'] as bool?,
      compactMode: json['compactMode'] as bool?,
      reduceMotion: json['reduceMotion'] as bool?,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AppearanceSettings &&
          followSystem == other.followSystem &&
          darkMode == other.darkMode &&
          pureBlackOled == other.pureBlackOled &&
          accentMode == other.accentMode &&
          accentColorValue == other.accentColorValue &&
          tintedSurfaces == other.tintedSurfaces &&
          compactMode == other.compactMode &&
          reduceMotion == other.reduceMotion;

  @override
  int get hashCode => Object.hash(
    followSystem,
    darkMode,
    pureBlackOled,
    accentMode,
    accentColorValue,
    tintedSurfaces,
    compactMode,
    reduceMotion,
  );
}

class DanmakuSettings {
  const DanmakuSettings({
    this.enabled = true,
    this.opacity = 0.86,
    this.fontSize = 18,
    this.displayArea = .75,
    this.speed = 1,
    this.timeOffsetSeconds = 0,
    this.maxOnScreen = 0,
    this.blockTop = false,
    this.blockBottom = false,
    this.blockScroll = false,
    this.blockKeywords = const [],
  });

  final bool enabled;
  final double opacity;
  final double fontSize;

  /// Fraction of the video height available to every danmaku mode.
  final double displayArea;

  /// Danmaku travel speed, independent of video playback speed.
  final double speed;
  final double timeOffsetSeconds;
  final int maxOnScreen;
  final bool blockTop;
  final bool blockBottom;
  final bool blockScroll;
  final List<String> blockKeywords;

  DanmakuSettings copyWith({
    bool? enabled,
    double? opacity,
    double? fontSize,
    double? displayArea,
    double? speed,
    double? timeOffsetSeconds,
    int? maxOnScreen,
    bool? blockTop,
    bool? blockBottom,
    bool? blockScroll,
    List<String>? blockKeywords,
  }) => DanmakuSettings(
    enabled: enabled ?? this.enabled,
    opacity: opacity ?? this.opacity,
    fontSize: fontSize ?? this.fontSize,
    displayArea: displayArea ?? this.displayArea,
    speed: speed ?? this.speed,
    timeOffsetSeconds: timeOffsetSeconds ?? this.timeOffsetSeconds,
    maxOnScreen: maxOnScreen ?? this.maxOnScreen,
    blockTop: blockTop ?? this.blockTop,
    blockBottom: blockBottom ?? this.blockBottom,
    blockScroll: blockScroll ?? this.blockScroll,
    blockKeywords: blockKeywords ?? this.blockKeywords,
  );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    'opacity': opacity,
    'fontSize': fontSize,
    'displayArea': displayArea,
    'speed': speed,
    'timeOffsetSeconds': timeOffsetSeconds,
    'maxOnScreen': maxOnScreen,
    'blockTop': blockTop,
    'blockBottom': blockBottom,
    'blockScroll': blockScroll,
    'blockKeywords': blockKeywords,
  };

  factory DanmakuSettings.fromJson(Map<String, dynamic> json) {
    double? number(String key, double min, double max) {
      final value = json[key];
      if (value is! num || !value.isFinite) return null;
      return value.clamp(min, max).toDouble();
    }

    return const DanmakuSettings().copyWith(
      enabled: json['enabled'] as bool?,
      opacity: number('opacity', .2, 1),
      fontSize: number('fontSize', 12, 28),
      displayArea: number('displayArea', .25, 1),
      speed: number('speed', .5, 2),
      timeOffsetSeconds: number('timeOffsetSeconds', -10, 10),
      maxOnScreen: switch (json['maxOnScreen']) {
        int n when n > 0 => n,
        _ => 0,
      },
      blockTop: json['blockTop'] as bool?,
      blockBottom: json['blockBottom'] as bool?,
      blockScroll: json['blockScroll'] as bool?,
      blockKeywords: _stringListFromJson(json['blockKeywords']),
    );
  }
}

class MiscSettings {
  const MiscSettings({
    this.autoCheckUpdates = true,
    this.wifiOnlyCache = true,
    this.keepScreenOn = true,
    this.saveCrashLog = true,
    this.bangumiAutoSyncProgress = false,
  });

  final bool autoCheckUpdates;
  final bool wifiOnlyCache;
  final bool keepScreenOn;
  final bool saveCrashLog;
  final bool bangumiAutoSyncProgress;

  MiscSettings copyWith({
    bool? autoCheckUpdates,
    bool? wifiOnlyCache,
    bool? keepScreenOn,
    bool? saveCrashLog,
    bool? bangumiAutoSyncProgress,
  }) {
    return MiscSettings(
      autoCheckUpdates: autoCheckUpdates ?? this.autoCheckUpdates,
      wifiOnlyCache: wifiOnlyCache ?? this.wifiOnlyCache,
      keepScreenOn: keepScreenOn ?? this.keepScreenOn,
      saveCrashLog: saveCrashLog ?? this.saveCrashLog,
      bangumiAutoSyncProgress:
          bangumiAutoSyncProgress ?? this.bangumiAutoSyncProgress,
    );
  }

  Map<String, dynamic> toJson() => {
    'autoCheckUpdates': autoCheckUpdates,
    'wifiOnlyCache': wifiOnlyCache,
    'keepScreenOn': keepScreenOn,
    'saveCrashLog': saveCrashLog,
    'bangumiAutoSyncProgress': bangumiAutoSyncProgress,
  };

  factory MiscSettings.fromJson(Map<String, dynamic> json) {
    return const MiscSettings().copyWith(
      autoCheckUpdates: json['autoCheckUpdates'] as bool?,
      wifiOnlyCache: json['wifiOnlyCache'] as bool?,
      keepScreenOn: json['keepScreenOn'] as bool?,
      saveCrashLog: json['saveCrashLog'] as bool?,
      bangumiAutoSyncProgress: json['bangumiAutoSyncProgress'] == true,
    );
  }
}

const _defaultPlaybackBackendEnabled = bool.fromEnvironment(
  'ZELUNA_BACKEND_ENABLED',
  defaultValue: true,
);
const defaultPlaybackBackendEndpoint = String.fromEnvironment(
  'ZELUNA_BACKEND_URL',
  defaultValue: 'https://api.zeluna.top',
);

class ExternalServiceSettings {
  const ExternalServiceSettings({
    this.mediaMetadataEnabled = true,
    this.mediaMetadataProvider = 'TMDB + Cinemeta + TVMaze',
    this.tmdbEnabled = true,
    this.cinemetaEnabled = true,
    this.watchHubEnabled = false,
    this.peerTubeEnabled = true,
    this.wikimediaCommonsEnabled = true,
    this.anilistEnabled = true,
    this.jikanEnabled = true,
    this.kitsuEnabled = true,
    this.bangumiEnabled = true,
    this.preferBangumiChinese = true,
    this.publicCollectionSyncEnabled = true,
    this.bilibiliSubtitleEnabled = true,
    this.subtitleLanguage = 'zh-CN',
    this.autoMatchSubtitle = true,
    this.dandanplayDanmakuEnabled = true,
    this.bilibiliDanmakuEnabled = true,
    this.customDanmakuEnabled = false,
    this.customDanmakuEndpoint = '',
    this.danmakuTimelineSync = true,
    this.playbackBackendEnabled = _defaultPlaybackBackendEnabled,
    this.playbackBackendEndpoint = defaultPlaybackBackendEndpoint,
    this.playbackBackendSelfHosted = false,
    this.allowInsecurePlaybackBackend = false,
  });

  final bool mediaMetadataEnabled;
  final String mediaMetadataProvider;
  final bool tmdbEnabled;
  final bool cinemetaEnabled;
  final bool watchHubEnabled;
  final bool peerTubeEnabled;
  final bool wikimediaCommonsEnabled;
  final bool anilistEnabled;
  final bool jikanEnabled;
  final bool kitsuEnabled;
  final bool bangumiEnabled;
  final bool preferBangumiChinese;
  final bool publicCollectionSyncEnabled;
  final bool bilibiliSubtitleEnabled;
  final String subtitleLanguage;
  final bool autoMatchSubtitle;
  final bool dandanplayDanmakuEnabled;
  final bool bilibiliDanmakuEnabled;
  final bool customDanmakuEnabled;
  final String customDanmakuEndpoint;
  final bool danmakuTimelineSync;
  final bool playbackBackendEnabled;
  final String playbackBackendEndpoint;
  final bool playbackBackendSelfHosted;
  final bool allowInsecurePlaybackBackend;

  ExternalServiceSettings copyWith({
    bool? mediaMetadataEnabled,
    String? mediaMetadataProvider,
    bool? tmdbEnabled,
    bool? cinemetaEnabled,
    bool? watchHubEnabled,
    bool? peerTubeEnabled,
    bool? wikimediaCommonsEnabled,
    bool? anilistEnabled,
    bool? jikanEnabled,
    bool? kitsuEnabled,
    bool? bangumiEnabled,
    bool? preferBangumiChinese,
    bool? publicCollectionSyncEnabled,
    bool? bilibiliSubtitleEnabled,
    String? subtitleLanguage,
    bool? autoMatchSubtitle,
    bool? dandanplayDanmakuEnabled,
    bool? bilibiliDanmakuEnabled,
    bool? customDanmakuEnabled,
    String? customDanmakuEndpoint,
    bool? danmakuTimelineSync,
    bool? playbackBackendEnabled,
    String? playbackBackendEndpoint,
    bool? playbackBackendSelfHosted,
    bool? allowInsecurePlaybackBackend,
  }) {
    return ExternalServiceSettings(
      mediaMetadataEnabled: mediaMetadataEnabled ?? this.mediaMetadataEnabled,
      mediaMetadataProvider:
          mediaMetadataProvider ?? this.mediaMetadataProvider,
      tmdbEnabled: tmdbEnabled ?? this.tmdbEnabled,
      cinemetaEnabled: cinemetaEnabled ?? this.cinemetaEnabled,
      watchHubEnabled: watchHubEnabled ?? this.watchHubEnabled,
      peerTubeEnabled: peerTubeEnabled ?? this.peerTubeEnabled,
      wikimediaCommonsEnabled:
          wikimediaCommonsEnabled ?? this.wikimediaCommonsEnabled,
      anilistEnabled: anilistEnabled ?? this.anilistEnabled,
      jikanEnabled: jikanEnabled ?? this.jikanEnabled,
      kitsuEnabled: kitsuEnabled ?? this.kitsuEnabled,
      bangumiEnabled: bangumiEnabled ?? this.bangumiEnabled,
      preferBangumiChinese: preferBangumiChinese ?? this.preferBangumiChinese,
      publicCollectionSyncEnabled:
          publicCollectionSyncEnabled ?? this.publicCollectionSyncEnabled,
      bilibiliSubtitleEnabled:
          bilibiliSubtitleEnabled ?? this.bilibiliSubtitleEnabled,
      subtitleLanguage: subtitleLanguage ?? this.subtitleLanguage,
      autoMatchSubtitle: autoMatchSubtitle ?? this.autoMatchSubtitle,
      dandanplayDanmakuEnabled:
          dandanplayDanmakuEnabled ?? this.dandanplayDanmakuEnabled,
      bilibiliDanmakuEnabled:
          bilibiliDanmakuEnabled ?? this.bilibiliDanmakuEnabled,
      customDanmakuEnabled: customDanmakuEnabled ?? this.customDanmakuEnabled,
      customDanmakuEndpoint:
          customDanmakuEndpoint ?? this.customDanmakuEndpoint,
      danmakuTimelineSync: danmakuTimelineSync ?? this.danmakuTimelineSync,
      playbackBackendEnabled:
          playbackBackendEnabled ?? this.playbackBackendEnabled,
      playbackBackendEndpoint:
          playbackBackendEndpoint ?? this.playbackBackendEndpoint,
      playbackBackendSelfHosted:
          playbackBackendSelfHosted ?? this.playbackBackendSelfHosted,
      allowInsecurePlaybackBackend:
          allowInsecurePlaybackBackend ?? this.allowInsecurePlaybackBackend,
    );
  }

  Map<String, dynamic> toJson() => {
    'mediaMetadataEnabled': mediaMetadataEnabled,
    'mediaMetadataProvider': mediaMetadataProvider,
    'tmdbEnabled': tmdbEnabled,
    'cinemetaEnabled': cinemetaEnabled,
    'watchHubEnabled': watchHubEnabled,
    'peerTubeEnabled': peerTubeEnabled,
    'wikimediaCommonsEnabled': wikimediaCommonsEnabled,
    'anilistEnabled': anilistEnabled,
    'jikanEnabled': jikanEnabled,
    'kitsuEnabled': kitsuEnabled,
    'bangumiEnabled': bangumiEnabled,
    'preferBangumiChinese': preferBangumiChinese,
    'publicCollectionSyncEnabled': publicCollectionSyncEnabled,
    'bilibiliSubtitleEnabled': bilibiliSubtitleEnabled,
    'subtitleLanguage': subtitleLanguage,
    'autoMatchSubtitle': autoMatchSubtitle,
    'dandanplayDanmakuEnabled': dandanplayDanmakuEnabled,
    'bilibiliDanmakuEnabled': bilibiliDanmakuEnabled,
    'customDanmakuEnabled': customDanmakuEnabled,
    'customDanmakuEndpoint': customDanmakuEndpoint,
    'danmakuTimelineSync': danmakuTimelineSync,
    'playbackBackendEnabled': playbackBackendEnabled,
    'playbackBackendEndpoint': playbackBackendEndpoint,
    'playbackBackendSelfHosted': playbackBackendSelfHosted,
    'allowInsecurePlaybackBackend': allowInsecurePlaybackBackend,
  };

  factory ExternalServiceSettings.fromJson(Map<String, dynamic> json) {
    final playbackEndpoint =
        _blankToNull(json['playbackBackendEndpoint']) ??
        defaultPlaybackBackendEndpoint;
    final selfHosted =
        json['playbackBackendSelfHosted'] as bool? ??
        playbackEndpoint != defaultPlaybackBackendEndpoint;
    return const ExternalServiceSettings().copyWith(
      mediaMetadataEnabled: json['mediaMetadataEnabled'] as bool?,
      mediaMetadataProvider: json['mediaMetadataProvider']?.toString(),
      tmdbEnabled: json['tmdbEnabled'] as bool?,
      cinemetaEnabled: json['cinemetaEnabled'] as bool?,
      // Legacy platform links stay disabled even if a stored switch is true.
      watchHubEnabled: false,
      peerTubeEnabled: json['peerTubeEnabled'] as bool?,
      wikimediaCommonsEnabled: json['wikimediaCommonsEnabled'] as bool?,
      anilistEnabled: json['anilistEnabled'] as bool?,
      jikanEnabled: json['jikanEnabled'] as bool?,
      kitsuEnabled: json['kitsuEnabled'] as bool?,
      bangumiEnabled: json['bangumiEnabled'] as bool?,
      preferBangumiChinese: json['preferBangumiChinese'] as bool?,
      publicCollectionSyncEnabled: json['publicCollectionSyncEnabled'] as bool?,
      bilibiliSubtitleEnabled: json['bilibiliSubtitleEnabled'] as bool?,
      subtitleLanguage: json['subtitleLanguage']?.toString(),
      autoMatchSubtitle: json['autoMatchSubtitle'] as bool?,
      dandanplayDanmakuEnabled: json['dandanplayDanmakuEnabled'] as bool?,
      bilibiliDanmakuEnabled: json['bilibiliDanmakuEnabled'] as bool?,
      customDanmakuEnabled: json['customDanmakuEnabled'] as bool?,
      customDanmakuEndpoint: json['customDanmakuEndpoint']?.toString(),
      danmakuTimelineSync: json['danmakuTimelineSync'] as bool?,
      playbackBackendEnabled: json['playbackBackendEnabled'] as bool?,
      playbackBackendEndpoint: playbackEndpoint,
      playbackBackendSelfHosted: selfHosted,
      allowInsecurePlaybackBackend:
          selfHosted &&
          (json['allowInsecurePlaybackBackend'] as bool? ?? false),
    );
  }
}

class LocalFeedback {
  const LocalFeedback({
    required this.id,
    required this.title,
    required this.content,
    required this.createdAt,
    this.subject,
  });

  final String id;
  final String title;
  final String content;
  final DateTime createdAt;
  final AnimeSubject? subject;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'content': content,
    'createdAt': createdAt.toIso8601String(),
    'subject': subject?.toJson(),
  };

  factory LocalFeedback.fromJson(Map<String, dynamic> json) {
    final subjectJson = json['subject'];
    return LocalFeedback(
      id: json['id']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      content: json['content']?.toString() ?? '',
      createdAt:
          DateTime.tryParse(json['createdAt']?.toString() ?? '') ??
          DateTime.fromMillisecondsSinceEpoch(0),
      subject: subjectJson is Map
          ? AnimeSubject.fromJson(subjectJson.cast<String, dynamic>())
          : null,
    );
  }
}

class SkipTiming {
  const SkipTiming({
    this.introStartSeconds = 0,
    this.introSeconds = 0,
    this.outroStartSeconds = 0,
    this.outroEndSeconds = 0,
    this.outroSeconds = 0,
  });
  final int introStartSeconds,
      introSeconds,
      outroStartSeconds,
      outroEndSeconds,
      outroSeconds;

  List<SkipSegment> toManualSegments({required Duration duration}) {
    SkipSegment mark(SkipSegmentType type, Duration start, Duration end) =>
        SkipSegment(
          type: type,
          start: start,
          end: end,
          source: SkipSegmentSource.manual,
        );
    return [
      if (introSeconds > introStartSeconds)
        mark(
          SkipSegmentType.op,
          Duration(seconds: introStartSeconds),
          Duration(seconds: introSeconds),
        ),
      if (outroStartSeconds > 0 && outroEndSeconds > outroStartSeconds)
        mark(
          SkipSegmentType.ed,
          Duration(seconds: outroStartSeconds),
          Duration(seconds: outroEndSeconds),
        )
      else if (outroSeconds > 0 &&
          duration > Duration(seconds: outroSeconds + 30))
        mark(
          SkipSegmentType.ed,
          duration - Duration(seconds: outroSeconds),
          duration,
        ),
    ];
  }

  Map<String, dynamic> toJson() => {
    'introStartSeconds': introStartSeconds,
    'introSeconds': introSeconds,
    'outroStartSeconds': outroStartSeconds,
    'outroEndSeconds': outroEndSeconds,
    'outroSeconds': outroSeconds,
  };
  factory SkipTiming.fromJson(Map<String, dynamic> json) => SkipTiming(
    introStartSeconds: _absoluteSeconds(json['introStartSeconds']),
    introSeconds: json.containsKey('introStartSeconds')
        ? _absoluteSeconds(json['introSeconds'])
        : _skipSeconds(json['introSeconds']),
    outroStartSeconds: _absoluteSeconds(json['outroStartSeconds']),
    outroEndSeconds: _absoluteSeconds(json['outroEndSeconds']),
    outroSeconds: _skipSeconds(json['outroSeconds']),
  );
  @override
  bool operator ==(Object other) =>
      other is SkipTiming &&
      introStartSeconds == other.introStartSeconds &&
      introSeconds == other.introSeconds &&
      outroStartSeconds == other.outroStartSeconds &&
      outroEndSeconds == other.outroEndSeconds &&
      outroSeconds == other.outroSeconds;
  @override
  int get hashCode => Object.hash(
    introStartSeconds,
    introSeconds,
    outroStartSeconds,
    outroEndSeconds,
    outroSeconds,
  );
}

int _absoluteSeconds(Object? value) => value is int && value > 0 ? value : 0;
int _skipSeconds(Object? value) => value is int ? value.clamp(0, 300) : 0;

class PlaybackSettings {
  const PlaybackSettings({
    this.volumeBoost = 0.26,
    this.superResolution = false,
    this.superResolutionTier = 'quality',
    this.superResolutionMode = 'a',
    this.superResolutionCustomShaders = const [],
    this.videoScale = '适应',
    this.speed = 1.0,
    this.defaultSpeed = 1.0,
    this.holdSpeed = 2.0,
    this.edgeDoubleTap = true,
    this.rewindSeconds = 10,
    this.forwardSeconds = 10,
    this.compatibilityMode = true,
    this.skipIntroStartSeconds = 0,
    this.skipOutroStartSeconds = 0,
    this.skipOutroEndSeconds = 0,
    this.autoSkipOp = false,
    this.autoSkipEd = false,
    this.skipIntroSeconds = 0,
    this.skipOutroSeconds = 0,
    this.subjectSkipTimings = const {},
    this.autoNext = true,
    this.autoSwitchLine = true,
    this.autoFullscreen = false,
    this.rememberLine = true,
    this.keyboardShortcutsEnabled = true,
    this.shortcutPlayPause = true,
    this.shortcutSeek = true,
    this.shortcutVolume = true,
    this.shortcutFullscreen = true,
    this.shortcutMute = true,
    this.shortcutReload = true,
  });

  final double volumeBoost;
  final bool superResolution;

  /// Anime4K quality tier: `quality` / `balance` / `efficiency` / `custom`.
  final String superResolutionTier;

  /// Anime4K mode: `a` / `b` / `c` / `aa` / `bb` / `ca`.
  final String superResolutionMode;
  final List<String> superResolutionCustomShaders;
  final String videoScale;
  final double speed;
  final double defaultSpeed;
  final double holdSpeed;
  final bool edgeDoubleTap;
  final int rewindSeconds;
  final int forwardSeconds;
  final bool compatibilityMode;
  final int skipIntroStartSeconds;
  final int skipOutroStartSeconds;
  final int skipOutroEndSeconds;
  final bool autoSkipOp;
  final bool autoSkipEd;
  final int skipIntroSeconds;
  final int skipOutroSeconds;
  final Map<String, SkipTiming> subjectSkipTimings;
  final bool autoNext;
  final bool autoSwitchLine;
  final bool autoFullscreen;
  final bool rememberLine;
  final bool keyboardShortcutsEnabled;
  final bool shortcutPlayPause;
  final bool shortcutSeek;
  final bool shortcutVolume;
  final bool shortcutFullscreen;
  final bool shortcutMute;
  final bool shortcutReload;

  static const _maxSubjectSkips = 200;

  SkipTiming effectiveSkipFor(String subjectKey) =>
      subjectSkipTimings[subjectKey] ?? globalSkipTiming;

  SkipTiming get globalSkipTiming => SkipTiming(
    introStartSeconds: skipIntroStartSeconds,
    outroStartSeconds: skipOutroStartSeconds,
    outroEndSeconds: skipOutroEndSeconds,
    introSeconds: skipIntroSeconds,
    outroSeconds: skipOutroSeconds,
  );

  PlaybackSettings withSubjectSkip(String subjectKey, SkipTiming? timing) {
    final entries = {...subjectSkipTimings}..remove(subjectKey);
    if (timing != null && timing != const SkipTiming()) {
      entries[subjectKey] = timing;
    }
    if (entries.length > _maxSubjectSkips) entries.remove(entries.keys.first);
    return copyWith(subjectSkipTimings: Map.unmodifiable(entries));
  }

  static Map<String, SkipTiming> _readSubjectSkips(Object? raw) {
    if (raw is! Map || raw.isEmpty) return const {};
    final entries = <String, SkipTiming>{};
    for (final entry in raw.entries) {
      if (entry case MapEntry(key: String key, value: Map value)) {
        final timing = SkipTiming.fromJson(value.cast<String, dynamic>());
        if (key.isNotEmpty && timing != const SkipTiming()) {
          entries[key] = timing;
          if (entries.length > _maxSubjectSkips) {
            entries.remove(entries.keys.first);
          }
        }
      }
    }
    return Map.unmodifiable(entries);
  }

  PlaybackSettings copyWith({
    double? volumeBoost,
    bool? superResolution,
    String? superResolutionTier,
    String? superResolutionMode,
    List<String>? superResolutionCustomShaders,
    String? videoScale,
    double? speed,
    double? defaultSpeed,
    double? holdSpeed,
    bool? edgeDoubleTap,
    int? rewindSeconds,
    int? forwardSeconds,
    bool? compatibilityMode,
    int? skipIntroStartSeconds,
    int? skipOutroStartSeconds,
    int? skipOutroEndSeconds,
    bool? autoSkipOp,
    bool? autoSkipEd,
    int? skipIntroSeconds,
    int? skipOutroSeconds,
    Map<String, SkipTiming>? subjectSkipTimings,
    bool? autoNext,
    bool? autoSwitchLine,
    bool? autoFullscreen,
    bool? rememberLine,
    bool? keyboardShortcutsEnabled,
    bool? shortcutPlayPause,
    bool? shortcutSeek,
    bool? shortcutVolume,
    bool? shortcutFullscreen,
    bool? shortcutMute,
    bool? shortcutReload,
  }) {
    return PlaybackSettings(
      volumeBoost: volumeBoost ?? this.volumeBoost,
      superResolution: superResolution ?? this.superResolution,
      superResolutionTier: superResolutionTier ?? this.superResolutionTier,
      superResolutionMode: superResolutionMode ?? this.superResolutionMode,
      superResolutionCustomShaders:
          superResolutionCustomShaders ?? this.superResolutionCustomShaders,
      videoScale: videoScale ?? this.videoScale,
      speed: speed ?? this.speed,
      defaultSpeed: defaultSpeed ?? this.defaultSpeed,
      holdSpeed: holdSpeed ?? this.holdSpeed,
      edgeDoubleTap: edgeDoubleTap ?? this.edgeDoubleTap,
      rewindSeconds: rewindSeconds ?? this.rewindSeconds,
      forwardSeconds: forwardSeconds ?? this.forwardSeconds,
      compatibilityMode: compatibilityMode ?? this.compatibilityMode,
      skipIntroStartSeconds:
          skipIntroStartSeconds ?? this.skipIntroStartSeconds,
      skipOutroStartSeconds:
          skipOutroStartSeconds ?? this.skipOutroStartSeconds,
      skipOutroEndSeconds: skipOutroEndSeconds ?? this.skipOutroEndSeconds,
      autoSkipOp: autoSkipOp ?? this.autoSkipOp,
      autoSkipEd: autoSkipEd ?? this.autoSkipEd,
      skipIntroSeconds: skipIntroSeconds ?? this.skipIntroSeconds,
      skipOutroSeconds: skipOutroSeconds ?? this.skipOutroSeconds,
      subjectSkipTimings: subjectSkipTimings ?? this.subjectSkipTimings,
      autoNext: autoNext ?? this.autoNext,
      autoSwitchLine: autoSwitchLine ?? this.autoSwitchLine,
      autoFullscreen: autoFullscreen ?? this.autoFullscreen,
      rememberLine: rememberLine ?? this.rememberLine,
      keyboardShortcutsEnabled:
          keyboardShortcutsEnabled ?? this.keyboardShortcutsEnabled,
      shortcutPlayPause: shortcutPlayPause ?? this.shortcutPlayPause,
      shortcutSeek: shortcutSeek ?? this.shortcutSeek,
      shortcutVolume: shortcutVolume ?? this.shortcutVolume,
      shortcutFullscreen: shortcutFullscreen ?? this.shortcutFullscreen,
      shortcutMute: shortcutMute ?? this.shortcutMute,
      shortcutReload: shortcutReload ?? this.shortcutReload,
    );
  }

  Map<String, dynamic> toJson() => {
    'volumeBoost': volumeBoost,
    'superResolution': superResolution,
    'superResolutionTier': superResolutionTier,
    'superResolutionMode': superResolutionMode,
    'superResolutionCustomShaders': superResolutionCustomShaders,
    'videoScale': videoScale,
    'speed': speed,
    'defaultSpeed': defaultSpeed,
    'holdSpeed': holdSpeed,
    'edgeDoubleTap': edgeDoubleTap,
    'rewindSeconds': rewindSeconds,
    'forwardSeconds': forwardSeconds,
    'compatibilityMode': compatibilityMode,
    'skipIntroStartSeconds': skipIntroStartSeconds,
    'skipOutroStartSeconds': skipOutroStartSeconds,
    'skipOutroEndSeconds': skipOutroEndSeconds,
    'autoSkipOp': autoSkipOp,
    'autoSkipEd': autoSkipEd,
    'skipIntroSeconds': skipIntroSeconds,
    'skipOutroSeconds': skipOutroSeconds,
    'subjectSkipTimings': subjectSkipTimings.map(
      (key, timing) => MapEntry(key, timing.toJson()),
    ),
    'autoNext': autoNext,
    'autoSwitchLine': autoSwitchLine,
    'autoFullscreen': autoFullscreen,
    'rememberLine': rememberLine,
    'keyboardShortcutsEnabled': keyboardShortcutsEnabled,
    'shortcutPlayPause': shortcutPlayPause,
    'shortcutSeek': shortcutSeek,
    'shortcutVolume': shortcutVolume,
    'shortcutFullscreen': shortcutFullscreen,
    'shortcutMute': shortcutMute,
    'shortcutReload': shortcutReload,
  };

  factory PlaybackSettings.fromJson(Map<String, dynamic> json) {
    return const PlaybackSettings().copyWith(
      volumeBoost: (json['volumeBoost'] as num?)?.toDouble(),
      superResolution: json['superResolution'] as bool?,
      superResolutionTier: _normalizeSuperResolutionTier(
        json['superResolutionTier'] ?? json['superResolutionProfile'],
      ),
      superResolutionMode: _normalizeSuperResolutionMode(
        json['superResolutionMode'],
      ),
      superResolutionCustomShaders: _stringListFromJson(
        json['superResolutionCustomShaders'],
      ),
      videoScale: json['videoScale'] as String?,
      speed: (json['speed'] as num?)?.toDouble(),
      defaultSpeed: (json['defaultSpeed'] as num?)?.toDouble(),
      holdSpeed: (json['holdSpeed'] as num?)?.toDouble(),
      edgeDoubleTap: json['edgeDoubleTap'] as bool?,
      rewindSeconds: json['rewindSeconds'] as int?,
      forwardSeconds: json['forwardSeconds'] as int?,
      compatibilityMode: json['compatibilityMode'] as bool?,
      skipIntroStartSeconds: _absoluteSeconds(json['skipIntroStartSeconds']),
      skipOutroStartSeconds: _absoluteSeconds(json['skipOutroStartSeconds']),
      skipOutroEndSeconds: _absoluteSeconds(json['skipOutroEndSeconds']),
      autoSkipOp: json['autoSkipOp'] == true,
      autoSkipEd: json['autoSkipEd'] == true,
      skipIntroSeconds: json.containsKey('skipIntroStartSeconds')
          ? _absoluteSeconds(json['skipIntroSeconds'])
          : _skipSeconds(json['skipIntroSeconds']),
      skipOutroSeconds: _skipSeconds(json['skipOutroSeconds']),
      subjectSkipTimings: _readSubjectSkips(json['subjectSkipTimings']),
      autoNext: json['autoNext'] as bool?,
      autoSwitchLine: json['autoSwitchLine'] as bool?,
      autoFullscreen: json['autoFullscreen'] as bool?,
      rememberLine: json['rememberLine'] as bool?,
      keyboardShortcutsEnabled: json['keyboardShortcutsEnabled'] as bool?,
      shortcutPlayPause: json['shortcutPlayPause'] as bool?,
      shortcutSeek: json['shortcutSeek'] as bool?,
      shortcutVolume: json['shortcutVolume'] as bool?,
      shortcutFullscreen: json['shortcutFullscreen'] as bool?,
      shortcutMute: json['shortcutMute'] as bool?,
      shortcutReload: json['shortcutReload'] as bool?,
    );
  }

  /// Accepts both the current tier names and the profile names written by the
  /// previous single-field UI, so stored settings survive the upgrade.
  static String _normalizeSuperResolutionTier(Object? value) {
    final tier = value?.toString();
    return switch (tier) {
      'balance' || 'efficiency' || 'custom' => tier!,
      // Legacy profile values.
      'performance' => 'efficiency',
      'balanced' => 'balance',
      'advanced' => 'custom',
      // Legacy auto, clear, soft, low_resolution, strong and unknown values.
      _ => 'quality',
    };
  }

  static String _normalizeSuperResolutionMode(Object? value) {
    final mode = value?.toString();
    return switch (mode) {
      'a' || 'b' || 'c' || 'aa' || 'bb' || 'ca' => mode!,
      _ => 'a',
    };
  }
}

int _intFromJson(Object? value) => _nullableIntFromJson(value) ?? 0;

int? _nullableIntFromJson(Object? value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.round();
  return int.tryParse(value.toString());
}

String? _blankToNull(Object? value) {
  final text = value?.toString().trim();
  if (text == null || text.isEmpty) return null;
  return text;
}

List<T> _listFromJson<T>(
  Object? value,
  T Function(Map<String, dynamic> json) convert,
) {
  if (value is! List) return const [];
  return [
    for (final item in value)
      if (item is Map) convert(item.cast<String, dynamic>()),
  ];
}

List<String> _stringListFromJson(Object? value) {
  if (value is List) return [for (final item in value) item.toString()];
  if (value is String && value.trim().isNotEmpty) {
    return value
        .split(RegExp(r'[,，\n]'))
        .map((item) => item.trim())
        .where((item) => item.isNotEmpty)
        .toList();
  }
  return const [];
}

List<int> _intListFromJson(Object? value) {
  if (value is! List) return const [];
  final ids = {for (final item in value) ?_nullableIntFromJson(item)};
  return ids.toList(growable: false);
}

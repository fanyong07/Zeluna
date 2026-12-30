import 'dart:async';
import 'dart:convert';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/media_request_headers.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../domain/route_ad_risk.dart';
import '../rules/rule_playback_cancellation.dart';
import '../sources/media_library_adapter.dart';

export '../domain/route_ad_risk.dart';

/// Cleanliness tier for automatic route selection.
///
/// - [clean] (Tier 0): local files, private media libraries and lower-risk
///   direct/community sources. This is a ranking hint, never an ad-free claim.
/// - [cleanable] (Tier 1): ordinary HLS/MP4 routes or unknown hosts.
/// - [adHeavy] (Tier 2): hosts/providers reported by the user as carrying ads
///   (7-day TTL) or known uncleaned burned-in ad collection sources.
enum RouteCleanlinessTier { clean, cleanable, adHeavy }

typedef _MirrorTarget = ({int episode, String resource});
typedef _Interruption = ({DateTime until, _MirrorTarget? target, bool anime});
typedef _RouteTraits = ({int network, RouteCleanlinessTier cleanliness});

/// Drivers supply the fields that matter for their policy. Equal tiers may
/// race on latency; measured speed cannot overrule a tier boundary.
final class PlaybackTier {
  const PlaybackTier({
    required this.availability,
    required this.network,
    required this.cleanliness,
    this.risk = 0,
    this.verification = 0,
    this.continuity = 0,
    this.profile = 0,
  });
  final int availability,
      risk,
      network,
      verification,
      cleanliness,
      continuity,
      profile;

  int compareTo(PlaybackTier other) {
    if (availability != other.availability) {
      return availability.compareTo(other.availability);
    }
    if (risk != other.risk) return risk.compareTo(other.risk);
    if (network != other.network) return network.compareTo(other.network);
    if (verification != other.verification) {
      return verification.compareTo(other.verification);
    }
    if (cleanliness != other.cleanliness) {
      return cleanliness.compareTo(other.cleanliness);
    }
    if (continuity != other.continuity) {
      return continuity.compareTo(other.continuity);
    }
    return profile.compareTo(other.profile);
  }

  /// Capture time-sensitive feedback once and preserve input order on ties.
  static List<PlaybackLine> order(
    Iterable<PlaybackLine> lines,
    PlaybackTier Function(PlaybackLine) tier, {
    Duration? unknownLatency,
  }) {
    final ranker = LocalRouteRanker.instance;
    final entries =
        [
          for (final (index, line) in lines.indexed)
            (
              line: line,
              index: index,
              tier: tier(line),
              latency:
                  ranker.predictedLatency(line.url) ??
                  line.latency ??
                  unknownLatency,
            ),
        ]..sort((a, b) {
          final order = a.tier.compareTo(b.tier);
          if (order != 0) return order;
          final x = a.latency, y = b.latency;
          if (x == y) return a.index.compareTo(b.index);
          if (x == null) return 1;
          if (y == null) return -1;
          return x.compareTo(y);
        });
    return List<PlaybackLine>.unmodifiable(entries.map((entry) => entry.line));
  }
}

/// Tracks on-device CDN host speed (EMA) and user-reported ad sources, and
/// races top candidates directly from the user's real network.
final class LocalRouteRanker {
  LocalRouteRanker({
    DateTime Function()? now,
    this.emaAlpha = 0.35,
    this.adDemotionTtl = const Duration(days: 7),
    this.maxHosts = 256,
  }) : _now = now ?? DateTime.now;

  static final LocalRouteRanker instance = LocalRouteRanker();
  static const _settingsKey = 'playback.localRouteRanker';

  /// Once a playable but flagged stream exists, allow a bounded head start
  /// for alternatives already being resolved. Never wait for the full scan.
  static const alternativeWait = Duration(seconds: 2);

  final DateTime Function() _now;
  final double emaAlpha;
  final Duration adDemotionTtl;
  final int maxHosts;

  final Map<String, double> _hostLatencyMs = <String, double>{};
  final Map<String, DateTime> _adReportedKeys = <String, DateTime>{};
  // Only digests survive a probe. A URL can serve different editions by
  // request header, even across aliases for the same public gateway.
  final _requestUrls = Expando<String>();
  final _headerDigests = Expando<String>();
  final _captionedRequests =
      <(String, bool, String), ({DateTime until, RouteAdRisk risk})>{};
  Set<String>? _captionAddresses;
  static final _defaultHeaderDigest = _digestHeaders(const {});
  // A failed transfer on the current network is a short-lived hint. Never
  // persist this as a user report or attach an ad badge to the route.
  final _interrupted = <String, _Interruption>{};
  // Recent playback is specific to one episode and request. Aliases of
  // identical media share feedback. Neither URLs nor observations go to disk.
  final _animeRuns = <String, ({DateTime until, bool stalled})>{};
  Box<dynamic>? _settings;

  static const _cleanProviderTokens = <String>[
    'local',
    'offline',
    'emby',
    'jellyfin',
    'webdav',
    'alist',
    'girigiri',
    'nivod',
    'ppnix',
    'yhdm',
    'yhdmm',
    'yinghua',
    'xifan',
    'xfdm',
    'mxdm',
    'fanshu',
    'nyafun',
    'clicli',
    'omofun',
    'ntdm',
    'sorani',
    'qukanba',
    'cyfz',
    'mcy',
    'haixing',
    'xgcartoon',
    'wedm',
    'aafun',
    'moonci',
    'mitaodm',
    'ciyuancheng',
    '2k-dongman',
    'agedm',
    'age动漫',
    'zakoway',
    'blbl',
    'dm84',
    'mutefun',
    'dalvdm',
    'dilidili',
    'senzhiwu',
    'senfun',
    'xinyouku',
    'youknow',
    'mifun',
    '7sefun',
    'qisefan',
    'lumanman',
    'lmm',
    'aniwatch',
    'anime7',
    'bilfun',
    'milimili',
    'dmmiku',
    'akianime',
    'yinhuadm',
    '聚合线路',
    'byteimg',
    'bytecdn',
    'xiaohongshu',
    'xhscdn',
    'akamaized',
    'capcutvod',
    'vzcdn',
    'scsusercontent',
    'inkwai',
    'bytednsdoc',
    'toutiaoimg',
    'kwimgs',
    'topbuzzcdn',
    'hypstarcdn',
    'lemon8cdn',
    'muscdn',
    'aliyuncs',
    'alicdn',
    'yximgs',
    'ctyun',
    'jxdunrui',
    'myqcloud',
    'qcloudcdn',
    'bcebos',
    'shihuocdn',
    'volccdn',
    'volces',
    'douyinvod',
    'pstatp',
    'myhuaweicloud',
    'qiniucdn',
    'hdslb',
    'bilivideo',
    'toutiao50',
    'telecomjs',
  ];

  // Keep the same suffixes as the backend's playback._CHINA_DIRECT_CDN_HOSTS.
  static const _domesticDirectCdnHosts = <String>[
    'xiaohongshu.com',
    'xhscdn.com',
    'byteimg.com',
    'bytednsdoc.com',
    'toutiaoimg.com',
    'toutiao50.com',
    'volccdn.com',
    'volces.com',
    'douyinvod.com',
    'pstatp.com',
    'aliyuncs.com',
    'alicdn.com',
    'yximgs.com',
    'kwimgs.com',
    'inkwai.com',
    'ctyun.cn',
    'telecomjs.com',
    'jxdunrui.top',
    'myqcloud.com',
    'qcloudcdn.com',
    'myhuaweicloud.com',
    'qiniucdn.com',
    'bcebos.com',
    'scsusercontent.cn',
    'shihuocdn.cn',
    'hdslb.com',
    'bilivideo.com',
    'bilivideo.cn',
  ];

  static const _highSpeedObjectStoreHosts = <String>[
    ..._domesticDirectCdnHosts,
    'akamaized.net',
    'bytecdn.com',
    'capcutvod.com',
    'vzcdn.net',
    'topbuzzcdn.com',
    'hypstarcdn.com',
    'lemon8cdn.com',
    'muscdn.com',
  ];

  static String? domesticCdnFamily(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine) return null;
    final host = hostOf(line.url);
    if (host.isEmpty) return null;
    return _domesticDirectCdnHosts
        .where((suffix) => host == suffix || host.endsWith('.$suffix'))
        .firstOrNull;
  }

  static bool isDomesticDirectCdnLine(PlaybackLine line) =>
      domesticCdnFamily(line) != null;

  static bool isHighSpeedObjectStoreLine(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine) return false;
    final host = hostOf(line.url);
    if (host.isEmpty) return false;
    return _highSpeedObjectStoreHosts.any(
      (suffix) => host == suffix || host.endsWith('.$suffix'),
    );
  }

  /// Network-locality priority tier shared by startup ranking, autoplay
  /// selection, failover, and display ordering:
  /// - 0: local files and private media libraries (when not ad-flagged)
  /// - 1: domestic China-direct major CDNs (no ad risk, not bulk resource)
  /// - 2: overseas high-speed object stores (no ad risk, not bulk resource)
  /// - 3: all other routes (or any route with ad risk)
  int networkPriorityTierOf(PlaybackLine line) =>
      hasAdRisk(line) ? 3 : _traitsOf(line).network;

  // The line owns these weakly attached scalar results. No URL, credentials,
  // previous account state, interruption or timing data is retained here.
  static final _baseTraits = Expando<_RouteTraits>();
  static final _baseAdRisk = Expando<RouteAdRisk>();

  static _RouteTraits _traitsOf(PlaybackLine line) =>
      _baseTraits[line] ??= _classify(line);

  static _RouteTraits _classify(PlaybackLine line) {
    final rawUrl = (line.url ?? '').trim().toLowerCase();
    if (line is MediaLibraryPlaybackLine || rawUrl.startsWith('file://')) {
      return (network: 0, cleanliness: RouteCleanlinessTier.clean);
    }
    if (isResourceCollectionLine(line)) {
      return (network: 3, cleanliness: RouteCleanlinessTier.cleanable);
    }
    final idTokens =
        '${line.providerId} ${line.providerName} ${line.sourceName} $rawUrl'
            .toLowerCase();
    final clean =
        _cleanProviderTokens.any(idTokens.contains) ||
        line.providerId.trim().toLowerCase() == 'crawler.age';
    return (
      network: isDomesticDirectCdnLine(line)
          ? 1
          : isHighSpeedObjectStoreLine(line)
          ? 2
          : 3,
      cleanliness: clean
          ? RouteCleanlinessTier.clean
          : RouteCleanlinessTier.cleanable,
    );
  }

  static bool _domesticAnimation(PlaybackLine line) =>
      line.animeMirror && _traitsOf(line).network == 1;

  bool isAnimationPrimary(PlaybackLine line) =>
      _domesticAnimation(line) && !avoidForAutoplay(line);

  /// A fresh animation mirror can race a stale one in its existing device
  /// check. Eligibility alone never grants client verification.
  bool canJoinAnimeStartup(PlaybackLine line) =>
      !line.clientVerified && isFastAnimeMirror(line);

  bool isFastAnimeMirror(PlaybackLine line) =>
      line.animePlaybackMirror &&
      line.serverVerified &&
      (line.clientVerified || line.cacheState != 'stale') &&
      line.startupProfile == PlaybackStartupProfile.mp4FastStart &&
      line.format.toLowerCase() == 'mp4' &&
      line.headers.isEmpty &&
      !line.sizeEstimated &&
      (line.sizeBytes ?? 0) >= 30 * 1024 * 1024 &&
      (line.vodSeconds ?? 0) >= 180 &&
      line.latency != null &&
      line.latency! > Duration.zero &&
      line.latency! <= const Duration(milliseconds: 800) &&
      _definitionOrder(line) < 0 &&
      isAnimationPrimary(line) &&
      !recentlyInterrupted(line) &&
      canRace(line);

  /// The caller supplies verified, unexpired rows in freshness or startup
  /// order. Remembered providers only break ties within their own group.
  PlaybackLine? firstReady(
    Iterable<PlaybackLine> lines, {
    String? preferredProviderId,
  }) {
    final preferred = preferredProviderId?.trim();
    PlaybackLine? best;
    var bestOrder = 6;
    var bestContinuity = 0;
    for (final line in lines) {
      if (avoidForAutoplay(line)) continue;
      final tier = _traitsOf(line).network == 0
          ? 0
          : _domesticAnimation(line)
          ? 1
          : 2;
      final remembered =
          preferred != null &&
          preferred.isNotEmpty &&
          line.providerId == preferred;
      final order = 2 * tier + (remembered ? 0 : 1);
      final continuity = continuityOrder(line);
      if (order < bestOrder ||
          order == bestOrder && continuity < bestContinuity) {
        best = line;
        bestOrder = order;
        bestContinuity = continuity;
      }
    }
    return best;
  }

  /// Within the domestic tier, prefer a known anime mirror. Preserve
  /// local/private priority and never promote a fallback into that tier.
  int networkOrder(PlaybackLine line) {
    final tier = networkPriorityTierOf(line);
    if (tier == 0) return 0;
    if (tier == 1 &&
        (line.animeMirror || _isAniCh(line.providerId.trim().toLowerCase()))) {
      return 1;
    }
    return tier + 1;
  }

  static const _resourceCollectionProviderTokens = <String>[
    'maccms',
    'tvbox',
    'lunatv',
    '资源',
  ];

  static final _decorations = RegExp(r'[\s🎬🎥📺🔥⚡⭐·•\-_|()（）]+');

  // Scheduling hints for the managed catalogue only. Resolve alternatives
  // before spending the small quick-lookup budget on feeds seen carrying
  // promotions. A name alone never adds an ad warning to an actual stream.
  static bool deprioritizeManagedFeed(String name) => const {
    'ikun资源',
    '红牛资源',
    '光速资源',
    'u酷影视',
    '360资源',
    '新浪资源',
    '魔都资源',
    '速播资源',
    '豪华资源',
    '金鹰资源',
    '极速资源',
    '量子资源',
    '非凡资源',
    '优质资源库',
    '独播库',
    '爱看机器人',
    '叽哔动漫',
    '影视森林',
    '番茄动漫',
  }.contains(name.replaceAll(_decorations, '').toLowerCase());

  // Tie-break only inside an existing source priority. Prefer starting cold
  // lookups with feeds that delivered lower-risk samples; device measurements
  // and explicit preferences still take precedence. Never exempt the URL
  // itself from ad or reachability checks based on the feed name.
  static int managedFeedTieBreak(String name) =>
      switch (name.replaceAll(_decorations, '').toLowerCase()) {
        '如意资源' || 'akianime' => -2,
        '暴风资源' => -1,
        _ => 0,
      };

  // Only the supplement cleared both series and movie long-play checks.
  // A fast first frame alone does not justify a permanent boost.
  static int liveActionFeedTieBreak(String name, {required bool supplement}) =>
      switch (name.replaceAll(_decorations, '').toLowerCase()) {
        '厂长资源' when supplement => -1,
        _ => 0,
      };

  static const _resourceCollectionShortNames = <String>{
    '豪华',
    '暴风',
    '非凡',
    '无尽',
    '卧龙',
    '量子',
    '极速',
    '索尼',
    '红牛',
    '光速',
    '茅台',
    '魔爪',
    '最大',
    '魔都',
    'ikun',
    '360',
    '海外看',
    '如意',
    '旺旺',
    '电影天堂',
    '木耳',
    '牛牛',
    '鸭鸭',
    '新浪',
    '虎牙',
    '百度',
  };

  static const _resourceCollectionHostHints = <String>[
    'lzcdn',
    'cdnlz',
    'lz-cdn',
    'lziapi',
    'fsvod',
    'ffzy',
    'yzzy',
    'baofeng',
    'fengbao',
    'bfllvip',
    'bfzy',
    'jisuzy',
    'rrcdnbf',
    'ddbbffcdn',
    'haiwaikan',
    'suonizy',
    'wujin',
    'wolong',
    'maotai',
    'mozhuazy',
    'ikun',
  ];

  /// Whether [line] comes from a bulk MacCMS / TVBox resource collection site
  /// (e.g. iKun资源, 量子资源, 360资源, 豪华) that frequently bakes scrolling
  /// subtitle ads into video streams.
  static bool isResourceCollectionLine(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine) return false;
    final rawUrl = (line.url ?? '').trim();
    final idTokens =
        '${line.providerId} ${line.providerName} ${line.sourceName} $rawUrl'
            .toLowerCase();
    if (_resourceCollectionProviderTokens.any(idTokens.contains)) {
      return true;
    }
    for (final rawName in <String>[line.providerName, line.sourceName]) {
      final normalized = rawName.replaceAll(_decorations, '').toLowerCase();
      if (normalized.isNotEmpty &&
          _resourceCollectionShortNames.contains(normalized)) {
        return true;
      }
    }
    final host = hostOf(line.url);
    if (host.isNotEmpty && _resourceCollectionHostHints.any(host.contains)) {
      return true;
    }
    return false;
  }

  static String hostOf(String? rawUrl) {
    final uri = Uri.tryParse((rawUrl ?? '').trim());
    return uri?.host.toLowerCase() ?? '';
  }

  void loadFromSettings(Box<dynamic> settings) {
    _settings = settings;
    _hostLatencyMs.clear();
    _adReportedKeys.clear();
    _captionedRequests.clear();
    _captionAddresses = null;
    _interrupted.clear();
    _animeRuns.clear();
    final saved = settings.get(_settingsKey);
    if (saved is! Map) return;
    if (saved['hostLatencyMs'] case final Map hosts) {
      for (final entry in hosts.entries) {
        final ms = entry.value;
        if (entry.key is String && ms is num && ms >= 10 && ms <= 30000) {
          _hostLatencyMs[entry.key as String] = ms.toDouble();
        }
      }
      _trimHosts();
    }
    if (saved['adExpiryMs'] case final Map reports) {
      final nowMs = _now().millisecondsSinceEpoch;
      for (final entry in reports.entries) {
        final expiry = entry.value;
        if (entry.key is String &&
            expiry is int &&
            expiry > nowMs &&
            expiry <= nowMs + adDemotionTtl.inMilliseconds) {
          _adReportedKeys[entry.key as String] =
              DateTime.fromMillisecondsSinceEpoch(expiry);
        }
      }
    }
  }

  void _persist() {
    final settings = _settings;
    if (settings == null || !settings.isOpen) return;
    final now = _now();
    _adReportedKeys.removeWhere((_, expiry) => !expiry.isAfter(now));
    // Store no full playback URL or request headers, and never block playback.
    unawaited(
      settings
          .put(_settingsKey, {
            'hostLatencyMs': Map<String, double>.of(_hostLatencyMs),
            'adExpiryMs': _adReportedKeys.map(
              (key, expiry) => MapEntry(key, expiry.millisecondsSinceEpoch),
            ),
          })
          .onError((_, _) {}),
    );
  }

  void recordHostLatency(String? rawUrl, Duration latency) {
    final host = hostOf(rawUrl);
    final ms = latency.inMilliseconds.toDouble();
    if (host.isEmpty || ms < 10 || ms > 30000) return;
    final previous = _hostLatencyMs.remove(host);
    _hostLatencyMs[host] = previous == null
        ? ms
        : previous * (1 - emaAlpha) + ms * emaAlpha;
    _trimHosts();
    _persist();
  }

  void _trimHosts() {
    while (_hostLatencyMs.length > maxHosts) {
      _hostLatencyMs.remove(_hostLatencyMs.keys.first);
    }
  }

  Duration? predictedLatency(String? rawUrl) {
    final host = hostOf(rawUrl);
    if (host.isEmpty) return null;
    final ms = _hostLatencyMs[host];
    return ms == null ? null : Duration(milliseconds: ms.round());
  }

  // Shared gateways carry unrelated sites. Keep the anonymous site identity,
  // never a signed playlist path, and don't penalize every line on the API.
  static bool _isAniCh(String id) =>
      id == 'anich' || id == 'crawler.anich' || id == 'zeluna:anich';

  static String? mirrorTag(PlaybackLine line) {
    if (!_isAniCh(line.providerId.trim().toLowerCase())) return null;
    final tag = line.sourceName.trim().toLowerCase();
    return tag.isEmpty || _isAniCh(tag) ? null : tag;
  }

  static bool _isAggregator(String id) =>
      _isAniCh(id) ||
      id == 'crawler.animeko' ||
      id == 'crawler.kazumi' ||
      id == 'managed.urls' ||
      id.startsWith('aggregate.') ||
      id.startsWith('managed:');

  Iterable<String> _routeKeys(
    PlaybackLine line, {
    bool interruption = false,
  }) sync* {
    final provider = line.providerId.trim().toLowerCase();
    // Multiple independent renditions share one delivery host. A report or
    // interruption follows the upstream tag across episodes, not the CDN.
    if (line.animeMirror && !_isAniCh(provider) && provider.isNotEmpty) {
      // Keep reports for the deployed, tag-based provider ID. A shared
      // bucket is not evidence that another rendition has the same ads.
      yield 'provider:$provider';
      return;
    }
    if (_isAniCh(provider)) {
      final key = mirrorTag(line) ?? line.id;
      yield 'site:${stableDigest('$provider|$key')}';
      return;
    }
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (line is! MediaLibraryPlaybackLine &&
        uri != null &&
        uri.host.isNotEmpty) {
      if (interruption) {
        // A failed object cannot disqualify an independent verified spare on
        // this host. Still demote the same request behind another label.
        if (line.clientResolver == null) {
          final url = _requestUrls[line] ??= stableDigest(uri.toString());
          yield 'request:${line.episodeId}:${line.publicHttpOnly}:$url:${_requestHeaders(line)}';
        }
      } else if (!uri.path.toLowerCase().contains('/api/v3/playlist/')) {
        yield 'host:${uri.host.toLowerCase()}';
      }
    }
    if (provider.isEmpty) return;
    if (_isAggregator(provider)) {
      final site =
          (line.sourceName.trim().isNotEmpty
                  ? line.sourceName
                  : line.providerName)
              .trim()
              .toLowerCase();
      final key = site.isEmpty || site == provider ? line.id : site;
      yield 'site:${stableDigest('$provider|$key')}';
    } else {
      yield 'provider:$provider';
    }
  }

  void markLineAsAd(PlaybackLine line) {
    final expiry = _now().add(adDemotionTtl);
    for (final key in _routeKeys(line)) {
      _adReportedKeys[key] = expiry;
    }
    _persist();
  }

  /// Reverses this user's demotion only. Independently observed risks (for
  /// example a recurring overlay) are still handled by selectionRisk.
  void undoAdReport(PlaybackLine line) {
    final keys = _routeKeys(line).toList();
    final expiry = keys.reversed
        .map((key) => _adReportedKeys[key])
        .nonNulls
        .firstOrNull;
    if (expiry == null) return;
    for (final key in keys) {
      if (_adReportedKeys[key] == expiry) _adReportedKeys.remove(key);
    }
    _persist();
  }

  bool _active(Map<String, DateTime> entries, String key) {
    final expiry = entries[key];
    if (expiry == null) return false;
    if (expiry.isAfter(_now())) return true;
    entries.remove(key);
    return false;
  }

  bool isAdDemoted(PlaybackLine line) =>
      _adReportedKeys.isNotEmpty &&
      _routeKeys(line).any((key) => _active(_adReportedKeys, key));

  _Interruption? _interruption(String key) {
    final hit = _interrupted[key];
    if (hit == null || hit.until.isAfter(_now())) return hit;
    _interrupted.remove(key);
    return null;
  }

  static _MirrorTarget? _mirrorTarget(PlaybackLine line, [Uri? uri]) {
    if (line.episodeId == 0 ||
        line.clientResolver != null ||
        line.providerId.trim().isEmpty ||
        !_domesticAnimation(line)) {
      return null;
    }
    uri ??= Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery && line.expiresAt == null ||
        !uri.isScheme('https') && !uri.isScheme('http')) {
      return null;
    }
    // A different signature alone cannot establish a different resource.
    return (
      episode: line.episodeId,
      resource: stableDigest(uri.origin + uri.path),
    );
  }

  // A previously decoded route can outlive an outage on another episode.
  // Keep the cooldown for discovery, mixed failures and matching media.
  bool canReplayDecodedMirror(PlaybackLine line) {
    if (!line.clientVerified || line.isLive || hasAdRisk(line)) return false;
    final old = _mirrorTarget(line);
    if (old == null) return false;
    final key = _routeKeys(line, interruption: true).first;
    final failed = _interruption(key)?.target;
    if (failed == null || failed.episode == old.episode) return false;
    final now = _now();
    return _interrupted.values.every(
      (hit) =>
          !hit.until.isAfter(now) ||
          hit.target != null && hit.target!.resource != old.resource,
    );
  }

  /// Drop both good and bad hints from the previous network. Reports,
  /// verified content risks and other media keep their own lifetimes.
  void invalidateAnimeNetwork() {
    _animeRuns.clear();
    _interrupted.removeWhere((_, hit) => hit.anime);
  }

  void recordInterruption(PlaybackLine line, {bool? anime}) {
    if (line is MediaLibraryPlaybackLine || line.isLive) return;
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null || !uri.isScheme('http') && !uri.isScheme('https')) return;
    final expiry = _now().add(const Duration(minutes: 5));
    if (_animeRuns.isNotEmpty && line.animeMirror) {
      _animeRuns.remove(_animeRunKey(line));
    }
    final target = _mirrorTarget(line, uri);
    final animation = anime ?? line.animePlaybackMirror;
    for (final key in _routeKeys(line, interruption: true)) {
      final previous = _interruption(key);
      // A custom rule can serve both kinds of content. A later anime
      // observation must not take ownership of an existing movie cooldown.
      if (animation && previous != null && !previous.anime) continue;
      _interrupted.remove(key);
      _interrupted[key] = (
        anime: animation,
        until: expiry,
        target: previous == null || previous.target == target ? target : null,
      );
    }
    while (_interrupted.length > 128) {
      _interrupted.remove(_interrupted.keys.first);
    }
  }

  String? _animeRunKey(PlaybackLine line) {
    if (!line.animeMirror ||
        !line.animePlaybackMirror ||
        line.isLive ||
        line.episodeId == 0 ||
        line is MediaLibraryPlaybackLine ||
        line.clientResolver != null) {
      return null;
    }
    final url = line.url?.trim() ?? '';
    if (url.isEmpty) return null;
    final digest = _requestUrls[line] ??= stableDigest(
      Uri.tryParse(url)?.toString() ?? url,
    );
    final kind = line.animeFeatureMirror ? 'movie' : 'episode';
    return '$kind:${line.episodeId}:${line.publicHttpOnly}:$digest:${_requestHeaders(line)}';
  }

  bool? _animeStalled(PlaybackLine line) {
    if (_animeRuns.isEmpty) return null;
    final key = _animeRunKey(line);
    final hit = _animeRuns[key];
    if (hit == null) return null;
    if (hit.until.isAfter(_now())) return hit.stalled;
    _animeRuns.remove(key);
    return null;
  }

  void recordAnimeRun(PlaybackLine line, {required bool stalled}) {
    final key = _animeRunKey(line);
    if (key == null || (!stalled && recentlyInterrupted(line))) return;
    _animeRuns.remove(key);
    _animeRuns[key] = (
      until: _now().add(const Duration(minutes: 5)),
      stalled: stalled,
    );
    while (_animeRuns.length > 128) {
      _animeRuns.remove(_animeRuns.keys.first);
    }
  }

  // Prefer a measured height to a catalogue hint. A larger 4K file does
  // not automatically displace a quicker 1080p version.
  static int _definitionOrder(PlaybackLine line) {
    final height = line.videoHeight;
    if (height != null && height > 0) return height >= 1080 ? -1 : 1;
    return switch (line.quality.trim().toLowerCase()) {
      '1080p' || '1440p' || '2160p' || '2k' || '4k' => -1,
      '360p' || '480p' || '540p' || '720p' => 1,
      _ => 0,
    };
  }

  /// Sort by observed stability, then definition, then station credit.
  /// The six possible tie-breaks cannot cross a stability boundary.
  int continuityOrder(PlaybackLine line) {
    if (!line.animeMirror || !line.animePlaybackMirror || line.isLive) return 0;
    final credit = line.animeStationPromotion ? 1 : 0;
    final continuity = switch (_animeStalled(line)) {
      false => -1,
      true => 1,
      null => 0,
    };
    return 6 * continuity + 2 * _definitionOrder(line) + credit;
  }

  bool recentlyInterrupted(PlaybackLine line) =>
      _animeStalled(line) == true ||
      _interrupted.isNotEmpty &&
          _routeKeys(
            line,
            interruption: true,
          ).any((key) => _interruption(key) != null);

  String? preferredProvider(String? providerId) {
    final id = providerId?.trim();
    if (id == null || id.isEmpty) return null;
    final lower = id.toLowerCase();
    if (!_isAggregator(lower) &&
        (_active(_adReportedKeys, 'provider:$lower') ||
            _interruption('provider:$lower') != null)) {
      return null;
    }
    return id;
  }

  // The sampled renditions carried burned-in promotions, sometimes several
  // minutes into the programme. Compare the actual delivery domain label:
  // the same video appears under different provider and subscription names.
  // Never blacklist an entire aggregator or a shared playlist endpoint.
  static const _burnedInAdHosts = {
    'bfvvs',
    'bfikuncdn',
    'ukubf3',
    'gsuus',
    'guoluche',
    'maowushi',
    'xluuss',
    'modujx11',
    'subokk',
    'hhuus',
    'play-cdn2',
    'play-cdn6',
    'play-cdn8',
    'yzzy5-play',
    'kuktxu',
    'jisuzyv',
    'lz-cdn5',
    'lzcdn2',
    'maoyanplay',
    'dzzybf2',
    'dzzybf4',
    'ffzy-plays',
    'hdzyk-cdn',
  };

  // A repeated site banner and a separately inserted spot were also observed.
  // Keep them below regular routes, even if the spot can often be removed.
  // Note: ffzy-* delivery hosts are classified under _burnedInAdHostPatterns.
  static const _promotionHosts = {'dbokutv', 'ryplay9'};

  static final _burnedInAdHostPatterns = <RegExp>[
    RegExp(r'^modujx\d+$'),
    RegExp(r'^ukubf\d+$'),
    RegExp(r'^(?:lz-?cdn\d*|cdnlz\d*)$'),
    RegExp(r'^ffzy-?(?:play|online)\w*$'),
    RegExp(r'^(?:dzzybf|bdzybf)\d+$'),
    RegExp(
      r'^(?:bfvvs|bfikuncdn|gsuus|guoluche|maowushi|xluuss|subokk|hhuus|kuktxu|jisuzyv|maoyanplay)$',
    ),
    RegExp(r'^yzzy\d*-play\d*$'),
    RegExp(r'^hdzyk-cdn$'),
    RegExp(r'^play-cdn\d+$'),
  ];

  static final _promotionHostPatterns = <RegExp>[
    RegExp(r'^ryplay\d+$'),
    RegExp(r'^dbokutv$'),
  ];

  // A server playlist can remove inserted segments, but it cannot remove
  // text already encoded into a picture. Match only observed provider IDs on
  // this path. The gateway hostname and display names are shared by peers.
  static const _burnedInPlaylistFeeds = {'hg资源', '魔都2'};

  static String? _deliveryLabel(Uri uri) {
    final labels = uri.host.toLowerCase().split('.');
    final index = labels.length - (labels.last.isEmpty ? 3 : 2);
    return index < 0 ? null : labels[index];
  }

  // Mirrors server/playlist_tokens.py. The limit includes the separator
  // and signature. Decoding here is only a ranking hint, never authorization.
  static const _maxPlaylistTokenLength = 4096;

  static String? _playlistToken(Uri uri) {
    final path = uri.path;
    const prefix = '/api/v3/playlist/';
    if (!path.toLowerCase().startsWith(prefix)) return null;
    var token = path.substring(prefix.length);
    final slash = token.indexOf('/');
    if (slash >= 0) token = token.substring(0, slash);
    // Some providers also use this path for opaque, unsigned aliases.
    if (!token.startsWith('eyJ') && !token.contains('.')) return null;
    return token;
  }

  static Uri? _playlistUpstreamUri(String token) {
    if (token.length > _maxPlaylistTokenLength) return null;
    final dot = token.indexOf('.');
    if (dot <= 0 || dot == token.length - 1 || dot != token.lastIndexOf('.')) {
      return null;
    }
    try {
      final normalized = base64Url.normalize(token.substring(0, dot));
      final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
      if (decoded is! Map) return null;
      final raw = (decoded['u'] ?? decoded['url'])?.toString().trim() ?? '';
      if (raw.isEmpty) return null;
      final upstream = Uri.tryParse(raw);
      if (upstream == null ||
          upstream.host.isEmpty ||
          (upstream.scheme != 'http' && upstream.scheme != 'https')) {
        return null;
      }
      return upstream;
    } catch (_) {
      return null;
    }
  }

  static RouteAdRisk captionRisk(Uri? uri, {num? seconds}) =>
      _captionRisk(uri, seconds) ?? RouteAdRisk.unknown;

  static RouteAdRisk? _captionRisk(Uri? uri, num? seconds) {
    if (uri == null || uri.host.isEmpty) return null;
    final host = uri.host.toLowerCase();
    final observed = RouteAdRisk.observedHost(
      stableDigest(
        host.endsWith('.') ? host.substring(0, host.length - 1) : host,
      ),
      seconds: seconds,
    );
    if (observed != null) return observed;
    final label = _deliveryLabel(uri);
    return label != null &&
            (_burnedInAdHosts.contains(label) ||
                _burnedInAdHostPatterns.any(
                  (pattern) => pattern.hasMatch(label),
                ))
        ? RouteAdRisk.burnedIn
        : null;
  }

  void recordCaptionProbe(Uri uri, {required bool captioned}) =>
      recordCaptionEvidence(
        uri,
        captioned ? RouteAdRisk.burnedIn : RouteAdRisk.unknown,
      );

  String _requestHeaders(PlaybackLine line) => line.headers.isEmpty
      ? _defaultHeaderDigest
      : line.hasFrozenHeaders
      ? (_headerDigests[line.headers] ??= _digestHeaders(line.headers))
      : _digestHeaders(line.headers);

  static String _digestHeaders(Map<String, String> headers) {
    final fields = effectiveMediaRequestHeaders(headers, catalogHls: true);
    final values = {
      for (final h in fields.entries) h.key.toLowerCase(): h.value,
    };
    // Duplicate spellings are order-sensitive. Otherwise aliases may differ
    // in header spelling or order, but never in values.
    return stableDigest(
      jsonEncode(
        fields.length != values.length
            ? fields
            : {
                for (final name in values.keys.toList()..sort())
                  name: values[name],
              },
      ),
    );
  }

  void recordCaptionEvidence(Uri uri, RouteAdRisk risk) =>
      captionObserver(uri)(risk);

  void Function(RouteAdRisk) captionObserver(
    Uri uri, {
    Map<String, String> headers = const {},
    bool publicHttpOnly = false,
  }) {
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return (_) {};
    final key = (
      stableDigest(uri.toString()),
      publicHttpOnly,
      _digestHeaders(headers),
    );
    final permanent = captionRisk(uri);
    return (risk) {
      if (risk == RouteAdRisk.unknown && _captionedRequests.isEmpty) return;
      _captionedRequests.remove(key);
      _captionAddresses = null;
      if (risk.index <= permanent.index) return;
      _captionedRequests[key] = (
        until: _now().add(const Duration(minutes: 2)),
        risk: risk,
      );
      while (_captionedRequests.length > 128) {
        _captionedRequests.remove(_captionedRequests.keys.first);
      }
    };
  }

  RouteAdRisk adRisk(PlaybackLine line) {
    if (isAdDemoted(line)) return RouteAdRisk.reported;
    if (line is MediaLibraryPlaybackLine) return RouteAdRisk.unknown;
    final base = _baseAdRisk[line] ??= _classifyAdRisk(line);
    final risk = base.merge(line.captionEvidence);
    if (_captionedRequests.isEmpty ||
        line.isLive ||
        risk == RouteAdRisk.recurringOverlay) {
      return risk;
    }
    final address = line.url?.trim() ?? '';
    if (address.isEmpty) return risk;
    final url = _requestUrls[line] ??= stableDigest(
      Uri.tryParse(address)?.toString() ?? address,
    );
    // A final line can still have a mutable header map. Only snapshot the
    // current values when the URL has a pending observation.
    final addresses = _captionAddresses ??= {
      for (final k in _captionedRequests.keys) k.$1,
    };
    if (!addresses.contains(url)) return risk;
    final key = (url, line.publicHttpOnly, _requestHeaders(line));
    final probe = _captionedRequests[key];
    if (probe == null) return risk;
    if (probe.until.isAfter(_now())) return risk.merge(probe.risk);
    _captionedRequests.remove(key);
    _captionAddresses = null;
    return risk;
  }

  static RouteAdRisk _classifyAdRisk(PlaybackLine line) {
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null || uri.host.isEmpty) {
      return line.adFallback ? RouteAdRisk.fallbackOnly : RouteAdRisk.unknown;
    }
    final token = _playlistToken(uri);
    final upstream = token == null ? null : _playlistUpstreamUri(token);
    final seconds = line.isLive ? null : line.vodSeconds;
    final hostRisk = captionRisk(
      uri,
      seconds: seconds,
    ).merge(captionRisk(upstream, seconds: seconds));
    if (hostRisk != RouteAdRisk.unknown) return hostRisk;
    if (uri.path.toLowerCase().startsWith('/api/v3/playlist/') &&
        _burnedInPlaylistFeeds.contains(line.providerId.trim().toLowerCase())) {
      return RouteAdRisk.burnedIn;
    }
    if (line.adFallback || (token != null && upstream == null)) {
      return RouteAdRisk.fallbackOnly;
    }
    for (final candidate in <Uri>[uri, ?upstream]) {
      final deliveryLabel = _deliveryLabel(candidate);
      if (deliveryLabel != null &&
          (_promotionHosts.contains(deliveryLabel) ||
              _promotionHostPatterns.any(
                (pattern) => pattern.hasMatch(deliveryLabel),
              ))) {
        return RouteAdRisk.promotion;
      }
    }
    return RouteAdRisk.unknown;
  }

  /// Keep observations for diagnostics and the explicit ad-report action.
  /// Managed live-action playback only acts on the viewer's own rejection.
  RouteAdRisk selectionRisk(PlaybackLine line) {
    if (!line.managedLiveAction || line.isLive || line.animeMirror) {
      return adRisk(line);
    }
    return isAdDemoted(line) ? RouteAdRisk.reported : RouteAdRisk.unknown;
  }

  bool hasAdRisk(PlaybackLine line) =>
      selectionRisk(line) != RouteAdRisk.unknown;

  bool needsAlternative(PlaybackLine line) =>
      hasAdRisk(line) || recentlyInterrupted(line);

  /// Keep looking for a regular sibling even when a film or series may
  /// eventually autoplay this mirror. The player decides final eligibility.
  bool isLastResort(PlaybackLine line) => manualOnly(line);

  /// Anime strictly keeps burned-in gambling/caption mirrors manual-only so
  /// clean anime playback is never polluted. Live-action TV series and movies
  /// depend heavily on MacCMS mirrors when clean CDNs are unavailable, so they
  /// allow burned-in mirrors as a last-resort automatic fallback (still ranked
  /// strictly behind clean and lower-risk routes).
  static bool allowsBurnedInFallbackFor(AnimeSubject subject) {
    return !usesAnimationSources(subject);
  }

  /// A reported line or confirmed recurring overlay remains available by hand.
  bool manualOnly(PlaybackLine line, {bool allowBurnedInFallback = false}) =>
      selectionRisk(
        line,
      ).requiresManualChoice(allowBurnedInFallback: allowBurnedInFallback);

  bool needsStartupReserve(PlaybackLine line) {
    if (line.isLive || line is MediaLibraryPlaybackLine) return false;
    if (recentlyInterrupted(line)) return true;
    if (!line.clientVerified) return false;
    if (line.startupProfile == PlaybackStartupProfile.hlsLargeOpening) {
      return true;
    }
    // A slow response even to the small file probe can mean a very long
    // wait for the first few seconds of a large progressive download. This
    // is a tie-break, not a bandwidth estimate. Use only known lengths and
    // the current device's observation. No extra transfer or host blacklist.
    return line.format.trim().toLowerCase() == 'mp4' &&
        !line.sizeEstimated &&
        (line.sizeBytes ?? 0) >= 192 * 1024 * 1024 &&
        (line.latency ?? Duration.zero) >= const Duration(milliseconds: 1500);
  }

  /// Prepare a reserve for expensive starts, but only a real interruption
  /// or an ad signal displaces an eligible domestic animation source.
  int autoplayPenalty(PlaybackLine line) {
    final risk = selectionRisk(line);
    if (risk != RouteAdRisk.unknown) return risk.index + 1;
    if (_domesticAnimation(line)) return recentlyInterrupted(line) ? 1 : 0;
    return needsStartupReserve(line) ? 1 : 0;
  }

  bool avoidForAutoplay(PlaybackLine line) => autoplayPenalty(line) != 0;

  /// Retain source order within each group so a slow or failed alternative
  /// never removes the only usable stream.
  List<PlaybackLine> fallbacksLast(Iterable<PlaybackLine> lines) {
    final groups = List.generate(
      RouteAdRisk.values.length + 1,
      (_) => <PlaybackLine>[],
    );
    for (final line in lines) {
      groups[autoplayPenalty(line)].add(line);
    }
    for (final group in groups.skip(1)) {
      groups.first.addAll(group);
    }
    return groups.first;
  }

  void clearAdReports() {
    _adReportedKeys.clear();
    _persist();
  }

  void resetForTesting() {
    _settings = null;
    _hostLatencyMs.clear();
    _adReportedKeys.clear();
    _captionedRequests.clear();
    _captionAddresses = null;
    _interrupted.clear();
    _animeRuns.clear();
  }

  RouteCleanlinessTier cleanlinessTierOf(PlaybackLine line) => hasAdRisk(line)
      ? RouteCleanlinessTier.adHeavy
      : _traitsOf(line).cleanliness;

  /// Compare time to first nonempty payload on already verified routes.
  /// The timing sample never changes a route's verification status.
  Future<PlaybackLine?> raceFastestPlayable(
    Iterable<PlaybackLine> lines, {
    required http.Client client,
    RulePlaybackCancellationToken? cancellationToken,
    int maxCandidates = 4,
    Duration timeout = const Duration(milliseconds: 2500),
  }) async {
    final candidates = lines
        .where(canRace)
        .take(maxCandidates)
        .toList(growable: false);
    if (candidates.length < 2 || cancellationToken?.isCancelled == true) {
      return null;
    }

    final winner = Completer<PlaybackLine?>();
    final budget = cancellationToken?.probeBudget;
    final epoch = budget?.generation;
    final race = cancellationToken?.fork();
    final unlink = cancellationToken?.register(() {
      race?.cancel();
      if (!winner.isCompleted) winner.complete(null);
    });
    var remaining = candidates.length;

    Future<void> readPayload(PlaybackLine candidate) async {
      if (winner.isCompleted || budget?.generation != epoch) return;
      final watch = Stopwatch()..start();
      try {
        final request = http.Request('GET', Uri.parse(candidate.url!.trim()))
          ..followRedirects = false
          ..headers.addAll(effectiveMediaRequestHeaders(candidate.headers))
          ..headers['Range'] = 'bytes=0-4095';
        final response = await client.send(request);
        final status = response.statusCode;
        final contentType = (response.headers['content-type'] ?? '')
            .toLowerCase();
        if (winner.isCompleted ||
            (status != 200 && status != 206) ||
            contentType.contains('html') ||
            contentType.contains('json')) {
          unawaited(response.stream.listen(null).cancel().onError((_, _) {}));
          return;
        }
        // Some CDNs return 200 immediately then withhold the body. Stop at the
        // first chunk even if Range was ignored. A winner or deadline must
        // also release peers still waiting for their first byte.
        final body = StreamIterator(
          response.stream.where((chunk) => chunk.isNotEmpty),
        );
        try {
          final hasData = await Future.any([
            body.moveNext(),
            winner.future.then((_) => false),
          ]);
          if (!hasData || winner.isCompleted || budget?.generation != epoch) {
            return;
          }
          watch.stop();
          recordHostLatency(candidate.url, watch.elapsed);
          winner.complete(candidate);
        } finally {
          unawaited(body.cancel().onError((_, _) {}));
        }
      } catch (_) {
        // Ignore individual probe failure; fastest valid peer wins.
      }
    }

    Future<void> probe(PlaybackLine candidate) async {
      try {
        if (budget == null || race == null) {
          await readPayload(candidate);
        } else {
          await budget.run(
            Uri.parse(candidate.url!.trim()).host,
            race,
            () async {
              await readPayload(candidate);
              return true;
            },
            foreground: true,
          );
        }
      } finally {
        remaining--;
        if (remaining == 0 && !winner.isCompleted) {
          winner.complete(null);
        }
      }
    }

    for (final candidate in candidates) {
      unawaited(probe(candidate));
    }
    try {
      return await winner.future.timeout(
        timeout,
        onTimeout: () {
          if (!winner.isCompleted) winner.complete(null);
          return null;
        },
      );
    } finally {
      unlink?.call();
      race?.cancel();
    }
  }

  static bool canRace(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine) return false;
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    return line.available &&
        (line.clientVerified || line.serverVerified) &&
        !line.requiresClientProbe &&
        !line.isLive &&
        uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !line.headers.keys.any(isSensitiveNetworkHeader);
  }
}

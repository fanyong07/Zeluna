import 'dart:async';
import 'dart:convert';

import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;

import '../core/identity/stable_identity.dart';
import '../core/network/media_request_headers.dart';
import '../core/network/network_security.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';
import '../sources/media_library_adapter.dart';

/// Cleanliness tier for automatic route selection.
///
/// - [clean] (Tier 0): local files, private media libraries and lower-risk
///   direct/community sources. This is a ranking hint, never an ad-free claim.
/// - [cleanable] (Tier 1): ordinary HLS/MP4 routes or unknown hosts.
/// - [adHeavy] (Tier 2): hosts/providers reported by the user as carrying ads
///   (7-day TTL) or known uncleaned burned-in ad collection sources.
enum RouteCleanlinessTier { clean, cleanable, adHeavy }

/// Lower risk first. A removable interstitial or site promotion should never
/// push a player onto a mirror carrying recurring gambling captions.
enum RouteAdRisk { unknown, promotion, fallbackOnly, burnedIn, reported }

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
  // Probe results may arrive after a different provider has already published
  // the same gateway URL. Remember only its digest for the probe lifetime.
  final Map<String, DateTime> _captionedRequests = <String, DateTime>{};
  // A failed transfer on the current network is a short-lived hint. Never
  // persist this as a user report or attach an ad badge to the route.
  final Map<String, DateTime> _interrupted = <String, DateTime>{};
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

  static bool isDomesticDirectCdnLine(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine) return false;
    final host = hostOf(line.url);
    if (host.isEmpty) return false;
    return _domesticDirectCdnHosts.any(
      (suffix) => host == suffix || host.endsWith('.$suffix'),
    );
  }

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
  int networkPriorityTierOf(PlaybackLine line) {
    if (hasAdRisk(line)) return 3;
    if (line is MediaLibraryPlaybackLine) return 0;
    final rawUrl = (line.url ?? '').trim().toLowerCase();
    if (rawUrl.startsWith('file://')) return 0;
    if (isResourceCollectionLine(line)) return 3;
    if (isDomesticDirectCdnLine(line)) return 1;
    if (isHighSpeedObjectStoreLine(line)) return 2;
    return 3;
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
    _interrupted.clear();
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

  static Iterable<String> _reportKeys(PlaybackLine line) sync* {
    final provider = line.providerId.trim().toLowerCase();
    // Multiple independent renditions share one delivery host. A report or
    // interruption follows the upstream tag across episodes, not the CDN.
    if (_isAniCh(provider)) {
      final key = mirrorTag(line) ?? line.id;
      yield 'site:${stableDigest('$provider|$key')}';
      return;
    }
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (line is! MediaLibraryPlaybackLine &&
        uri != null &&
        uri.host.isNotEmpty &&
        !uri.path.toLowerCase().contains('/api/v3/playlist/')) {
      yield 'host:${uri.host.toLowerCase()}';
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
    for (final key in _reportKeys(line)) {
      _adReportedKeys[key] = expiry;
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
      _reportKeys(line).any((key) => _active(_adReportedKeys, key));

  void recordInterruption(PlaybackLine line) {
    if (line is MediaLibraryPlaybackLine || line.isLive) return;
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null || !uri.isScheme('http') && !uri.isScheme('https')) return;
    final expiry = _now().add(const Duration(minutes: 5));
    for (final key in _reportKeys(line)) {
      _interrupted.remove(key);
      _interrupted[key] = expiry;
    }
    while (_interrupted.length > 128) {
      _interrupted.remove(_interrupted.keys.first);
    }
  }

  bool recentlyInterrupted(PlaybackLine line) =>
      _interrupted.isNotEmpty &&
      _reportKeys(line).any((key) => _active(_interrupted, key));

  String? preferredProvider(String? providerId) {
    final id = providerId?.trim();
    if (id == null || id.isEmpty) return null;
    final lower = id.toLowerCase();
    if (!_isAggregator(lower) &&
        (_active(_adReportedKeys, 'provider:$lower') ||
            _active(_interrupted, 'provider:$lower'))) {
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

  static bool knownCaptionHost(Uri? uri) {
    if (uri == null || uri.host.isEmpty) return false;
    final label = _deliveryLabel(uri);
    if (label != null &&
        (_burnedInAdHosts.contains(label) ||
            _burnedInAdHostPatterns.any(
              (pattern) => pattern.hasMatch(label),
            ))) {
      return true;
    }
    // Exact delivery host observed with repeated gambling overlays in the
    // Windows movie run. The QA log retains only a SHA-256 prefix.
    final host = uri.host.toLowerCase();
    return stableDigest(
      host.endsWith('.') ? host.substring(0, host.length - 1) : host,
    ).startsWith('838e324deea7');
  }

  void recordCaptionProbe(Uri uri, {required bool captioned}) {
    if (!captioned && _captionedRequests.isEmpty) return;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty || knownCaptionHost(uri)) {
      return;
    }
    final key = stableDigest(uri.toString());
    _captionedRequests.remove(key);
    // A gateway may serve a different rendition at the same address.
    // Only a new segment probe may clear this transient hint. Permanent
    // host rules and the viewer's own reports remain independent.
    if (!captioned) return;
    _captionedRequests[key] = _now().add(const Duration(minutes: 2));
    while (_captionedRequests.length > 128) {
      _captionedRequests.remove(_captionedRequests.keys.first);
    }
  }

  RouteAdRisk adRisk(PlaybackLine line) {
    if (isAdDemoted(line)) return RouteAdRisk.reported;
    if (line is MediaLibraryPlaybackLine) return RouteAdRisk.unknown;
    if (line.captionAdRisk) return RouteAdRisk.burnedIn;
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null || uri.host.isEmpty) {
      return line.adFallback ? RouteAdRisk.fallbackOnly : RouteAdRisk.unknown;
    }
    if (_captionedRequests.isNotEmpty &&
        _active(_captionedRequests, stableDigest(uri.toString()))) {
      return RouteAdRisk.burnedIn;
    }
    if (uri.path.toLowerCase().startsWith('/api/v3/playlist/') &&
        _burnedInPlaylistFeeds.contains(line.providerId.trim().toLowerCase())) {
      return RouteAdRisk.burnedIn;
    }
    final token = _playlistToken(uri);
    final upstream = token == null ? null : _playlistUpstreamUri(token);
    if (knownCaptionHost(uri) || knownCaptionHost(upstream)) {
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

  bool hasAdRisk(PlaybackLine line) => adRisk(line) != RouteAdRisk.unknown;

  /// Keep looking for a regular sibling even when a film or series may
  /// eventually autoplay this mirror. The player decides final eligibility.
  bool isLastResort(PlaybackLine line) => switch (adRisk(line)) {
    RouteAdRisk.fallbackOnly ||
    RouteAdRisk.burnedIn ||
    RouteAdRisk.reported => true,
    RouteAdRisk.unknown || RouteAdRisk.promotion => false,
  };

  /// Anime strictly keeps burned-in gambling/caption mirrors manual-only so
  /// clean anime playback is never polluted. Live-action TV series and movies
  /// depend heavily on MacCMS mirrors when clean CDNs are unavailable, so they
  /// allow burned-in mirrors as a last-resort automatic fallback (still ranked
  /// strictly behind clean and lower-risk routes).
  static bool allowsBurnedInFallbackFor(AnimeSubject subject) {
    return subjectContentTypeOf(subject) != SubjectContentType.anime;
  }

  /// Keep these rows visible for an explicit selection. User-reported lines
  /// always stay manual-only; known burned-in mirrors stay manual-only for
  /// anime and only open automatically as a fallback for TV series and movies
  /// when [allowBurnedInFallback] is true.
  bool manualOnly(PlaybackLine line, {bool allowBurnedInFallback = false}) =>
      switch (adRisk(line)) {
        RouteAdRisk.reported => true,
        RouteAdRisk.fallbackOnly ||
        RouteAdRisk.burnedIn => !allowBurnedInFallback,
        RouteAdRisk.unknown || RouteAdRisk.promotion => false,
      };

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

  /// A demanding start or recent interruption is a weaker reason to avoid a
  /// line than a known promotion. Keep recurring captions below both.
  int autoplayPenalty(PlaybackLine line) {
    final risk = adRisk(line);
    if (risk != RouteAdRisk.unknown) return risk.index + 1;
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
    _interrupted.clear();
  }

  RouteCleanlinessTier cleanlinessTierOf(PlaybackLine line) {
    if (hasAdRisk(line)) return RouteCleanlinessTier.adHeavy;
    if (line is MediaLibraryPlaybackLine) return RouteCleanlinessTier.clean;
    final rawUrl = (line.url ?? '').trim().toLowerCase();
    if (rawUrl.startsWith('file://')) return RouteCleanlinessTier.clean;
    if (isResourceCollectionLine(line)) return RouteCleanlinessTier.cleanable;
    final idTokens =
        '${line.providerId} ${line.providerName} ${line.sourceName} $rawUrl'
            .toLowerCase();
    if (_cleanProviderTokens.any(idTokens.contains)) {
      return RouteCleanlinessTier.clean;
    }
    if (line.providerId.trim().toLowerCase() == 'crawler.age') {
      return RouteCleanlinessTier.clean;
    }
    return RouteCleanlinessTier.cleanable;
  }

  /// Compare time to first nonempty payload on already verified routes.
  /// The timing sample never changes a route's verification status.
  Future<PlaybackLine?> raceFastestPlayable(
    Iterable<PlaybackLine> lines, {
    required http.Client client,
    int maxCandidates = 4,
    Duration timeout = const Duration(milliseconds: 2500),
  }) async {
    final candidates = lines
        .where(canRace)
        .take(maxCandidates)
        .toList(growable: false);
    if (candidates.length < 2) return null;

    final winner = Completer<PlaybackLine?>();
    var remaining = candidates.length;

    Future<void> probe(PlaybackLine candidate) async {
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
          if (!hasData || winner.isCompleted) return;
          watch.stop();
          recordHostLatency(candidate.url, watch.elapsed);
          winner.complete(candidate);
        } finally {
          unawaited(body.cancel().onError((_, _) {}));
        }
      } catch (_) {
        // Ignore individual probe failure; fastest valid peer wins.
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
    return winner.future.timeout(
      timeout,
      onTimeout: () {
        if (!winner.isCompleted) winner.complete(null);
        return null;
      },
    );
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

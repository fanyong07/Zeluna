import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';

import '../accounts/account_controller.dart';
import '../core/identity/stable_identity.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';
import '../domain/subject_content_type.dart';

const animeRoutePreferencesSettingsKey = 'animeRoutePreferences.v1';

enum AnimeRouteQuality { auto, p1080, p2160 }

enum AnimeRouteSubtitle { any, simplified, traditional }

const animeRouteSources = <String>[
  '源A',
  '源B',
  '源C',
  '源D',
  '源E',
  '源F',
  '源G',
  '源H',
  '源I',
  '源J',
  '源K',
  '源L',
  '源M',
  '源N',
  '源O',
  '源P',
  '源Q',
  '源R',
  '源S',
  '源T',
  '源U',
  '源V',
  '源W',
  '源X',
  '源Y',
  '源Z',
  '源AA',
  '源AB',
];

@immutable
final class AnimeRouteDefaults {
  const AnimeRouteDefaults({
    this.sourceOrder = const [],
    this.quality = AnimeRouteQuality.auto,
    this.subtitle = AnimeRouteSubtitle.any,
  });
  final List<String> sourceOrder;
  final AnimeRouteQuality quality;
  final AnimeRouteSubtitle subtitle;
  AnimeRouteDefaults copyWith({
    List<String>? sourceOrder,
    AnimeRouteQuality? quality,
    AnimeRouteSubtitle? subtitle,
  }) => AnimeRouteDefaults(
    sourceOrder: sourceOrder ?? this.sourceOrder,
    quality: quality ?? this.quality,
    subtitle: subtitle ?? this.subtitle,
  );

  bool get _active =>
      sourceOrder.isNotEmpty ||
      quality != AnimeRouteQuality.auto ||
      subtitle != AnimeRouteSubtitle.any;

  AnimeRouteDefaults get _normalized => copyWith(
    sourceOrder: List.unmodifiable(
      sourceOrder.where(animeRouteSources.contains).toSet(),
    ),
  );

  int get _targetHeight => switch (quality) {
    AnimeRouteQuality.auto => 0,
    AnimeRouteQuality.p1080 => 1080,
    AnimeRouteQuality.p2160 => 2160,
  };

  int get _targetSubtitles => switch (subtitle) {
    AnimeRouteSubtitle.any => 0,
    AnimeRouteSubtitle.simplified => 1,
    AnimeRouteSubtitle.traditional => 2,
  };

  int _sourceRank(String? family) {
    final index = family == null ? -1 : sourceOrder.indexOf(family);
    return index < 0 ? sourceOrder.length : index;
  }

  List<int> _rank(_RouteVersion candidate) => [
    if (sourceOrder.isNotEmpty) _sourceRank(candidate.family),
    if (_targetSubtitles != 0)
      candidate.subtitles & _targetSubtitles != 0 ? 0 : 1,
    if (_targetHeight != 0) candidate.height == _targetHeight ? 0 : 1,
  ];

  String get _label => [
    if (sourceOrder.isNotEmpty) sourceOrder.first,
    if (quality != AnimeRouteQuality.auto)
      quality == AnimeRouteQuality.p2160 ? '4K' : '1080P',
    if (subtitle != AnimeRouteSubtitle.any)
      subtitle == AnimeRouteSubtitle.simplified ? '简中' : '繁中',
  ].join(' · ');

  Map<String, Object> _write() => {
    'order': sourceOrder,
    'quality': quality.name,
    'subtitle': subtitle.name,
  };

  static AnimeRouteDefaults _read(Object? raw) {
    if (raw is! Map) return const AnimeRouteDefaults();
    final order = raw['order'];
    return AnimeRouteDefaults(
      sourceOrder: order is List
          ? order.whereType<String>().toList()
          : const [],
      quality:
          AnimeRouteQuality.values
              .where((v) => v.name == raw['quality'])
              .firstOrNull ??
          AnimeRouteQuality.auto,
      subtitle:
          AnimeRouteSubtitle.values
              .where((v) => v.name == raw['subtitle'])
              .firstOrNull ??
          AnimeRouteSubtitle.any,
    )._normalized;
  }
}

/// A preference is never authority to play a row. The caller owns membership,
/// episode/edition checks, safety and freshness. These keys only break ties.
final class AnimeRouteChoice {
  factory AnimeRouteChoice({
    AnimeRouteDefaults global = const AnimeRouteDefaults(),
    PlaybackLine? pinned,
    PlaybackLine? remembered,
  }) => AnimeRouteChoice._(
    global._normalized,
    pinned == null ? null : _versionOf(pinned),
    remembered == null ? null : _versionOf(remembered),
  );

  const AnimeRouteChoice._(this.global, this._pin, this._memory);
  final AnimeRouteDefaults global;
  final _RouteVersion? _pin;
  final _RouteVersion? _memory;
  bool get hasPin => _pin != null;
  bool get hasPreference => hasPin || global._active;
  bool get hasMemory => _memory != null;
  String? get pinLabel => _pin?.label;
  String? get preferredProviderId =>
      _pin?.provider ?? (hasPreference ? null : _memory?.provider);
  bool matchesPin(PlaybackLine line) =>
      _pin?.matches(_versionOf(line)) ?? false;

  /// A warmed route needs affirmative version evidence when a pin exists.
  bool matchesPreferred(PlaybackLine line) {
    if (hasPin) return matchesPin(line);
    if (global._active) {
      return global._rank(_versionOf(line)).every((value) => value == 0);
    }
    return _memory?.matches(_versionOf(line)) ?? true;
  }

  int compare(PlaybackLine a, PlaybackLine b) {
    final explicit = compareExplicit(a, b);
    return explicit == 0 ? compareMemory(a, b) : explicit;
  }

  int compareExplicit(PlaybackLine a, PlaybackLine b) =>
      _compare(explicitRank(a), explicitRank(b));
  int compareMemory(PlaybackLine a, PlaybackLine b) =>
      _compare(memoryRank(a), memoryRank(b));

  List<int> explicitRank(PlaybackLine line) {
    if (!hasPreference) return const [];
    final candidate = _versionOf(line);
    return [...?_pin?.rank(candidate), ...global._rank(candidate)];
  }

  List<int> memoryRank(PlaybackLine line) =>
      _memory?.rank(_versionOf(line)) ?? const [];

  static int _compare(List<int> left, List<int> right) {
    for (var i = 0; i < left.length; i++) {
      final result = left[i].compareTo(right[i]);
      if (result != 0) return result;
    }
    return 0;
  }

  String? fallbackReason(PlaybackLine line) {
    if (!hasPreference || matchesPreferred(line)) return null;
    return '未匹配到${pinLabel ?? global._label}，已临时使用其他版本。';
  }
}

// Retain only source fingerprints and coarse version facts. Episode titles,
// line ids, headers and addresses cannot be used as persistent preferences.
final _versions = Expando<_RouteVersion>();
_RouteVersion _versionOf(PlaybackLine line) =>
    _versions[line] ??= _RouteVersion.read(line);

final class _RouteVersion {
  const _RouteVersion(
    this.source,
    this.provider,
    this.displayTag,
    this.tag,
    this.height,
    this.subtitles,
    this.audio,
  );

  final String source;
  final String? provider;
  final String? displayTag;
  String? get family => displayTag?.split('-').first;
  final String tag;
  final int height;
  final int subtitles;
  final int audio;

  static final _label = RegExp(r'^(源(?:[A-Z]|AA|AB))(?:-[0-9]{1,6}){0,4}$');
  static final _quality = RegExp(
    r'(?:^|[^0-9])(2160|1440|1080|720|480|360)\s*p',
    caseSensitive: false,
  );
  static final _plainHeight = RegExp(
    r'(?:^|[^0-9])(2160|1440|1080|720|480|360)$',
  );
  static final _ultra = RegExp(r'(?:^|[^0-9])4[kK](?![a-zA-Z0-9])');
  static final _simplified = RegExp(
    r'简中|簡中|简体|簡體|简繁|簡繁|\b(?:CHS|zh[-_]?(?:hans|cn))\b',
    caseSensitive: false,
  );
  static final _traditional = RegExp(
    r'繁中|繁体|繁體|简繁|簡繁|\b(?:CHT|zh[-_]?(?:hant|tw))\b',
    caseSensitive: false,
  );
  static final _ja = RegExp('日语|日語|日配|日文配音');
  static final _zh = RegExp('国语|國語|国配|國配|普通话|普通話|中文配音');
  static final _yue = RegExp('粤语|粵語|粤配|粵配');
  static final _en = RegExp('英语|英語|英文配音');

  // Only a catalogue tag may be returned to the legacy provider lookup.
  // Custom provider IDs, titles, URLs and headers never leave the row.
  static String? _safeProvider(String? displayTag, Object? id) {
    if (displayTag == null || id is! String) return null;
    if (id == displayTag) return id;
    return PlaybackLine.expandedAnimeLabel(id) == displayTag ? id : null;
  }

  static int _height(PlaybackLine line) {
    final measured = line.videoHeight;
    if (measured != null && measured > 0 && measured <= 16384) return measured;
    final quality = line.quality.trim();
    if (_ultra.hasMatch(quality)) return 2160;
    final claimed =
        _quality.firstMatch(quality) ?? _plainHeight.firstMatch(quality);
    if (claimed != null) return int.parse(claimed[1]!);
    // A bare number in the release title can also be an episode number.
    if (_ultra.hasMatch(line.title)) return 2160;
    return int.tryParse(_quality.firstMatch(line.title)?[1] ?? '') ?? 0;
  }

  static _RouteVersion read(PlaybackLine line) {
    final id = line.providerId.trim();
    final tag = line.sourceName.trim();
    final mirror = line.animeEpisodeMirror || line.animeMirror;
    final displayTag = mirror
        ? _label.stringMatch(line.providerName.trim())
        : null;
    final provider = _safeProvider(displayTag, id);
    final raw = '${line.quality} ${line.title}';
    return _RouteVersion(
      stableDigest(
        jsonEncode([
          mirror,
          displayTag?.split('-').first,
          if (provider == null) id,
          line.sourceInventoryId,
        ]),
      ),
      provider,
      displayTag,
      stableDigest(jsonEncode([provider, displayTag, tag.isEmpty ? id : tag])),
      _height(line),
      (_simplified.hasMatch(raw) ? 1 : 0) |
          (_traditional.hasMatch(raw) ? 2 : 0),
      (_ja.hasMatch(raw) ? 1 : 0) |
          (_zh.hasMatch(raw) ? 2 : 0) |
          (_yue.hasMatch(raw) ? 4 : 0) |
          (_en.hasMatch(raw) ? 8 : 0),
    );
  }

  String get label => [
    displayTag ?? '本番优先线路',
    if (height > 0) height == 2160 ? '4K' : '${height}P',
    if (subtitles != 0) const ['', '简中', '繁中', '简繁'][subtitles],
    if (audio == 1) '日语',
    if (audio == 2) '国语',
    if (audio == 4) '粤语',
    if (audio == 8) '英语',
  ].join(' · ');

  bool matches(_RouteVersion other) =>
      source == other.source &&
      tag == other.tag &&
      (height > 0 || subtitles != 0 || audio != 0) &&
      (height == 0 || height == other.height) &&
      subtitles & other.subtitles == subtitles &&
      audio & other.audio == audio;

  List<int> rank(_RouteVersion other) => [
    if (source == other.source)
      0
    else if (family != null && family == other.family)
      1
    else
      2,
    if (subtitles != 0) subtitles & other.subtitles == subtitles ? 0 : 1,
    if (audio != 0) audio & other.audio == audio ? 0 : 1,
    if (height > 0) height == other.height ? 0 : 1,
    if (tag == other.tag) 0 else 1,
  ];

  Map<String, Object> write() => {
    'source': source,
    'tag': tag,
    'height': height,
    'subtitles': subtitles,
    'audio': audio,
    'displayTag': ?displayTag,
    'provider': ?provider,
  };

  static final digest = RegExp(r'^[0-9a-f]{64}$');

  static _RouteVersion? fromData(Object? raw) {
    if (raw is! Map) return null;
    final source = raw['source'],
        tag = raw['tag'],
        height = raw['height'],
        subtitles = raw['subtitles'],
        audio = raw['audio'];
    if (source is! String ||
        !digest.hasMatch(source) ||
        tag is! String ||
        !digest.hasMatch(tag) ||
        height is! int ||
        height < 0 ||
        height > 16384 ||
        subtitles is! int ||
        subtitles < 0 ||
        subtitles > 3 ||
        audio is! int ||
        audio < 0 ||
        audio > 15) {
      return null;
    }
    final label = raw['displayTag'];
    final displayTag = label is String ? _label.stringMatch(label) : null;
    return _RouteVersion(
      source,
      _safeProvider(displayTag, raw['provider']),
      displayTag,
      tag,
      height,
      subtitles,
      audio,
    );
  }
}

final class AnimeRoutePreferences extends ChangeNotifier {
  AnimeRoutePreferences(this._settings);

  static const maxEntries = 200;
  final Box<dynamic> _settings;
  final _writes = SerialQueue();
  final _pins = <String, _RouteVersion>{};
  final _memory = <String, _RouteVersion>{};
  var _global = const AnimeRouteDefaults();
  String? _key;
  int _contextVersion = 0;
  int _epoch = 0;
  int _revision = 0;
  bool _disposed = false;

  AnimeRouteDefaults get global => _global;
  int get contextVersion => _contextVersion;

  bool _current(int version) =>
      !_disposed && _key != null && version == _contextVersion;

  void loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) {
    if (_disposed) return;
    _epoch++;
    _contextVersion = contextVersion;
    _key = AccountController.settingsKeyFor(
      accountId,
      animeRoutePreferencesSettingsKey,
    );
    _read();
    notifyListeners();
  }

  void _read() {
    final raw = _settings.get(_key);
    final data = raw is Map && raw['version'] == 1 ? raw : const {};
    _global = AnimeRouteDefaults._read(data['global']);
    _restore(_pins, data['pins']);
    _restore(_memory, data['memory']);
  }

  static void _restore(Map<String, _RouteVersion> target, Object? raw) {
    target.clear();
    if (raw is! Map) return;
    for (final key in raw.keys) {
      if (key is! String || !_RouteVersion.digest.hasMatch(key)) continue;
      final version = _RouteVersion.fromData(raw[key]);
      if (version != null) _insert(target, key, version);
    }
  }

  static void _insert(
    Map<String, _RouteVersion> target,
    String key,
    _RouteVersion value,
  ) {
    target.remove(key);
    target[key] = value;
    if (target.length > maxEntries) target.remove(target.keys.first);
  }

  Future<void> settleWrites() => _writes.settled;

  Future<void> _save() {
    final key = _key!;
    final epoch = _epoch;
    final revision = ++_revision;
    final snapshot = <String, Object>{
      'version': 1,
      'global': _global._write(),
      'pins': _pins.map((k, v) => MapEntry(k, v.write())),
      'memory': _memory.map((k, v) => MapEntry(k, v.write())),
    };
    final pending = _writes.run(() async {
      if (epoch != _epoch) return;
      try {
        await _settings.put(key, snapshot);
      } catch (_) {
        if (!_disposed && epoch == _epoch && revision == _revision) {
          _read();
          notifyListeners();
        }
        rethrow;
      }
    });
    notifyListeners();
    return pending;
  }

  static bool _privateSource(String id) => const {
    'direct',
    'offline',
    'network',
    'local',
  }.contains(id.trim().toLowerCase().split(':').first);

  static String? _season(AnimeSubject subject, AnimeEpisode episode) {
    if (episode.subjectId != subject.id || !usesAnimePlaybackPolicy(subject)) {
      return null;
    }
    // A film can share a catalogue identifier with an older TV card. Do
    // not reuse its season's pin or key a feature by a synthetic season.
    if (subjectContentTypeOf(subject) == SubjectContentType.movie) {
      return stableDigest('anime-feature:1|${subject.identityKey}');
    }
    return stableDigest(
      'anime-version:1|${subject.identityKey}|${episode.seasonNumber}',
    );
  }

  /// A preference cannot restore an ineligible source or a missing episode,
  /// even if a stale URL is still present on the result.
  static bool sourceBlocked(PlaybackLine line) =>
      line.matched == false ||
      line.episodeFound == false ||
      const {
        PlaybackDiscoveryStatus.clientResolverRequired,
        PlaybackDiscoveryStatus.sourceDisabled,
        PlaybackDiscoveryStatus.retired,
        PlaybackDiscoveryStatus.quarantined,
        PlaybackDiscoveryStatus.candidateUnadmitted,
        PlaybackDiscoveryStatus.unsupportedContentType,
        PlaybackDiscoveryStatus.compatibilityInactive,
        PlaybackDiscoveryStatus.routeUnavailable,
        PlaybackDiscoveryStatus.matchedNoEpisode,
        PlaybackDiscoveryStatus.circuitSuppressed,
      }.contains(line.diagnosticStatus);

  static bool canPin(PlaybackLine line) {
    final uri = Uri.tryParse(line.url?.trim() ?? '');
    if (uri == null ||
        !(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return false;
    }
    final version = _versionOf(line);
    return version.matches(version) &&
        line.providerId.trim().isNotEmpty &&
        !_privateSource(line.providerId) &&
        line.acceptsPublicProbe &&
        !line.managedLiveAction &&
        !line.isLive &&
        line.clientResolver == null &&
        (!line.animeMirror || line.animePlaybackMirror) &&
        !line.captionEvidence.requiresManualChoice(
          allowBurnedInFallback: false,
        ) &&
        !sourceBlocked(line) &&
        (line.expiresAt?.isAfter(DateTime.now()) ?? true) &&
        (line.available || line.requiresClientProbe);
  }

  AnimeRouteChoice choiceFor(
    AnimeSubject subject,
    AnimeEpisode episode, {
    required bool rememberLine,
  }) {
    final key = _season(subject, episode);
    if (_disposed || _key == null || key == null) {
      return const AnimeRouteChoice._(AnimeRouteDefaults(), null, null);
    }
    return AnimeRouteChoice._(
      _global,
      _pins[key],
      rememberLine ? _memory[key] : null,
    );
  }

  Future<void> setGlobal(
    AnimeRouteDefaults value, {
    required int expectedContextVersion,
  }) {
    if (!_current(expectedContextVersion)) return Future.value();
    _global = value._normalized;
    return _save();
  }

  Future<void> pin({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required PlaybackLine line,
    required int expectedContextVersion,
  }) => _record(_pins, subject, episode, line, expectedContextVersion);

  /// Called by the player after continuous, stable playback. A temporary
  /// fallback never overwrites the viewer's explicit selection.
  Future<void> remember({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required PlaybackLine line,
    required int expectedContextVersion,
  }) {
    if (!line.available || line.requiresClientProbe) return Future.value();
    return _record(_memory, subject, episode, line, expectedContextVersion);
  }

  Future<void> _record(
    Map<String, _RouteVersion> target,
    AnimeSubject subject,
    AnimeEpisode episode,
    PlaybackLine line,
    int version,
  ) {
    if (!_current(version) ||
        line.episodeId != episode.id ||
        !canPin(line) ||
        (line.animeMirror &&
            line.animeFeatureMirror !=
                (subjectContentTypeOf(subject) == SubjectContentType.movie))) {
      return Future.value();
    }
    final key = _season(subject, episode);
    if (key == null) return Future.value();
    _insert(target, key, _versionOf(line));
    return _save();
  }

  Future<void> clearPin({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required int expectedContextVersion,
  }) {
    if (!_current(expectedContextVersion) ||
        _pins.remove(_season(subject, episode)) == null) {
      return Future.value();
    }
    return _save();
  }

  Future<void> resetForSubject({
    required AnimeSubject subject,
    required AnimeEpisode episode,
    required int expectedContextVersion,
  }) {
    if (!_current(expectedContextVersion)) return Future.value();
    final key = _season(subject, episode);
    if (key == null) return Future.value();
    _pins.remove(key);
    _memory.remove(key);
    return _save();
  }

  Future<void> clearForCurrentAccount({required int expectedContextVersion}) {
    if (!_current(expectedContextVersion)) return Future.value();
    _memory.clear();
    return _save();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

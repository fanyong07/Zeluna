import 'dart:async';

import '../accounts/account_controller.dart';
import '../core/local_store.dart';
import '../core/serial_queue.dart';
import '../data/playback_backend_endpoint.dart';
import '../domain/anime_models.dart';

typedef SettingsSnapshotPublisher = void Function(SettingsSnapshot snapshot);
typedef KeepScreenOnApplier = Future<void> Function(bool enabled);
typedef ExternalServicesChangeHandler =
    Future<void> Function(ExternalServicesChange change);
typedef PlaybackSettingsSynchronizer =
    Future<bool> Function(
      String? accountId,
      int contextVersion,
      PlaybackSettings settings,
    );
typedef AppearanceSettingsSynchronizer =
    Future<bool> Function(
      String? accountId,
      int contextVersion,
      AppearanceSettings settings,
    );

final class SettingsSnapshot {
  const SettingsSnapshot({
    this.playback = const PlaybackSettings(),
    this.homePreferences = const HomePreferences(),
    this.appearance = const AppearanceSettings(),
    this.danmaku = const DanmakuSettings(),
    this.misc = const MiscSettings(),
    this.showRestrictedContent = false,
    this.services = const ExternalServiceSettings(),
  });

  final PlaybackSettings playback;
  final HomePreferences homePreferences;
  final AppearanceSettings appearance;
  final DanmakuSettings danmaku;
  final MiscSettings misc;
  final bool showRestrictedContent;
  final ExternalServiceSettings services;

  SettingsSnapshot copyWith({
    PlaybackSettings? playback,
    HomePreferences? homePreferences,
    AppearanceSettings? appearance,
    DanmakuSettings? danmaku,
    MiscSettings? misc,
    bool? showRestrictedContent,
    ExternalServiceSettings? services,
  }) => SettingsSnapshot(
    playback: playback ?? this.playback,
    homePreferences: homePreferences ?? this.homePreferences,
    appearance: appearance ?? this.appearance,
    danmaku: danmaku ?? this.danmaku,
    misc: misc ?? this.misc,
    showRestrictedContent: showRestrictedContent ?? this.showRestrictedContent,
    services: services ?? this.services,
  );
}

final class ExternalServicesChange {
  const ExternalServicesChange({
    required this.previous,
    required this.current,
    required this.accountId,
    required this.contextVersion,
  });

  final ExternalServiceSettings previous;
  final ExternalServiceSettings current;
  final String? accountId;
  final int contextVersion;

  bool get metadataChanged =>
      SettingsController.servicesSignature(previous) !=
      SettingsController.servicesSignature(current);

  bool get playbackBackendChanged =>
      SettingsController.playbackBackendSignature(previous) !=
      SettingsController.playbackBackendSignature(current);
}

/// Owns account-scoped user settings and their ordered persistence.
///
/// Platform effects and cache invalidation remain explicit callbacks so this
/// domain does not reach into playback, catalog, or UI state directly.
final class SettingsController {
  SettingsController({
    required ValueStore storage,
    required SettingsSnapshotPublisher publishSnapshot,
    required KeepScreenOnApplier applyKeepScreenOn,
    required ExternalServicesChangeHandler onExternalServicesChanged,
    PlaybackSettingsSynchronizer? syncPlayback,
    AppearanceSettingsSynchronizer? syncAppearance,
  }) : _storage = storage,
       _publishSnapshot = publishSnapshot,
       _applyKeepScreenOn = applyKeepScreenOn,
       _onExternalServicesChanged = onExternalServicesChanged,
       _syncPlayback = syncPlayback,
       _syncAppearance = syncAppearance;

  final ValueStore _storage;
  final SettingsSnapshotPublisher _publishSnapshot;
  final KeepScreenOnApplier _applyKeepScreenOn;
  final ExternalServicesChangeHandler _onExternalServicesChanged;
  final PlaybackSettingsSynchronizer? _syncPlayback;
  final AppearanceSettingsSynchronizer? _syncAppearance;

  SettingsSnapshot _snapshot = const SettingsSnapshot();
  String? _accountId;
  var _contextVersion = 0;
  var _loaded = false;
  var _miscMutation = 0;
  var _visibilityMutation = 0;
  late ExternalServiceSettings _appliedServices;
  final _writeQueue = SerialQueue();

  SettingsSnapshot get snapshot => _snapshot;
  String? get accountId => _accountId;
  int get contextVersion => _contextVersion;
  bool get isLoaded => _loaded;

  Future<void> settleWrites() => _writeQueue.settled;

  SettingsSnapshot loadForAccount({
    required String? accountId,
    required int contextVersion,
  }) {
    _accountId = accountId;
    _contextVersion = contextVersion;
    _miscMutation++;
    _visibilityMutation++;
    Object? raw(String key) =>
        _storage.get(AccountController.settingsKeyFor(accountId, key));
    final rawServices = raw('services');
    final hasLegacyDandanplayCredentials =
        rawServices is Map &&
        (rawServices.containsKey('dandanplayAppId') ||
            rawServices.containsKey('dandanplayAppSecret'));
    _snapshot = SettingsSnapshot(
      playback: _read(raw('playback'), PlaybackSettings.fromJson),
      homePreferences: _read(raw('homePreferences'), HomePreferences.fromJson),
      appearance: _read(raw('appearance'), AppearanceSettings.fromJson),
      danmaku: _read(raw('danmaku'), DanmakuSettings.fromJson),
      misc: _read(raw('misc'), MiscSettings.fromJson),
      showRestrictedContent: raw('showRestrictedContent') == true,
      services: normalizeServices(
        _read(rawServices, ExternalServiceSettings.fromJson),
      ),
    );
    _appliedServices = _snapshot.services;
    _loaded = true;
    if (hasLegacyDandanplayCredentials) {
      unawaited(
        _write('services', _snapshot.services.toJson()).catchError((_) {}),
      );
    }
    return _snapshot;
  }

  Future<void> applyRuntimeEffects() async {
    _requireLoaded();
    await _applyKeepScreenOn(_snapshot.misc.keepScreenOn);
  }

  Future<void> updatePlayback(PlaybackSettings value) =>
      _playback(value, _syncPlayback);

  Future<void> applyRemotePlayback(PlaybackSettings value) =>
      _playback(value, null);

  Future<void> _playback(
    PlaybackSettings value,
    PlaybackSettingsSynchronizer? record,
  ) => _write(
    'playback',
    value.toJson(),
    next: _snapshot.copyWith(playback: value),
    journal: (id, version) => record?.call(id, version, value),
  );

  Future<void> updateAppearance(AppearanceSettings value) =>
      _appearance(value, _syncAppearance);

  Future<void> applyRemoteAppearance(AppearanceSettings value) =>
      _appearance(value, null);

  Future<void> _appearance(
    AppearanceSettings value,
    AppearanceSettingsSynchronizer? record,
  ) => _write(
    'appearance',
    value.toJson(),
    next: _snapshot.copyWith(appearance: value),
    journal: (id, version) => record?.call(id, version, value),
  );

  Future<void> updateHomePreferences(HomePreferences value) => _write(
    'homePreferences',
    value.toJson(),
    next: _snapshot.copyWith(homePreferences: value),
  );

  Future<void> updateDanmaku(DanmakuSettings value) => _write(
    'danmaku',
    value.toJson(),
    next: _snapshot.copyWith(danmaku: value),
  );

  Future<void> updateMisc(MiscSettings value) async {
    final mutation = ++_miscMutation;
    await _write('misc', value.toJson(), next: _snapshot.copyWith(misc: value));
    if (mutation == _miscMutation) {
      await _applyKeepScreenOn(value.keepScreenOn);
    }
  }

  /// A local preference, separate from synced playback and appearance.
  /// Revocation is synchronous. Only a successful, still-current local write
  /// can opt the current account in, including during rapid switches.
  Future<void> setShowRestrictedContent(bool value) async {
    final mutation = ++_visibilityMutation;
    await _write(
      'showRestrictedContent',
      value,
      next: value ? null : _snapshot.copyWith(showRestrictedContent: false),
    );
    if (!value || mutation != _visibilityMutation) return;
    _snapshot = _snapshot.copyWith(showRestrictedContent: true);
    _publishSnapshot(_snapshot);
  }

  Future<void> updateServices(ExternalServiceSettings value) async {
    final normalized = normalizeServices(value);
    await _write(
      'services',
      normalized.toJson(),
      next: _snapshot.copyWith(services: normalized),
    );
    if (!identical(_snapshot.services, normalized)) return;

    // Intervening edits may have been superseded before they ran any effects.
    final change = ExternalServicesChange(
      previous: _appliedServices,
      current: normalized,
      accountId: _accountId,
      contextVersion: _contextVersion,
    );
    _appliedServices = normalized;
    if (change.metadataChanged || change.playbackBackendChanged) {
      await _onExternalServicesChanged(change);
    }
  }

  static ExternalServiceSettings normalizeServices(
    ExternalServiceSettings settings,
  ) {
    return settings.copyWith(
      watchHubEnabled: false,
      mediaMetadataEnabled: true,
      tmdbEnabled: false,
      cinemetaEnabled: false,
      peerTubeEnabled: false,
      wikimediaCommonsEnabled: false,
      anilistEnabled: false,
      jikanEnabled: false,
      kitsuEnabled: false,
      bangumiEnabled: false,
      publicCollectionSyncEnabled: false,
      preferBangumiChinese: true,
      playbackBackendEnabled: settings.configuredBackendUri != null,
      allowInsecurePlaybackBackend: settings.insecureBackendAllowed,
    );
  }

  static String servicesSignature(ExternalServiceSettings services) => [
    services.mediaMetadataEnabled,
    services.tmdbEnabled,
    services.cinemetaEnabled,
    services.anilistEnabled,
    services.jikanEnabled,
    services.kitsuEnabled,
    services.bangumiEnabled,
    services.publicCollectionSyncEnabled,
    services.peerTubeEnabled,
    services.wikimediaCommonsEnabled,
    services.preferBangumiChinese,
  ].join(':');

  static String playbackBackendSignature(ExternalServiceSettings services) => [
    services.playbackBackendEnabled,
    services.playbackBackendEndpoint.trim(),
    services.playbackBackendSelfHosted,
    services.allowInsecurePlaybackBackend,
  ].join(':');

  T _read<T>(Object? value, T Function(Map<String, dynamic>) decode) {
    if (value is Map) {
      try {
        return decode(value.cast<String, dynamic>());
      } catch (_) {
        // Use this section's defaults without affecting other settings.
      }
    }
    return decode(const {});
  }

  Future<void> _write(
    String key,
    Object? value, {
    SettingsSnapshot? next,
    Future<bool>? Function(String, int)? journal,
  }) {
    _requireLoaded();
    final id = _accountId;
    final version = _contextVersion;
    // Both callbacks may reenter. Reserve storage order before either callback,
    // and journal now even if an earlier local write is blocked.
    late final Future<bool?>? receipt;
    final write = _writeQueue.run(() async {
      if (receipt != null) await receipt;
      await _storage.put(AccountController.settingsKeyFor(id, key), value);
    });
    if (next != null) _snapshot = next;
    receipt = id == null || journal == null
        ? null
        : Future<bool?>.sync(
            () => journal(id, version),
          ).onError((_, _) => false);
    if (next != null && identical(next, _snapshot)) _publishSnapshot(next);
    return write;
  }

  void _requireLoaded() {
    if (!_loaded) throw StateError('SettingsController has not been loaded');
  }
}

import 'dart:async';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/settings/settings_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'restricted visibility is local, opt-in, and immediately revoked',
    () async {
      final storage = _MemorySettingsStorage({'showRestrictedContent': 'true'});
      final published = <bool>[];
      final controller = SettingsController(
        storage: storage,
        publishSnapshot: (state) => published.add(state.showRestrictedContent),
        applyKeepScreenOn: (_) async {},
        onExternalServicesChanged: (_) async {},
        syncPlayback: (_, _, _) => fail('must not sync'),
        syncAppearance: (_, _, _) => fail('must not sync'),
      );
      int version = 0;
      bool open(String? id) => controller
          .loadForAccount(accountId: id, contextVersion: ++version)
          .showRestrictedContent;
      expect(open(null), isFalse);
      expect(open('one'), isFalse);
      final gate = storage.blockNextWrite();
      final enabling = controller.setShowRestrictedContent(true);
      await gate.started.future;
      expect(controller.snapshot.showRestrictedContent, isFalse);
      gate.release.complete();
      await enabling;
      expect(published, [true]);
      expect(open('two'), isFalse);
      expect(open('one'), isTrue);
      final closing = controller.setShowRestrictedContent(false);
      expect(controller.snapshot.showRestrictedContent, isFalse);
      await closing;
      expect(open('one'), isFalse);
      final pending = storage.blockNextWrite();
      final stale = controller.setShowRestrictedContent(true);
      await pending.started.future;
      expect(open('two'), isFalse);
      pending.release.complete();
      await stale;
      expect(controller.snapshot.showRestrictedContent, isFalse);
      expect(published, [true, false]);

      final failed = storage.blockNextWrite();
      final opening = controller.setShowRestrictedContent(true);
      await failed.started.future;
      failed.release.completeError(StateError('test write failed'));
      await expectLater(opening, throwsStateError);
      expect(controller.snapshot.showRestrictedContent, isFalse);
      expect(published, [true, false]);

      final blocked = storage.blockNextWrite();
      final first = controller.setShowRestrictedContent(true);
      await blocked.started.future;
      final last = controller.setShowRestrictedContent(false);
      blocked.release.complete();
      await Future.wait([first, last]);
      expect(controller.snapshot.showRestrictedContent, isFalse);
      expect(open('two'), isFalse);
      expect(published, [true, false, false]);
    },
  );

  for (final revert in [false, true]) {
    test(
      'service effects follow the last visible endpoint (revert=$revert)',
      () async {
        final storage = _MemorySettingsStorage();
        final changes = <ExternalServicesChange>[];
        final controller = SettingsController(
          storage: storage,
          publishSnapshot: (_) {},
          applyKeepScreenOn: (_) async {},
          onExternalServicesChanged: (change) async => changes.add(change),
        );
        final initial = controller
            .loadForAccount(accountId: 'a', contextVersion: 3)
            .services;
        final gate = storage.blockNextWrite();
        final next = initial.copyWith(
          playbackBackendEndpoint: 'https://next.example',
        );
        final first = controller.updateServices(next);
        await gate.started.future;
        final second = controller.updateServices(
          (revert ? initial : next).copyWith(danmakuTimelineSync: false),
        );
        gate.release.complete();
        await Future.wait([first, second]);
        if (revert) {
          expect(changes, isEmpty);
        } else {
          expect(
            changes.single.previous.playbackBackendEndpoint,
            initial.playbackBackendEndpoint,
          );
          expect(
            changes.single.current.playbackBackendEndpoint,
            next.playbackBackendEndpoint,
          );
          expect(changes.single.current.danmakuTimelineSync, isFalse);
        }
      },
    );
  }

  test(
    'a reentrant edit from the journal cannot reverse a later setting',
    () async {
      final storage = _MemorySettingsStorage();
      late final SettingsController controller;
      late Future<void> nested;
      final observed = <double>[];
      controller = SettingsController(
        storage: storage,
        publishSnapshot: (value) => observed.add(value.playback.speed),
        applyKeepScreenOn: (_) async {},
        onExternalServicesChanged: (_) async {},
        syncPlayback: (_, _, value) async {
          if (value.speed == 1.25) {
            nested = controller.updatePlayback(
              const PlaybackSettings(speed: 2),
            );
          }
          return true;
        },
      );
      controller.loadForAccount(accountId: 'a', contextVersion: 3);
      await controller.updatePlayback(const PlaybackSettings(speed: 1.25));
      await nested;
      await controller.settleWrites();
      expect(observed.last, 2);
      expect(controller.snapshot.playback.speed, 2);
      final saved = controller.loadForAccount(
        accountId: 'a',
        contextVersion: 4,
      );
      expect(saved.playback.speed, 2);
    },
  );

  test(
    'a blocked local setting does not delay journaling another change',
    () async {
      final storage = _MemorySettingsStorage();
      final logged = <bool>[];
      final controller = SettingsController(
        storage: storage,
        publishSnapshot: (_) {},
        applyKeepScreenOn: (_) async {},
        onExternalServicesChanged: (_) async {},
        syncAppearance: (_, _, next) async {
          logged.add(next.compactMode);
          throw StateError('offline');
        },
      );
      controller.loadForAccount(accountId: 'a', contextVersion: 1);
      final gate = storage.blockNextWrite();
      final first = controller.updateMisc(
        const MiscSettings(keepScreenOn: false),
      );
      await gate.started.future;
      final second = controller.updateAppearance(
        const AppearanceSettings(compactMode: true),
      );
      await Future<void>.delayed(Duration.zero);
      final beforeRelease = logged.length;
      gate.release.complete();
      await Future.wait([first, second]);
      expect(beforeRelease, 1);
      expect(logged, [true]);
      expect(
        controller
            .loadForAccount(accountId: 'a', contextVersion: 2)
            .appearance
            .compactMode,
        isTrue,
      );
    },
  );

  test(
    'empty local settings rows decode to the same defaults as new installs',
    () {
      expect(
        PlaybackSettings.fromJson({}).toJson(),
        const PlaybackSettings().toJson(),
      );
      expect(
        HomePreferences.fromJson({}).toJson(),
        const HomePreferences().toJson(),
      );
      expect(
        AppearanceSettings.fromJson({}).toJson(),
        const AppearanceSettings().toJson(),
      );
      expect(
        DanmakuSettings.fromJson({}).toJson(),
        const DanmakuSettings().toJson(),
      );
      expect(MiscSettings.fromJson({}).toJson(), const MiscSettings().toJson());
      expect(
        ExternalServiceSettings.fromJson({}).toJson(),
        const ExternalServiceSettings().toJson(),
      );
    },
  );

  test(
    'journal latency cannot reverse settings or let settle return early',
    () async {
      final storage = _MemorySettingsStorage();
      final gate = _WriteGate();
      final controller = SettingsController(
        storage: storage,
        publishSnapshot: (_) {},
        applyKeepScreenOn: (_) async {},
        onExternalServicesChanged: (_) async {},
        syncPlayback: (account, version, settings) async {
          if (settings.speed == 1.25) {
            gate.started.complete();
            await gate.release.future;
          }
          return true;
        },
      );
      controller.loadForAccount(accountId: 'a', contextVersion: 3);
      final first = controller.updatePlayback(
        const PlaybackSettings(speed: 1.25),
      );
      await gate.started.future;
      final second = controller.updatePlayback(
        const PlaybackSettings(speed: 2),
      );
      var settled = false;
      final barrier = controller.settleWrites().then((_) => settled = true);
      await Future<void>.delayed(Duration.zero);
      final returnedEarly = settled;
      expect(controller.snapshot.playback.speed, 2);
      gate.release.complete();
      await Future.wait([first, second]);
      await barrier;
      expect(
        controller
            .loadForAccount(accountId: 'a', contextVersion: 4)
            .playback
            .speed,
        2,
      );
      expect(returnedEarly, isFalse);
    },
  );

  test(
    'home preferences keep personalized recommendations on for old JSON',
    () {
      final legacy = HomePreferences.fromJson({
        'defaultTab': AnimeHomeTab.browse.name,
      });
      expect(legacy.defaultTab, AnimeHomeTab.browse);
      expect(legacy.personalizedRecommendations, isTrue);

      final disabled = legacy.copyWith(personalizedRecommendations: false);
      expect(disabled.personalizedRecommendations, isFalse);
      expect(
        HomePreferences.fromJson(disabled.toJson()).personalizedRecommendations,
        isFalse,
      );
    },
  );

  test('loads and persists independent account settings scopes', () async {
    final storage = _MemorySettingsStorage({
      AccountController.settingsKeyFor('account-a', 'playback'):
          const PlaybackSettings(speed: 1.5).toJson(),
      AccountController.settingsKeyFor('account-a', 'appearance'):
          const AppearanceSettings(compactMode: true).toJson(),
      AccountController.settingsKeyFor('account-a', 'misc'): const MiscSettings(
        keepScreenOn: false,
      ).toJson(),
      AccountController.settingsKeyFor(
        'account-a',
        'services',
      ): const ExternalServiceSettings(
        playbackBackendEndpoint: 'https://settings-a.example',
      ).toJson(),
    });
    final published = <SettingsSnapshot>[];
    final keepScreenOn = <bool>[];
    final serviceChanges = <ExternalServicesChange>[];
    final controller = SettingsController(
      storage: storage,
      publishSnapshot: published.add,
      applyKeepScreenOn: (enabled) async => keepScreenOn.add(enabled),
      onExternalServicesChanged: (change) async {
        serviceChanges.add(change);
      },
    );

    var snapshot = controller.loadForAccount(
      accountId: 'account-a',
      contextVersion: 1,
    );
    expect(snapshot.playback.speed, 1.5);
    expect(snapshot.appearance.compactMode, isTrue);
    expect(snapshot.misc.keepScreenOn, isFalse);
    expect(snapshot.services.playbackBackendEnabled, isTrue);
    expect(snapshot.services.tmdbEnabled, isFalse);
    await controller.applyRuntimeEffects();
    expect(keepScreenOn, [false]);

    await controller.updatePlayback(snapshot.playback.copyWith(speed: 1.75));
    await controller.updateAppearance(
      snapshot.appearance.copyWith(darkMode: false),
    );
    expect(published.last.playback.speed, 1.75);
    expect(published.last.appearance.darkMode, isFalse);
    expect(
      (storage.values[AccountController.settingsKeyFor('account-a', 'playback')]
          as Map)['speed'],
      1.75,
    );

    snapshot = controller.loadForAccount(
      accountId: 'account-b',
      contextVersion: 2,
    );
    expect(snapshot.playback.speed, const PlaybackSettings().speed);
    expect(snapshot.appearance.compactMode, isFalse);
    await controller.updateHomePreferences(
      const HomePreferences(defaultTab: AnimeHomeTab.browse),
    );
    expect(
      storage.values[AccountController.settingsKeyFor(
        'account-b',
        'homePreferences',
      )],
      isNotNull,
    );

    snapshot = controller.loadForAccount(
      accountId: 'account-a',
      contextVersion: 3,
    );
    expect(snapshot.playback.speed, 1.75);
    expect(snapshot.appearance.darkMode, isFalse);
    expect(serviceChanges, isEmpty);
  });

  test('legacy dandanplay credentials are scrubbed per account', () async {
    final accountAKey = AccountController.settingsKeyFor(
      'account-a',
      'services',
    );
    final accountBKey = AccountController.settingsKeyFor(
      'account-b',
      'services',
    );
    final storage = _MemorySettingsStorage({
      accountAKey: {
        ...const ExternalServiceSettings().toJson(),
        'dandanplayAppId': 'legacy-app-a',
        'dandanplayAppSecret': 'legacy-secret-a',
      },
      accountBKey: {
        ...const ExternalServiceSettings().toJson(),
        'dandanplayAppId': 'legacy-app-b',
        'dandanplayAppSecret': 'legacy-secret-b',
      },
    });
    final controller = SettingsController(
      storage: storage,
      publishSnapshot: (_) {},
      applyKeepScreenOn: (_) async {},
      onExternalServicesChanged: (_) async {},
    );

    controller.loadForAccount(accountId: 'account-a', contextVersion: 1);
    await controller.settleWrites();

    final persistedA = storage.values[accountAKey] as Map;
    final untouchedB = storage.values[accountBKey] as Map;
    expect(persistedA, isNot(contains('dandanplayAppId')));
    expect(persistedA, isNot(contains('dandanplayAppSecret')));
    expect(untouchedB, contains('dandanplayAppId'));
    expect(untouchedB, contains('dandanplayAppSecret'));

    controller.loadForAccount(accountId: 'account-b', contextVersion: 2);
    await controller.settleWrites();
    final persistedB = storage.values[accountBKey] as Map;
    expect(persistedB, isNot(contains('dandanplayAppId')));
    expect(persistedB, isNot(contains('dandanplayAppSecret')));
  });

  test(
    'stale settings writes cannot apply cross-account side effects',
    () async {
      final storage = _MemorySettingsStorage();
      final keepScreenOn = <bool>[];
      final serviceChanges = <ExternalServicesChange>[];
      final controller = SettingsController(
        storage: storage,
        publishSnapshot: (_) {},
        applyKeepScreenOn: (enabled) async => keepScreenOn.add(enabled),
        onExternalServicesChanged: (change) async {
          serviceChanges.add(change);
        },
      );
      controller.loadForAccount(accountId: 'account-a', contextVersion: 1);

      final miscGate = storage.blockNextWrite();
      final staleMisc = controller.updateMisc(
        const MiscSettings(keepScreenOn: false),
      );
      await miscGate.started.future;
      controller.loadForAccount(accountId: 'account-b', contextVersion: 2);
      miscGate.release.complete();
      await staleMisc;
      expect(keepScreenOn, isEmpty);

      final serviceGate = storage.blockNextWrite();
      final staleServices = controller.updateServices(
        controller.snapshot.services.copyWith(
          playbackBackendEndpoint: 'https://stale-settings.example',
        ),
      );
      await serviceGate.started.future;
      controller.loadForAccount(accountId: 'account-a', contextVersion: 3);
      serviceGate.release.complete();
      await staleServices;
      expect(serviceChanges, isEmpty);

      await controller.updateServices(
        controller.snapshot.services.copyWith(
          playbackBackendEndpoint: 'https://current-settings.example',
        ),
      );
      expect(serviceChanges, hasLength(1));
      expect(serviceChanges.single.playbackBackendChanged, isTrue);
      expect(serviceChanges.single.metadataChanged, isFalse);

      final orderedWriteGate = storage.blockNextWrite();
      final firstPlaybackWrite = controller.updatePlayback(
        controller.snapshot.playback.copyWith(speed: 1.25),
      );
      await orderedWriteGate.started.future;
      final secondPlaybackWrite = controller.updatePlayback(
        controller.snapshot.playback.copyWith(speed: 1.75),
      );
      await Future<void>.delayed(Duration.zero);
      orderedWriteGate.release.complete();
      await Future.wait([firstPlaybackWrite, secondPlaybackWrite]);
      expect(
        (storage.values[AccountController.settingsKeyFor(
              'account-a',
              'playback',
            )]
            as Map)['speed'],
        1.75,
      );

      final denied = SettingsController.normalizeServices(
        const ExternalServiceSettings(
          playbackBackendEndpoint: 'http://192.168.1.20:8080',
          playbackBackendSelfHosted: true,
        ),
      );
      expect(denied.playbackBackendEnabled, isFalse);
      expect(denied.allowInsecurePlaybackBackend, isFalse);
      final confirmed = SettingsController.normalizeServices(
        const ExternalServiceSettings(
          playbackBackendEndpoint: 'http://192.168.1.20:8080',
          playbackBackendSelfHosted: true,
          allowInsecurePlaybackBackend: true,
        ),
      );
      expect(confirmed.playbackBackendEnabled, isTrue);
      expect(confirmed.allowInsecurePlaybackBackend, isTrue);
    },
  );

  test(
    'selected settings journal before persistence and remote apply has no echo',
    () async {
      final storage = _MemorySettingsStorage();
      final playbackMutations = <PlaybackSettings>[];
      final appearanceMutations = <AppearanceSettings>[];
      final controller = SettingsController(
        storage: storage,
        publishSnapshot: (_) {},
        applyKeepScreenOn: (_) async {},
        onExternalServicesChanged: (_) async {},
        syncPlayback: (accountId, contextVersion, settings) async {
          expect(accountId, 'account-a');
          expect(contextVersion, 4);
          expect(
            storage.values[AccountController.settingsKeyFor(
              'account-a',
              'playback',
            )],
            isNull,
          );
          playbackMutations.add(settings);
          return true;
        },
        syncAppearance: (accountId, contextVersion, settings) async {
          expect(accountId, 'account-a');
          expect(contextVersion, 4);
          expect(
            storage.values[AccountController.settingsKeyFor(
              'account-a',
              'appearance',
            )],
            isNull,
          );
          appearanceMutations.add(settings);
          return true;
        },
      );
      controller.loadForAccount(accountId: 'account-a', contextVersion: 4);

      await controller.updatePlayback(const PlaybackSettings(speed: 1.5));
      await controller.updateAppearance(
        const AppearanceSettings(compactMode: true),
      );
      expect(playbackMutations, hasLength(1));
      expect(appearanceMutations, hasLength(1));

      await controller.applyRemotePlayback(const PlaybackSettings(speed: 2));
      await controller.applyRemoteAppearance(
        const AppearanceSettings(reduceMotion: true),
      );
      expect(playbackMutations, hasLength(1), reason: 'pull must not echo');
      expect(appearanceMutations, hasLength(1), reason: 'pull must not echo');
      expect(controller.snapshot.playback.speed, 2);
      expect(controller.snapshot.appearance.reduceMotion, isTrue);
    },
  );
}

final class _WriteGate {
  final started = Completer<void>();
  final release = Completer<void>();
}

final class _MemorySettingsStorage implements ValueStore {
  _MemorySettingsStorage([Map<String, Object?>? seed]) : values = {...?seed};

  final Map<String, Object?> values;
  _WriteGate? _nextGate;

  _WriteGate blockNextWrite() {
    final gate = _WriteGate();
    _nextGate = gate;
    return gate;
  }

  @override
  Object? get(String key) => values[key];

  @override
  Future<void> put(String key, Object? value) async {
    final gate = _nextGate;
    _nextGate = null;
    if (gate != null) {
      gate.started.complete();
      await gate.release.future;
    }
    values[key] = value;
  }
}

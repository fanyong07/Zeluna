import 'dart:async';
import 'dart:typed_data';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../core/serial_queue.dart';
import '../data/bangumi_credential_store.dart';
import '../data/media_download_result.dart';
import '../data/search_history_store.dart';
import '../data/tmdb_credential_store.dart';
import '../domain/anime_models.dart';
import '../player/subtitles/subtitle_store.dart';
import '../recommendations/recommendation_models.dart'
    show
        recommendationBehaviorStorageKey,
        recommendationDailyRotationStorageKey,
        recommendationServedStorageKey;
import 'cloud_account_repository.dart';
import 'local_account_repository.dart';

typedef AccountScopeActivator =
    Future<void> Function(AccountScopeActivation activation);
typedef AccountDownloadQuiescer = Future<void> Function();
typedef AccountOwnedDownloadsReader = List<AccountOwnedDownload> Function();
typedef AccountDownloadCanceller =
    void Function(String accountId, String taskId);
typedef AccountDownloadFileDeleter = Future<void> Function(String path);
typedef AccountContextSelector =
    void Function(String? accountId, {required bool resetCredentialState});
typedef AccountSessionPublisher = void Function(LocalAccountSession session);
typedef AccountProfilePublisher = void Function(AccountProfileUpdate update);

const historyCheckpointKey = 'historyCheckpoint.v1';

final class AccountOwnedDownload {
  const AccountOwnedDownload({
    required this.id,
    this.temporaryPath,
    this.localPath,
  });

  final String id;
  final String? temporaryPath;
  final String? localPath;
}

final class AccountBootstrap {
  const AccountBootstrap({required this.activeAccount, required this.session});

  final LocalAccount? activeAccount;
  final LocalAccountSession session;
}

final class AccountScopeActivation {
  const AccountScopeActivation({
    required this.account,
    required this.session,
    required this.contextVersion,
  });

  final LocalAccount? account;
  final LocalAccountSession session;
  final int contextVersion;
}

final class AccountProfileUpdate {
  const AccountProfileUpdate({
    required this.accountId,
    required this.profile,
    required this.session,
  });

  final String? accountId;
  final UserProfileSettings profile;
  final LocalAccountSession session;
}

/// Owns account identity, lifecycle recovery, serialized account operations,
/// and the account-context revision used to reject stale cross-domain work.
///
/// Other domains remain behind callbacks while [AnimeController] is migrated.
/// This keeps account switching atomic without making this controller depend on
/// the legacy aggregate application state.
final class AccountController {
  AccountController({
    required CloudAccountService cloudService,
    required LocalAccountRepository localRepository,
    required Box<dynamic> settings,
    required Box<dynamic> library,
    required BangumiCredentialStore bangumiCredentialStore,
    required TmdbCredentialStore tmdbCredentialStore,
    required AccountScopeActivator activateScope,
    required AccountDownloadQuiescer quiesceDownloads,
    required AccountOwnedDownloadsReader readOwnedDownloads,
    required AccountDownloadCanceller cancelDownload,
    required AccountDownloadFileDeleter deleteDownloadFile,
    required AccountContextSelector selectCredentialContext,
    required AccountSessionPublisher publishSession,
    required AccountProfilePublisher publishProfile,
    this.onActivationFailure,
    SearchHistoryStore? searchHistoryStore,
    Future<void> Function(String accountId)? clearSubtitleAccount,
  }) : _cloudService = cloudService,
       _localRepository = localRepository,
       _settings = settings,
       _library = library,
       _bangumiCredentialStore = bangumiCredentialStore,
       _tmdbCredentialStore = tmdbCredentialStore,
       _activateScope = activateScope,
       _quiesceDownloads = quiesceDownloads,
       _readOwnedDownloads = readOwnedDownloads,
       _cancelDownload = cancelDownload,
       _deleteDownloadFile = deleteDownloadFile,
       _selectCredentialContext = selectCredentialContext,
       _publishSession = publishSession,
       _publishProfile = publishProfile,
       _searchHistoryStore = searchHistoryStore ?? SearchHistoryStore(),
       _clearSubtitleAccount =
           clearSubtitleAccount ?? SubtitleStore.clearAccount;

  Iterable<(String, Future<void> Function(String))> get _credentialMigrations =>
      [
        (
          'credentials.pending.bangumi.v1',
          _bangumiCredentialStore.migrateGuestToAccount,
        ),
        (
          'credentials.pending.tmdb.v1',
          _tmdbCredentialStore.migrateGuestToAccount,
        ),
      ];

  Iterable<(Box<dynamic>, List<String>)> get _accountBoxes => [
    (_settings, _accountSettingKeys),
    (_library, _accountLibraryKeys),
  ];

  // This device-only marker spans Hive and platform secure storage. A
  // partial switch must never authorize use of the offline account cache.
  static const _handoffKey = 'account.handoff.v1';

  static const _accountSettingKeys = [
    'playback',
    'profile',
    'homePreferences',
    'appearance',
    'danmaku',
    'misc',
    'showRestrictedContent',
    'services',
    'rulePlugins',
    'sourceEnabled',
    'syncState.v1',
    'playbackLineMemory.v1',
    'animeRoutePreferences.v1',
    'animePlaybackHistory.v1',
  ];
  static const _accountLibraryKeys = [
    'favorites',
    'history',
    historyCheckpointKey,
    'following',
    'offlineTasks',
    'imageFavorites',
    'feedbacks',
    recommendationBehaviorStorageKey,
    recommendationServedStorageKey,
    recommendationDailyRotationStorageKey,
    'metadata.cache.home',
    'metadata.cache.details',
  ];

  final CloudAccountService _cloudService;
  final LocalAccountRepository _localRepository;
  final Box<dynamic> _settings;
  final Box<dynamic> _library;
  final BangumiCredentialStore _bangumiCredentialStore;
  final TmdbCredentialStore _tmdbCredentialStore;
  final AccountScopeActivator _activateScope;
  final void Function(StackTrace)? onActivationFailure;
  final AccountDownloadQuiescer _quiesceDownloads;
  final AccountOwnedDownloadsReader _readOwnedDownloads;
  final AccountDownloadCanceller _cancelDownload;
  final AccountDownloadFileDeleter _deleteDownloadFile;
  final AccountContextSelector _selectCredentialContext;
  final AccountSessionPublisher _publishSession;
  final AccountProfilePublisher _publishProfile;
  final SearchHistoryStore _searchHistoryStore;
  final Future<void> Function(String accountId) _clearSubtitleAccount;

  LocalAccount? _activeAccount;
  var _contextVersion = 0;
  var _publishedVersion = 0;
  var _initialized = false;
  final _operationQueue = SerialQueue();

  LocalAccount? get activeAccount => _activeAccount;
  int get contextVersion => _contextVersion;
  bool get isInitialized => _initialized;
  bool get isViewCurrent =>
      _initialized && _publishedVersion == _contextVersion;

  Future<String?> officialDanmakuToken() async {
    final account = _activeAccount;
    final service = _cloudService;
    if (!isViewCurrent ||
        account == null ||
        service is! CloudAccountRepository) {
      return null;
    }
    final version = _contextVersion;
    final token = await service.officialDanmakuToken(account.id);
    return isViewCurrent && isContextCurrent(version) ? token : null;
  }

  LocalAccountSession get session => LocalAccountSession(
    current: _activeAccount,
    available: _localRepository.listCloudAccounts(),
    hasPendingCleanup: _localRepository.pendingDeletion() != null,
  );

  static String settingsKeyFor(String? accountId, String key) =>
      accountId == null ? key : 'account.$accountId.$key';

  static String libraryKeyFor(String? accountId, String key) =>
      settingsKeyFor(accountId, key);

  String settingsKey(String key) => settingsKeyFor(_activeAccount?.id, key);

  String libraryKey(String key) => libraryKeyFor(_activeAccount?.id, key);

  bool isContextCurrent(int version) => version == _contextVersion;

  void ensureContext(int expectedVersion) {
    if (!isContextCurrent(expectedVersion)) {
      throw const AccountException('账号已切换，请重新打开当前内容');
    }
  }

  Future<AccountBootstrap> initialize() => _operationQueue.run(() async {
    if (_initialized) {
      return AccountBootstrap(activeAccount: _activeAccount, session: session);
    }

    final pendingDeletion = _localRepository.pendingDeletion();
    if (pendingDeletion != null) {
      try {
        await _resumePendingDeletion(pendingDeletion);
      } catch (_) {
        // Keep the durable marker. The user can retry after startup.
      }
    }
    await _migrateCredentials();

    var pending = _localRepository.pendingRegistration();
    if (pending != null && !pending.awaitingCredential) {
      await _resumeRegistration(pending);
    }
    final interrupted =
        _settings.get(_handoffKey) == true ||
        pending?.awaitingCredential == true;
    final cachedAccount = interrupted
        ? null
        : _localRepository.currentCloudAccount() ?? pending?.account;
    LocalAccount? restoredAccount;
    try {
      restoredAccount = await _cloudService
          .restoreSession(cachedAccount)
          .timeout(
            const Duration(milliseconds: 1200),
            onTimeout: () => cachedAccount,
          );
    } on Object {
      // Never let secure-storage or network startup errors crash app launch.
      restoredAccount = cachedAccount;
    }
    if (pending != null && pending.awaitingCredential) {
      if (restoredAccount?.id == pending.account.id) {
        await _resumeRegistration(pending, verifiedOwner: restoredAccount?.id);
      } else {
        // No guest row can have moved before credential confirmation.
        await _localRepository.cancelUnverifiedRegistration(
          pending.account.id,
          dropStagedRecord: true,
        );
        pending = null;
      }
    }
    // Finish the imported data under its original owner. A different restored
    // identity may replace a stale record with the same email.
    if (pending != null) {
      await _localRepository.setActiveAccount(
        restoredAccount?.id == pending.account.id ? pending.account.id : null,
      );
      await _localRepository.finalizeRegistration(pending.account.id);
    }
    if (restoredAccount != null) {
      await _localRepository.rememberCloudAccount(restoredAccount);
      if (_localRepository.currentCloudAccount()?.id != restoredAccount.id) {
        await _localRepository.setActiveAccount(restoredAccount.id);
      }
    } else if (pending == null) {
      await _localRepository.signOut();
    }
    if (interrupted) await _finishHandoff();
    _selectAccount(restoredAccount);
    _selectCredentialContext(_activeAccount?.id, resetCredentialState: false);
    _initialized = true;
    return AccountBootstrap(activeAccount: _activeAccount, session: session);
  });

  Future<void> register({
    required String email,
    required String nickname,
    required String password,
    required String verificationCode,
  }) => _runOperation(() async {
    await _cloudService.register(
      handoff: (account, commit) => _signIn(account, commit, register: true),
      email: email,
      nickname: nickname,
      password: password,
      verificationCode: verificationCode,
    );
  });

  Future<void> _signIn(
    LocalAccount account,
    Future<void> Function() commit, {
    bool register = false,
  }) async {
    if (_localRepository.pendingDeletion()?.accountId == account.id) {
      throw const AccountException('该账号仍在清理中，请稍后重试');
    }
    await _quiesceDownloads();
    final importGuestData =
        register &&
        _activeAccount == null &&
        _localRepository.listCloudAccounts().isEmpty;
    if (importGuestData) await _library.flush();
    // Until both stores agree, a cold start needs a verified identity.
    await _settings.put(_handoffKey, true);
    await _settings.flush();
    await _localRepository.activateCloudAccount(
      account,
      commit,
      importGuestData: importGuestData,
    );
    await _activate(account, importGuestData: importGuestData);
    await _finishHandoff();
  }

  Future<void> _finishHandoff() async {
    try {
      await _settings.put(_handoffKey, false);
    } catch (_) {
      // The next restart will require a confirmed identity again. Local
      // guest use must remain possible even when the device is out of space.
    }
  }

  Future<void> requestRegistrationCode(String email) =>
      _cloudService.requestRegistrationCode(email);

  Future<void> requestPasswordResetCode(String email) =>
      _cloudService.requestPasswordResetCode(email);

  Future<void> resetPassword({
    required String email,
    required String verificationCode,
    required String newPassword,
  }) => _runOperation(() async {
    final normalizedEmail = email.trim().toLowerCase();
    await _cloudService.resetPassword(
      email: normalizedEmail,
      verificationCode: verificationCode,
      newPassword: newPassword,
    );
    if (_activeAccount?.email != normalizedEmail) return;
    await _cloudService.logout();
    await _quiesceDownloads();
    await _activate(null);
  });

  Future<void> login({required String email, required String password}) =>
      _runOperation(() async {
        await _cloudService.login(
          email: email,
          password: password,
          handoff: _signIn,
        );
      });

  Future<void> signOut() => _forCurrentAccount(() async {
    await _cloudService.logout();
    await _quiesceDownloads();
    await _activate(null);
  });

  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
  }) => _forCurrentAccount(() async {
    if (_activeAccount == null) throw const AccountException('请先登录账号');
    await _cloudService.changePassword(
      currentPassword: currentPassword,
      newPassword: newPassword,
    );
  });

  Future<void> updateProfile(
    UserProfileSettings profile,
  ) => _forCurrentAccount(() async {
    var normalized = profile;
    final account = _activeAccount;
    if (account != null) {
      final cloudUpdated = await _cloudService.updateNickname(profile.nickname);
      if (cloudUpdated.id != account.id) {
        throw const AccountException('账号信息不一致，请重新登录');
      }
      final updated = await _localRepository.rememberCloudAccount(cloudUpdated);
      if (_activeAccount?.id != account.id) return;
      _activeAccount = updated;
      normalized = profile.copyWith(
        nickname: updated.nickname,
        uid: updated.shortId,
      );
    }
    _publishProfile(
      AccountProfileUpdate(
        accountId: account?.id,
        profile: normalized,
        session: session,
      ),
    );
    await _settings.put(
      settingsKeyFor(account?.id, 'profile'),
      normalized.toJson(),
    );
  });

  Future<void> deleteCurrent({required String password}) =>
      _forCurrentAccount(() async {
        final account = _activeAccount;
        if (account == null) throw const AccountException('请先登录账号');
        await _cloudService.verifyPassword(password);
        await _cloudService.logout();
        await _quiesceDownloads();
        final ownedDownloads = _readOwnedDownloads();
        final pendingDeletion = await _localRepository.beginDeletion(
          accountId: account.id,
          taskIds: ownedDownloads.map((task) => task.id),
          paths: ownedDownloads.expand(
            (task) => <String?>[task.temporaryPath, task.localPath],
          ),
        );
        await _activate(null);
        try {
          await _resumePendingDeletion(pendingDeletion);
        } finally {
          _publishSession(session);
        }
      });

  Future<Uint8List> exportAccountData() => _forCurrentAccount(() {
    if (_activeAccount == null) {
      throw const AccountException('请先登录账号');
    }
    return _cloudService.exportAccountData();
  });

  Future<AccountDeletionSchedule> requestCloudAccountDeletion({
    required String password,
  }) => _forCurrentAccount(() async {
    if (_activeAccount == null) throw const AccountException('请先登录账号');
    await _quiesceDownloads();
    final schedule = await _cloudService.requestAccountDeletion(password);
    await _activate(null);
    return schedule;
  });

  Future<void> cancelCloudAccountDeletionAndLogin({
    required String email,
    required String password,
  }) => _runOperation(() async {
    await _cloudService.cancelAccountDeletion(email: email, password: password);
    await _cloudService.login(
      email: email,
      password: password,
      handoff: _signIn,
    );
  });

  Future<void> retryPendingCleanup() => _runOperation(() async {
    final pending = _localRepository.pendingDeletion();
    if (pending != null) await _resumePendingDeletion(pending);
    if (isViewCurrent) _publishSession(session);
  });

  Future<void> retryActivation() => _runOperation(() async {
    if (isViewCurrent) return;
    await _activate(_activeAccount);
    await _finishHandoff();
  });

  static UserProfileSettings profileFromJson(
    Object? value,
    LocalAccount? account,
  ) {
    var profile = value is Map
        ? UserProfileSettings.fromJson(value.cast<String, dynamic>())
        : const UserProfileSettings();
    if (account != null) {
      return profile.copyWith(
        nickname: account.nickname,
        uid: account.shortId,
        density: profile.density < 0 ? 0 : profile.density,
        coins: profile.coins < 0 ? 0 : profile.coins,
      );
    }
    final isLegacyPlaceholder =
        profile.nickname.trim().toLowerCase() == 'fanyong' &&
        profile.uid == '31979';
    if (isLegacyPlaceholder || profile.nickname.trim().isEmpty) {
      profile = const UserProfileSettings();
    }
    return profile;
  }

  void _selectAccount(LocalAccount? account) {
    _activeAccount = account;
    final service = _cloudService;
    if (service is CloudAccountRepository) {
      service.selectLocalAccount(account?.id);
    }
  }

  Future<void> _activate(
    LocalAccount? account, {
    bool importGuestData = false,
  }) async {
    if (account == null) await _localRepository.signOut();
    _selectAccount(account);
    // Revoke the old view before any further await, including guest migration.
    _contextVersion++;
    if (account != null) {
      if (importGuestData) {
        await _localRepository.completeRegistration(
          account.id,
          verifiedOwner: account.id,
        );
        await _importGuestData(account.id);
        await _localRepository.finalizeRegistration(account.id);
      }
      await _localRepository.removeReplacedCloudAliases(account);
    }
    _selectCredentialContext(account?.id, resetCredentialState: true);
    await _activateScope(
      AccountScopeActivation(
        account: account,
        session: session,
        contextVersion: _contextVersion,
      ),
    );
    _publishedVersion = _contextVersion;
  }

  Future<void> _resumeRegistration(
    PendingLocalAccountRegistration pending, {
    String? verifiedOwner,
  }) async {
    await _localRepository.completeRegistration(
      pending.account.id,
      verifiedOwner: verifiedOwner,
    );
    if (pending.importGuestData) await _importGuestData(pending.account.id);
  }

  Future<void> _importGuestData(String accountId) async {
    await _migrateCredentials(accountId);
    await _searchHistoryStore.migrateGuestToAccount(accountId);
    // Finish both copies before consuming any guest rows. The durable
    // registration marker makes an interrupted batch safe to replay.
    for (final (box, keys) in _accountBoxes) {
      final missing = <String, Object>{};
      for (final key in keys) {
        // An opt-in on the shared guest profile is not the new user's choice.
        if (key == 'profile' || key == 'showRestrictedContent') continue;
        final target = settingsKeyFor(accountId, key);
        if (box.containsKey(target)) continue;
        final value = box.get(key);
        if (value != null) missing[target] = value;
      }
      if (missing.isNotEmpty) await box.putAll(missing);
    }
    for (final (box, keys) in _accountBoxes) {
      await box.deleteAll(keys);
    }
  }

  Future<void> _migrateCredentials([String? registration]) async {
    for (final (key, migrate) in _credentialMigrations) {
      // A new registration needs a durable retry marker before any move.
      if (registration != null) await _settings.put(key, registration);
      try {
        final id = registration ?? _settings.get(key)?.toString().trim();
        if (id == null ||
            id.isEmpty ||
            _localRepository.pendingDeletion()?.accountId == id) {
          continue;
        }
        if (registration != null ||
            _localRepository.pendingRegistration()?.account.id == id ||
            _localRepository.listCloudAccounts().any(
              (account) => account.id == id,
            )) {
          await migrate(id);
        }
        await _settings.delete(key);
      } catch (_) {
        // Keep this marker and still try the other independent provider.
      }
    }
  }

  Future<void> _resumePendingDeletion(
    PendingLocalAccountDeletion pending,
  ) async {
    Object? firstError;

    Future<void> attempt(Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        firstError ??= error;
      }
    }

    for (final taskId in pending.taskIds) {
      _cancelDownload(pending.accountId, taskId);
    }
    await attempt(
      () => _localRepository.deleteAccountRecord(pending.accountId),
    );
    if (pending.paths.isNotEmpty) {
      final owner = libraryKeyFor(pending.accountId, 'offlineTasks');
      final retained = registeredDownloadKeys(
        () => _library.keys.whereType<String>(),
        _library.get,
        owner: owner,
      );
      for (final path in pending.paths) {
        if (!downloadStorageOverlaps(path, retained)) {
          await attempt(() => _deleteDownloadFile(path));
        }
      }
    }
    for (final (box, keys) in _accountBoxes) {
      final targets = keys.map((key) => settingsKeyFor(pending.accountId, key));
      await attempt(() => box.deleteAll(targets));
    }
    await attempt(
      () => _bangumiCredentialStore.clearAccount(pending.accountId),
    );
    await attempt(() => _tmdbCredentialStore.clearAccount(pending.accountId));
    await attempt(() => _searchHistoryStore.clearAccount(pending.accountId));
    await attempt(() => _clearSubtitleAccount(pending.accountId));
    for (final (key, _) in _credentialMigrations) {
      if (_settings.get(key)?.toString() == pending.accountId) {
        await attempt(() => _settings.delete(key));
      }
    }
    if (firstError == null) {
      await _localRepository.completeDeletion(pending.accountId);
      return;
    }
    throw const AccountException('账号已退出，但部分本机文件仍在清理；下次启动会自动继续');
  }

  // An action belongs to the account the user saw when pressing the button.
  // A login ahead of it in the queue can change that account before it runs.
  Future<T> _forCurrentAccount<T>(Future<T> Function() action) {
    final submitted = _contextVersion;
    final visible = isViewCurrent;
    return _runOperation(() {
      if (!visible || !isViewCurrent || !isContextCurrent(submitted)) {
        throw const AccountException('账号已切换，请重新打开当前内容');
      }
      return action();
    });
  }

  Future<T> _runOperation<T>(Future<T> Function() action) {
    return _operationQueue.run(() async {
      _requireInitialized();
      final previous = _contextVersion;
      try {
        // Finish the original import before a later login or logout can
        // establish a new guest session and put unrelated rows in its place.
        final pending = _localRepository.pendingRegistration();
        if (pending != null) {
          await _resumeRegistration(pending, verifiedOwner: _activeAccount?.id);
          await _localRepository.finalizeRegistration(pending.account.id);
        }
        return await action();
      } catch (_, stack) {
        if (previous != _contextVersion && !isViewCurrent) {
          onActivationFailure?.call(stack);
        }
        rethrow;
      }
    });
  }

  void _requireInitialized() {
    if (!_initialized) throw const AccountException('应用还在启动，请稍后再试');
  }
}

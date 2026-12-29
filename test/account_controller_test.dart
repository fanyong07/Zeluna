import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/accounts/cloud_account_repository.dart';
import 'package:anime/src/accounts/local_account_repository.dart';
import 'package:anime/src/data/bangumi_credential_store.dart';
import 'package:anime/src/data/credential_backend.dart';
import 'package:anime/src/data/search_history_store.dart';
import 'package:anime/src/data/tmdb_credential_store.dart';
import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/recommendations/recommendation_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/fake_cloud_account_service.dart';

// An opaque persisted document exercises the existing key, including ordered rows.
const _dailyKey = 'recommendation.daily_rotation.v1';

Map<String, Object> _daily(int seed) {
  Map<String, dynamic> card(int id) =>
      AnimeSubject.fromJson({'id': id, 'title': 'Work $id'}).toJson();
  return {
    'version': 1,
    'dayKey': '2026-12-27',
    'nonce': seed,
    'shownWorkKeys': ['bangumi:$seed'],
    'scope': 'catalog-v1',
    'pages': {
      'home': [card(seed), card(8)],
      'anime': [card(8), card(seed)],
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a login cannot expose new credentials before the old account drains',
    () async {
      final root = await Directory.systemTemp.createTemp('account-handoff-');
      Hive.init(root.path);
      addTearDown(() async {
        await Hive.close();
        await root.delete(recursive: true);
      });
      final local = LocalAccountRepository(
        await Hive.openBox<dynamic>('accounts'),
      );
      final settings = await Hive.openBox<dynamic>('settings');
      final library = await Hive.openBox<dynamic>('library');
      final guarded = <bool>[];
      var relink = false;
      final credentials = _LoginStore()
        ..onWrite = () =>
            guarded.add(settings.get('account.handoff.v1') == true);
      final client = MockClient((request) async {
        final email = (jsonDecode(request.body) as Map)['email'] as String;
        final id = relink ? 'charlie' : email.split('@').first;
        return http.Response(
          jsonEncode({
            'access_token': 'access-$id',
            'user': {'id': id, 'email': email, 'nickname': id},
          }),
          200,
        );
      });
      addTearDown(client.close);
      final repo = CloudAccountRepository(
        client: client,
        baseUrl: 'https://api.example',
        tokenStore: credentials,
      );
      addTearDown(repo.close);
      final backend = _MemoryCredentialBackend();
      final atDrain = <String?>[];
      final viewsDuringActivation = <bool>[];
      late final AccountController owner;
      owner = AccountController(
        cloudService: repo,
        localRepository: local,
        settings: settings,
        library: library,
        bangumiCredentialStore: BangumiCredentialStore(backend: backend),
        tmdbCredentialStore: TmdbCredentialStore(backend: backend),
        activateScope: (_) async {
          viewsDuringActivation.add(owner.isViewCurrent);
          expect(await owner.officialDanmakuToken(), isNull);
        },
        quiesceDownloads: () async => atDrain.add(await credentials.read()),
        readOwnedDownloads: () => const [],
        cancelDownload: (_, _) {},
        deleteDownloadFile: (_) async {},
        selectCredentialContext: (_, {required resetCredentialState}) {},
        publishSession: (_) {},
        publishProfile: (_) {},
      );
      await owner.initialize();
      // A transient platform fault may disappear after a guest bootstrap.
      credentials.token = 'orphaned';
      expect(await owner.officialDanmakuToken(), isNull);
      credentials.token = null;
      await library.put('history', ['guest history']);
      credentials.fail = true;
      await expectLater(
        owner.register(
          email: 'draft@example.com',
          nickname: 'draft',
          password: 'password-123',
          verificationCode: '123456',
        ),
        throwsA(isA<AccountException>()),
      );
      expect(guarded, [true]);
      expect(local.pendingRegistration(), isNull);
      expect(local.listCloudAccounts(), isEmpty);
      expect(library.get('history'), ['guest history']);
      expect(library.get('account.draft.history'), isNull);
      guarded.clear();
      atDrain.clear();
      credentials.fail = false;
      Future<void> enter(String id) =>
          owner.login(email: '$id@example.com', password: 'password-123');
      await enter('alice');
      expect(await owner.officialDanmakuToken(), 'access-alice');
      await enter('bob');
      expect(await owner.officialDanmakuToken(), 'access-bob');
      expect(await repo.officialDanmakuToken('alice'), isNull);
      expect(guarded, [true, true]);
      expect(settings.get('account.handoff.v1'), isNot(true));
      await local.beginDeletion(accountId: 'alice', taskIds: [], paths: []);
      await expectLater(enter('alice'), throwsA(isA<AccountException>()));
      expect(owner.activeAccount?.id, 'bob');
      expect(credentials.token, 'access-bob');
      expect(atDrain.take(2), [null, 'access-alice']);
      expect(viewsDuringActivation, [false, false]);
      expect(owner.isViewCurrent, isTrue);
      credentials.fail = true;
      relink = true;
      await expectLater(enter('bob'), throwsA(isA<AccountException>()));
      expect(local.currentCloudAccount()?.id, 'bob');
      expect(owner.activeAccount?.id, 'bob');
      expect(owner.isViewCurrent, isTrue);
      expect(credentials.token, 'access-bob');
    },
  );

  test(
    'resumed account cleanup notices an HLS package adopted mid-delete',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'account-file-owners-',
      );
      Hive.init(root.path);
      addTearDown(() async {
        await Hive.close();
        await root.delete(recursive: true);
      });
      final settings = await Hive.openBox<dynamic>('settings');
      final library = await Hive.openBox<dynamic>('library');
      final repository = LocalAccountRepository(
        await Hive.openBox<dynamic>('accounts'),
      );
      final fixture = LocalAccount(
        id: 'a',
        email: 'test@example.invalid',
        nickname: 'fixture',
        createdAt: DateTime.utc(2026),
        lastLoginAt: DateTime.utc(2026),
        cloudAuthenticated: true,
      );
      await repository.rememberCloudAccount(fixture);
      await repository.beginDeletion(
        accountId: 'a',
        taskIds: ['one', 'two'],
        paths: ['one.part', r'C:\media\two.hls\index.m3u8'],
      );
      await library.put(AccountController.libraryKeyFor('a', 'offlineTasks'), [
        {'temporaryPath': 'one.part'},
        {'localPath': r'C:\media\two.hls\index.m3u8'},
      ]);
      final removed = <String>[];
      final local = _MemoryCredentialBackend();
      final controller = AccountController(
        cloudService: FakeCloudAccountService(),
        localRepository: repository,
        settings: settings,
        library: library,
        bangumiCredentialStore: BangumiCredentialStore(backend: local),
        tmdbCredentialStore: TmdbCredentialStore(backend: local),
        activateScope: (_) async {},
        quiesceDownloads: () async {},
        readOwnedDownloads: () => const [],
        cancelDownload: (_, _) {},
        deleteDownloadFile: (path) async {
          removed.add(path);
          if (path == 'one.part') {
            await library.put('offlineTasks', [
              {'localPath': 'c:/media/TWO.hls'},
            ]);
          }
        },
        selectCredentialContext: (_, {required resetCredentialState}) {},
        publishSession: (_) {},
        publishProfile: (_) {},
        clearSubtitleAccount: (_) async {},
      );
      await controller.initialize();
      expect(repository.pendingDeletion(), isNull);
      expect(removed, ['one.part']);
      expect(library.get('offlineTasks'), isNotEmpty);
      expect(
        library.get(AccountController.libraryKeyFor('a', 'offlineTasks')),
        isNull,
      );
    },
  );

  for (final scenario in [
    'expired',
    'restored',
    'concurrent',
    'offline during login',
    'offline during registration',
    'staged confirmed',
    'staged missing',
    'staged replaced',
    'offline during staging',
    'changed',
    'relinked',
    'copy interrupted',
    'delete interrupted',
  ]) {
    test(
      'startup commits one account choice after a partial registration ($scenario)',
      () async {
        final root = await Directory.systemTemp.createTemp('account-startup-');
        Hive.init(root.path);
        addTearDown(() async {
          await Hive.close();
          await root.delete(recursive: true);
        });
        final settings = await Hive.openBox<dynamic>('settings');
        final library = await Hive.openBox<dynamic>('library');
        final repository = LocalAccountRepository(
          await Hive.openBox<dynamic>('accounts'),
        );
        LocalAccount user(String id) => LocalAccount(
          id: id,
          email: scenario == 'relinked'
              ? 'a@example.invalid'
              : '$id@example.invalid',
          nickname: 'fixture',
          createdAt: DateTime.utc(2026),
          lastLoginAt: DateTime.utc(2026),
          cloudAuthenticated: true,
        );
        final staged =
            scenario.startsWith('staged') ||
            scenario == 'offline during staging';
        final switching = scenario.startsWith('offline during');
        final login = scenario == 'offline during login';
        if (switching || staged) await settings.put('account.handoff.v1', true);
        if (login || staged) {
          await repository.rememberCloudAccount(user('a'));
          await repository.setActiveAccount('a');
        }
        if (!login) {
          await repository.beginCloudRegistration(
            account: user('a'),
            importGuestData: true,
            awaitingCredential: staged,
          );
        }
        await library.put('history', [
          {'value': 1},
        ]);
        final fault = scenario.endsWith('interrupted');
        if (fault) {
          await library.putAll({
            'favorites': ['guest'],
            'following': ['copied'],
            'account.a.favorites': ['already-saved'],
          });
        }
        final restored = switch (scenario) {
          'expired' ||
          'offline during registration' ||
          'offline during login' ||
          'offline during staging' ||
          'staged missing' => null,
          'changed' || 'relinked' || 'staged replaced' => user('b'),
          _ => user('a'),
        };
        final service = _StartupCloud(restored, offline: switching);
        final selected = <String?>[];
        final local = _MemoryCredentialBackend();
        final controller = AccountController(
          cloudService: service,
          localRepository: repository,
          settings: settings,
          library: fault
              ? _PartialBox(library, failCopy: scenario.startsWith('copy'))
              : library,
          bangumiCredentialStore: BangumiCredentialStore(backend: local),
          tmdbCredentialStore: TmdbCredentialStore(backend: local),
          activateScope: (_) async {},
          quiesceDownloads: () async {},
          readOwnedDownloads: () => const [],
          cancelDownload: (_, _) {},
          deleteDownloadFile: (_) async {},
          selectCredentialContext: (id, {required resetCredentialState}) =>
              selected.add(id),
          publishSession: (_) {},
          publishProfile: (_) {},
          clearSubtitleAccount: (_) async {},
        );
        if (fault) {
          await expectLater(controller.initialize(), throwsStateError);
          expect(repository.pendingRegistration()?.account.id, 'a');
          expect(service.calls, 0);
          expect(selected, isEmpty);
          expect(library.get('account.a.favorites'), ['already-saved']);
          expect(library.get('account.a.history'), [
            {'value': 1},
          ]);
          expect(library.get('following'), ['copied']);
        }
        final results = await Future.wait([
          controller.initialize(),
          if (scenario == 'concurrent') controller.initialize(),
        ]);
        expect(service.calls, 1);
        if (fault) {
          expect(library.get('account.a.favorites'), ['already-saved']);
          expect(library.get('account.a.following'), ['copied']);
          expect(library.get('following'), isNull);
          expect(library.get('favorites'), isNull);
        }
        expect(repository.pendingRegistration(), isNull);
        expect(controller.activeAccount?.id, restored?.id);
        expect(repository.currentCloudAccount()?.id, restored?.id);
        expect(selected, [restored?.id]);
        for (final result in results) {
          expect(result.activeAccount?.id, restored?.id);
        }
        if (staged) {
          expect(service.cachedAccount, isNull);
          expect(repository.listCloudAccounts().map((e) => e.id), [
            if (restored != null) restored.id,
          ]);
          expect(library.get('account.b.history'), isNull);
        }
        if (login || (staged && restored?.id != 'a')) {
          expect(library.get('history'), [
            {'value': 1},
          ]);
          expect(
            library.get(AccountController.libraryKeyFor('a', 'history')),
            isNull,
          );
          return;
        }
        expect(library.get('history'), isNull);
        expect(library.get(AccountController.libraryKeyFor('a', 'history')), [
          {'value': 1},
        ]);
        expect(
          library.get(AccountController.libraryKeyFor('b', 'history')),
          isNull,
        );
      },
    );
  }

  for (final failCopy in [true, false]) {
    test(
      'an interrupted registration cannot adopt a later guest session (copy=$failCopy)',
      () async {
        final root = await Directory.systemTemp.createTemp('account-retry-');
        Hive.init(root.path);
        addTearDown(() async {
          await Hive.close();
          await root.delete(recursive: true);
        });
        final repository = LocalAccountRepository(
          await Hive.openBox<dynamic>('accounts'),
        );
        final library = await Hive.openBox<dynamic>('library');
        final settings = await Hive.openBox<dynamic>('settings');
        final backend = _MemoryCredentialBackend();
        final cloud = FakeCloudAccountService();
        AccountController open(Box<dynamic> data) => AccountController(
          cloudService: cloud,
          localRepository: repository,
          settings: settings,
          library: data,
          bangumiCredentialStore: BangumiCredentialStore(backend: backend),
          tmdbCredentialStore: TmdbCredentialStore(backend: backend),
          activateScope: (_) async {},
          quiesceDownloads: () async {},
          readOwnedDownloads: () => const [],
          cancelDownload: (_, _) {},
          deleteDownloadFile: (_) async {},
          selectCredentialContext: (_, {required resetCredentialState}) {},
          publishSession: (_) {},
          publishProfile: (_) {},
        );
        final fault = _PartialBox(library, failCopy: failCopy);
        final owner = open(fault);
        await owner.initialize();
        await library.put('history', ['before']);
        const email = 'new@example.invalid';
        const password = 'test-only-123';
        await expectLater(
          owner.register(
            email: email,
            nickname: 'test',
            password: password,
            verificationCode: '123456',
          ),
          throwsStateError,
        );
        expect(fault.failed, isTrue);
        expect(owner.isViewCurrent, isFalse);
        final id = repository.pendingRegistration()!.account.id;
        await owner.login(email: email, password: password);
        expect(repository.pendingRegistration(), isNull);
        await owner.signOut();
        await library.put('history', ['after']);
        await library.put('offlineTasks', ['new guest task']);
        final restored = await open(library).initialize();
        expect(restored.activeAccount, isNull);
        expect(library.get('history'), ['after']);
        expect(library.get('offlineTasks'), ['new guest task']);
        expect(library.get('account.$id.history'), ['before']);
        expect(library.get('account.$id.offlineTasks'), isNull);
      },
    );
  }

  test('serializes account changes and owns context revisions', () async {
    final root = await Directory.systemTemp.createTemp(
      'account-controller-ownership-',
    );
    Hive.init(root.path);
    final settings = await Hive.openBox<dynamic>('settings');
    final library = await Hive.openBox<dynamic>('library');
    final accounts = await Hive.openBox<dynamic>('accounts');
    addTearDown(() async {
      await Hive.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    final firstActivationStarted = Completer<void>();
    final releaseFirstActivation = Completer<void>();
    final activations = <AccountScopeActivation>[];
    final selectedContexts = <({String? accountId, bool reset})>[];
    final profileUpdates = <AccountProfileUpdate>[];
    var activationCalls = 0;
    var quiesceCalls = 0;
    final credentialBackend = _MemoryCredentialBackend();
    final cloudService = FakeCloudAccountService();
    final controller = AccountController(
      cloudService: cloudService,
      localRepository: LocalAccountRepository(accounts),
      settings: settings,
      library: library,
      bangumiCredentialStore: BangumiCredentialStore(
        backend: credentialBackend,
      ),
      tmdbCredentialStore: TmdbCredentialStore(backend: credentialBackend),
      activateScope: (activation) async {
        activationCalls++;
        if (activationCalls == 1) {
          firstActivationStarted.complete();
          await releaseFirstActivation.future;
        }
        activations.add(activation);
      },
      quiesceDownloads: () async => quiesceCalls++,
      readOwnedDownloads: () => const <AccountOwnedDownload>[],
      cancelDownload: (_, _) {},
      deleteDownloadFile: (_) async {},
      selectCredentialContext: (accountId, {required resetCredentialState}) {
        selectedContexts.add((
          accountId: accountId,
          reset: resetCredentialState,
        ));
      },
      publishSession: (_) {},
      publishProfile: profileUpdates.add,
    );

    final bootstrap = await controller.initialize();
    expect(bootstrap.activeAccount, isNull);
    expect(bootstrap.session.isSignedIn, isFalse);
    expect(selectedContexts, [(accountId: null, reset: false)]);

    final first = controller.register(
      email: 'first@example.com',
      nickname: 'First',
      password: 'first-password',
      verificationCode: '123456',
    );
    await firstActivationStarted.future;
    final firstDailyKey = controller.libraryKey(_dailyKey);
    await library.put(firstDailyKey, _daily(1));
    final second = controller.register(
      email: 'second@example.com',
      nickname: 'Second',
      password: 'second-password',
      verificationCode: '123456',
    );
    await Future<void>.delayed(Duration.zero);

    expect(activationCalls, 1);
    expect(controller.contextVersion, 1);
    expect(controller.activeAccount?.email, 'first@example.com');

    final staleProfile = expectLater(
      controller.updateProfile(
        const UserProfileSettings().copyWith(nickname: 'First edit'),
      ),
      throwsA(isA<AccountException>()),
    );
    releaseFirstActivation.complete();
    await Future.wait([first, second, staleProfile]);
    expect(profileUpdates, isEmpty);

    expect(activations.map((value) => value.contextVersion), [1, 2]);
    expect(controller.contextVersion, 2);
    expect(controller.activeAccount?.email, 'second@example.com');
    expect(controller.session.available, hasLength(2));
    expect(quiesceCalls, 2);
    expect(selectedContexts.skip(1).every((value) => value.reset), isTrue);

    final secondAccountId = controller.activeAccount!.id;
    final secondDailyKey = recommendationScopedStorageKey(
      secondAccountId,
      _dailyKey,
    );
    expect(controller.libraryKey(_dailyKey), secondDailyKey);
    expect(library.containsKey(secondDailyKey), isFalse);
    await library.put(secondDailyKey, _daily(2));
    await controller.updateProfile(
      const UserProfileSettings().copyWith(nickname: 'Second Renamed'),
    );
    expect(controller.activeAccount?.nickname, 'Second Renamed');
    expect(profileUpdates.single.profile.nickname, 'Second Renamed');
    expect(
      settings.containsKey(
        AccountController.settingsKeyFor(secondAccountId, 'profile'),
      ),
      isTrue,
    );

    final signedInContext = controller.contextVersion;
    await controller.signOut();
    expect(controller.activeAccount, isNull);
    expect(controller.contextVersion, 3);
    expect(activations.last.account, isNull);
    expect(controller.libraryKey(_dailyKey), _dailyKey);
    expect(library.containsKey(_dailyKey), isFalse);
    await library.put(_dailyKey, _daily(3));
    expect(quiesceCalls, 3);
    expect(
      () => controller.ensureContext(signedInContext),
      throwsA(isA<AccountException>()),
    );

    await controller.login(
      email: 'second@example.com',
      password: 'second-password',
    );
    expect(library.get(controller.libraryKey(_dailyKey)), _daily(2));
    final deletion = await controller.requestCloudAccountDeletion(
      password: 'second-password',
    );
    expect(
      deletion.dueAt.difference(deletion.requestedAt),
      const Duration(days: 7),
    );
    expect(controller.activeAccount, isNull);
    expect(
      controller.session.available.map((account) => account.email),
      contains('second@example.com'),
    );
    expect(library.get(controller.libraryKey(_dailyKey)), _daily(3));
    await expectLater(
      controller.login(
        email: 'second@example.com',
        password: 'second-password',
      ),
      throwsA(isA<AccountDeletionPendingException>()),
    );
    await controller.cancelCloudAccountDeletionAndLogin(
      email: 'second@example.com',
      password: 'second-password',
    );
    expect(controller.activeAccount?.email, 'second@example.com');
    expect(library.get(controller.libraryKey(_dailyKey)), _daily(2));
    expect(library.get(firstDailyKey), _daily(1));
    expect(library.get(_dailyKey), _daily(3));
  });

  test(
    'first registration migrates and account deletion clears recommendation data',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'account-controller-recommendation-data-',
      );
      Hive.init(root.path);
      final settings = await Hive.openBox<dynamic>('settings');
      final library = await Hive.openBox<dynamic>('library');
      final accounts = await Hive.openBox<dynamic>('accounts');
      addTearDown(() async {
        await Hive.close();
        if (await root.exists()) await root.delete(recursive: true);
      });

      const behavior = [
        {'subjectKey': 'bangumi:1', 'type': 'play'},
      ];
      const served = [
        {'subjectKey': 'bangumi:2', 'servedAt': '2026-08-09T00:00:00Z'},
      ];
      const homeCache = {'version': 1, 'items': <Object>[]};
      await library.put(recommendationBehaviorStorageKey, behavior);
      await library.put(recommendationServedStorageKey, served);
      await library.put(_dailyKey, _daily(4));
      await library.put('metadata.cache.home', homeCache);
      final searchHistory = SearchHistoryStore();
      final deletedSubtitleScopes = <String>[];
      await searchHistory.add('', '科幻');
      await searchHistory.add('', '冒险');

      final credentialBackend = _MemoryCredentialBackend();
      final controller = AccountController(
        cloudService: FakeCloudAccountService(),
        localRepository: LocalAccountRepository(accounts),
        settings: settings,
        library: library,
        bangumiCredentialStore: BangumiCredentialStore(
          backend: credentialBackend,
        ),
        tmdbCredentialStore: TmdbCredentialStore(backend: credentialBackend),
        activateScope: (_) async {},
        quiesceDownloads: () async {},
        readOwnedDownloads: () => const <AccountOwnedDownload>[],
        cancelDownload: (_, _) {},
        deleteDownloadFile: (_) async {},
        selectCredentialContext: (_, {required resetCredentialState}) {},
        publishSession: (_) {},
        publishProfile: (_) {},
        searchHistoryStore: searchHistory,
        clearSubtitleAccount: (id) async => deletedSubtitleScopes.add(id),
      );

      await controller.initialize();
      await controller.register(
        email: 'recommendations@example.com',
        nickname: 'Recommendations',
        password: 'recommendation-password',
        verificationCode: '123456',
      );
      final accountId = controller.activeAccount!.id;

      expect(
        library.get(
          AccountController.libraryKeyFor(
            accountId,
            recommendationBehaviorStorageKey,
          ),
        ),
        behavior,
      );
      expect(
        library.get(
          AccountController.libraryKeyFor(
            accountId,
            recommendationServedStorageKey,
          ),
        ),
        served,
      );
      expect(
        library.get(
          AccountController.libraryKeyFor(accountId, 'metadata.cache.home'),
        ),
        homeCache,
      );
      expect(library.containsKey(recommendationBehaviorStorageKey), isFalse);
      expect(library.containsKey(recommendationServedStorageKey), isFalse);
      final daily = recommendationScopedStorageKey(accountId, _dailyKey);
      expect(library.get(daily), _daily(4));
      expect(library.containsKey(_dailyKey), isFalse);
      expect(library.containsKey('metadata.cache.home'), isFalse);
      expect(await searchHistory.load(''), isEmpty);
      expect(await searchHistory.load(accountId), ['冒险', '科幻']);

      await library.put(_dailyKey, _daily(5));
      await controller.deleteCurrent(password: 'recommendation-password');
      expect(library.containsKey(daily), isFalse);
      expect(library.get(_dailyKey), _daily(5));

      expect(
        library.containsKey(
          AccountController.libraryKeyFor(
            accountId,
            recommendationBehaviorStorageKey,
          ),
        ),
        isFalse,
      );
      expect(
        library.containsKey(
          AccountController.libraryKeyFor(
            accountId,
            recommendationServedStorageKey,
          ),
        ),
        isFalse,
      );
      expect(
        library.containsKey(
          AccountController.libraryKeyFor(accountId, 'metadata.cache.home'),
        ),
        isFalse,
      );
      expect(await searchHistory.load(accountId), isEmpty);
      expect(deletedSubtitleScopes, [accountId]);
    },
  );
}

class _LoginStore implements CloudAccountTokenStore {
  void Function()? onWrite;
  String? token;
  bool fail = false;
  @override
  Future<void> delete() async => token = null;
  @override
  Future<String?> read() async => token;
  @override
  Future<void> write(String value) async {
    onWrite?.call();
    if (fail) throw StateError('cannot replace credential');
    token = value;
  }
}

class _MemoryCredentialBackend implements CredentialBackend {
  final _values = <String, String>{};

  @override
  Future<void> delete(String key) async {
    _values.remove(key);
  }

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}

class _StartupCloud extends FakeCloudAccountService {
  _StartupCloud(this.account, {this.offline = false});
  final bool offline;
  final LocalAccount? account;
  int calls = 0;
  LocalAccount? cachedAccount;

  @override
  Future<LocalAccount?> restoreSession(LocalAccount? cachedAccount) async {
    calls++;
    this.cachedAccount = cachedAccount;
    if (offline) throw TimeoutException('offline fixture');
    return account;
  }
}

// Inject one partial Hive operation while preserving previously written keys.
class _PartialBox implements Box<dynamic> {
  _PartialBox(this.inner, {required this.failCopy});
  final Box<dynamic> inner;
  final bool failCopy;
  var failed = false;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      inner.get(key, defaultValue: defaultValue);
  @override
  bool containsKey(dynamic key) => inner.containsKey(key);
  @override
  Future<void> flush() => inner.flush();
  @override
  Future<void> put(dynamic key, dynamic value) => inner.put(key, value);
  @override
  Future<void> delete(dynamic key) => inner.delete(key);

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    if (!failed && failCopy) {
      failed = true;
      final first = entries.entries.first;
      await inner.put(first.key, first.value);
      throw StateError('copy interrupted');
    }
    await inner.putAll(entries);
  }

  @override
  Future<void> deleteAll(Iterable<dynamic> keys) async {
    if (!failed && !failCopy) {
      failed = true;
      await inner.delete(keys.first);
      throw StateError('delete interrupted');
    }
    await inner.deleteAll(keys);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

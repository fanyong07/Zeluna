import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/network/network_http_client.dart';
import '../core/network/network_security.dart';
import '../core/serial_queue.dart';
import '../domain/anime_models.dart';
import '../sync/cloud_sync_transport.dart';
import 'local_account_repository.dart';

const _defaultZelunaBackendUrl = String.fromEnvironment(
  'ZELUNA_BACKEND_URL',
  defaultValue: 'https://api.zeluna.top',
);
const defaultCloudAccountBaseUrl = String.fromEnvironment(
  'ZELUNA_ACCOUNT_URL',
  defaultValue: _defaultZelunaBackendUrl,
);

String get _deviceName => kIsWeb
    ? 'Web'
    : switch (defaultTargetPlatform) {
        TargetPlatform.windows => 'Windows',
        TargetPlatform.android => 'Android',
        TargetPlatform.iOS => 'iOS',
        TargetPlatform.macOS => 'macOS',
        TargetPlatform.linux => 'Linux',
        TargetPlatform.fuchsia => 'Fuchsia',
      };

String get _platformName => kIsWeb ? 'web' : defaultTargetPlatform.name;

/// The controller drains the previous owner and validates local activation
/// before committing the replacement credentials. No secrets leave the store.
typedef CloudSessionHandoff =
    Future<void> Function(LocalAccount account, Future<void> Function() commit);

typedef _Access = ({Object session, String value});

abstract interface class CloudAccountService {
  Future<LocalAccount?> restoreSession(LocalAccount? cachedAccount);

  Future<void> requestRegistrationCode(String email);

  Future<void> requestPasswordResetCode(String email);

  Future<LocalAccount> register({
    CloudSessionHandoff? handoff,
    required String email,
    required String nickname,
    required String password,
    required String verificationCode,
  });

  Future<LocalAccount> login({
    required String email,
    required String password,
    CloudSessionHandoff? handoff,
  });

  Future<void> logout();

  Future<LocalAccount> updateNickname(String nickname);

  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
  });

  Future<void> verifyPassword(String password);

  Future<Uint8List> exportAccountData();

  Future<AccountDeletionSchedule> requestAccountDeletion(String password);

  Future<void> cancelAccountDeletion({
    required String email,
    required String password,
  });

  Future<void> resetPassword({
    required String email,
    required String verificationCode,
    required String newPassword,
  });
}

abstract interface class CloudDanmakuService {
  Future<DanmakuComment> createDanmaku({
    required String subjectKey,
    required String episodeKey,
    required Duration time,
    required DanmakuMode mode,
    required int color,
    required String text,
  });

  Future<void> deleteDanmaku(String commentId);
}

abstract interface class CloudAccountTokenStore {
  Future<String?> read();

  Future<void> write(String token);

  Future<void> delete();
}

class CloudAccountCredentials {
  const CloudAccountCredentials({
    required this.accessToken,
    this.refreshToken,
    this.sessionId,
    this.deviceId,
    this.deviceName,
    this.platform,
    this.accessExpiresAt,
    this.refreshExpiresAt,
  });

  final String accessToken;
  final String? refreshToken;
  final String? sessionId;
  final String? deviceId;
  final String? deviceName;
  final String? platform;
  final DateTime? accessExpiresAt;
  final DateTime? refreshExpiresAt;
}

abstract interface class CloudAccountCredentialStore {
  Future<CloudAccountCredentials?> readCredentials();

  Future<void> writeCredentials(CloudAccountCredentials credentials);
}

class SecureCloudAccountTokenStore
    implements CloudAccountTokenStore, CloudAccountCredentialStore {
  SecureCloudAccountTokenStore({FlutterSecureStorage? storage})
    : _platform = _PlatformCredentials(storage ?? const FlutterSecureStorage());

  // Direct use and repository operations share a single boundary, including
  // different wrappers around the same platform store.
  final _PlatformCredentials _platform;
  static final _queues = Expando<SerialQueue>();
  late final _queue = _queues[_platform._storage] ??= SerialQueue();

  @override
  Future<String?> read() => _queue.run(_platform.read);
  @override
  Future<CloudAccountCredentials?> readCredentials() =>
      _queue.run(_platform.readCredentials);
  @override
  Future<void> write(String token) => _queue.run(() => _platform.write(token));
  @override
  Future<void> writeCredentials(CloudAccountCredentials credentials) =>
      _queue.run(() => _platform.writeCredentials(credentials));
  @override
  Future<void> delete() => _queue.run(_platform.delete);

  Future<String> readOrCreateDeviceId() => _platform.readOrCreateDeviceId();
}

final class _PlatformCredentials
    implements CloudAccountTokenStore, CloudAccountCredentialStore {
  _PlatformCredentials(this._storage);

  // A non-secret commit marker covers the existing v1/v2 fields.
  // Successful sign-ins remain readable by earlier clients.
  static const _stateKey = 'zeluna.cloud.account.write-state.v1';
  static const _key = 'zeluna.cloud.account.token.v1';
  static const _accessKey = 'zeluna.cloud.account.access.v2';
  static const _refreshKey = 'zeluna.cloud.account.refresh.v2';
  static const _sessionKey = 'zeluna.cloud.account.session.v2';
  static const _deviceKey = 'zeluna.cloud.account.device.v2';
  static const _deviceNameKey = 'zeluna.cloud.account.device-name.v2';
  static const _platformKey = 'zeluna.cloud.account.platform.v2';
  static const _accessExpiryKey = 'zeluna.cloud.account.access-expiry.v2';
  static const _refreshExpiryKey = 'zeluna.cloud.account.refresh-expiry.v2';
  final FlutterSecureStorage _storage;

  Future<String?> _read(String key) =>
      _storage.read(key: key).timeout(const Duration(seconds: 2));

  Future<void> _safeDelete(String key) async {
    try {
      // A timeout cannot cancel an in-flight native mutation. Keep our queue
      // slot until deletion actually settles, even if the caller stops waiting.
      await _storage.delete(key: key);
    } on Object {
      // Ignore Android KeyStore / ROM secure-storage deletion failures.
    }
  }

  @override
  Future<String?> read() async =>
      (await _restore(accessOnly: true))?.accessToken;

  @override
  Future<void> write(String token) =>
      writeCredentials(CloudAccountCredentials(accessToken: token));

  @override
  Future<void> delete({void Function()? onSignedOut}) async {
    try {
      await _storage.write(key: _stateKey, value: 'signedOut');
      onSignedOut?.call();
    } finally {
      for (final key in [
        _key,
        _accessKey,
        _refreshKey,
        _sessionKey,
        _deviceNameKey,
        _platformKey,
        _accessExpiryKey,
        _refreshExpiryKey,
      ]) {
        await _safeDelete(key);
      }
    }
  }

  @override
  Future<CloudAccountCredentials?> readCredentials() =>
      _restore(accessOnly: false);

  Future<CloudAccountCredentials?> _restore({
    required bool accessOnly,
    bool requireRead = false,
    bool retireBrokenLegacy = false,
  }) async {
    try {
      final state = await _read(_stateKey);
      if (state != null && state != 'legacy' && state != 'committed') {
        return null;
      }
      final modern = (await _read(_accessKey))?.trim() ?? '';
      if (modern.isEmpty) {
        if (state == 'committed') return null;
        final String legacy;
        try {
          legacy = (await _read(_key))?.trim() ?? '';
        } on Object {
          if (!retireBrokenLegacy) rethrow;
          // Explicit sign-out on a legacy-only installation. The marker and
          // the modern access slot were both checked under the storage lock.
          // Limit removal to v1 and propagate a failure to the caller.
          await _storage.delete(key: _key);
          return null;
        }
        // v1 never owned a refresh secret. Orphaned v2 fields cannot be
        // paired with an older access token.
        return legacy.isEmpty
            ? null
            : CloudAccountCredentials(accessToken: legacy);
      }
      if (accessOnly) return CloudAccountCredentials(accessToken: modern);
      return CloudAccountCredentials(
        accessToken: modern,
        refreshToken: (await _read(_refreshKey))?.trim(),
        sessionId: await _read(_sessionKey),
        deviceId: await _read(_deviceKey),
        deviceName: await _read(_deviceNameKey),
        platform: await _read(_platformKey),
        accessExpiresAt: _readDate(await _read(_accessExpiryKey)),
        refreshExpiresAt: _readDate(await _read(_refreshExpiryKey)),
      );
    } on Object {
      // A failed read is not evidence that the field was absent.
      if (requireRead) {
        throw const AccountException('登录状态暂时无法确认，请稍后重试');
      }
      return null;
    }
  }

  @override
  Future<void> writeCredentials(CloudAccountCredentials credentials) async {
    final next = {
      _key: credentials.accessToken,
      _accessKey: credentials.accessToken,
      _sessionKey: credentials.sessionId ?? '',
      if (credentials.deviceId?.trim().isNotEmpty == true)
        _deviceKey: credentials.deviceId!,
      _deviceNameKey: credentials.deviceName ?? '',
      _platformKey: credentials.platform ?? '',
      _accessExpiryKey:
          credentials.accessExpiresAt?.millisecondsSinceEpoch.toString() ?? '',
      _refreshExpiryKey:
          credentials.refreshExpiresAt?.millisecondsSinceEpoch.toString() ?? '',
      _refreshKey: credentials.refreshToken ?? '',
    };
    final state = await _read(_stateKey);
    final previous = {for (final key in next.keys) key: await _read(key) ?? ''};
    Future<void> replace(Map<String, String> fields, String marker) async {
      // Keep compatibility readers from ever pairing A's refresh with B's
      // access. Refresh is always restored last, including during rollback.
      await _storage.write(key: _refreshKey, value: '');
      for (final entry in fields.entries) {
        await _storage.write(key: entry.key, value: entry.value);
      }
      await _storage.write(key: _stateKey, value: marker);
    }

    await _storage.write(key: _stateKey, value: 'writing');
    try {
      await replace(next, 'committed');
    } catch (_) {
      // If rollback itself fails or the process stops, the marker prevents
      // this client from restoring a partially written login on restart.
      await replace(previous, state ?? 'legacy');
      rethrow;
    }
  }

  Future<String> readOrCreateDeviceId() async {
    final existing = (await _storage.read(key: _deviceKey))?.trim() ?? '';
    if (RegExp(r'^[a-f0-9]{32}$').hasMatch(existing)) return existing;
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    final deviceId = bytes
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    await _storage.write(key: _deviceKey, value: deviceId);
    return deviceId;
  }

  DateTime? _readDate(String? value) {
    final milliseconds = int.tryParse(value?.trim() ?? '');
    if (milliseconds == null || milliseconds <= 0) return null;
    try {
      return DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
    } on Object {
      return null;
    }
  }
}

class AccountDeletionSchedule {
  const AccountDeletionSchedule({
    required this.requestedAt,
    required this.dueAt,
  });

  final DateTime requestedAt;
  final DateTime dueAt;
}

class AccountDeletionPendingException extends AccountException {
  const AccountDeletionPendingException({
    required String message,
    required this.dueAt,
    required this.canCancel,
  }) : super(message);

  final DateTime dueAt;
  final bool canCancel;
}

class CloudAccountRepository
    implements CloudAccountService, CloudDanmakuService, CloudSyncTransport {
  CloudAccountRepository({
    String baseUrl = defaultCloudAccountBaseUrl,
    http.Client? client,
    CloudAccountTokenStore? tokenStore,
    this.requestTimeout = const Duration(seconds: 12),
  }) : _baseUri = _normalizeBaseUrl(baseUrl),
       _client = createNetworkHttpClient(
         NetworkRequestPolicy.forService(NetworkServiceKind.accountBackend),
         borrowed: client,
       ),
       _storage = tokenStore ?? SecureCloudAccountTokenStore();

  final Uri _baseUri;
  final http.Client _client;
  final CloudAccountTokenStore _storage;
  late final CloudAccountTokenStore _tokenStore =
      _storage is SecureCloudAccountTokenStore ? _storage._platform : _storage;
  final Duration requestTimeout;
  // Capture the owner before asynchronous reads. Serialize storage only,
  // never the network, so a delayed response cannot block the next login.
  late final _credentials = _storage is SecureCloudAccountTokenStore
      ? _storage._queue
      : SerialQueue();
  String? _verifiedAccountId;
  Object _session = Object();
  String? _sessionAccess;
  ({String? id})? _localOwner;
  Future<LocalAccount?>? _restoring;
  Future<String?>? _refreshInFlight;

  // Local data may be available before the network has confirmed its owner.
  // A late restore may verify a credential, but cannot select a local library.
  void selectLocalAccount(String? id) => _localOwner = (id: id);

  void _newSession({String? accountId, String? access}) {
    _verifiedAccountId = accountId;
    _session = Object();
    _sessionAccess = access;
    _restoring = null;
    _refreshInFlight = null;
    _episodeContextSupported = null;
  }

  void _requireCurrent(_Access access) {
    if (access.session != _session) {
      throw const AccountException('账号已切换，请重试');
    }
  }

  Future<void> _retire(
    Object owner, {
    String? rejectedAccess,
    bool explicitLogout = false,
  }) {
    if (owner != _session) return Future.value();
    var signedOut = false;
    return _credentials
        .run(() async {
          if (owner != _session) return;
          final store = _tokenStore;
          final access = _sessionAccess;
          // A newer refresh may have committed during the retried request.
          // Recheck inside the same queue as the credential write.
          if (rejectedAccess != null && rejectedAccess != access) {
            throw const AccountException('登录状态已更新，请重试');
          }
          // Only remove the session we actually observed. A concurrent login
          // may have committed while the logout request was in flight.
          final stored = store is _PlatformCredentials
              ? (await store._restore(
                  accessOnly: true,
                  requireRead: true,
                  retireBrokenLegacy: explicitLogout && access == null,
                ))?.accessToken
              : (await store.read())?.trim();
          if ((access == null && stored != null) ||
              (stored == null &&
                  access != null &&
                  store is! _PlatformCredentials)) {
            throw const AccountException('登录状态暂时无法确认，请稍后重试');
          }
          final otherOwner =
              _localOwner != null &&
              _verifiedAccountId != null &&
              _verifiedAccountId != _localOwner?.id;
          // A stale offline view cannot truthfully claim the verified
          // account signed out or use its credential to perform that action.
          if (explicitLogout && otherOwner) {
            throw const AccountException('登录账号已变化，请重新登录后再退出');
          }
          _newSession();
          if (otherOwner || stored == null || stored != access) return;
          if (store is _PlatformCredentials) {
            await store.delete(onSignedOut: () => signedOut = true);
          } else {
            await store.delete();
          }
        })
        .timeout(
          const Duration(seconds: 2),
          onTimeout: () {
            // Only cleanup may outlive a successful sign-out. The queue remains
            // occupied until the native operation completes in either case.
            if (!signedOut) {
              throw const AccountException('退出状态尚未保存，请稍后重试');
            }
          },
        );
  }

  Future<String?> officialDanmakuToken(String accountId) async {
    if (_verifiedAccountId != accountId) return null;
    final access = await _accountToken();
    return access != null &&
            access.session == _session &&
            _verifiedAccountId == accountId
        ? access.value
        : null;
  }

  CloudAccountCredentialStore? get _credentialStore =>
      _tokenStore is CloudAccountCredentialStore
      ? _tokenStore as CloudAccountCredentialStore
      : null;

  @override
  Future<LocalAccount?> restoreSession(LocalAccount? cachedAccount) {
    final pending = _restore(cachedAccount);
    _restoring = pending;
    return pending.whenComplete(() {
      if (identical(_restoring, pending)) _restoring = null;
    });
  }

  Future<LocalAccount?> _restore(LocalAccount? cachedAccount) async {
    final token = await _readToken();
    if (token == null) return null;
    try {
      final response = await _send('GET', 'me', token: token);
      // A 401 was already checked against the exact rejected token by _send.
      if (response.statusCode == 401) return null;
      if (response.statusCode == 410 || response.statusCode == 423) {
        await _retire(token.session);
        return null;
      }
      final body = _decodeSuccess(response);
      final account = _accountFrom(body['user']);
      _requireCurrent(token);
      _verifiedAccountId = account.id;
      return account;
    } on TimeoutException {
      return cachedAccount;
    } on http.ClientException {
      return cachedAccount;
    } on NetworkSecurityException {
      return cachedAccount;
    } on FormatException {
      return cachedAccount;
    } on AccountException {
      return cachedAccount;
    }
  }

  @override
  Future<void> requestRegistrationCode(String email) =>
      _requestCode(email, 'register');

  @override
  Future<void> requestPasswordResetCode(String email) =>
      _requestCode(email, 'reset_password');

  Future<void> _requestCode(String email, String purpose) async {
    final response = await _post(
      'code',
      body: {'email': _validateEmail(email), 'purpose': purpose},
    );
    _decodeSuccess(response);
  }

  @override
  Future<LocalAccount> register({
    CloudSessionHandoff? handoff,
    required String email,
    required String nickname,
    required String password,
    required String verificationCode,
  }) async {
    final device = await _deviceMetadata();
    final response = await _post(
      'register',
      body: {
        'email': _validateEmail(email),
        'nickname': _validateNickname(nickname),
        'password': _validatePassword(password),
        'code': _validateCode(verificationCode),
        ...device,
      },
    );
    return _persistSession(_decodeSuccess(response), handoff);
  }

  @override
  Future<LocalAccount> login({
    required String email,
    required String password,
    CloudSessionHandoff? handoff,
  }) async {
    final device = await _deviceMetadata();
    final response = await _post(
      'login',
      body: {'email': _validateEmail(email), 'password': password, ...device},
    );
    return _persistSession(_decodeSuccess(response), handoff);
  }

  @override
  Future<void> logout() async {
    final owner = _session;
    try {
      final token = await _accountToken();
      if (token != null) {
        await _post('logout', token: token);
      }
    } on Object {
      // Signing out locally must remain possible when the network is down.
    } finally {
      await _retire(owner, explicitLogout: true);
    }
  }

  @override
  Future<LocalAccount> updateNickname(String nickname) async {
    final token = await _requiredToken();
    final response = await _send(
      'PATCH',
      'profile',
      token: token,
      body: {'nickname': _validateNickname(nickname)},
    );
    final body = _decodeSuccess(response);
    return _accountFrom(body['user']);
  }

  @override
  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    final token = await _requiredToken();
    final response = await _post(
      'password',
      token: token,
      body: {
        'current_password': currentPassword,
        'new_password': _validatePassword(newPassword),
      },
    );
    _decodeSuccess(response);
  }

  @override
  Future<void> verifyPassword(String password) async {
    final token = await _requiredToken();
    final response = await _post(
      'password/verify',
      token: token,
      body: {'password': password},
    );
    _decodeSuccess(response);
  }

  @override
  Future<Uint8List> exportAccountData() async {
    final token = await _requiredToken();
    final response = await _send(
      'GET',
      'privacy/export',
      token: token,
      maxResponseBytes: accountBackendExportMaxResponseBytes,
    );
    final body = _decodeSuccess(response);
    if (body['schema_version'] != 1 || body['account'] is! Map) {
      throw const AccountException('账号数据导出失败，请稍后重试');
    }
    return Uint8List.fromList(response.bodyBytes);
  }

  @override
  Future<AccountDeletionSchedule> requestAccountDeletion(
    String password,
  ) async {
    final token = await _requiredToken();
    final response = await _post(
      'privacy/deletion',
      token: token,
      body: {'password': password},
    );
    final body = _decodeSuccess(response);
    final requestedAt = _dateTimeFromSeconds(body['deletion_requested_at']);
    final dueAt = _dateTimeFromSeconds(body['deletion_due_at']);
    if (body['status'] != 'pending' ||
        requestedAt == null ||
        dueAt == null ||
        !dueAt.isAfter(requestedAt)) {
      throw const AccountException('删除申请没有提交成功，请稍后重试');
    }
    try {
      await _retire(token.session);
    } catch (_) {
      // The server already revoked every session. A stale local token is inert.
    }
    return AccountDeletionSchedule(requestedAt: requestedAt, dueAt: dueAt);
  }

  @override
  Future<void> cancelAccountDeletion({
    required String email,
    required String password,
  }) async {
    final response = await _post(
      'privacy/deletion/cancel',
      body: {'email': _validateEmail(email), 'password': password},
    );
    _decodeSuccess(response);
  }

  @override
  Future<void> resetPassword({
    required String email,
    required String verificationCode,
    required String newPassword,
  }) async {
    final response = await _post(
      'password/reset',
      body: {
        'email': _validateEmail(email),
        'code': _validateCode(verificationCode),
        'new_password': _validatePassword(newPassword),
      },
    );
    _decodeSuccess(response);
  }

  @override
  Future<DanmakuComment> createDanmaku({
    required String subjectKey,
    required String episodeKey,
    required Duration time,
    required DanmakuMode mode,
    required int color,
    required String text,
  }) async {
    final token = await _requiredToken();
    final response = await _send(
      'POST',
      '',
      token: token,
      uri: _api('v3/danmaku'),
      body: {
        'subject_key': subjectKey,
        'episode_key': episodeKey,
        'time_seconds': time.inMilliseconds / 1000,
        'mode': switch (mode) {
          DanmakuMode.top => 'top',
          DanmakuMode.bottom => 'bottom',
          _ => 'scroll',
        },
        'color': color,
        'text': text.trim(),
      },
    );
    return _danmakuCommentFrom(_decodeSuccess(response));
  }

  @override
  Future<void> deleteDanmaku(String commentId) async {
    final normalized = commentId.trim().replaceFirst('zeluna-', '');
    if (!RegExp(r'^\d+$').hasMatch(normalized)) {
      throw const AccountException('这条弹幕已经不存在了');
    }
    final token = await _requiredToken();
    final response = await _send(
      'DELETE',
      '',
      token: token,
      uri: _api('v3/danmaku/$normalized'),
    );
    _decodeSuccess(response);
  }

  Future<LocalAccount> _persistSession(
    Map<String, dynamic> body,
    CloudSessionHandoff? handoff,
  ) async {
    final account = _accountFrom(body['user']);
    final credentials = _parseCredentials(body);
    Future<void> commit() => _credentials.run(() async {
      try {
        await _writeCredentials(credentials);
        _newSession(accountId: account.id, access: credentials.accessToken);
      } catch (_) {
        throw const AccountException('登录信息保存失败，请重启应用后重试');
      }
    });
    if (handoff == null) {
      await commit();
    } else {
      await handoff(account, commit);
    }
    return account;
  }

  CloudAccountCredentials _parseCredentials(Map<String, dynamic> body) {
    final token = body['access_token']?.toString().trim() ?? '';
    final refresh = body['refresh_token']?.toString().trim();
    if (token.isEmpty ||
        (_credentialStore != null && (refresh == null || refresh.isEmpty))) {
      throw const AccountException('登录没有完成，请重试');
    }
    final session = body['session'];
    final fields = session is Map ? session : const {};
    return CloudAccountCredentials(
      accessToken: token,
      refreshToken: refresh,
      sessionId: fields['session_id']?.toString(),
      deviceId: fields['device_id']?.toString(),
      deviceName: fields['device_name']?.toString(),
      platform: fields['platform']?.toString(),
      accessExpiresAt: _dateTimeFromSeconds(fields['access_expires_at']),
      refreshExpiresAt: _dateTimeFromSeconds(fields['refresh_expires_at']),
    );
  }

  Future<void> _writeCredentials(CloudAccountCredentials credentials) =>
      _credentialStore?.writeCredentials(credentials) ??
      _tokenStore.write(credentials.accessToken);

  // Session and sync payloads must be objects. Ordinary account actions
  // also permit an empty response or another well-formed JSON value.
  Map<String, dynamic> _decodeJsonBody(
    http.Response response, {
    bool requireObject = true,
  }) {
    try {
      if (response.bodyBytes.isNotEmpty) {
        final decoded = jsonDecode(utf8.decode(response.bodyBytes));
        if (decoded is Map) return decoded.cast<String, dynamic>();
      }
      if (!requireObject) return const {};
    } on Object {
      // Empty required body, invalid UTF-8, and malformed JSON fail alike.
    }
    throw const AccountException('账号服务暂时无法使用，请稍后重试');
  }

  Future<http.Response> _post(
    String path, {
    Map<String, Object?>? body,
    _Access? token,
  }) => _send('POST', path, body: body, token: token);

  Future<String?> _refreshSingleFlight(_Access failedAccessToken) {
    _requireCurrent(failedAccessToken);
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    final future = _refresh(failedAccessToken);
    _refreshInFlight = future;
    return future.whenComplete(() {
      if (identical(_refreshInFlight, future)) _refreshInFlight = null;
    });
  }

  Future<String?> _refresh(_Access failed) async {
    final credentials = await _credentials.run(() {
      _requireCurrent(failed);
      return _readCredentials();
    });
    _requireCurrent(failed);
    if (_credentialStore != null && credentials == null) {
      throw const AccountException('登录信息暂时无法读取，请稍后再试');
    }
    final refreshToken = credentials?.refreshToken?.trim() ?? '';
    if (credentials == null || refreshToken.isEmpty) return null;
    if (credentials.accessToken != failed.value) {
      // Only a rotation we committed in this session can authorize replay.
      if (credentials.accessToken == _sessionAccess) return _sessionAccess;
      throw const AccountException('账号已切换，请重试');
    }
    final response = await _sendRaw(
      'POST',
      'refresh',
      body: {'refresh_token': refreshToken},
    );
    _requireCurrent(failed);
    if (response.statusCode == 401 || response.statusCode == 403) return null;
    final body = _decodeSuccess(response);
    final next = _parseCredentials(body);
    final expected = _verifiedAccountId ?? _localOwner?.id;
    if (expected != null) {
      // Older clients could stop between writing the access and refresh
      // fields. Check the replacement before persisting or replaying data.
      final user =
          body['user'] ??
          _decodeSuccess(
            await _sendRaw('GET', 'me', token: next.accessToken),
          )['user'];
      _requireCurrent(failed);
      if (user is! Map || user['id']?.toString().trim() != expected) {
        throw const AccountException('登录账号已变更，请重新登录');
      }
    }
    return _credentials.run(() async {
      _requireCurrent(failed);
      final current = await _readCredentials();
      if (current?.accessToken != failed.value ||
          current?.refreshToken != credentials.refreshToken) {
        throw const AccountException('登录状态已变更，请重新登录');
      }
      await _writeCredentials(next);
      return _sessionAccess = next.accessToken;
    });
  }

  Future<http.Response> _send(
    String method,
    String path, {
    Map<String, Object?>? body,
    _Access? token,
    Uri? uri,
    int maxResponseBytes = accountBackendDefaultMaxResponseBytes,
    bool sync = false,
  }) async {
    Future<http.Response> send(String? value) => _sendRaw(
      method,
      path,
      body: body,
      token: value,
      uri: uri,
      maxResponseBytes: maxResponseBytes,
      sync: sync,
    );
    if (token == null) return send(null);
    _requireCurrent(token);
    var response = await send(token.value);
    _requireCurrent(token);
    if (response.statusCode != 401) return response;
    final refreshed = await _refreshSingleFlight(token);
    _requireCurrent(token);
    if (refreshed != null && refreshed != token.value) {
      response = await send(refreshed);
      _requireCurrent(token);
    }
    if (response.statusCode == 401) {
      await _retire(token.session, rejectedAccess: refreshed ?? token.value);
    }
    return response;
  }

  Future<http.Response> _sendRaw(
    String method,
    String path, {
    Map<String, Object?>? body,
    String? token,
    Uri? uri,
    int maxResponseBytes = accountBackendDefaultMaxResponseBytes,
    bool sync = false,
  }) async {
    try {
      final request = http.Request(method, uri ?? _endpoint(path));
      request.headers.addAll({
        'Accept': 'application/json',
        if (sync) 'X-Zeluna-Sync': 'bounded-v1',
        if (sync) 'X-Zeluna-Sync-Context': '1',
        if (body != null) 'Content-Type': 'application/json; charset=utf-8',
        if (token != null) 'Authorization': 'Bearer $token',
      });
      if (body != null) {
        request.body = jsonEncode(body);
        if (sync && request.bodyBytes.length > maxResponseBytes) {
          throw const CloudSyncPageTooLarge();
        }
      }
      final streamed = await _client.send(request).timeout(requestTimeout);
      final declaredLength = streamed.contentLength;
      if (declaredLength != null && declaredLength > maxResponseBytes) {
        throw const _ResponseTooLarge();
      }
      final responseBytes = await _readBoundedBytes(
        streamed.stream,
        maxResponseBytes: maxResponseBytes,
      ).timeout(requestTimeout);
      return http.Response.bytes(
        responseBytes,
        streamed.statusCode,
        headers: streamed.headers,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
        request: streamed.request,
      );
    } on TimeoutException {
      throw const AccountException('连接账号服务器超时，请检查网络后重试');
    } on http.ClientException {
      throw const AccountException('无法连接账号服务器，请检查网络后重试');
    } on NetworkSecurityException {
      throw const AccountException('网络连接不安全，请检查网络后重试');
    }
  }

  Map<String, dynamic> _decodeSuccess(http.Response response) {
    final body = _decodeJsonBody(response, requireObject: false);
    if (response.statusCode >= 200 && response.statusCode < 300) return body;
    final detail = body['detail'];
    if (detail is Map) {
      final detailMap = detail.cast<Object?, Object?>();
      final code = detailMap['code']?.toString();
      if (code == 'account_deletion_pending' ||
          code == 'account_deletion_finalizing') {
        final dueAt = _dateTimeFromSeconds(detailMap['deletion_due_at']);
        if (dueAt != null) {
          throw AccountDeletionPendingException(
            message: detailMap['message']?.toString().trim().isNotEmpty == true
                ? detailMap['message'].toString().trim()
                : '账号正在删除流程中',
            dueAt: dueAt,
            canCancel: code == 'account_deletion_pending',
          );
        }
      }
    }
    final message = detail is String && detail.trim().isNotEmpty
        ? detail.trim()
        : switch (response.statusCode) {
            429 => '操作太频繁，请稍后再试',
            503 => '邮箱服务暂不可用，请稍后再试',
            _ => '账号操作没有完成，请稍后重试',
          };
    throw AccountException(message);
  }

  LocalAccount _accountFrom(Object? value) {
    if (value is! Map) throw const AccountException('账号信息读取失败，请稍后重试');
    final json = value.cast<Object?, Object?>();
    final id = json['id']?.toString().trim() ?? '';
    final email = json['email']?.toString().trim().toLowerCase() ?? '';
    final nickname = json['nickname']?.toString().trim() ?? '';
    if (id.isEmpty || email.isEmpty || nickname.isEmpty) {
      throw const AccountException('账号信息读取失败，请稍后重试');
    }
    final now = DateTime.now().toUtc();
    DateTime timestamp(Object? value) => value is num
        ? DateTime.fromMillisecondsSinceEpoch(
            (value.toDouble() * 1000).round(),
            isUtc: true,
          )
        : now;
    return LocalAccount(
      id: id,
      email: email,
      nickname: nickname,
      createdAt: timestamp(json['created_at']),
      lastLoginAt: timestamp(json['updated_at']),
      cloudAuthenticated: true,
    );
  }

  Future<Map<String, String>> _deviceMetadata() async {
    final store = _storage;
    if (store is! SecureCloudAccountTokenStore) return const {};
    final deviceId = await store.readOrCreateDeviceId();
    return {
      'device_id': deviceId,
      'device_name': _deviceName,
      'platform': _platformName,
    };
  }

  Future<CloudAccountCredentials?> _readCredentials() async {
    final store = _credentialStore;
    if (store == null) return null;
    try {
      return await store.readCredentials();
    } catch (_) {
      return null;
    }
  }

  Future<_Access?> _readToken() {
    final owner = _session;
    return _credentials.run(() async {
      if (owner != _session) return null;
      try {
        final value = (await _tokenStore.read())?.trim() ?? '';
        if (value.isEmpty) return null;
        // Never inherit credentials written outside this session, even if a
        // different repository shares the same platform storage.
        _sessionAccess ??= value;
        if (_sessionAccess != value) return null;
        return (session: owner, value: value);
      } catch (_) {
        return null;
      }
    });
  }

  Future<_Access?> _accountToken() async {
    final local = _localOwner;
    if (local != null) {
      if (local.id == null) return null;
      final session = _session;
      if (_verifiedAccountId == null) {
        // Reuse a slow startup check. If startup was offline, retry on the
        // next online operation without sending any cached user's data.
        await (_restoring ?? restoreSession(null));
        if (session != _session || local != _localOwner) return null;
        if (_verifiedAccountId == null) {
          throw const AccountException('暂时无法确认登录账号，请稍后重试');
        }
      }
      if (_verifiedAccountId != local.id) return null;
    }
    return _readToken();
  }

  Future<_Access> _requiredToken() async {
    final token = await _accountToken();
    if (token == null) throw const AccountException('登录状态已失效，请重新登录');
    return token;
  }

  Uri _endpoint(String path) => _api('v1/auth/$path');
  Uri _syncEndpoint(String path) => _api('v1/sync/$path');

  Uri _api(String path) => _baseUri.replace(
    pathSegments: [
      ..._baseUri.pathSegments.where((segment) => segment.isNotEmpty),
      'api',
      ...path.split('/').where((segment) => segment.isNotEmpty),
    ],
  );

  DanmakuComment _danmakuCommentFrom(Map<String, dynamic> json) {
    final id = json['id']?.toString().trim() ?? '';
    final text = json['text']?.toString().trim() ?? '';
    final seconds = switch (json['time_seconds']) {
      final num value => value.toDouble(),
      _ => null,
    };
    final color = switch (json['color']) {
      final num value => value.toInt(),
      _ => null,
    };
    if (id.isEmpty ||
        text.isEmpty ||
        seconds == null ||
        !seconds.isFinite ||
        seconds < 0 ||
        color == null ||
        color < 0 ||
        color > 0xFFFFFF) {
      throw const AccountException('弹幕加载失败，请稍后重试');
    }
    final author = json['author'];
    final authorMap = author is Map
        ? author.cast<Object?, Object?>()
        : const <Object?, Object?>{};
    return DanmakuComment(
      id: 'zeluna-$id',
      provider: 'Zeluna',
      time: Duration(milliseconds: (seconds * 1000).round()),
      mode: switch (json['mode']?.toString()) {
        'top' => DanmakuMode.top,
        'bottom' => DanmakuMode.bottom,
        _ => DanmakuMode.scroll,
      },
      color: color,
      text: text,
      authorName: authorMap['display_name']?.toString().trim() ?? '',
      isMine: authorMap['is_mine'] == true,
    );
  }

  bool? _episodeContextSupported;

  @override
  Future<CloudSyncPushResult> push(List<CloudSyncMutation> mutations) async {
    if (mutations.isEmpty || mutations.length > 100) {
      throw const CloudSyncProtocolException();
    }
    final contexts = {
      if (_episodeContextSupported != false)
        for (final item in mutations)
          if (item.episodeContext != null) item.mutationId: item.episodeContext,
    };
    final response = await _sendSync(
      'POST',
      _syncEndpoint(contexts.isEmpty ? 'push' : 'push-context'),
      body: {
        'mutations': mutations.map((item) => item.toWireJson()).toList(),
        if (contexts.isNotEmpty) 'episodeContexts': contexts,
      },
    );
    return _decodeSync(response, CloudSyncPushResult.fromJson);
  }

  @override
  Future<CloudSyncPullResult> pull({
    required int afterRevision,
    int limit = 200,
  }) async {
    if (afterRevision < 0 || limit < 1 || limit > 500) {
      throw const CloudSyncProtocolException();
    }
    final endpoint = _syncEndpoint('pull').replace(
      queryParameters: {'after_revision': '$afterRevision', 'limit': '$limit'},
    );
    final response = await _sendSync('GET', endpoint);
    final page = _decodeSync(response, CloudSyncPullResult.fromJson);
    _episodeContextSupported = response.headers['x-zeluna-sync-context'] == '1';
    return page;
  }

  Future<http.Response> _sendSync(
    String method,
    Uri uri, {
    Map<String, Object?>? body,
  }) async {
    try {
      final token = await _accountToken();
      if (token == null) throw const CloudSyncAuthenticationException();
      final response = await _send(
        method,
        '',
        body: body,
        token: token,
        uri: uri,
        sync: true,
      );
      if (body != null &&
          body.containsKey('episodeContexts') &&
          (response.statusCode == 404 || response.statusCode == 405)) {
        // Older installations have no context endpoint. Keep the exact v1
        // mutation IDs and never retry with another account's credentials.
        _episodeContextSupported = false;
        if (await _accountToken() != token) {
          throw const CloudSyncUnavailableException();
        }
        return await _send(
          'POST',
          '',
          token: token,
          uri: _syncEndpoint('push'),
          body: {'mutations': body['mutations']},
          sync: true,
        );
      }
      return response;
    } on _ResponseTooLarge {
      throw const CloudSyncPageTooLarge();
    } on AccountException {
      throw const CloudSyncUnavailableException();
    }
  }

  T _decodeSync<T>(
    http.Response response,
    T Function(Map<String, dynamic>) parse,
  ) {
    if (response.statusCode == 413) throw const CloudSyncPageTooLarge();
    if (response.statusCode == 401) {
      throw const CloudSyncAuthenticationException();
    }
    if (response.statusCode == 408 ||
        response.statusCode == 429 ||
        response.statusCode >= 500) {
      throw const CloudSyncUnavailableException();
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw const CloudSyncProtocolException();
    }
    try {
      return parse(_decodeJsonBody(response));
    } on AccountException {
      throw const CloudSyncProtocolException();
    } on FormatException {
      throw const CloudSyncProtocolException();
    }
  }

  void close() => _client.close();
}

DateTime? _dateTimeFromSeconds(Object? value) {
  if (value is! num || !value.isFinite || value <= 0) return null;
  return DateTime.fromMillisecondsSinceEpoch(
    (value.toDouble() * 1000).round(),
    isUtc: true,
  );
}

final class _ResponseTooLarge extends AccountException {
  const _ResponseTooLarge() : super('数据读取失败，请稍后重试');
}

Future<Uint8List> _readBoundedBytes(
  Stream<List<int>> stream, {
  required int maxResponseBytes,
}) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > maxResponseBytes) {
      throw const _ResponseTooLarge();
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

Uri _normalizeBaseUrl(String value) {
  final uri = Uri.tryParse(value.trim());
  if (uri == null ||
      !uri.hasAuthority ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.query.isNotEmpty ||
      uri.fragment.isNotEmpty) {
    throw ArgumentError.value(value, 'baseUrl', '必须是完整的 HTTPS 地址');
  }
  NetworkRequestPolicy.forService(
    NetworkServiceKind.accountBackend,
  ).ensureUriAllowed(uri);
  return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
}

String _validateEmail(String value) {
  final email = value.trim().toLowerCase();
  final at = email.indexOf('@');
  if (email.length > 254 ||
      at <= 0 ||
      at == email.length - 1 ||
      !email.substring(at).contains('.')) {
    throw const AccountException('请输入有效的邮箱地址');
  }
  return email;
}

String _validateNickname(String value) {
  final nickname = value.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (nickname.length < 2 || nickname.length > 40) {
    throw const AccountException('昵称需要 2 到 40 个字符');
  }
  return nickname;
}

String _validatePassword(String value) {
  if (value.length < 8 || value.length > 128) {
    throw const AccountException('密码需要 8 到 128 个字符');
  }
  return value;
}

String _validateCode(String value) {
  final code = value.trim();
  if (!RegExp(r'^\d{6}$').hasMatch(code)) {
    throw const AccountException('请输入邮件中的 6 位验证码');
  }
  return code;
}

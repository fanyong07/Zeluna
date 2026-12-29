import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/serial_queue.dart';
import 'app_update_download.dart';
import 'app_update_models.dart';
import 'app_update_platform.dart';
import 'app_update_repository.dart';
import 'app_update_store.dart';
import 'windows_app_update_platform.dart';

typedef _VerifiedInstaller = ({UpdateRelease release, String path});

enum AppUpdatePhase {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  ready,
  permissionRequired,
  openingInstaller,
  installerOpened,
  failed,
  unsupported,
}

final appUpdateControllerProvider = Provider<AppUpdateController>((ref) {
  final windows = !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  final controller = AppUpdateController(
    supported:
        windows || (!kIsWeb && defaultTargetPlatform == TargetPlatform.android),
    repository: ReleaseAppUpdateRepository(
      targetPlatform: windows ? 'windows' : 'android',
    ),
    downloader: createAppUpdateDownloader(),
    platform: windows
        ? const WindowsAppUpdatePlatform()
        : const AndroidAppUpdatePlatform(),
    store: HiveAppUpdateStore(),
  );
  ref.onDispose(controller.dispose);
  return controller;
});

/// One app-scoped operation survives route changes. Downloads never auto-install;
/// permission returns only restore the explicit Install button.
class AppUpdateController extends ChangeNotifier {
  AppUpdateController({
    required this.supported,
    required AppUpdateRepository repository,
    required AppUpdateDownloader downloader,
    required AppUpdatePlatform platform,
    required AppUpdateStore store,
    DateTime Function()? now,
  }) : _repository = repository,
       _downloader = downloader,
       _platform = platform,
       _store = store,
       _now = now ?? DateTime.now;

  final bool supported;
  final AppUpdateRepository _repository;
  final AppUpdateDownloader _downloader;
  final AppUpdatePlatform _platform;
  final AppUpdateStore _store;
  final DateTime Function() _now;
  AppUpdatePhase phase = AppUpdatePhase.idle;
  InstalledUpdateEnvironment? environment;
  // An offer has no verified bytes. Keep the last good package and its
  // metadata together until the replacement is verified and durably saved.
  _VerifiedInstaller? _installer;
  UpdateRelease? _offer;
  bool _viewingDownload = false;
  UpdateRelease? get release => hasInstaller ? _installer!.release : _offer;
  UpdateRelease? get previousDownload =>
      hasInstaller ? null : _installer?.release;
  UpdateRelease? get newerOffer => hasInstaller ? _offer : null;
  UpdateProgress? progress;
  String? errorMessage;
  bool automaticChecks = false;
  bool _persistedChecks = false;
  DateTime? lastChecked;
  bool _disposed = false;
  bool _awaitingPermission = false;
  bool _permissionDenied = false;
  bool _resuming = false;
  bool _operationActive = false;
  int _settingsGeneration = 0;
  Future<void>? _initialization;
  bool _initialized = false;
  UpdateCancellation? _cancellation;
  int _generation = 0;
  final _writes = SerialQueue();
  DateTime? _lastProgress;

  bool get busy =>
      _operationActive ||
      _resuming ||
      {
        AppUpdatePhase.checking,
        AppUpdatePhase.downloading,
        AppUpdatePhase.verifying,
        AppUpdatePhase.openingInstaller,
      }.contains(phase);
  bool get hasInstaller =>
      _installer != null && (_offer == null || _viewingDownload);
  AppUpdatePhase get _downloadedPhase =>
      _permissionDenied && environment?.canRequestInstallPackages == false
      ? AppUpdatePhase.permissionRequired
      : AppUpdatePhase.ready;
  bool get canCancel =>
      phase == AppUpdatePhase.checking || phase == AppUpdatePhase.downloading;
  bool get initializing =>
      _initialization != null && environment == null && supported;

  Future<void> initialize() {
    if (_disposed || _initialized) return Future<void>.value();
    return _initialization ??= _initialize().whenComplete(() {
      _initialization = null;
    });
  }

  Future<void> _initialize() async {
    if (!supported) {
      phase = AppUpdatePhase.unsupported;
      _initialized = true;
      _notify();
      return;
    }
    try {
      final saved = await _store.read();
      if (_disposed) return;
      automaticChecks = _persistedChecks = saved['automaticChecks'] == true;
      lastChecked = DateTime.tryParse(saved['lastChecked']?.toString() ?? '');
      environment = await _platform.environment();
      if (_disposed) return;
      final pending = saved['pending'];
      if (pending is Map &&
          pending['release'] is Map &&
          pending['path'] is String) {
        try {
          final candidate = UpdateRelease.fromJson(
            Map<String, dynamic>.from(pending['release'] as Map),
          );
          final installedPlatform = environment!.sdkInt == 0
              ? 'windows'
              : 'android';
          if (candidate.platform == installedPlatform &&
              _compatible(candidate) &&
              candidate.isNewerThan(
                environment!.versionName,
                environment!.versionCode,
              )) {
            phase = AppUpdatePhase.verifying;
            _notify();
            await _platform.verify(pending['path'] as String, candidate);
            if (_disposed) return;
            _installer = (release: candidate, path: pending['path'] as String);
            phase = AppUpdatePhase.ready;
          } else if ((installedPlatform == 'android' ||
                  installedPlatform == 'windows') &&
              candidate.platform == installedPlatform &&
              !candidate.isNewerThan(
                environment!.versionName,
                environment!.versionCode,
              )) {
            // Upgrades may kill the old process before it can remove its APK.
            // Delete only our strict filenames in the newly queried native dir.
            await _discardPrivate(pending['path'] as String);
          }
        } catch (_) {
          // Cache eviction, a stale version or a replaced package clears the
          // pending reference. Never delete an arbitrary persisted path.
          _installer = null;
          phase = AppUpdatePhase.idle;
        }
      }
      if (!_disposed) {
        await _persist();
        _initialized = true;
        errorMessage = null;
        if (phase == AppUpdatePhase.failed) phase = AppUpdatePhase.idle;
        _notify();
      }
    } catch (error) {
      if (!_disposed) {
        phase = AppUpdatePhase.failed;
        errorMessage = updateErrorMessage(error);
        _notify();
      }
    }
  }

  bool _compatible(UpdateRelease value) {
    final env = environment;
    if (env == null || env.packageName != appUpdatePackageName) return false;
    if (env.sdkInt == 0) {
      return value.platform == 'windows' && value.artifactKind.isWindows;
    }
    if (value.platform != 'android' ||
        value.artifactKind != UpdateArtifactKind.androidApk) {
      return false;
    }
    return (value.minSdk == null || value.minSdk! <= env.sdkInt) &&
        (value.abis.isEmpty || value.abis.any(env.supportedAbis.contains));
  }

  Future<void> setAutomaticChecks(bool value) async {
    await initialize();
    if (_disposed || !_initialized || !supported) return;
    final own = ++_settingsGeneration;
    automaticChecks = value;
    try {
      await _persist();
    } catch (_) {
      if (!_disposed && own == _settingsGeneration) {
        automaticChecks = _persistedChecks;
        errorMessage = '更新设置保存失败，请稍后重试';
      }
    }
    _notify();
  }

  /// Called on a non-player route; enabled checks run at most once per 24h,
  /// including failures, so startup never loops on an unavailable endpoint.
  Future<void> maybeCheckAutomatically({bool Function()? canCheck}) async {
    await initialize();
    if (canCheck != null && !canCheck()) return;
    if (_disposed ||
        !_initialized ||
        !automaticChecks ||
        busy ||
        _awaitingPermission ||
        phase == AppUpdatePhase.permissionRequired) {
      return;
    }
    final age = lastChecked == null ? null : _now().difference(lastChecked!);
    if (age != null && (age.isNegative || age < const Duration(hours: 24))) {
      return;
    }
    await check();
  }

  Future<void> check() async {
    await initialize();
    if (_disposed || !_initialized || !supported || busy) {
      return;
    }
    final own = ++_generation;
    _operationActive = true;
    final token = _cancellation = UpdateCancellation();
    phase = AppUpdatePhase.checking;
    errorMessage = null;
    progress = null;
    lastChecked = _now();
    _notify();
    try {
      await _persist();
      token.throwIfCancelled();
      final env = await _platform.environment();
      if (!_current(own)) return;
      environment = env;
      if (env.canRequestInstallPackages) _permissionDenied = false;
      bool usable(UpdateRelease item) =>
          _compatible(item) &&
          item.isNewerThan(env.versionName, env.versionCode);
      if (_offer != null && !usable(_offer!)) _offer = null;
      if (_installer != null && !usable(_installer!.release)) {
        _installer = null;
        _awaitingPermission = false;
        await _persist();
      }
      token.throwIfCancelled();
      final candidate = await _repository.check(token);
      token.throwIfCancelled();
      if (!_current(own)) return;
      final cached = _installer?.release;
      _offer = null;
      if (candidate == null ||
          !candidate.isNewerThan(env.versionName, env.versionCode) ||
          (cached != null &&
              !candidate.isNewerThan(cached.version, cached.buildNumber))) {
        phase = cached == null ? AppUpdatePhase.upToDate : _downloadedPhase;
      } else if (!_compatible(candidate)) {
        throw const UpdateFailure('incompatible', '新版本暂不适用于此设备，请等待兼容的安装包');
      } else {
        _offer = candidate;
        _viewingDownload = false;
        _awaitingPermission = false;
        phase = AppUpdatePhase.available;
      }
    } on UpdateCancelled {
      if (_current(own)) _restoreSelection();
    } catch (error) {
      if (_current(own)) _restoreSelection(error);
    } finally {
      if (_current(own)) {
        _cancellation = null;
        _operationActive = false;
        _notify();
      }
    }
  }

  void showPreviousDownload() {
    if (_disposed || busy || previousDownload == null) return;
    _restoreSelection();
    _notify();
  }

  void showNewerOffer() {
    if (_disposed || busy || newerOffer == null) return;
    _viewingDownload = false;
    _awaitingPermission = false;
    errorMessage = null;
    phase = AppUpdatePhase.available;
    _notify();
  }

  void _restoreSelection([Object? error]) {
    progress = null;
    errorMessage = error == null ? null : updateErrorMessage(error);
    if (_installer != null) {
      _viewingDownload = true;
      phase = _downloadedPhase;
    } else if (error != null) {
      phase = AppUpdatePhase.failed;
    } else {
      phase = _offer == null ? AppUpdatePhase.idle : AppUpdatePhase.available;
    }
  }

  Future<void> download() async {
    await initialize();
    final selected = hasInstaller ? null : _offer;
    if (_disposed || !_initialized || !supported || busy || selected == null) {
      return;
    }
    final own = ++_generation;
    _operationActive = true;
    final token = _cancellation = UpdateCancellation();
    phase = AppUpdatePhase.downloading;
    errorMessage = null;
    progress = UpdateProgress(received: 0, total: selected.bytes);
    _lastProgress = null;
    _notify();
    String? downloaded;
    try {
      final directory = await _platform.downloadDirectory();
      token.throwIfCancelled();
      // Space for the archive plus installation staging; this is an early
      // check, not a guarantee about Android's system installation partition.
      if (directory.availableBytes < selected.bytes * 2 + 32 * 1024 * 1024) {
        throw const UpdateFailure('space', '可用空间不足，请清理空间后重试');
      }
      downloaded = await _downloader.download(
        selected,
        directory: directory.path,
        cancellation: token,
        onProgress: (value) {
          if (!_current(own)) return;
          progress = value;
          final now = _now();
          if (_lastProgress == null ||
              now.difference(_lastProgress!) >=
                  const Duration(milliseconds: 200) ||
              value.received == value.total) {
            _lastProgress = now;
            _notify();
          }
        },
      );
      token.throwIfCancelled();
      if (!_current(own)) return;
      phase = AppUpdatePhase.verifying;
      _notify();
      await _platform.verify(downloaded, selected);
      if (!_current(own)) return;
      await _persist(replacement: (release: selected, path: downloaded));
      if (!_current(own)) return;
      phase = AppUpdatePhase.ready;
    } on UpdateCancelled {
      if (_current(own)) _restoreSelection();
    } catch (error) {
      if (_current(own)) _restoreSelection(error);
    } finally {
      if (downloaded != null && _installer?.path != downloaded) {
        try {
          await _downloader.discard(downloaded);
        } catch (_) {}
      }
      if (_current(own)) {
        _cancellation = null;
        _operationActive = false;
        _notify();
      }
    }
  }

  void cancel() {
    if (!canCancel) return;
    // Keep the operation busy until its cleanup completes. A replacement
    // download must not race deletion of its own part file by an old task.
    _cancellation?.cancel();
  }

  Future<void> install() async {
    await initialize();
    final file = _installer;
    if (_disposed || !_initialized || busy || file == null || !hasInstaller) {
      return;
    }
    final selected = file.release;
    final path = file.path;
    ++_generation;
    _operationActive = true;
    final revalidation = _cancellation = UpdateCancellation();
    phase = AppUpdatePhase.openingInstaller;
    errorMessage = null;
    _notify();
    try {
      var verified = selected;
      if (selected.platform == 'windows') {
        final official = await _repository.check(revalidation);
        revalidation.throwIfCancelled();
        final env = await _platform.environment();
        revalidation.throwIfCancelled();
        environment = env;
        if (official == null ||
            !_compatible(official) ||
            !official.isNewerThan(env.versionName, env.versionCode) ||
            !selected.matchesVerifiedArtifact(official)) {
          throw const UpdateFailure('release_changed', '官方更新信息已变化，请重新检查更新');
        }
        verified = official;
        _installer = (release: official, path: path);
      }
      final launched = await _platform.install(path, verified);
      if (_disposed) return;
      _permissionDenied = !launched;
      phase = launched
          ? AppUpdatePhase.installerOpened
          : AppUpdatePhase.permissionRequired;
    } catch (error) {
      if (!_disposed) {
        if (updateErrorInvalidatesPackage(error)) {
          // Never reuse persisted Windows metadata for a retry or deletion.
          if (selected.platform != 'windows') {
            await _discardPrivate(path);
            if (_disposed) return;
            _offer ??= selected;
          }
          _installer = null;
          try {
            await _persist();
          } catch (_) {}
        }
        phase = AppUpdatePhase.failed;
        errorMessage = updateErrorMessage(error);
      }
    } finally {
      _cancellation = null;
      _operationActive = false;
      _notify();
    }
  }

  Future<void> openPermissionSettings() async {
    if (_disposed ||
        busy ||
        phase != AppUpdatePhase.permissionRequired ||
        _awaitingPermission) {
      return;
    }
    _awaitingPermission = true;
    try {
      if (!await _platform.openInstallPermission()) {
        _awaitingPermission = false;
        errorMessage = '请在系统设置中允许 Zeluna 安装应用后返回';
      }
    } catch (error) {
      _awaitingPermission = false;
      errorMessage = updateErrorMessage(error);
    }
    _notify();
  }

  Future<void> onResumed() async {
    if (_disposed ||
        _resuming ||
        busy ||
        !hasInstaller ||
        (!_awaitingPermission &&
            phase != AppUpdatePhase.installerOpened &&
            phase != AppUpdatePhase.permissionRequired)) {
      return;
    }
    _resuming = true;
    final own = _generation;
    _notify();
    try {
      final env = await _platform.environment();
      if (!_current(own)) return;
      environment = env;
      if (!release!.isNewerThan(env.versionName, env.versionCode)) {
        await _discardPrivate(_installer!.path);
        if (!_current(own)) return;
        _installer = null;
        if (_offer?.isNewerThan(env.versionName, env.versionCode) != true) {
          _offer = null;
        }
        phase = _offer == null
            ? AppUpdatePhase.upToDate
            : AppUpdatePhase.available;
        await _persist();
      } else if (_awaitingPermission ||
          phase == AppUpdatePhase.permissionRequired) {
        // Returning from Settings never launches an installer without a fresh tap.
        _permissionDenied = !env.canRequestInstallPackages;
        phase = _downloadedPhase;
      }
      errorMessage = null;
    } catch (error) {
      if (!_disposed) errorMessage = updateErrorMessage(error);
    } finally {
      _awaitingPermission = false;
      _resuming = false;
      _notify();
    }
  }

  Future<void> discardDownload() async {
    if (_disposed || busy || !hasInstaller) return;
    final own = ++_generation;
    final path = _installer!.path;
    _operationActive = true;
    _awaitingPermission = false;
    _notify();
    try {
      final directory = await _platform.downloadDirectory();
      if (!_current(own)) return;
      await _downloader.discard(path, directory: directory.path);
      if (!_current(own)) return;
      if (release?.platform == 'android') _offer ??= release;
      _installer = null;
      phase = release == null ? AppUpdatePhase.idle : AppUpdatePhase.available;
      await _persist();
      errorMessage = null;
    } catch (_) {
      if (_current(own)) errorMessage = '安装包清理未完成，可稍后重试';
    } finally {
      if (_current(own)) {
        _operationActive = false;
        _notify();
      }
    }
  }

  Future<void> _discardPrivate(String path) async {
    try {
      final directory = await _platform.downloadDirectory();
      if (_disposed) return;
      await _downloader.discard(path, directory: directory.path);
    } catch (_) {
      // Cleanup is best effort; the installer reference is invalidated even
      // when Android already evicted the private cache file.
    }
  }

  bool _current(int own) => !_disposed && own == _generation;
  // Read and publish the package inside the queue. A concurrent settings
  // write must never put a failed or already superseded download back.
  Future<void> _persist({_VerifiedInstaller? replacement}) =>
      _writes.run(() async {
        final pending = replacement ?? _installer;
        final checks = automaticChecks;
        await _store.write({
          'automaticChecks': checks,
          'lastChecked': lastChecked?.toIso8601String(),
          if (pending != null)
            'pending': {
              'path': pending.path,
              'release': pending.release.toJson(),
            },
        });
        _persistedChecks = checks;
        if (replacement != null) {
          _installer = replacement;
          _offer = null;
        }
      });

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _cancellation?.cancel();
    super.dispose();
  }
}

import 'dart:io';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';

import 'app_update_models.dart';
import 'app_update_platform.dart';
import 'windows_update_lock_stub.dart'
    if (dart.library.ffi) 'windows_update_lock.dart';

typedef WindowsAppUpdateProcessLauncher =
    Future<void> Function(
      String executable,
      List<String> arguments, {
      String? workingDirectory,
    });
typedef WindowsAppUpdateExit = Future<void> Function();

class WindowsAppUpdatePlatform implements AppUpdatePlatform {
  const WindowsAppUpdatePlatform({
    WindowsAppUpdateProcessLauncher? launcher,
    WindowsAppUpdateExit? exitProcess,
  }) : _launcher = launcher,
       _exitProcess = exitProcess ?? _defaultExitProcess;

  final WindowsAppUpdateProcessLauncher? _launcher;
  final WindowsAppUpdateExit _exitProcess;

  static Future<void> _defaultExitProcess() async {
    await ServicesBinding.instance.exitApplication(ui.AppExitType.required);
  }

  static Future<void> _startProcess(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
  }) async {
    await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      runInShell: false,
      mode: ProcessStartMode.detached,
    );
  }

  @override
  Future<InstalledUpdateEnvironment> environment() async {
    final info = await PackageInfo.fromPlatform();
    return InstalledUpdateEnvironment(
      packageName: appUpdatePackageName,
      versionName: info.version,
      versionCode: int.tryParse(info.buildNumber) ?? 1,
      sdkInt: 0,
      supportedAbis: const ['windows-x64'],
      canRequestInstallPackages: true,
    );
  }

  Future<Directory> updatesDirectory() async => Directory.fromUri(
    (await getApplicationSupportDirectory()).uri.resolve('updates/'),
  );

  @override
  Future<UpdateDownloadDirectory> downloadDirectory() async {
    final dir = await (await updatesDirectory()).create(recursive: true);
    final bytes = await const MethodChannel(
      'app.anime.anime/storage',
    ).invokeMethod<int>('getAvailableBytes', {'path': dir.path});
    if (bytes == null || bytes < 0) {
      throw const UpdateFailure('storage', '读取更新存储空间失败，请重试');
    }
    return UpdateDownloadDirectory(dir.path, bytes);
  }

  @override
  Future<void> verify(String path, UpdateRelease release) async {
    const failure = UpdateFailure('verification', '更新包校验失败，请重新下载');
    final file = File(await _checkedPath(path, release));
    try {
      if (await FileSystemEntity.type(path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != release.bytes ||
          (await sha256.bind(file.openRead()).first).toString() !=
              release.sha256) {
        throw failure;
      }
    } on FileSystemException {
      throw failure;
    }
  }

  @override
  Future<bool> openInstallPermission() async => true;

  @override
  Future<bool> install(String path, UpdateRelease release) async {
    final expected = await _checkedPath(path, release);
    await withUpdateLock(expected, () async {
      await verify(expected, release);
      if (release.artifactKind == UpdateArtifactKind.windowsExe) {
        // A shortcut often starts Zeluna in its own installation directory.
        // Pass it as a target only: inheriting it would lock it during swap.
        final target = File(Platform.resolvedExecutable).parent.absolute.path;
        await (_launcher ?? _startProcess)(expected, [
          '/target',
          target,
          '/wait-pid',
          '$pid',
        ], workingDirectory: File(expected).parent.path);
        // The installer waits for this process before swapping files.  Exit
        // only after Process.start has completed, so a failed launch leaves
        // the current app and downloaded package intact for retry.
        if (Platform.isWindows) await _exitProcess();
        return;
      }
      final systemRoot =
          Platform.environment['SystemRoot'] ?? Platform.environment['WINDIR'];
      if (systemRoot == null || systemRoot.isEmpty) {
        throw const UpdateFailure('explorer', '找不到 Windows 资源管理器');
      }
      final explorer = File.fromUri(
        Directory(systemRoot).uri.resolve('explorer.exe'),
      );
      if (!explorer.isAbsolute || !await explorer.exists()) {
        throw const UpdateFailure('explorer', '找不到 Windows 资源管理器');
      }
      await (_launcher ?? _startProcess)(explorer.path, ['/select,', expected]);
    });
    return true;
  }

  Future<String> _checkedPath(String path, UpdateRelease release) async {
    if (release.platform != 'windows' || !release.artifactKind.isWindows) {
      throw invalidUpdateManifest;
    }
    final checked = UpdateRelease.fromJson(release.toJson());
    final root = await updatesDirectory();
    final expected = File.fromUri(
      root.uri.resolve(checked.cacheName),
    ).absolute.path;
    const invalid = UpdateFailure('storage_path', '更新包文件位置不正确，请重新检查更新');
    try {
      if (_pathKey(path) != _pathKey(expected) ||
          await FileSystemEntity.type(expected, followLinks: false) !=
              FileSystemEntityType.file ||
          _pathKey(await File(expected).resolveSymbolicLinks()) !=
              _pathKey(expected)) {
        throw invalid;
      }
    } on FileSystemException {
      throw invalid;
    }
    return expected;
  }

  static String _pathKey(String value) =>
      Platform.isWindows ? value.toLowerCase() : value;
}

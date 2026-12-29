import 'dart:io';

import 'package:anime/src/updates/app_update_controller.dart';
import 'package:anime/src/updates/app_update_download_io.dart';
import 'package:anime/src/updates/app_update_models.dart';
import 'package:anime/src/updates/app_update_platform.dart';
import 'package:anime/src/updates/app_update_repository.dart';
import 'package:anime/src/updates/app_update_store.dart';
import 'package:anime/src/updates/windows_app_update_platform.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'app_update_repository_test.dart'
    show productionManifest, githubRelease, jsonResponse;

// Empty ZIP archive: end-of-central-directory record, no entries.
final zip = [0x50, 0x4b, 5, 6, ...List.filled(18, 0)];
final hash = sha256.convert(zip).toString();
const name = 'Zeluna-v1.3.1-Windows.zip';

const exeName = 'Zeluna-v1.3.1-Windows.exe';
final exe = [77, 90, 1, 2];
final exeHash = sha256.convert(exe).toString();

ReleaseAppUpdateRepository repository({
  int? assetBytes,
  bool installer = false,
  bool limited = false,
  void Function(Map<String, dynamic>, Map<String, dynamic>)? edit,
  void Function()? onCheck,
  bool Function()? offline,
}) {
  final manifest = productionManifest();
  (manifest['artifacts'] as List).add({
    'name': name,
    'bytes': zip.length,
    'sha256': hash,
  });
  if (installer) {
    (manifest['artifacts'] as List).add({
      'name': exeName,
      'bytes': exe.length,
      'sha256': exeHash,
    });
  }
  final github = githubRelease(manifest);
  if (installer) {
    (github['assets'] as List).add({
      'name': exeName,
      'size': exe.length,
      'digest': 'sha256:$exeHash',
    });
  }
  (github['assets'] as List).add({
    'name': name,
    'size': assetBytes ?? zip.length,
  });
  edit?.call(github, manifest);
  github['assets'][0]['size'] = jsonResponse(manifest).bodyBytes.length;
  return ReleaseAppUpdateRepository(
    endpoint: Uri.parse('https://example.com/latest'),
    manifestUrl: 'https://example.com/override',
    targetPlatform: 'windows',
    clientFactory: () => MockClient((request) async {
      if (request.url == ReleaseAppUpdateRepository.githubLatestEndpoint) {
        onCheck?.call();
        if (offline?.call() == true) return http.Response('', 503);
        if (limited) return http.Response('', 429);
        return jsonResponse(github);
      }
      expect(request.url.host, 'github.com');
      if (request.method == 'HEAD') {
        if (request.url.path.endsWith('/latest')) {
          return http.Response(
            '',
            302,
            headers: {'location': '/fanyong07/Zeluna/releases/tag/v1.3.1'},
          );
        }
        return http.Response('', 200);
      }
      expect(request.url.pathSegments.last, 'Zeluna-v1.3.1-manifest.json');
      return jsonResponse(manifest);
    }),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('zeluna-update-test-');
  });
  tearDown(() => dir.delete(recursive: true));
  test(
    'EXE wins in API and rate-limited paths, legacy ZIP stays ZIP',
    () async {
      for (final limited in [false, true]) {
        final release = (await repository(
          installer: true,
          limited: limited,
        ).check(UpdateCancellation()))!;
        expect(release.apkUri.pathSegments.last, exeName);
        expect(release.artifactKind, UpdateArtifactKind.windowsExe);
        expect(release.sha256, exeHash);
        expect(
          UpdateRelease.fromJson(
            release.toJson(),
          ).matchesVerifiedArtifact(release),
          isTrue,
        );
        final old = (await repository(
          limited: limited,
        ).check(UpdateCancellation()))!.toJson();
        (old['apk'] as Map).remove('kind');
        expect(
          UpdateRelease.fromJson(old).artifactKind,
          UpdateArtifactKind.windowsZip,
        );
        for (final key in ['url', 'kind']) {
          final bad = release.toJson();
          (bad['apk'] as Map)[key] = key == 'url'
              ? 'https://example.com/$exeName'
              : 'zip';
          expect(
            () => UpdateRelease.fromJson(bad),
            throwsA(isA<UpdateFailure>()),
          );
        }
      }
    },
  );

  test(
    'broken or ambiguous installer never silently falls back to ZIP',
    () async {
      for (final edit
          in <void Function(Map<String, dynamic>, Map<String, dynamic>)>[
            (g, m) => g['assets'].removeAt(2),
            (g, m) => m['artifacts'].removeLast(),
            (g, m) => g['assets'].add(g['assets'][2]),
            (g, m) => m['artifacts'].add(m['artifacts'].last),
            (g, m) => g['assets'][2]['size'] = 1,
            (g, m) => m['artifacts'].last['sha256'] = 'f' * 64,
          ]) {
        await expectLater(
          repository(installer: true, edit: edit).check(UpdateCancellation()),
          throwsA(isA<UpdateFailure>()),
        );
      }
    },
  );

  test(
    'Windows refuses unrelated redirect before sending a second request',
    () async {
      var calls = 0;
      final repo = ReleaseAppUpdateRepository(
        targetPlatform: 'windows',
        clientFactory: () => MockClient((request) async {
          calls++;
          if (calls == 1) {
            return jsonResponse(
              githubRelease(productionManifest())
                ..['assets'].add({'name': name, 'size': zip.length}),
            );
          }
          return http.Response(
            '',
            302,
            headers: {'location': 'https://example.com/file'},
          );
        }),
      );
      await expectLater(
        repo.check(UpdateCancellation()),
        throwsA(isA<UpdateFailure>()),
      );
      expect(calls, 2);
    },
  );

  test(
    'verified EXE starts in the update cache and targets the current installation',
    () async {
      var checks = 0;
      var offline = false;
      final calls = <(String, List<String>, String?)>[];
      final store = _Store();
      final controller = AppUpdateController(
        supported: true,
        store: store,
        repository: repository(
          installer: true,
          onCheck: () => checks++,
          offline: () => offline,
        ),
        platform: _Platform(
          dir,
          launcher: (path, args, {workingDirectory}) async {
            if (Platform.isWindows) {
              await expectLater(
                File(path).writeAsBytes([0]),
                throwsA(isA<FileSystemException>()),
              );
              await expectLater(
                File(path).rename('$path.moved'),
                throwsA(isA<FileSystemException>()),
              );
            }
            calls.add((path, args, workingDirectory));
          },
        ),
        downloader: IoAppUpdateDownloader(
          clientFactory: () => MockClient((request) async {
            expect(request.url.pathSegments.last, exeName);
            return http.Response.bytes(exe, 200);
          }),
        ),
      );
      addTearDown(controller.dispose);
      await controller.check();
      await controller.download();
      expect(controller.phase, AppUpdatePhase.ready);
      final file = File.fromUri(dir.uri.resolve('app-87-$exeHash.exe'));
      expect(await file.readAsBytes(), exe);
      expect(calls, isEmpty);
      offline = true;
      await controller.install();
      expect(calls, isEmpty);
      expect(controller.hasInstaller, isTrue);
      offline = false;
      await Future.wait([controller.install(), controller.install()]);
      expect(checks, 3);
      expect(calls.single.$1, file.path);
      expect(calls.single.$2, hasLength(4));
      expect(calls.single.$3, file.parent.absolute.path);
      expect(calls.single.$3, isNot(calls.single.$2[1]));
      expect(calls.single.$2.first, '/target');
      expect(
        calls.single.$2[1],
        File(Platform.resolvedExecutable).parent.absolute.path,
      );
      expect(calls.single.$2[2], '/wait-pid');
      expect(calls.single.$2[3], '$pid');
      await file.writeAsBytes([77, 90, 0, 0]);
      await controller.install();
      expect(checks, 4);
      expect(calls, hasLength(1));
      expect(controller.hasInstaller, isFalse);
      expect(store.value['pending'], isNull);
    },
  );

  test(
    'matching forged file, filename and saved digest cannot authorize launch',
    () async {
      final saved = (await repository(
        installer: true,
      ).check(UpdateCancellation()))!.toJson();
      final forged = [77, 90, 3, 4];
      final digest = sha256.convert(forged).toString();
      (saved['apk'] as Map)['sha256'] = digest;
      final file = File.fromUri(dir.uri.resolve('app-87-$digest.exe'));
      await file.writeAsBytes(forged);
      final store = _Store()
        ..value = {
          'pending': {'path': file.path, 'release': saved},
        };
      var launches = 0, checks = 0;
      final controller = AppUpdateController(
        supported: true,
        store: store,
        repository: repository(installer: true, onCheck: () => checks++),
        platform: _Platform(
          dir,
          launcher: (_, _, {workingDirectory}) async {
            launches++;
          },
        ),
        downloader: IoAppUpdateDownloader(),
      );
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.hasInstaller, isTrue);
      expect(checks, 0);
      await controller.install();
      expect(checks, 1);
      expect(launches, 0);
      expect(controller.release, isNull);
      expect(store.value['pending'], isNull);
      expect(await file.exists(), isTrue);
    },
  );

  test('ZIP only selects the owned file in Explorer', () async {
    final release = (await repository().check(UpdateCancellation()))!;
    final file = File.fromUri(dir.uri.resolve(release.cacheName));
    await file.writeAsBytes(zip);
    var calls = 0;
    final platform = _Platform(
      dir,
      launcher: (exe, args, {workingDirectory}) async {
        calls++;
        expect(workingDirectory, isNull);
        expect(File(exe).uri.pathSegments.last, 'explorer.exe');
        expect(args, ['/select,', file.path]);
      },
    );
    await platform.install(file.path, release);
    expect(calls, 1);
  }, skip: !Platform.isWindows);

  test(
    'selects exact Windows asset without native ABIs and cross-checks bytes',
    () async {
      final release = (await repository().check(UpdateCancellation()))!;
      expect(release.platform, 'windows');
      expect(release.abis, isEmpty);
      expect(release.apkUri.pathSegments.last, name);
      expect(release.sha256, hash);
      await expectLater(
        repository(assetBytes: 1).check(UpdateCancellation()),
        throwsA(isA<UpdateFailure>()),
      );
    },
  );
  test(
    'uses application support/updates and never opens a ZIP outside it',
    () async {
      const platform = WindowsAppUpdatePlatform();
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      const storage = MethodChannel('app.anime.anime/storage');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(paths, (call) async {
        expect(call.method, 'getApplicationSupportDirectory');
        return dir.path;
      });
      messenger.setMockMethodCallHandler(storage, (call) async {
        expect(call.method, 'getAvailableBytes');
        expect(
          Directory(call.arguments['path'] as String).uri,
          dir.uri.resolve('updates/'),
        );
        return 123456;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(paths, null);
        messenger.setMockMethodCallHandler(storage, null);
      });
      final target = await platform.downloadDirectory();
      expect(target.availableBytes, 123456);
      expect(await Directory(target.path).exists(), isTrue);
      final release = (await repository().check(UpdateCancellation()))!;
      final outside = File.fromUri(dir.uri.resolve('app-87-$hash.zip'));
      await outside.writeAsBytes(zip);
      await expectLater(
        platform.install(outside.path, release),
        throwsA(
          isA<UpdateFailure>().having((e) => e.code, 'code', 'storage_path'),
        ),
      );
    },
  );
  test(
    'Windows version comes from package info with fallback for a missing build',
    () async {
      for (final build in ['99', '']) {
        PackageInfo.setMockInitialValues(
          appName: 'Zeluna',
          packageName: 'Zeluna',
          version: '3.0.8',
          buildNumber: build,
          buildSignature: '',
        );
        final env = await const WindowsAppUpdatePlatform().environment();
        expect(env.packageName, appUpdatePackageName);
        expect(env.versionName, '3.0.8');
        expect(env.versionCode, build.isEmpty ? 1 : 99);
        expect(env.supportedAbis, ['windows-x64']);
        expect(env.sdkInt, 0);
      }
    },
  );
  test(
    'streamed ZIP verification rejects same-length tampering and truncation',
    () async {
      final platform = _Platform(dir);
      final release = (await repository().check(UpdateCancellation()))!;
      final file = File.fromUri(dir.uri.resolve(release.cacheName));
      await file.writeAsBytes(zip);
      await platform.verify(file.path, release);
      await file.writeAsBytes([...zip]..[0] = 0);
      await expectLater(
        platform.verify(file.path, release),
        throwsA(isA<UpdateFailure>()),
      );
      await file.writeAsBytes([1]);
      await expectLater(
        platform.verify(file.path, release),
        throwsA(isA<UpdateFailure>()),
      );
    },
  );
  test(
    'Windows controller downloads an owned ZIP, verifies, persists and discards it',
    () async {
      final store = _Store();
      final controller = AppUpdateController(
        supported: true,
        repository: repository(),
        platform: _Platform(dir),
        store: store,
        downloader: IoAppUpdateDownloader(
          clientFactory: () => MockClient((request) async {
            expect(request.url.pathSegments.last, name);
            expect(request.headers['accept'], 'application/zip');
            return http.Response.bytes(zip, 200);
          }),
        ),
      );
      addTearDown(controller.dispose);
      final phases = <AppUpdatePhase>[];
      controller.addListener(() => phases.add(controller.phase));
      await controller.check();
      await controller.download();
      expect(
        phases,
        containsAllInOrder([
          AppUpdatePhase.checking,
          AppUpdatePhase.available,
          AppUpdatePhase.downloading,
          AppUpdatePhase.verifying,
          AppUpdatePhase.ready,
        ]),
      );
      expect(store.value['pending']['release']['platform'], 'windows');
      final file = File(store.value['pending']['path'] as String);
      expect(file.uri.pathSegments.last, 'app-87-$hash.zip');
      expect(await file.readAsBytes(), zip);
      await controller.discardDownload();
      expect(await file.exists(), isFalse);
    },
  );
}

Future<void> _noopWindowsExit() async {}

class _Platform extends WindowsAppUpdatePlatform {
  const _Platform(this.dir, {super.launcher})
    : super(exitProcess: _noopWindowsExit);
  @override
  Future<Directory> updatesDirectory() async => dir;
  final Directory dir;
  @override
  Future<InstalledUpdateEnvironment> environment() async =>
      const InstalledUpdateEnvironment(
        packageName: appUpdatePackageName,
        versionName: '1.3.0',
        versionCode: 86,
        sdkInt: 0,
        supportedAbis: ['windows-x64'],
        canRequestInstallPackages: true,
      );
  @override
  Future<UpdateDownloadDirectory> downloadDirectory() async =>
      UpdateDownloadDirectory(dir.path, 1024 * 1024 * 1024);
}

class _Store implements AppUpdateStore {
  Map<String, dynamic> value = {};
  @override
  Future<Map<String, dynamic>> read() async => value;
  @override
  Future<void> write(Map<String, dynamic> next) async {
    value = next;
  }
}

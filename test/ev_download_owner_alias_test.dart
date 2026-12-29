import 'dart:io';

import 'package:anime/src/accounts/account_controller.dart';
import 'package:anime/src/core/local_store.dart';
import 'package:anime/src/data/media_download_service.dart';
import 'package:anime/src/data/media_download_service_io.dart';
import 'package:anime/src/downloads/download_controller.dart';
import 'package:flutter_test/flutter_test.dart';

final class _Store implements EnumerableStore {
  final rows = <String, Object?>{};

  @override
  Object? get(String key) => rows[key];

  @override
  Iterable<String> get keys => rows.keys;

  @override
  Future<void> put(String key, Object? value) async {
    rows[key] = value;
  }
}

void main() {
  for (final (label, alias) in [
    ('canonical', ''),
    ('dot directory', './'),
    ('repeated separator', '/'),
  ]) {
    test('cleanup protects another account via $label', () async {
      final root = await Directory.systemTemp.createTemp('ev-owner-');
      addTearDown(() => root.delete(recursive: true));
      final package = await Directory('${root.path}/a.hls').create();
      final master = await File(
        '${package.path}/index.m3u8',
      ).writeAsString('#EXTM3U\n#EXTINF:4,\n0.ts\n#EXT-X-ENDLIST\n');
      await File('${package.path}/0.ts').writeAsBytes([0x47, 0x21]);
      final saved = '${root.path}/${alias}a.hls/index.m3u8';
      expect(await FileSystemEntity.identical(master.path, saved), isTrue);
      final storage = _Store();
      await storage.put(
        AccountController.libraryKeyFor('other', 'offlineTasks'),
        [
          {'id': 'other-id', 'localPath': saved},
        ],
      );
      final service = MediaDownloadService(
        backend: IoMediaDownloadBackend(directoryProvider: () async => root),
      );
      addTearDown(service.dispose);
      final controller = DownloadController(
        storage: storage,
        service: service,
        resolveLines: (_, _) => throw StateError('local fixture only'),
        publishSnapshot: (_) {},
      );
      addTearDown(controller.dispose);
      await controller.loadForAccount(accountId: 'active', contextVersion: 1);
      final snapshot = await controller.storageSnapshot();
      expect(snapshot.entries, hasLength(1));
      await controller.deleteConfirmedStorageEntries(snapshot.orphanedPaths);
      expect(
        await master.exists(),
        isTrue,
        reason: 'A real file owned by another account was deleted by cleanup.',
      );
      expect(snapshot.orphanedPaths, isEmpty);
    });
  }
}

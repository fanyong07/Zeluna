part of 'download_controller.dart';

final class DownloadLocationPlan {
  const DownloadLocationPlan._(
    this._owner,
    this.current,
    this.target,
    this._tasks,
  );
  final _DownloadScope _owner;
  final String current;
  final String target;
  final List<MediaDownloadTask> _tasks;
  int get count => _tasks.length;
  int get bytes => _tasks.fold<int>(
    0,
    (sum, task) =>
        sum + (task.totalBytes > 0 ? task.totalBytes : task.downloadedBytes),
  );
  bool get sameLocation =>
      downloadStorageKey(current) == downloadStorageKey(target);
}

typedef DownloadLocationResult = ({int moved, int retained});

extension DownloadLocationActions on DownloadController {
  DownloadLocations get _locations =>
      _service.locations ??
      (throw const DownloadLocationError('当前设备不支持更改下载目录'));

  Future<DownloadLocation?> downloadLocation() async =>
      _service.locations?.current();

  Future<void> revealDownload(String path) => _locations.reveal(path);

  Future<DownloadLocationPlan> planDownloadLocation(String? parent) async {
    final scope = _scope.capture();
    final current = await _locations.current();
    final path = await _locations.target(parent);
    _scope.ensureCurrent(scope);
    final prefix = '${downloadStorageKey(path)}/';
    return DownloadLocationPlan._(scope, current.path, path, [
      for (final task in snapshot.tasks)
        if (task.hasLocalDownload &&
            !downloadStorageKey(task.localPath!).startsWith(prefix))
          task,
    ]);
  }

  Future<DownloadLocationResult> changeDownloadLocation(
    DownloadLocationPlan plan, {
    required bool migrate,
    required void Function(int done, int total) onProgress,
  }) async {
    final scope = plan._owner;
    _scope.ensureCurrent(scope);
    if (_changingLocation) throw const DownloadLocationError('正在更改下载目录，请稍候');
    final store = _storage;
    if (store is! BatchStore) {
      throw const DownloadLocationError('无法同时保存目录和下载记录');
    }
    final tasks = migrate ? plan._tasks : const <MediaDownloadTask>[];
    void checkSelection() {
      _scope.ensureCurrent(scope);
      for (final task in tasks) {
        final current = _task(task.id);
        if (current == null ||
            !current.hasLocalDownload ||
            current.localPath != task.localPath ||
            current.totalBytes != task.totalBytes) {
          throw const DownloadLocationError('下载列表已变化，请重新确认迁移范围');
        }
      }
    }

    _changingLocation = true;
    PreparedDownloads? transfer;
    var committed = false;
    try {
      if ((await _locations.current()).path != plan.current) {
        throw const DownloadLocationError('下载目录已变化，请重新选择');
      }
      checkSelection();
      // Copy outside the write queue so unrelated downloads can still pause,
      // persist progress and finish in their original directories.
      final prepared = transfer = await _locations.prepare(
        plan.target,
        tasks,
        onProgress: (done, total) {
          _scope.ensureCurrent(scope);
          onProgress(done, total);
        },
      );
      List<MediaDownloadTask> moved(List<MediaDownloadTask> rows) => [
        for (final task in rows)
          if (prepared.paths[task.id] case final path?)
            task.copyWith(localPath: path, verificationPending: false)
          else
            task,
      ];
      await _writeQueue.run(() async {
        checkSelection();
        final owner = _list;
        final initial = owner.snapshot.tasks;
        final next = moved(initial);
        await (store as BatchStore).putAll({
          downloadLocationsKey: prepared.settings,
          if (tasks.isNotEmpty)
            _storageKey(scope.accountId): _encodedTasks(next),
        });
        committed = true;
        if (tasks.isEmpty) return;
        final live = owner.snapshot.tasks;
        owner.reset(identical(initial, live) ? next : moved(live));
      });
      // A failed flush is ambiguous. Never roll back the destination or
      // remove the source while the durable record may point to either one.
      if (store is HiveStore && tasks.isNotEmpty) {
        try {
          await store.flush();
        } catch (_) {
          return (moved: tasks.length, retained: tasks.length);
        }
      }
      var retained = 0;
      for (final path in tasks.map((task) => task.localPath!).toSet()) {
        if (!_scope.isCurrent(scope) ||
            downloadStorageOverlaps(path, _protectedStoragePaths()) ||
            !await prepared.retire(path)) {
          retained++;
        }
      }
      return (moved: tasks.length, retained: retained);
    } finally {
      try {
        if (!committed) await transfer?.rollback();
      } finally {
        _changingLocation = false;
        // Scanning before retirement counts both copies and offers to clear
        // the original as an orphan. Publish only after cleanup has settled.
        if (committed && tasks.isNotEmpty && _scope.isCurrent(scope)) {
          _publishSnapshot(snapshot);
        }
      }
    }
  }
}

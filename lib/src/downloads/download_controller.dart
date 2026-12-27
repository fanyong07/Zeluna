import 'dart:async';

import 'package:hive_ce_flutter/hive_flutter.dart';

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../core/identity/account_scope.dart';
import '../core/identity/stable_identity.dart';
import '../data/media_download_line_selector.dart';
import '../data/media_download_result.dart';
import '../data/media_download_service.dart';
import '../data/media_download_task.dart';
import '../domain/anime_models.dart';

abstract interface class DownloadStorage {
  Iterable<String> get taskKeys;

  Object? get(String key);

  Future<void> put(String key, Object? value);
}

final class HiveDownloadStorage implements DownloadStorage {
  const HiveDownloadStorage(this._box);

  final Box<dynamic> _box;

  @override
  Iterable<String> get taskKeys =>
      _box.keys.whereType<String>().where(isDownloadTaskKey);

  @override
  Object? get(String key) => _box.get(key);

  @override
  Future<void> put(String key, Object? value) => _box.put(key, value);
}

typedef DownloadLineResolver =
    Future<List<PlaybackLine>> Function(
      AnimeSubject subject,
      AnimeEpisode episode,
    );
typedef DownloadSnapshotPublisher = void Function(DownloadSnapshot snapshot);

final class DownloadSnapshot {
  const DownloadSnapshot({this.tasks = const []});

  final List<MediaDownloadTask> tasks;
}

final class DownloadStorageSnapshot {
  const DownloadStorageSnapshot({
    required this.totalBytes,
    required this.accountBytes,
    required this.byWorkBytes,
    required this.orphanedPaths,
    required this.failedPaths,
    required this.expiredTemporaryPaths,
    required this.entries,
  });

  final int totalBytes;
  final int accountBytes;
  final Map<String, int> byWorkBytes;
  final List<String> orphanedPaths;
  final List<String> failedPaths;
  final List<String> expiredTemporaryPaths;
  final List<MediaDownloadStorageEntry> entries;
}

/// Owns account-scoped download state, file lifecycle, ordered persistence,
/// and guarded asynchronous runs.
///
/// A stable task id identifies the media across restarts. Each live run also
/// receives a separate control id, so a late old-account callback can never
/// pause, cancel, publish into, or persist a new account's task with the same
/// stable id.
final class DownloadController {
  DownloadController({
    required DownloadStorage storage,
    required MediaDownloadService service,
    required DownloadLineResolver resolveLines,
    required DownloadSnapshotPublisher publishSnapshot,
    DateTime Function()? now,
    this.progressPersistInterval = const Duration(seconds: 1),
    this.quiesceTimeout = const Duration(seconds: 3),
    this.maxConcurrentDownloads = 2,
    this.retryAttemptsPerLine = 2,
    this.retryBaseDelay = const Duration(milliseconds: 250),
  }) : assert(maxConcurrentDownloads > 0),
       assert(retryAttemptsPerLine > 0),
       _storage = storage,
       _service = service,
       _resolveLines = resolveLines,
       _publishSnapshot = publishSnapshot,
       _now = now ?? DateTime.now;

  final DownloadStorage _storage;
  final MediaDownloadService _service;
  final DownloadLineResolver _resolveLines;
  final DownloadSnapshotPublisher _publishSnapshot;
  final DateTime Function() _now;
  final Duration progressPersistInterval;
  final Duration quiesceTimeout;
  final int maxConcurrentDownloads;
  final int retryAttemptsPerLine;
  final Duration retryBaseDelay;

  DownloadSnapshot _snapshot = const DownloadSnapshot();
  final _scope = AccountScopeGate<DownloadController>(
    notLoaded: 'DownloadController has not been loaded',
    closed: 'DownloadController has been disposed',
    interrupted: () => const AccountException('账号已切换，请重新打开下载管理'),
    stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
  );
  var _runSequence = 0;
  var _activeSlots = 0;
  final _runs = <String, _DownloadRun>{};
  final _resumeLines = <String, PlaybackLine>{};
  final _byId = <String, MediaDownloadTask>{};
  // A tile may still hold the previous task for one frame after publication.
  // Weak keys let that exact tile reuse its result without retaining old lists.
  var _fileChecks = Expando<Future<MediaDownloadTask?>>();
  Future<void>? _restoreSweep;
  Future<void> _foregroundTail = Future<void>.value();
  final _slotWaiters = <Completer<void>>{};
  final _persistedAt = <String, DateTime>{};
  Future<void> _writeQueue = Future<void>.value();
  Timer? _persistTimer;
  _DownloadScope? _persistTimerScope;

  DownloadSnapshot get snapshot => _snapshot;
  String? get accountId => _scope.accountId;
  int get contextVersion => _scope.contextVersion;
  bool get isLoaded => _scope.loaded;
  bool get supportsDownloads => _service.supportsDownloads;

  Future<DownloadSnapshot> loadForAccount({
    required String? accountId,
    required int contextVersion,
    bool deferVerification = false,
  }) async {
    _scope.ensureOpen();
    final previousScope = _scope.loaded ? _scope.capture() : null;
    final previousTasks = _snapshot.tasks;
    final hadPendingProgress = _cancelPersistTimer();

    final scope = _scope.begin(accountId, contextVersion);
    _resetVerification();
    _resumeLines.clear();
    _byId.clear();
    _wakeSlotWaiters(force: true);

    if (hadPendingProgress && previousScope != null) {
      await _persistSnapshot(previousScope, previousTasks);
    }
    await _writeQueue;
    _scope.ensureConfigured(scope);

    final restored = await _readTasks(scope, deferVerification);
    _scope.ensureConfigured(scope);
    _snapshot = DownloadSnapshot(
      tasks: List<MediaDownloadTask>.unmodifiable(restored),
    );
    _byId.addEntries(restored.map((task) => MapEntry(task.id, task)));
    _scope.ready(scope);
    return _snapshot;
  }

  void _resetVerification() {
    _restoreSweep = null;
    _foregroundTail = Future<void>.value();
    _fileChecks = Expando();
  }

  /// Start after the owner has published the restored account. Keep one
  /// sequential scanner, with a separate lane for explicit playback requests.
  Future<void> verifyRestoredDownloads() {
    if (!_scope.loaded || _scope.disposed) return Future.value();
    return _restoreSweep ??= _verifyInBackground(_scope.capture());
  }

  Future<MediaDownloadTask?> _checkOnce(
    _DownloadScope scope,
    MediaDownloadTask task, {
    bool foreground = false,
  }) {
    final existing = _fileChecks[task];
    if (existing != null) return existing;

    Future<MediaDownloadTask?> check() async {
      if (!_scope.isCurrent(scope) || !identical(_task(task.id), task)) {
        return null;
      }
      try {
        return await _verifyRestoredFile(task);
      } catch (_) {
        // A transient I/O failure is not proof of corruption. A click may retry.
        _fileChecks[task] = null;
        return null;
      }
    }

    final next = foreground ? _foregroundTail.then((_) => check()) : check();
    if (foreground) _foregroundTail = next.then<void>((_) {});
    return _fileChecks[task] = next;
  }

  Future<MediaDownloadTask?> verifyForPlayback(MediaDownloadTask task) async {
    if (!_scope.loaded) return null;
    if (!task.verificationPending) {
      return identical(_task(task.id), task) ? task : null;
    }
    final scope = _scope.capture();
    final checked = await _checkOnce(scope, task, foreground: true);
    if (checked == null || !_scope.isCurrent(scope)) return null;
    if (identical(_task(task.id), task)) {
      _replaceTask(scope, checked);
      if (_needsWrite(task, checked)) await _persistVerification(scope);
    }
    return identical(_task(task.id), checked) ? checked : null;
  }

  bool _needsWrite(MediaDownloadTask old, MediaDownloadTask checked) =>
      old.status != checked.status ||
      old.downloadedBytes != checked.downloadedBytes;

  Future<void> _persistVerification(_DownloadScope scope) =>
      _persistNow(scope).onError((_, _) {
        // The next restore checks the files again, even after a failed write.
      });

  Future<void> _verifyInBackground(_DownloadScope scope) async {
    final ready = <MediaDownloadTask, MediaDownloadTask>{};
    final elapsed = Stopwatch()..start();
    var changed = false;
    void flush() {
      if (ready.isEmpty || !_scope.isCurrent(scope)) return;
      ready.removeWhere((task, _) => !identical(_task(task.id), task));
      if (ready.isEmpty) return;
      changed |= ready.entries.any((row) => _needsWrite(row.key, row.value));
      _publish(
        scope,
        DownloadSnapshot(
          tasks: [for (final task in _snapshot.tasks) ready[task] ?? task],
        ),
      );
      ready.clear();
      elapsed.reset();
    }

    for (final task in _snapshot.tasks) {
      if (!_scope.isCurrent(scope)) return;
      if (!task.verificationPending || !identical(_task(task.id), task)) {
        continue;
      }
      final checked = await _checkOnce(scope, task);
      if (!_scope.isCurrent(scope)) return;
      if (checked != null) ready[task] = checked;
      if (ready.length >= 24 || elapsed.elapsedMilliseconds >= 150) flush();
    }
    flush();
    if (changed && _scope.isCurrent(scope)) await _persistVerification(scope);
  }

  Future<String> queueOffline(
    AnimeSubject subject,
    AnimeEpisode? episode,
  ) async {
    final scope = _scope.capture();
    if (episode == null) return '当前条目没有可下载的集数';
    if (!supportsDownloads) {
      return '网页版暂不支持离线下载，请使用桌面或移动客户端';
    }

    final subjectKey = subject.identityKey;
    final episodeKey = episode.identityKey(subjectKey: subjectKey);
    final existing = _snapshot.tasks
        .where(
          (item) =>
              sameSubjectIdentity(item.subject, subject) &&
              item.episode.identityKey(subjectKey: item.subject.identityKey) ==
                  episodeKey,
        )
        .firstOrNull;
    if (existing != null) {
      if (existing.isActive) return '该集已经在下载队列中';
      if (existing.hasLocalDownload && existing.verificationPending) {
        return '本地文件待校验，请在下载管理中查看';
      }
      if (existing.isPlayable &&
          await _service.fileExists(existing.localPath)) {
        _scope.ensureCurrent(scope);
        return '该集已经下载完成';
      }
      _scope.ensureCurrent(scope);
      await _resumeDownload(scope, existing.id);
      return '已重新开始下载';
    }

    await queueOfflineBatch(subject, [episode]);
    return '已加入下载队列';
  }

  /// Commit all new intents together before starting any network work. Existing
  /// resumable tasks keep their original files and use the guarded resume path.
  Future<int> queueOfflineBatch(
    AnimeSubject subject,
    List<AnimeEpisode> episodes,
  ) async {
    final scope = _scope.capture();
    if (!supportsDownloads || episodes.isEmpty) return 0;
    final key = subject.identityKey;
    final existing = {
      for (final task in _snapshot.tasks)
        if (sameSubjectIdentity(task.subject, subject))
          task.episode.identityKey(subjectKey: key): task,
    };
    final seen = <String>{};
    final additions = <MediaDownloadTask>[];
    final resume = <String>[];
    final timestamp = _now();
    for (final episode in episodes) {
      final identity = episode.identityKey(subjectKey: key);
      if (!seen.add(identity)) continue;
      final previous = existing[identity];
      if (previous != null) {
        if (!previous.isActive && !previous.hasLocalDownload) {
          resume.add(previous.id);
        }
        continue;
      }
      additions.add(
        MediaDownloadTask(
          id: stableDownloadTaskKey(subjectKey: key, episodeKey: identity),
          subject: subject,
          episode: episode,
          createdAt: timestamp,
          updatedAt: timestamp,
          status: MediaDownloadTaskStatus.resolving,
          message: '正在查找可下载线路',
        ),
      );
    }
    if (additions.isNotEmpty) {
      _publish(
        scope,
        DownloadSnapshot(tasks: [...additions.reversed, ..._snapshot.tasks]),
      );
      try {
        await _persistNow(scope);
      } catch (_) {
        if (_scope.isCurrent(scope)) {
          final pending = additions.toSet();
          _publish(
            scope,
            DownloadSnapshot(
              tasks: _snapshot.tasks
                  .where((t) => !pending.contains(t))
                  .toList(),
            ),
          );
        }
        rethrow;
      }
      _scope.ensureCurrent(scope);
      for (final task in additions) {
        if (identical(_task(task.id), task)) {
          unawaited(_launchDownload(scope, task.id));
        }
      }
    }
    var count = additions.length;
    for (final id in resume) {
      _scope.ensureCurrent(scope);
      final task = _task(id);
      if (task == null || task.isActive || task.hasLocalDownload) continue;
      await _resumeDownload(scope, id);
      count++;
    }
    return count;
  }

  Future<void> pauseDownload(String taskId) =>
      _pauseDownload(_scope.capture(), taskId);

  Future<void> resumeDownload(String taskId) =>
      _resumeDownload(_scope.capture(), taskId);

  Future<void> cancelDownload(String taskId) =>
      _cancelDownload(_scope.capture(), taskId);

  Future<void> removeDownload(String taskId) =>
      _removeDownload(_scope.capture(), taskId);

  Future<void> clearDownloads() async {
    final scope = _scope.capture();
    final taskIds = _snapshot.tasks
        .map((task) => task.id)
        .toList(growable: false);
    for (final taskId in taskIds) {
      _scope.ensureCurrent(scope);
      await _removeDownload(scope, taskId);
    }
  }

  Future<DownloadStorageSnapshot> storageSnapshot() async {
    final scope = _scope.capture();
    final entries = await _service.listStorageEntries();
    _scope.ensureCurrent(scope);
    final bytesByPath = <String, int>{
      for (final entry in entries) downloadStorageKey(entry.path): entry.bytes,
    };
    final ownedPaths = <String>{};
    final failedPaths = <String>{};
    final byWork = <String, int>{};
    for (final task in _snapshot.tasks) {
      final taskPaths = _taskStoragePaths(task);
      ownedPaths.addAll(taskPaths);
      if (task.status == MediaDownloadTaskStatus.failed ||
          task.status == MediaDownloadTaskStatus.corrupt) {
        failedPaths.addAll(taskPaths);
      }
      final workKey = task.subject.identityKey;
      byWork[workKey] =
          (byWork[workKey] ?? 0) +
          taskPaths.fold<int>(
            0,
            (total, path) => total + (bytesByPath[path] ?? 0),
          );
    }
    final totalBytes = entries.fold<int>(
      0,
      (total, entry) => total + entry.bytes,
    );
    final accountBytes = ownedPaths.fold<int>(
      0,
      (total, path) => total + (bytesByPath[path] ?? 0),
    );
    final protected = _protectedStoragePaths();
    final orphanedPaths = entries
        .map((entry) => entry.path)
        .where((path) => _canClean(path, protected))
        .toList(growable: false);
    final expiry = _now().subtract(const Duration(days: 7));
    final expiredTemporaryPaths = entries
        .where(
          (entry) =>
              _canClean(entry.path, protected) &&
              entry.modifiedAt.isBefore(expiry) &&
              _isTemporaryStoragePath(entry.path),
        )
        .map((entry) => entry.path)
        .toList(growable: false);
    return DownloadStorageSnapshot(
      totalBytes: totalBytes,
      accountBytes: accountBytes,
      byWorkBytes: Map.unmodifiable(byWork),
      orphanedPaths: List.unmodifiable(orphanedPaths),
      failedPaths: List.unmodifiable(failedPaths),
      expiredTemporaryPaths: List.unmodifiable(expiredTemporaryPaths),
      entries: List.unmodifiable(entries),
    );
  }

  /// Deletes only paths explicitly selected by the user after reviewing
  /// [storageSnapshot]. No automatic orphan cleanup is performed.
  Future<void> deleteConfirmedStorageEntries(Iterable<String> paths) async {
    final scope = _scope.capture();
    // The dialog can stay open across downloads and account switches. Only
    // accept exact, still-unowned entries returned by the managed directory.
    final selected = paths.toSet();
    final entries = await _service.listStorageEntries();
    _scope.ensureCurrent(scope);
    for (final entry in entries) {
      if (!selected.contains(entry.path)) continue;
      if (!_canClean(entry.path, _protectedStoragePaths())) continue;
      await _service.deleteFiles([entry.path]);
      _scope.ensureCurrent(scope);
    }
  }

  // All accounts and the guest share one directory. Only read ownership
  // fields, including pre-migration records; never publish other users' tasks.
  Set<String> _protectedStoragePaths({MediaDownloadTask? except}) {
    final paths = <String>{
      for (final task in _snapshot.tasks)
        if (!identical(task, except)) ..._taskStoragePaths(task),
    };
    final own = except == null ? null : _storageKey(accountId);
    for (final key in _storage.taskKeys) {
      paths.addAll(
        storedDownloadKeys(
          _storage.get(key),
          skipTaskId: key == own ? except?.id : null,
        ),
      );
    }
    return paths;
  }

  bool _canClean(String path, Set<String> protected) {
    // A running backend may create a partial before reporting its first path.
    if (_runs.isNotEmpty) return false;
    final key = downloadStorageKey(path);
    if (protected.contains(key)) return false;
    const backup = '.zeluna-replace';
    return !key.endsWith(backup) ||
        !protected.contains(key.substring(0, key.length - backup.length));
  }

  List<AccountOwnedDownload> ownedDownloads() => List.unmodifiable(
    _snapshot.tasks.map(
      (task) => AccountOwnedDownload(
        id: task.id,
        temporaryPath: task.temporaryPath,
        localPath: task.localPath,
      ),
    ),
  );

  /// Used by durable account-deletion recovery after the UI scope has moved
  /// on. The account id is mandatory to avoid cancelling a new account's run
  /// that happens to have the same stable task id.
  void cancelOwnedDownload(String accountId, String taskId) {
    final matches = _runs.values
        .where(
          (run) => run.scope.accountId == accountId && run.taskId == taskId,
        )
        .toList(growable: false);
    for (final run in matches) {
      _service.cancel(taskId, controlId: run.controlId);
    }
  }

  Future<void> quiesce() async {
    if (!_scope.loaded || _scope.disposed) {
      await _writeQueue;
      return;
    }
    final scope = _scope.capture();
    if (_snapshot.tasks.any((task) => task.isActive)) {
      final tasks = _snapshot.tasks
          .map((task) => task.isActive ? _pausedTask(scope, task) : task)
          .toList(growable: false);
      _publish(scope, DownloadSnapshot(tasks: tasks));
    }
    if (_scope.isCurrent(scope)) await _persistNow(scope);

    final runs = _runs.values
        .where((run) => run.scope == scope)
        .map((run) => run.future)
        .toList(growable: false);
    if (runs.isNotEmpty) {
      await Future.wait(
        runs,
      ).timeout(quiesceTimeout, onTimeout: () => const <void>[]);
    }
    await settleWrites();
  }

  Future<void> settleWrites() async {
    final scope = _scope.loaded && !_scope.disposed ? _scope.capture() : null;
    final hadPendingProgress = _cancelPersistTimer();
    if (hadPendingProgress && scope != null && _scope.isCurrent(scope)) {
      await _persistSnapshot(scope, _snapshot.tasks);
    }
    await _writeQueue;
  }

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _resetVerification();
    _wakeSlotWaiters();
    _cancelPersistTimer();
    for (final run in _runs.values.toList(growable: false)) {
      run.stop();
      _service.pause(run.taskId, controlId: run.controlId);
    }
    _runs.clear();
    _resumeLines.clear();
    _byId.clear();
  }

  Future<void> _pauseDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    final task = _task(taskId);
    if (task == null || !task.isActive) return;
    _replaceTask(scope, _pausedTask(scope, task));
    await _persistNow(scope);
  }

  MediaDownloadTask _pausedTask(_DownloadScope scope, MediaDownloadTask task) {
    final run = _run(scope, task.id);
    if (run != null) {
      _service.pause(task.id, controlId: run.controlId);
      run.stop();
    }
    return task.copyWith(
      status: MediaDownloadTaskStatus.paused,
      updatedAt: _now(),
      message: '下载已暂停',
    );
  }

  Future<void> _resumeDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    if (!supportsDownloads) return;
    var task = _task(taskId);
    if (task == null || task.isActive) return;

    final finishingRun = _run(scope, taskId);
    if (finishingRun != null) {
      await finishingRun.future;
      _scope.ensureCurrent(scope);
      task = _task(taskId);
      if (task == null || task.isActive) return;
    }

    if (task.verificationPending) {
      if (task.hasLocalDownload) return;
      task = await verifyForPlayback(task);
      _scope.ensureCurrent(scope);
      if (task == null || task.isActive) return;
    }
    if (task.isPlayable && await _service.fileExists(task.localPath)) {
      _scope.ensureCurrent(scope);
      return;
    }
    _scope.ensureCurrent(scope);
    MediaDownloadTask? retired;
    if (task.status == MediaDownloadTaskStatus.cancelled ||
        task.status == MediaDownloadTaskStatus.missing ||
        task.status == MediaDownloadTaskStatus.corrupt ||
        (task.status == MediaDownloadTaskStatus.completed &&
            !await _service.fileExists(task.localPath))) {
      _scope.ensureCurrent(scope);
      retired = task;
      task = _withoutFiles(task).copyWith(
        url: null,
        lineId: null,
        providerName: null,
        format: null,
        headers: const {},
      );
    }
    task = task.copyWith(
      status: MediaDownloadTaskStatus.queued,
      updatedAt: _now(),
      message: task.downloadedBytes > 0 ? '等待继续下载' : '等待下载',
    );
    _replaceTask(scope, task);
    await _persistNow(scope);
    if (retired != null) {
      await _deleteUnownedFiles([retired.temporaryPath, retired.localPath]);
    }
    _scope.ensureCurrent(scope);
    unawaited(
      _launchDownload(
        scope,
        taskId,
        preferStoredLine: task.url?.trim().isNotEmpty == true,
      ),
    );
  }

  Future<void> _cancelDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    final task = _task(taskId);
    if (task == null || task.status == MediaDownloadTaskStatus.completed) {
      return;
    }
    final run = _run(scope, taskId);
    final stopped =
        run != null && _service.cancel(taskId, controlId: run.controlId);
    run?.stop();
    _replaceTask(
      scope,
      _withoutFiles(task).copyWith(
        status: MediaDownloadTaskStatus.cancelled,
        updatedAt: _now(),
        message: '下载已取消',
      ),
    );
    await _persistNow(scope);
    if (!stopped) await _deleteUnownedFiles([task.temporaryPath]);
  }

  Future<void> _removeDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    var task = _task(taskId);
    if (task == null) return;
    final paths = <String?>[task.temporaryPath, task.localPath];
    if (task.status != MediaDownloadTaskStatus.completed) {
      await _cancelDownload(scope, taskId);
      _scope.ensureCurrent(scope);
      task = _task(taskId) ?? task;
      paths.addAll([task.temporaryPath, task.localPath]);
    }
    // Retire this generation before publishing removal. A new task with the
    // same stable id must not adopt the old transfer or its late callbacks.
    final run = _runs.remove(_runKey(scope, taskId));
    _resumeLines.remove(taskId);
    _publish(
      scope,
      DownloadSnapshot(
        tasks: _snapshot.tasks
            .where((item) => item.id != taskId)
            .toList(growable: false),
      ),
    );
    await _persistNow(scope);

    Future<void> cleanup() async {
      if (run != null) await run.future;
      await _deleteUnownedFiles(paths);
    }

    if (run == null) {
      await cleanup();
    } else {
      unawaited(cleanup().onError((_, _) {}));
    }
  }

  Future<void> _launchDownload(
    _DownloadScope scope,
    String taskId, {
    bool preferStoredLine = false,
  }) {
    _scope.ensureCurrent(scope);
    final key = _runKey(scope, taskId);
    final active = _runs[key];
    if (active != null) return active.future;

    final run = _DownloadRun(
      scope: scope,
      taskId: taskId,
      controlId: 'download-control:${scope.epoch}:${++_runSequence}:$taskId',
    );
    _runs[key] = run;
    run.future = _runDownload(run, preferStoredLine: preferStoredLine);
    return run.future;
  }

  Future<void> _runDownload(
    _DownloadRun run, {
    required bool preferStoredLine,
  }) async {
    var acquired = false;
    try {
      acquired = await _acquireSlot(run);
      if (!acquired) return;
      await _performDownload(run, preferStoredLine: preferStoredLine);
    } catch (_) {
      final task = _taskForRun(run);
      if (task != null &&
          task.status != MediaDownloadTaskStatus.cancelled &&
          task.status != MediaDownloadTaskStatus.paused) {
        _replaceTask(
          run.scope,
          task.copyWith(
            status: MediaDownloadTaskStatus.failed,
            updatedAt: _now(),
            message: '下载失败，可稍后重试',
          ),
        );
        await _persistNow(run.scope);
      }
    } finally {
      if (acquired) {
        _releaseSlot();
      } else {
        // A just-awakened waiter may have been paused before claiming its slot.
        _wakeSlotWaiters();
      }
      final key = _runKey(run.scope, run.taskId);
      if (identical(_runs[key], run)) _runs.remove(key);
    }
  }

  Future<void> _performDownload(
    _DownloadRun run, {
    required bool preferStoredLine,
  }) async {
    var task = _taskForRun(run);
    if (!_canContinue(task)) return;

    MediaDownloadResult? lastResult;
    // Use the original in-memory line, never a reconstructed "clean" line
    // that loses its provider, expiry, or ad classification after a pause.
    final storedLine = preferStoredLine ? _resumeLines[run.taskId] : null;
    if (storedLine != null &&
        automaticDownloadCandidates(
          [storedLine],
          subject: task!.subject,
          episode: task.episode,
          now: _now(),
        ).isNotEmpty) {
      lastResult = await _downloadLine(run, storedLine);
      if (lastResult.success || lastResult.paused || lastResult.cancelled) {
        return;
      }
    }

    task = _taskForRun(run);
    if (!_canContinue(task)) return;
    if (task!.status != MediaDownloadTaskStatus.resolving) {
      _replaceTask(
        run.scope,
        task.copyWith(
          status: MediaDownloadTaskStatus.resolving,
          updatedAt: _now(),
          message: lastResult == null ? '正在查找可下载线路' : '当前线路失败，正在换线',
        ),
      );
      await _persistNow(run.scope);
    }
    task = _taskForRun(run);
    if (!_canContinue(task)) return;

    List<PlaybackLine> lines;
    try {
      lines = await _resolveLines(task!.subject, task.episode);
    } catch (_) {
      final latest = _taskForRun(run);
      if (!_canContinue(latest)) return;
      _replaceTask(
        run.scope,
        latest!.copyWith(
          status: MediaDownloadTaskStatus.failed,
          updatedAt: _now(),
          message: '查找下载线路失败，请稍后重试',
        ),
      );
      await _persistNow(run.scope);
      return;
    }

    task = _taskForRun(run);
    if (!_canContinue(task)) return;
    final previous = task!;
    final candidates =
        automaticDownloadCandidates(
              lines,
              subject: previous.subject,
              episode: previous.episode,
              now: _now(),
            )
            .where(
              (line) =>
                  lastResult == null ||
                  line.url != previous.url ||
                  !_sameStringMap(line.headers, previous.headers),
            )
            .toList(growable: false);
    if (candidates.isEmpty) {
      final onlySegmented = lines.any(
        (line) => line.available && isSegmentedDownloadLine(line),
      );
      _replaceTask(
        run.scope,
        task.copyWith(
          status: MediaDownloadTaskStatus.failed,
          updatedAt: _now(),
          message: onlySegmented
              ? '没有找到可以离线下载的线路'
              : (lastResult?.message ?? '没有找到可直接下载的单文件线路'),
        ),
      );
      await _persistNow(run.scope);
      return;
    }

    for (var index = 0; index < candidates.length; index++) {
      final latest = _taskForRun(run);
      if (!_canContinue(latest)) return;
      final candidate = candidates[index];
      if (lastResult != null) await _discardPartialDownload(run, latest!);
      var attempt = 0;
      while (true) {
        lastResult = await _downloadLine(run, candidate);
        if (lastResult.success || lastResult.paused || lastResult.cancelled) {
          return;
        }
        attempt++;
        if (attempt >= retryAttemptsPerLine ||
            lastResult.outcome == MediaDownloadOutcome.unsupported) {
          break;
        }
        final retryTask = _taskForRun(run);
        if (!_canContinue(retryTask)) return;
        if (!lastResult.canRetryInPlace) {
          await _discardPartialDownload(run, retryTask!);
        }
        final resetTask = _taskForRun(run);
        if (!_canContinue(resetTask)) return;
        final delay = _retryDelay(attempt);
        _replaceTask(
          run.scope,
          resetTask!.copyWith(
            status: MediaDownloadTaskStatus.resolving,
            updatedAt: _now(),
            message: '线路暂时失败，${delay.inMilliseconds}ms 后重试',
          ),
        );
        await _persistNow(run.scope);
        if (!await _waitForRetry(run, delay)) return;
      }
      if (index + 1 < candidates.length) {
        final failed = _taskForRun(run);
        if (!_canContinue(failed)) return;
        _replaceTask(
          run.scope,
          failed!.copyWith(
            status: MediaDownloadTaskStatus.resolving,
            updatedAt: _now(),
            message: '${failed.providerName ?? '当前线路'}失败，正在尝试下一条',
          ),
        );
        await _persistNow(run.scope);
      }
    }

    final failed = _taskForRun(run);
    if (_canContinue(failed)) {
      _replaceTask(
        run.scope,
        failed!.copyWith(
          status: MediaDownloadTaskStatus.failed,
          updatedAt: _now(),
          message: lastResult?.message ?? '所有可下载线路都失败',
        ),
      );
      await _persistNow(run.scope);
    }
  }

  Future<MediaDownloadResult> _downloadLine(
    _DownloadRun run,
    PlaybackLine line,
  ) async {
    var task = _taskForRun(run);
    if (!_canContinue(task) || line.url == null) return _staleResult;
    // Providers may reuse and mutate a header map. Bind the bytes and the
    // request to one snapshot, including retries and pause/resume.
    final headers = Map<String, String>.unmodifiable(line.headers);
    if ((task!.temporaryPath != null || task.localPath != null) &&
        (_usesSharedFiles(task) ||
            (task.lineId != null && task.lineId != line.id) ||
            (task.url != null &&
                (task.url != line.url ||
                    !_sameStringMap(task.headers, headers))))) {
      await _discardPartialDownload(run, task);
      task = _taskForRun(run);
      if (!_canContinue(task)) return _staleResult;
    }
    _resumeLines[run.taskId] = line;
    task = task!.copyWith(
      status: MediaDownloadTaskStatus.downloading,
      updatedAt: _now(),
      lineId: line.id,
      providerName: line.providerName,
      format: line.format,
      url: line.url,
      headers: headers,
      message: '正在通过 ${line.providerName} 下载',
    );
    _replaceTask(run.scope, task);
    await _persistNow(run.scope);
    final persistedTask = _taskForRun(run);
    if (!_canContinue(persistedTask)) return _staleResult;
    task = persistedTask!;
    // Eligibility can change during a write, while another candidate is
    // active, or during retry backoff (expiry or a new local ad report).
    if (automaticDownloadCandidates(
      [line],
      subject: task.subject,
      episode: task.episode,
      now: _now(),
    ).isEmpty) {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.unsupported,
        message: '该线路已过期或不再适合自动下载',
      );
    }

    final producedPaths = <String?>{task.temporaryPath, task.localPath};
    MediaDownloadResult result;
    try {
      result = await _service.download(
        // The stable task id belongs to persisted product state. A separate
        // run-scoped file id prevents a timed-out old account/run from
        // writing to the same default path as a newer run of the same media.
        taskId: _fileTaskId(run),
        controlId: run.controlId,
        url: line.url!,
        title: '${task.subject.title}_EP${task.episode.number}',
        headers: headers,
        format: line.format,
        temporaryPath: task.temporaryPath,
        targetPath: task.localPath,
        etag: task.etag,
        lastModified: task.lastModified,
        onProgress: (progress) {
          producedPaths
            ..add(progress.temporaryPath)
            ..add(progress.targetPath);
          _updateDownloadProgress(run, progress);
        },
      );
    } catch (_) {
      if (_taskForRun(run) == null) {
        await _deleteUnownedFiles(producedPaths);
      }
      rethrow;
    }

    var latest = _taskForRun(run);
    if (latest == null || latest.status == MediaDownloadTaskStatus.cancelled) {
      await _deleteUnownedFiles({
        ...producedPaths,
        result.temporaryPath,
        result.path,
      });
      return result;
    }
    if (latest.status == MediaDownloadTaskStatus.paused) {
      if (result.success) {
        // A backend may finish just after pause wins the controller race.
        // Keep the user-visible task paused and remove the untracked final
        // artifact rather than silently promoting or leaking it.
        await _deleteUnownedFiles([result.path]);
      }
      return result;
    }
    if (result.success) {
      _replaceTask(
        run.scope,
        latest.copyWith(
          status: MediaDownloadTaskStatus.verifying,
          updatedAt: _now(),
          message: '正在校验下载文件',
        ),
      );
      await _persistNow(run.scope);
      final verification = await _service.verifyFile(
        result.path,
        expectedBytes: result.bytes > 0 ? result.bytes : null,
      );
      final verifiedTask = _taskForRun(run);
      if (verifiedTask == null ||
          verifiedTask.status == MediaDownloadTaskStatus.cancelled) {
        await _deleteUnownedFiles({result.path});
        return result;
      }
      if (verifiedTask.status == MediaDownloadTaskStatus.paused) {
        await _deleteUnownedFiles([result.path]);
        return result;
      }
      if (!verification.isValid) {
        final status = verification.status == MediaDownloadFileStatus.missing
            ? MediaDownloadTaskStatus.missing
            : MediaDownloadTaskStatus.corrupt;
        _replaceTask(
          run.scope,
          verifiedTask.copyWith(
            status: status,
            updatedAt: _now(),
            message: status == MediaDownloadTaskStatus.missing
                ? '下载完成后找不到本地文件'
                : '下载文件完整性校验失败，请重新下载',
          ),
        );
        await _persistNow(run.scope);
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: status == MediaDownloadTaskStatus.missing
              ? '下载完成后找不到本地文件'
              : '下载文件完整性校验失败，请重新下载',
          path: result.path,
          bytes: verification.bytes,
          totalBytes: result.totalBytes,
          etag: result.etag,
          lastModified: result.lastModified,
        );
      }
      latest = verifiedTask;
    }
    final nextStatus = switch (result.outcome) {
      MediaDownloadOutcome.completed => MediaDownloadTaskStatus.completed,
      MediaDownloadOutcome.paused => MediaDownloadTaskStatus.paused,
      MediaDownloadOutcome.cancelled => MediaDownloadTaskStatus.cancelled,
      MediaDownloadOutcome.failed ||
      MediaDownloadOutcome.unsupported => MediaDownloadTaskStatus.failed,
    };
    _replaceTask(
      run.scope,
      latest.copyWith(
        status: nextStatus,
        updatedAt: _now(),
        downloadedBytes: result.cancelled ? 0 : result.bytes,
        totalBytes: result.cancelled ? 0 : result.totalBytes,
        completedUnits: result.cancelled ? 0 : result.completedUnits,
        totalUnits: result.cancelled ? 0 : result.totalUnits,
        temporaryPath: result.cancelled ? null : result.temporaryPath,
        localPath: result.success ? result.path : latest.localPath,
        etag: result.cancelled ? null : result.etag,
        lastModified: result.cancelled ? null : result.lastModified,
        message: result.message,
      ),
    );
    await _persistNow(run.scope);
    return result;
  }

  void _updateDownloadProgress(
    _DownloadRun run,
    MediaDownloadProgress progress,
  ) {
    final task = _taskForRun(run);
    if (task == null || task.status != MediaDownloadTaskStatus.downloading) {
      return;
    }
    _replaceTask(
      run.scope,
      task.copyWith(
        updatedAt: _now(),
        downloadedBytes: progress.downloadedBytes,
        totalBytes: progress.totalBytes,
        completedUnits: progress.completedUnits,
        totalUnits: progress.totalUnits,
        temporaryPath: progress.temporaryPath,
        localPath: progress.targetPath.trim().isEmpty
            ? task.localPath
            : progress.targetPath,
        etag: progress.etag,
        lastModified: progress.lastModified,
      ),
    );
    _schedulePersist(run);
  }

  // An inherited partial may also belong to a different account or task.
  // Never hand a shared file to a backend that can truncate it on resume.
  bool _usesSharedFiles(MediaDownloadTask task) {
    final owned = _protectedStoragePaths(except: task);
    return [task.temporaryPath, task.localPath].whereType<String>().any(
      (path) => owned.contains(downloadStorageKey(path)),
    );
  }

  MediaDownloadTask _withoutFiles(MediaDownloadTask task) => task.copyWith(
    downloadedBytes: 0,
    totalBytes: 0,
    completedUnits: 0,
    totalUnits: 0,
    temporaryPath: null,
    localPath: null,
    etag: null,
    lastModified: null,
  );

  Future<void> _discardPartialDownload(
    _DownloadRun run,
    MediaDownloadTask task,
  ) async {
    if (!identical(_taskForRun(run), task)) return;
    _replaceTask(run.scope, _withoutFiles(task));
    await _persistNow(run.scope);
    await _deleteUnownedFiles([task.temporaryPath, task.localPath]);
  }

  Future<void> _deleteUnownedFiles(Iterable<String?> paths) async {
    // A late transfer can finish after an account switch. Wait for its last
    // progress write, then protect the original owner's resumable files too.
    await _writeQueue;
    final owned = _protectedStoragePaths();
    await _service.deleteFiles(
      paths.whereType<String>().toSet().where(
        (path) => !owned.contains(downloadStorageKey(path)),
      ),
    );
  }

  Future<MediaDownloadTask> _verifyRestoredFile(MediaDownloadTask task) async {
    if (task.status == MediaDownloadTaskStatus.completed) {
      final verification = await _service.verifyFile(
        task.localPath,
        expectedBytes: task.totalBytes > 0 ? task.totalBytes : null,
      );
      final nextStatus = switch (verification.status) {
        MediaDownloadFileStatus.valid => MediaDownloadTaskStatus.completed,
        MediaDownloadFileStatus.missing => MediaDownloadTaskStatus.missing,
        MediaDownloadFileStatus.corrupt => MediaDownloadTaskStatus.corrupt,
      };
      if (nextStatus != task.status) {
        task = task.copyWith(
          status: nextStatus,
          updatedAt: _now(),
          message: switch (nextStatus) {
            MediaDownloadTaskStatus.missing => '本地文件已不存在，请重新下载',
            MediaDownloadTaskStatus.corrupt => '本地文件大小异常，请重新下载',
            _ => task.message,
          },
        );
      }
    }
    if (task.downloadedBytes > 0 &&
        task.status != MediaDownloadTaskStatus.completed &&
        !await _service.fileExists(task.temporaryPath)) {
      task = task.copyWith(
        downloadedBytes: 0,
        totalBytes: 0,
        completedUnits: 0,
        totalUnits: 0,
        temporaryPath: null,
        etag: null,
        lastModified: null,
        message: task.status == MediaDownloadTaskStatus.paused
            ? '临时文件已不存在，将重新下载'
            : task.message,
      );
    }
    return task.verificationPending
        ? task.copyWith(verificationPending: false)
        : task;
  }

  Future<List<MediaDownloadTask>> _readTasks(
    _DownloadScope scope,
    bool deferVerification,
  ) async {
    final storageKey = _storageKey(scope.accountId);
    final value = _storage.get(storageKey);
    if (value is! List) return const [];
    final tasks = <MediaDownloadTask>[];
    var migrated = false;
    for (final raw in value.whereType<Map>()) {
      final json = raw.cast<String, dynamic>();
      MediaDownloadTask task;
      try {
        if (json.containsKey('status') && json.containsKey('id')) {
          task = MediaDownloadTask.fromJson(json);
          final rawHeaders = json['headers'];
          final storedHeaders = rawHeaders is Map
              ? {
                  for (final entry in rawHeaders.entries)
                    entry.key.toString(): entry.value.toString(),
                }
              : const <String, String>{};
          final storedUrl = json['url']?.toString().trim() ?? '';
          final storedMessage = json['message']?.toString() ?? '';
          if (json['version'] != 3 ||
              !_sameStringMap(storedHeaders, task.headers) ||
              storedUrl != (task.url ?? '') ||
              storedMessage != task.message) {
            migrated = true;
          }
        } else {
          task = MediaDownloadTask.fromLegacy(LibraryEntry.fromJson(json));
          migrated = true;
        }
      } catch (_) {
        migrated = true;
        continue;
      }
      if (task.id.trim().isEmpty ||
          task.subject.title.trim().isEmpty ||
          task.episode.id == 0) {
        migrated = true;
        continue;
      }
      if (task.isActive) {
        task = task.copyWith(
          status: MediaDownloadTaskStatus.paused,
          updatedAt: _now(),
          message: '上次下载已中断，可以继续下载',
        );
        migrated = true;
      }
      if (task.status == MediaDownloadTaskStatus.completed ||
          task.downloadedBytes > 0) {
        if (deferVerification) {
          task = task.copyWith(verificationPending: true);
        } else {
          final checked = await _verifyRestoredFile(task);
          _scope.ensureConfigured(scope);
          if (!identical(checked, task)) migrated = true;
          task = checked;
        }
      }
      tasks.add(task);
    }
    if (migrated) {
      await _persistSnapshot(scope, tasks);
    }
    return tasks;
  }

  MediaDownloadTask? _task(String taskId) => _byId[taskId];

  MediaDownloadTask? _taskForRun(_DownloadRun run) {
    if (!_scope.isCurrent(run.scope) ||
        !identical(_runs[_runKey(run.scope, run.taskId)], run)) {
      return null;
    }
    return _task(run.taskId);
  }

  bool _canContinue(MediaDownloadTask? task) =>
      task != null &&
      task.status != MediaDownloadTaskStatus.paused &&
      task.status != MediaDownloadTaskStatus.cancelled;

  _DownloadRun? _run(_DownloadScope scope, String taskId) =>
      _runs[_runKey(scope, taskId)];

  void _replaceTask(_DownloadScope scope, MediaDownloadTask task) {
    _scope.ensureCurrent(scope);
    if (!_byId.containsKey(task.id)) return;
    _byId[task.id] = task;
    if (task.status == MediaDownloadTaskStatus.completed ||
        task.status == MediaDownloadTaskStatus.cancelled ||
        task.status == MediaDownloadTaskStatus.corrupt ||
        task.status == MediaDownloadTaskStatus.missing) {
      _resumeLines.remove(task.id);
    }
    _snapshot = DownloadSnapshot(
      tasks: List.unmodifiable(
        _snapshot.tasks.map((item) => item.id == task.id ? task : item),
      ),
    );
    _publishSnapshot(_snapshot);
  }

  void _publish(_DownloadScope scope, DownloadSnapshot value) {
    _scope.ensureCurrent(scope);
    _byId
      ..clear()
      ..addEntries(value.tasks.map((task) => MapEntry(task.id, task)));
    _snapshot = DownloadSnapshot(
      tasks: List<MediaDownloadTask>.unmodifiable(value.tasks),
    );
    _publishSnapshot(_snapshot);
  }

  void _schedulePersist(_DownloadRun run) {
    if (!_scope.isCurrent(run.scope)) return;
    final key = _runKey(run.scope, run.taskId);
    final timestamp = _now();
    final last = _persistedAt[key];
    if (last == null || timestamp.difference(last) >= progressPersistInterval) {
      _persistedAt[key] = timestamp;
      unawaited(
        _persistSnapshot(run.scope, _snapshot.tasks).onError((_, _) {}),
      );
      return;
    }
    if (_persistTimer?.isActive ?? false) return;
    _persistTimerScope = run.scope;
    _persistTimer = Timer(progressPersistInterval, () {
      final scope = _persistTimerScope;
      _persistTimer = null;
      _persistTimerScope = null;
      if (scope == null || !_scope.isCurrent(scope)) return;
      _persistedAt[key] = _now();
      unawaited(_persistSnapshot(scope, _snapshot.tasks).onError((_, _) {}));
    });
  }

  Future<void> _persistNow(_DownloadScope scope) {
    if (!_scope.isCurrent(scope)) return Future<void>.value();
    _cancelPersistTimer();
    return _persistSnapshot(scope, _snapshot.tasks);
  }

  Future<void> _persistSnapshot(
    _DownloadScope scope,
    List<MediaDownloadTask> tasks,
  ) {
    final storageKey = _storageKey(scope.accountId);
    final serialized = tasks
        .map((task) => task.toJson())
        .toList(growable: false);
    final operation = _writeQueue.then(
      (_) => _storage.put(storageKey, serialized),
    );
    _writeQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<bool> _acquireSlot(_DownloadRun run) async {
    while (_activeSlots >= maxConcurrentDownloads) {
      if (!_canContinue(_taskForRun(run))) return false;
      final waiter = Completer<void>();
      _slotWaiters.add(waiter);
      try {
        await Future.any([waiter.future, run.stopSignal.future]);
      } finally {
        _slotWaiters.remove(waiter);
      }
      if (run.stopSignal.isCompleted) return false;
    }
    if (!_canContinue(_taskForRun(run))) return false;
    _activeSlots++;
    return true;
  }

  void _releaseSlot() {
    if (_activeSlots > 0) _activeSlots--;
    _wakeSlotWaiters();
  }

  void _wakeSlotWaiters({bool force = false}) {
    var limit = force || _scope.disposed
        ? _slotWaiters.length
        : maxConcurrentDownloads - _activeSlots;
    while (_slotWaiters.isNotEmpty && limit-- > 0) {
      final waiter = _slotWaiters.first;
      _slotWaiters.remove(waiter);
      waiter.complete();
    }
  }

  Duration _retryDelay(int attempt) {
    final shift = (attempt - 1).clamp(0, 5).toInt();
    final multiplier = 1 << shift;
    final milliseconds = retryBaseDelay.inMilliseconds * multiplier;
    return Duration(milliseconds: milliseconds.clamp(0, 8000).toInt());
  }

  Future<bool> _waitForRetry(_DownloadRun run, Duration delay) async {
    final winner = await Future.any<Object?>([
      Future<Object?>.delayed(delay),
      run.stopSignal.future.then<Object?>((_) => true),
    ]);
    if (winner != null) return false;
    return _canContinue(_taskForRun(run));
  }

  bool _cancelPersistTimer() {
    final hadPending = _persistTimer?.isActive ?? false;
    _persistTimer?.cancel();
    _persistTimer = null;
    _persistTimerScope = null;
    return hadPending;
  }

  String _storageKey(String? accountId) =>
      AccountController.libraryKeyFor(accountId, 'offlineTasks');

  String _runKey(_DownloadScope scope, String taskId) =>
      '${scope.epoch}:$taskId';

  String _fileTaskId(_DownloadRun run) {
    final scopedId = '${run.scope.accountId ?? ''}|${run.controlId}';
    return 'download-${stableDigest(scopedId)}';
  }
}

final class _DownloadRun {
  _DownloadRun({
    required this.scope,
    required this.taskId,
    required this.controlId,
  });

  final _DownloadScope scope;
  final String taskId;
  final String controlId;
  final Completer<void> stopSignal = Completer<void>();
  late final Future<void> future;

  void stop() {
    if (!stopSignal.isCompleted) stopSignal.complete();
  }
}

typedef _DownloadScope = AccountScope<DownloadController>;

const _staleResult = MediaDownloadResult(
  outcome: MediaDownloadOutcome.cancelled,
  message: '下载作用域已失效',
);

bool _sameStringMap(Map<String, String> left, Map<String, String> right) {
  if (left.length != right.length) return false;
  for (final entry in left.entries) {
    if (right[entry.key] != entry.value) return false;
  }
  return true;
}

Set<String> _taskStoragePaths(MediaDownloadTask task) => {
  for (final path in [
    task.localPath,
    task.temporaryPath,
    ...task.legacyLocalPaths,
  ])
    if (path != null && path.trim().isNotEmpty) downloadStorageKey(path),
};

bool _isTemporaryStoragePath(String path) {
  final lower = path.trim().toLowerCase();
  return lower.endsWith('.part') ||
      lower.endsWith('.hls.part') ||
      lower.endsWith('.zeluna-replace');
}

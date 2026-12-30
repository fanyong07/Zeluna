import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' show Random, max;

import 'package:flutter/foundation.dart' show mapEquals;

import '../accounts/account_controller.dart';
import '../accounts/local_account_repository.dart';
import '../core/identity/account_scope.dart';
import '../core/identity/stable_identity.dart';
import '../core/local_store.dart';
import '../core/serial_queue.dart';
import '../data/download_locations.dart';
import '../data/media_download_backend.dart';
import '../data/media_download_line_selector.dart';
import '../data/media_download_result.dart';
import '../data/media_download_service.dart';
import '../data/media_download_task.dart';
import '../domain/anime_models.dart';
import '../rules/rule_playback_cancellation.dart';

part 'download_location_controller.dart';

typedef DownloadLineResolver =
    Future<List<PlaybackLine>> Function(
      AnimeSubject subject,
      AnimeEpisode episode,
    );
typedef _CancellableDownloadLineResolver =
    Future<List<PlaybackLine>> Function(
      AnimeSubject subject,
      AnimeEpisode episode, {
      RulePlaybackCancellationToken? cancellationToken,
    });
typedef DownloadSnapshotPublisher = void Function(DownloadSnapshot snapshot);

final class DownloadSnapshot {
  const DownloadSnapshot({this.tasks = const []});

  final List<MediaDownloadTask> tasks;

  // Hidden tasks still own their files. Only filter the list sent to the UI.
  List<MediaDownloadTask> visibleTasks(bool Function(AnimeSubject) allows) {
    bool visible(MediaDownloadTask row) => allows(row.subject);
    return tasks.every(visible)
        ? tasks
        : List.unmodifiable(tasks.where(visible));
  }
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
    required EnumerableStore storage,
    required MediaDownloadService service,
    required DownloadLineResolver resolveLines,
    required DownloadSnapshotPublisher publishSnapshot,
    bool Function(AnimeSubject)? canAccessSubject,
    DateTime Function()? now,
    this.networkCheck,
    this.networkChanges,
    this.wifiOnly,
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
       _canAccessSubject =
           canAccessSubject ?? ((subject) => !subject.isRestricted),
       _now = now ?? DateTime.now {
    service.locations?.attach(storage);
  }

  final EnumerableStore _storage;
  final MediaDownloadService _service;
  final DownloadLineResolver _resolveLines;
  final DownloadSnapshotPublisher _publishSnapshot;
  final bool Function(AnimeSubject) _canAccessSubject;
  final DateTime Function() _now;
  final Future<bool?> Function()? networkCheck;
  final Stream<void>? networkChanges;
  final bool Function()? wifiOnly;
  final Duration progressPersistInterval;
  final Duration quiesceTimeout;
  final int maxConcurrentDownloads;
  final int retryAttemptsPerLine;
  final Duration retryBaseDelay;

  var _list = _DownloadList();
  final _scope = AccountScopeGate<DownloadController>(
    notLoaded: 'DownloadController has not been loaded',
    closed: 'DownloadController has been disposed',
    interrupted: () => const AccountException('账号已切换，请重新打开下载管理'),
    stale: () => const AccountException('账号已切换，请在当前账号下重新操作'),
  );
  var _activeSlots = 0;
  final _runs = <(_DownloadScope, String), _DownloadRun>{};
  // The one-time permission follows only this queued task instance and run.
  // It is neither stored with the file nor inherited on a later resume.
  final _waiting = <MediaDownloadTask, bool>{};
  final _resumeLines = <String, PlaybackLine>{};
  // A tile may still hold the previous task for one frame after publication.
  // Weak keys let that exact tile reuse its result without retaining old lists.
  var _fileChecks = Expando<Future<MediaDownloadTask?>>();
  Future<void>? _restoreSweep;
  Future<void> _foregroundTail = Future<void>.value();
  final _writeQueue = SerialQueue();
  // Tasks are replaced, never edited. Re-encode only the changed rows.
  final _rows = Expando<Map<String, dynamic>>();
  Timer? _persistTimer;
  bool _pendingProgress = false;
  bool _changingLocation = false;

  DownloadSnapshot get snapshot => _list.snapshot;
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
    final previous = _list;
    final hadPendingProgress = _cancelPersistTimer();

    final scope = _scope.begin(accountId, contextVersion);
    for (final run in _runs.values.toList(growable: false)) {
      run.lookup?.cancel();
    }
    _resetVerification();
    _resumeLines.clear();
    _list = _DownloadList();
    _waiting.clear();

    if (hadPendingProgress && previousScope != null) {
      await _persistSnapshot(previousScope, previous);
    }
    await _writeQueue.settled;
    _scope.ensureConfigured(scope);

    final restored = await _readTasks(scope, deferVerification);
    _scope.ensureConfigured(scope);
    _list.reset(restored);
    _scope.ready(scope);
    return snapshot;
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
    if (!_scope.loaded || !_canAccessSubject(task.subject)) return null;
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
    return identical(_task(task.id), checked) && _canAccessSubject(task.subject)
        ? checked
        : null;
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
    // Publish the first screen promptly, then scale batches with library size.
    // Always keep the 150ms bound when verification is I/O-limited.
    var batchSize = 24;
    var changed = false;
    void flush() {
      if (ready.isEmpty || !_scope.isCurrent(scope)) return;
      ready.removeWhere((task, _) => !identical(_task(task.id), task));
      if (ready.isEmpty) return;
      changed |= ready.entries.any((row) => _needsWrite(row.key, row.value));
      _replaceTasks(scope, ready.values);
      ready.clear();
      batchSize = max(24, snapshot.tasks.length ~/ 24);
      elapsed.reset();
    }

    for (final task in snapshot.tasks) {
      if (!_scope.isCurrent(scope)) return;
      if (!task.verificationPending || !identical(_task(task.id), task)) {
        continue;
      }
      final checked = await _checkOnce(scope, task);
      if (!_scope.isCurrent(scope)) return;
      if (checked != null) ready[task] = checked;
      if (ready.length >= batchSize || elapsed.elapsedMilliseconds >= 150) {
        flush();
      }
    }
    flush();
    if (changed && _scope.isCurrent(scope)) await _persistVerification(scope);
  }

  Future<String> queueOffline(
    AnimeSubject subject,
    AnimeEpisode? episode, {
    bool allowMobile = false,
  }) async {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject)) return '当前内容不可用';
    if (episode == null) return '当前条目没有可下载的集数';
    if (!supportsDownloads) {
      return '网页版暂不支持离线下载，请使用桌面或移动客户端';
    }

    final subjectKey = subject.identityKey;
    final episodeKey = episode.scopedKey(subjectKey: subjectKey);
    final existing = snapshot.tasks
        .where(
          (item) =>
              sameSubjectIdentity(item.subject, subject) &&
              item.episode.scopedKey(subjectKey: item.subject.identityKey) ==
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
      final resumed = await _resumeDownload(scope, existing, allowMobile);
      return resumed ? '已重新开始下载' : '下载任务已变化，请查看下载管理';
    }

    await queueOfflineBatch(subject, [episode], allowMobile: allowMobile);
    return '已加入下载队列';
  }

  /// Commit all new intents together before starting any network work. Existing
  /// resumable tasks keep their original files and use the guarded resume path.
  Future<int> queueOfflineBatch(
    AnimeSubject subject,
    List<AnimeEpisode> episodes, {
    bool allowMobile = false,
  }) async {
    final scope = _scope.capture();
    if (!_canAccessSubject(subject) || !supportsDownloads || episodes.isEmpty) {
      return 0;
    }
    final additions = <MediaDownloadTask>[];
    // A queued edit can start after the user has already cancelled a row.
    // Only carry the exact resumable rows from the original request.
    final resumable = snapshot.tasks
        .where((task) => !task.isActive && !task.hasLocalDownload)
        .toSet();
    final resume = <MediaDownloadTask>[];
    await _edit(scope, () {
      if (!_canAccessSubject(subject)) return null;
      final key = subject.identityKey;
      final existing = {
        for (final task in snapshot.tasks)
          if (sameSubjectIdentity(task.subject, subject))
            task.episode.scopedKey(subjectKey: key): task,
      };
      final seen = <String>{};
      final timestamp = _now();
      for (final episode in episodes) {
        final identity = episode.scopedKey(subjectKey: key);
        if (!seen.add(identity)) continue;
        final previous = existing[identity];
        if (previous != null) {
          if (resumable.contains(previous)) resume.add(previous);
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
      if (additions.isEmpty) return null;
      return (rows) => [...additions.reversed, ...rows];
    });
    _scope.ensureCurrent(scope);
    if (additions.isNotEmpty) {
      for (final task in additions) {
        _waiting[task] = allowMobile;
      }
      _fillSlots();
    }
    var count = additions.length;
    for (final previous in resume) {
      if (await _resumeDownload(scope, previous, allowMobile)) count++;
    }
    return count;
  }

  Future<void> pauseDownload(String taskId) =>
      _pauseDownload(_scope.capture(), taskId);

  Future<void> pauseRestrictedDownloads() async {
    final scope = _scope.capture();
    final paused = [
      for (final task in snapshot.tasks)
        if (task.isActive && !_canAccessSubject(task.subject))
          _pausedTask(scope, task),
    ];
    if (paused.isEmpty) return;
    _replaceTasks(scope, paused);
    await _persistNow(scope);
  }

  Future<void> resumeDownload(String taskId, {bool allowMobile = false}) async {
    await _resumeDownload(_scope.capture(), _task(taskId), allowMobile);
  }

  Future<void> cancelDownload(String taskId) =>
      _cancelDownload(_scope.capture(), taskId);

  Future<void> removeDownload(String taskId) => _remove(taskId);

  Future<void> clearDownloads() => _remove(null);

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
    for (final task in snapshot.tasks) {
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
    final protected = DownloadStorageOwners(_protectedStoragePaths());
    final orphanedPaths = <String>[];
    final expiry = _now().subtract(const Duration(days: 7));
    final expiredTemporaryPaths = <String>[];
    // A running backend may create a partial before reporting its first path.
    if (_activeSlots == 0) {
      for (final entry in entries) {
        if (protected.protects(entry.path)) continue;
        orphanedPaths.add(entry.path);
        if (entry.modifiedAt.isBefore(expiry) &&
            _isTemporaryStoragePath(entry.path)) {
          expiredTemporaryPaths.add(entry.path);
        }
      }
    }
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
    if (_changingLocation) throw const DownloadLocationError('正在迁移下载，请稍后再清理');
    final scope = _scope.capture();
    // The dialog can stay open across downloads and account switches. Only
    // accept exact, still-unowned entries returned by the managed directory.
    final selected = paths.toSet();
    final entries = await _service.listStorageEntries();
    _scope.ensureCurrent(scope);
    for (final entry in entries) {
      if (!selected.contains(entry.path)) continue;
      if (_changingLocation ||
          _activeSlots != 0 ||
          downloadStorageOverlaps(entry.path, _protectedStoragePaths())) {
        continue;
      }
      await _service.deleteFiles([entry.path]);
      _scope.ensureCurrent(scope);
    }
  }

  // All accounts and the guest share one directory. Only read ownership
  // fields, including pre-migration records; never publish other users' tasks.
  Iterable<String> _protectedStoragePaths({MediaDownloadTask? except}) sync* {
    for (final task in snapshot.tasks) {
      if (!identical(task, except)) yield* _taskStoragePaths(task);
    }
    yield* registeredDownloadKeys(
      () => _storage.keys,
      _storage.get,
      owner: except == null ? null : _storageKey(accountId),
      skipTaskId: except?.id,
    );
  }

  List<AccountOwnedDownload> ownedDownloads() => List.unmodifiable(
    snapshot.tasks.map(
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
      _service.cancel(run.transferId);
      run.stop();
    }
  }

  Future<void> quiesce() async {
    if (!_scope.loaded || _scope.disposed) {
      await _writeQueue.settled;
      return;
    }
    final scope = _scope.capture();
    final active = snapshot.tasks.where((task) => task.isActive);
    if (active.isNotEmpty) {
      _replaceTasks(scope, active.map((task) => _pausedTask(scope, task)));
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
      await _persistSnapshot(scope, _list);
    }
    await _writeQueue.settled;
  }

  void dispose() {
    if (_scope.disposed) return;
    _scope.dispose();
    _resetVerification();
    _waiting.clear();
    _cancelPersistTimer();
    for (final run in _runs.values.toList(growable: false)) {
      run.stop();
      _service.pause(run.transferId);
    }
    _runs.clear();
    _resumeLines.clear();
    _list.index.clear();
  }

  Future<void> _pauseDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    final task = _task(taskId);
    if (task == null || !task.isActive) return;
    _replaceTask(scope, _pausedTask(scope, task));
    await _persistNow(scope);
  }

  MediaDownloadTask _pausedTask(_DownloadScope scope, MediaDownloadTask task) {
    _waiting.remove(task);
    final run = _run(scope, task.id);
    if (run != null) {
      _service.pause(run.transferId);
      run.stop();
    }
    return task.copyWith(
      status: MediaDownloadTaskStatus.paused,
      updatedAt: _now(),
      message: '下载已暂停',
    );
  }

  Future<bool> _resumeDownload(
    _DownloadScope scope,
    MediaDownloadTask? task,
    bool allowMobile,
  ) async {
    _scope.ensureCurrent(scope);
    if (!supportsDownloads ||
        task == null ||
        task.isActive ||
        !_canAccessSubject(task.subject)) {
      return false;
    }
    final taskId = task.id;
    if (!identical(_task(taskId), task)) return false;
    final finishingRun = _run(scope, taskId);
    if (finishingRun != null) {
      await finishingRun.future;
      _scope.ensureCurrent(scope);
      if (!identical(_task(taskId), task)) return false;
    }

    if (task.verificationPending) {
      if (task.hasLocalDownload) return false;
      task = await verifyForPlayback(task);
      _scope.ensureCurrent(scope);
      if (task == null || task.isActive) return false;
    }
    if (task.isPlayable) {
      final exists = await _service.fileExists(task.localPath);
      _scope.ensureCurrent(scope);
      if (exists || !identical(_task(taskId), task)) return false;
    }
    final previous = task;
    MediaDownloadTask? retired;
    if (task.status.retiresSource) {
      retired = task;
      task = _withoutFiles(task).copyWith(
        url: null,
        lineId: null,
        providerName: null,
        format: null,
        headers: const {},
      );
    }
    final queued = task.copyWith(
      status: MediaDownloadTaskStatus.queued,
      updatedAt: _now(),
      message: task.downloadedBytes > 0 ? '等待继续下载' : '等待下载',
    );
    await _edit(scope, () {
      if (!identical(_task(taskId), previous) ||
          !_canAccessSubject(previous.subject)) {
        return null;
      }
      return (rows) => [
        for (final row in rows) identical(row, previous) ? queued : row,
      ];
    });
    _scope.ensureCurrent(scope);
    if (!identical(_task(taskId), queued)) return false;
    if (retired != null) {
      await _deleteUnownedFiles([retired.temporaryPath, retired.localPath]);
      _scope.ensureCurrent(scope);
      if (!identical(_task(taskId), queued)) return false;
    }
    _waiting[queued] = allowMobile;
    _fillSlots();
    return true;
  }

  Future<void> _cancelDownload(_DownloadScope scope, String taskId) async {
    _scope.ensureCurrent(scope);
    final task = _task(taskId);
    if (task == null || task.status == MediaDownloadTaskStatus.completed) {
      return;
    }
    _waiting.remove(task);
    final run = _run(scope, taskId);
    final stopped = run != null && _service.cancel(run.transferId);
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

  Future<void> _remove(String? id) async {
    final scope = _scope.capture();
    final paths = <String?>[];
    final pendingPaths = <String?>[];
    final finishing = <Future<void>>[];
    await _edit(scope, () {
      if (snapshot.tasks.isEmpty ||
          (id != null && !_list.index.containsKey(id))) {
        return null;
      }
      // Retire controls before a new task can adopt an old ID. A failed
      // deletion keeps the paused transfer and its files in their old order.
      final paused = <MediaDownloadTask>[];
      final removed = <String>{};
      for (final task in snapshot.tasks) {
        if (id != null && task.id != id) continue;
        if (!_canAccessSubject(task.subject)) continue;
        removed.add(task.id);
        if (task.isActive) paused.add(_pausedTask(scope, task));
        _resumeLines.remove(task.id);
        final run = _runs.remove((scope, task.id));
        if (task.temporaryPath == null && task.localPath == null) continue;
        if (run != null) finishing.add(run.future);
        (run == null ? paths : pendingPaths).addAll([
          task.temporaryPath,
          task.localPath,
        ]);
      }
      if (paused.isNotEmpty) _replaceTasks(scope, paused);
      if (removed.isEmpty) return null;
      return (rows) => rows
          .where((task) => !removed.contains(task.id))
          .toList(growable: false);
    });

    if (finishing.isNotEmpty) {
      unawaited(
        Future.wait(
          finishing,
        ).then((_) => _deleteUnownedFiles(pendingPaths)).onError((_, _) {}),
      );
    }
    if (paths.isNotEmpty) await _deleteUnownedFiles(paths);
  }

  // Waiting costs one immutable task reference. Only transfers that own a
  // slot need a control, a future, or a file identity.
  void _fillSlots() {
    while (_waiting.isNotEmpty && _activeSlots < maxConcurrentDownloads) {
      final task = _waiting.keys.first;
      final allowMobile = _waiting.remove(task)!;
      if (!identical(_task(task.id), task)) continue;
      if (!_canAccessSubject(task.subject)) {
        _pauseDownload(_scope.capture(), task.id).ignore();
        continue;
      }
      final run = _DownloadRun(_scope.capture(), task.id, allowMobile);
      _runs[(run.scope, task.id)] = run;
      _activeSlots++;
      run.future = Future.microtask(() => _runDownload(run));
    }
  }

  Future<void> _runDownload(_DownloadRun run) async {
    try {
      if (_activeTask(run) == null || run.stopSignal.isCompleted) return;
      if (networkCheck != null) {
        run.network = MediaDownloadControl(
          networkAllowed: () => _networkAllowed(run),
          networkChanges: networkChanges,
          // A late reply could otherwise start a fallback search while
          // Android is still checking permission for the new route.
          onNetworkChange: () {
            final lookup = run.lookup;
            if (lookup != null && wifiOnly?.call() != false) lookup.cancel();
          },
        );
      }
      await _performDownload(run);
    } catch (_) {
      await _phase(
        run,
        MediaDownloadTaskStatus.failed,
        '下载失败，可稍后重试',
      ).onError((_, _) {});
    } finally {
      run.network?.finish();
      _activeSlots--;
      final key = (run.scope, run.taskId);
      if (identical(_runs[key], run)) _runs.remove(key);
      _fillSlots();
    }
  }

  Future<void> _phase(
    _DownloadRun run,
    MediaDownloadTaskStatus status,
    String message,
  ) async {
    final task = _activeTask(run);
    if (task == null) return;
    _replaceTask(
      run.scope,
      task.copyWith(status: status, updatedAt: _now(), message: message),
    );
    await _persistNow(run.scope);
  }

  Future<bool> _networkAllowed(_DownloadRun run) async {
    if (_activeTask(run) == null) return false;
    final check = networkCheck;
    if (check == null || wifiOnly?.call() == false) return true;
    try {
      final wifi = await check().timeout(const Duration(seconds: 3));
      return _activeTask(run) != null &&
          (wifi == true || (wifi == false && run.allowMobile));
    } catch (_) {
      return false;
    }
  }

  Future<bool> _canStart(_DownloadRun run) async {
    final control = run.network!;
    do {
      await control.checkNetwork();
    } while (control.checkingNetwork);
    if (_activeTask(run) == null) return false;
    if (!control.isFinished) return true;
    await _phase(run, MediaDownloadTaskStatus.paused, control.pauseMessage);
    return false;
  }

  Future<List<PlaybackLine>> _startLookup(
    _DownloadRun run,
    MediaDownloadTask task,
  ) {
    final resolve = _resolveLines;
    // Keep two-argument inventory providers usable. Production discovery
    // accepts a token for this subscriber, independent of other viewers.
    if (resolve is! _CancellableDownloadLineResolver) {
      return resolve(task.subject, task.episode);
    }
    final token = RulePlaybackCancellationToken();
    run.lookup = token;
    return resolve(task.subject, task.episode, cancellationToken: token);
  }

  Future<void> _performDownload(_DownloadRun run) async {
    var task = _activeTask(run);
    if (task == null) return;

    MediaDownloadResult? lastResult;
    // Preserve the original provider, expiry and ad classification on resume.
    final stored = _resumeLines[run.taskId];
    if (stored != null && _candidates(task, [stored]).isNotEmpty) {
      lastResult = await _downloadLine(run, stored);
      if (lastResult.success || lastResult.paused || lastResult.cancelled) {
        return;
      }
    }

    task = _activeTask(run);
    if (task == null) return;
    if (task.status != MediaDownloadTaskStatus.resolving) {
      await _phase(
        run,
        MediaDownloadTaskStatus.resolving,
        lastResult == null ? '正在查找可下载线路' : '当前线路失败，正在换线',
      );
      task = _activeTask(run);
      if (task == null) return;
    }

    final network = run.network;
    List<PlaybackLine> lines;
    while (true) {
      if (network != null) {
        // A callback may invalidate a successful check before we resume.
        do {
          if (!await _canStart(run)) return;
        } while (network.checkingNetwork || network.isFinished);
      }
      if (_activeTask(run) == null || run.stopSignal.isCompleted) return;
      try {
        final lookup = _startLookup(run, task);
        if (network == null) {
          // A legacy resolver may not accept cancellation tokens. Release
          // the slot as soon as the task is paused, even without a network guard.
          lines = await Future.any([
            lookup,
            run.stopSignal.future.then((_) => const <PlaybackLine>[]),
          ]);
        } else {
          final result = await network.untilStopped(lookup);
          if (result is! List<PlaybackLine>) {
            return _phase(
              run,
              MediaDownloadTaskStatus.paused,
              network.pauseMessage,
            );
          }
          lines = result;
        }
        if (run.lookup?.isCancelled != true) break;
      } catch (_) {
        if (run.lookup?.isCancelled == true) continue;
        if (network != null && !await _canStart(run)) return;
        return _phase(run, MediaDownloadTaskStatus.failed, '查找下载线路失败，请稍后重试');
      } finally {
        final token = run.lookup;
        run.lookup = null;
        token?.cancel();
      }
    }

    final previous = _activeTask(run);
    if (previous == null) return;
    final candidates = _candidates(previous, lines)
        .where(
          (line) =>
              lastResult == null ||
              line.url != previous.url ||
              !mapEquals(line.headers, previous.headers),
        )
        .toList(growable: false);
    if (candidates.isEmpty) {
      final segmented = lines.any(
        (line) => line.available && isSegmentedDownloadLine(line),
      );
      return _phase(
        run,
        MediaDownloadTaskStatus.failed,
        segmented
            ? '没有找到可以离线下载的线路'
            : (lastResult?.message ?? '没有找到可直接下载的单文件线路'),
      );
    }

    for (final (index, candidate) in candidates.indexed) {
      final latest = _activeTask(run);
      if (latest == null) return;
      if (lastResult != null) {
        if (index > 0) {
          await _phase(
            run,
            MediaDownloadTaskStatus.resolving,
            '${latest.providerName ?? '当前线路'}失败，正在尝试下一条',
          );
        }
        if (networkCheck != null && !await _canStart(run)) return;
        final failed = _activeTask(run);
        if (failed == null) return;
        if (!failed.hasUnboundCheckpoint) {
          await _discardPartialDownload(run, failed);
        }
      }
      for (var attempt = 1; ; attempt++) {
        lastResult = await _downloadLine(run, candidate);
        if (lastResult.success || lastResult.paused || lastResult.cancelled) {
          return;
        }
        if (networkCheck != null && !await _canStart(run)) return;
        if (attempt >= retryAttemptsPerLine ||
            lastResult.outcome == MediaDownloadOutcome.unsupported) {
          break;
        }
        final retry = _activeTask(run);
        if (retry == null) return;
        if (!lastResult.canRetryInPlace && !retry.hasUnboundCheckpoint) {
          await _discardPartialDownload(run, retry);
        }
        final delay = _retryDelay(attempt);
        await _phase(
          run,
          MediaDownloadTaskStatus.resolving,
          '线路暂时失败，${delay.inMilliseconds}ms 后重试',
        );
        if (!await _waitForRetry(run, delay)) return;
      }
    }
    await _phase(
      run,
      MediaDownloadTaskStatus.failed,
      lastResult?.message ?? '所有可下载线路都失败',
    );
  }

  List<PlaybackLine> _candidates(
    MediaDownloadTask task,
    List<PlaybackLine> lines,
  ) => automaticDownloadCandidates(
    lines,
    subject: task.subject,
    episode: task.episode,
    now: _now(),
  );

  Future<MediaDownloadResult> _downloadLine(
    _DownloadRun run,
    PlaybackLine line,
  ) async {
    if (networkCheck != null && !await _canStart(run)) return _staleResult;
    var task = _activeTask(run);
    if (task == null || line.url == null) return _staleResult;
    // Providers may reuse and mutate a header map. Bind the bytes and the
    // request to one snapshot, including retries and pause/resume.
    final headers = Map<String, String>.unmodifiable(line.headers);
    final request = downloadRequestIdentity(line.url!, headers);
    final changed =
        !task.hasUnboundCheckpoint &&
        ((task.lineId != null && task.lineId != line.id) ||
            (task.requestIdentity != null && task.requestIdentity != request));
    if ((task.temporaryPath != null || task.localPath != null) &&
        (changed || _usesSharedFiles(task))) {
      await _discardPartialDownload(run, task);
      task = _activeTask(run);
      if (task == null) return _staleResult;
    }
    _resumeLines[run.taskId] = line;
    task = task.copyWith(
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
    if (networkCheck != null && !await _canStart(run)) return _staleResult;
    task = _activeTask(run);
    if (task == null) return _staleResult;
    // Eligibility can change during a write, while another candidate is
    // active, or during retry backoff (expiry or a new local ad report).
    if (_candidates(task, [line]).isEmpty) {
      return const MediaDownloadResult(
        outcome: MediaDownloadOutcome.unsupported,
        message: '该线路已过期或不再适合自动下载',
      );
    }

    final unbound = task.hasUnboundCheckpoint ? task.temporaryPath : null;
    // A single-file partial and a playlist directory cannot share a target.
    // Leave the old owner intact until a replacement actually starts.
    final detached =
        unbound != null &&
        unbound.toLowerCase().endsWith('.hls.part') != isHlsDownloadLine(line);
    final transfer = _transfer(
      run,
      detached ? _withoutFiles(task) : task,
      request,
      unbound,
    );
    return detached
        ? transfer.whenComplete(
            () => _deleteUnownedFiles([unbound]).onError((_, _) {}),
          )
        : transfer;
  }

  Future<MediaDownloadResult> _transfer(
    _DownloadRun run,
    MediaDownloadTask task,
    String request,
    String? unbound,
  ) async {
    // A rejected response must never relabel a legacy partial as this request.
    bool accepted(String? path) =>
        unbound == null ||
        (path != null &&
            path.trim().isNotEmpty &&
            downloadStorageKey(path) != downloadStorageKey(unbound));
    final producedPaths = <String?>{task.temporaryPath, task.localPath};
    MediaDownloadResult result;
    try {
      result = await _service.download(
        taskId: run.transferId,
        runControl: run.network,
        unboundCheckpoint: unbound != null,
        url: task.url!,
        title: '${task.subject.title}_EP${task.episode.number}',
        headers: task.headers,
        format: task.format!,
        temporaryPath: task.temporaryPath,
        targetPath: task.localPath,
        etag: task.etag,
        lastModified: task.lastModified,
        onProgress: (progress) {
          producedPaths
            ..add(progress.temporaryPath)
            ..add(progress.targetPath);
          if (accepted(progress.temporaryPath)) {
            _updateDownloadProgress(run, progress, request);
          }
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
      await _phase(run, MediaDownloadTaskStatus.verifying, '正在校验下载文件');
      final verification = await _service.verifyFile(
        result.path,
        expectedBytes: result.bytes > 0 ? result.bytes : null,
      );
      final verifiedTask = _activeTask(run);
      if (verifiedTask == null) {
        await _deleteUnownedFiles([result.path]);
        return result;
      }
      if (!verification.isValid) {
        final missing = verification.status == MediaDownloadFileStatus.missing;
        final message = missing ? '下载完成后找不到本地文件' : '下载文件完整性校验失败，请重新下载';
        await _phase(
          run,
          missing
              ? MediaDownloadTaskStatus.missing
              : MediaDownloadTaskStatus.corrupt,
          message,
        );
        return MediaDownloadResult(
          outcome: MediaDownloadOutcome.failed,
          message: message,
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
    // A backend may name its next file even on a rejected opening response.
    final unopened =
        latest.hasUnboundCheckpoint &&
        task.temporaryPath == null &&
        result.bytes == 0;
    if (!result.success &&
        !result.cancelled &&
        (result.checkpointUnchanged ||
            unopened ||
            !accepted(result.temporaryPath))) {
      await _phase(run, nextStatus, result.message);
      return result;
    }
    _replaceTask(
      run.scope,
      latest.copyWith(
        status: nextStatus,
        requestIdentity: result.cancelled ? null : request,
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
    String request,
  ) {
    final task = _taskForRun(run);
    if (task == null || task.status != MediaDownloadTaskStatus.downloading) {
      return;
    }
    _replaceTask(
      run.scope,
      task.copyWith(
        updatedAt: _now(),
        requestIdentity: request,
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
    _schedulePersist(run.scope);
  }

  // An inherited partial may also belong to a different account or task.
  // Never hand a shared file to a backend that can truncate it on resume.
  bool _usesSharedFiles(MediaDownloadTask task) {
    final retained = _protectedStoragePaths(except: task);
    return [task.temporaryPath, task.localPath].whereType<String>().any(
      (path) => downloadStorageOverlaps(path, retained),
    );
  }

  MediaDownloadTask _withoutFiles(MediaDownloadTask task) => task.copyWith(
    downloadedBytes: 0,
    totalBytes: 0,
    completedUnits: 0,
    totalUnits: 0,
    temporaryPath: null,
    requestIdentity: null,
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
    await _writeQueue.settled;
    final owned = _protectedStoragePaths();
    await _service.deleteFiles(
      paths.whereType<String>().toSet().where(
        (path) => !downloadStorageOverlaps(path, owned),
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
        requestIdentity: null,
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
          task = MediaDownloadTask.fromJson(json).withScopedId();
          if (json['version'] != 3 ||
              json['id'] != task.id ||
              json['requestIdentity'] != task.requestIdentity ||
              (json['headers'] is Map && (json['headers'] as Map).isNotEmpty) ||
              json['url'] != null ||
              (json['message']?.toString() ?? '') != task.message) {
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
      await _writeQueue.run(() => _save(scope, tasks));
    }
    return tasks;
  }

  MediaDownloadTask? _task(String taskId) {
    final index = _list.index[taskId];
    return index == null ? null : snapshot.tasks[index];
  }

  MediaDownloadTask? _taskForRun(_DownloadRun run) {
    if (!_scope.isCurrent(run.scope) ||
        !identical(_run(run.scope, run.taskId), run)) {
      return null;
    }
    return _task(run.taskId);
  }

  MediaDownloadTask? _activeTask(_DownloadRun run) {
    final task = _taskForRun(run);
    return task?.status == MediaDownloadTaskStatus.paused ||
            task?.status == MediaDownloadTaskStatus.cancelled
        ? null
        : task;
  }

  _DownloadRun? _run(_DownloadScope scope, String taskId) =>
      _runs[(scope, taskId)];

  void _replaceTask(_DownloadScope scope, MediaDownloadTask task) =>
      _replaceTasks(scope, [task]);

  void _replaceTasks(
    _DownloadScope scope,
    Iterable<MediaDownloadTask> updates,
  ) {
    _scope.ensureCurrent(scope);
    final next = snapshot.tasks.toList(growable: false);
    for (final task in updates) {
      final index = _list.index[task.id];
      if (index == null) continue;
      next[index] = task;
      if (task.status.retiresSource) {
        _resumeLines.remove(task.id);
      }
    }
    _list.snapshot = DownloadSnapshot(tasks: UnmodifiableListView(next));
    _publishSnapshot(snapshot);
  }

  // Structural edits use one serial commit point. A failed edit is never
  // published or copied into a later write. Keep progress that arrived while
  // storage was busy by applying the same edit to the latest task list.
  Future<void> _edit(_DownloadScope scope, _TaskEdit? Function() prepare) =>
      _writeQueue.run(() async {
        _scope.ensureCurrent(scope);
        final owner = _list;
        final apply = prepare();
        if (apply == null) return;
        final initial = owner.snapshot.tasks;
        final next = apply(initial);
        await _save(scope, next);
        final live = owner.snapshot.tasks;
        owner.reset(identical(initial, live) ? next : apply(live));
        if (_scope.isCurrent(scope)) _publishSnapshot(owner.snapshot);
      });

  // A write saves all slots. One leading and one trailing snapshot suffice
  // even when several transfers report progress in the same interval.
  void _schedulePersist(_DownloadScope scope) {
    if (!_scope.isCurrent(scope)) return;
    if (_persistTimer != null) {
      _pendingProgress = true;
      return;
    }
    unawaited(_persistSnapshot(scope, _list).onError((_, _) {}));
    if (progressPersistInterval > Duration.zero) {
      _persistTimer = Timer(progressPersistInterval, () {
        if (_cancelPersistTimer()) _schedulePersist(scope);
      });
    }
  }

  Future<void> _persistNow(_DownloadScope scope) {
    if (!_scope.isCurrent(scope)) return Future<void>.value();
    _cancelPersistTimer();
    return _persistSnapshot(scope, _list);
  }

  Future<void> _persistSnapshot(_DownloadScope scope, _DownloadList owner) =>
      _writeQueue.run(() => _save(scope, owner.snapshot.tasks));

  List<Map<String, dynamic>> _encodedTasks(List<MediaDownloadTask> tasks) =>
      tasks
          .map((task) => _rows[task] ??= task.toJson())
          .toList(growable: false);

  Future<void> _save(_DownloadScope scope, List<MediaDownloadTask> tasks) =>
      _storage.put(_storageKey(scope.accountId), _encodedTasks(tasks));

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
    return _activeTask(run) != null;
  }

  bool _cancelPersistTimer() {
    final hadPending = _pendingProgress;
    _persistTimer?.cancel();
    _persistTimer = null;
    _pendingProgress = false;
    return hadPending;
  }

  String _storageKey(String? accountId) =>
      AccountController.libraryKeyFor(accountId, 'offlineTasks');
}

typedef _TaskEdit = List<MediaDownloadTask> Function(List<MediaDownloadTask>);

final class _DownloadList {
  DownloadSnapshot snapshot = const DownloadSnapshot();
  final index = <String, int>{};

  void reset(List<MediaDownloadTask> tasks) {
    index.clear();
    for (var i = 0; i < tasks.length; i++) {
      index[tasks[i].id] = i;
    }
    snapshot = DownloadSnapshot(tasks: List.unmodifiable(tasks));
  }
}

final class _DownloadRun {
  _DownloadRun(this.scope, this.taskId, this.allowMobile);

  final bool allowMobile;
  MediaDownloadControl? network;
  RulePlaybackCancellationToken? lookup;

  final _DownloadScope scope;
  final String taskId;

  // Never reuse an orphaned file or a still-running control, even after a
  // restart with the same account and the same stable product task ID.
  static final _random = Random.secure();
  final transferId =
      'download-${base64Url.encode(List.generate(18, (_) => _random.nextInt(256)))}';
  final Completer<void> stopSignal = Completer<void>();
  late final Future<void> future;

  void stop() {
    network?.pause();
    lookup?.cancel();
    if (!stopSignal.isCompleted) stopSignal.complete();
  }
}

typedef _DownloadScope = AccountScope<DownloadController>;

const _staleResult = MediaDownloadResult(
  outcome: MediaDownloadOutcome.cancelled,
  message: '下载作用域已失效',
);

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

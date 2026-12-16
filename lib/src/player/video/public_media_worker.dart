part of 'native_media_transport_io.dart';

/// Keep playlist parsing, bounded look-ahead and loopback I/O off Flutter's UI
/// isolate. One open owns the entire worker, including its HTTP connection pool.
/// The worker never receives library credentials or a caller-provided client.
final class _PublicMediaWorker {
  _PublicMediaWorker(
    this.uri,
    this._worker,
    this._commands,
    this._exit,
    this._port,
    this.stats,
  );

  final Uri uri;
  final Isolate _worker;
  final SendPort _commands;
  final _lastBufferHint = Stopwatch();
  bool _hadReserve = false;

  void updateBufferedAhead(Duration ahead) {
    final reserve = ahead >= const Duration(seconds: 40);
    if (_hadReserve == reserve &&
        (!reserve || _lastBufferHint.elapsed < const Duration(seconds: 2))) {
      return;
    }
    _hadReserve = reserve;
    _lastBufferHint
      ..reset()
      ..start();
    _commands.send(ahead);
  }

  final Future<void> _exit;
  final ReceivePort _port;
  final _SegmentStats stats;

  static Future<_PublicMediaWorker?> start(
    Uri source,
    Map<String, String> headers,
    bool publicHttpOnly, {
    required bool mp4,
    required Duration resumePosition,
    required _Mp4Indexes indexes,
    required VerifiedVodManifests? verifiedVod,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    final inbox = ReceivePort();
    final indexKey = mp4 ? _Mp4Indexes.key(source, headers) : null;
    final previous = indexKey == null ? null : indexes.read(indexKey);
    final ready = Completer<(Uri, SendPort)?>();
    final stats = _SegmentStats();
    final exit = Completer<void>();
    Isolate? worker;
    inbox.listen((event) {
      if (event is (Uri, SendPort)) {
        if (!ready.isCompleted) ready.complete(event);
      } else if (event is MediaTransportFailure) {
        try {
          onFailure?.call(event);
        } catch (_) {
          // An observer must not interrupt the worker's control channel.
        }
      } else if (event is _Mp4Index && indexKey != null) {
        indexes.remember(indexKey, event);
      } else if (event == 'mp4_index') {
        stats.reusedMp4Index = true;
      } else if (event is bool) {
        stats.served++;
        if (event) stats.prepared++;
      } else if (event is ({int deliveredKiB})) {
        stats.deliveredKiB = event.deliveredKiB;
        stats.sinceDelivery
          ..reset()
          ..start();
      } else if (event is ({bool firstRange})) {
        stats.firstRange = event.firstRange;
      } else if (event == 'resumed') {
        stats.resumedRanges++;
      } else if (event == 'manifest') {
        stats.reusedManifests++;
      } else if (event == 'manifest_reconnect') {
        stats.manifestReconnects++;
      } else if (event == 'repeat') {
        stats.repeatedRootServed = true;
      } else if (event == 'retry') {
        stats.retries++;
      } else if (event == 'recovered') {
        stats.recovered++;
      } else if (event is int) {
        stats.verifiedBreaks = event;
      } else {
        if (!ready.isCompleted) ready.complete(null);
        if (!exit.isCompleted) exit.complete();
      }
    });
    try {
      worker = await Isolate.spawn(
        _serve,
        (
          inbox.sendPort,
          source,
          headers,
          publicHttpOnly,
          mp4,
          resumePosition,
          verifiedVod,
          previous,
        ),
        onExit: inbox.sendPort,
        onError: inbox.sendPort,
        debugName: 'Zeluna public media',
      );
      final info = await ready.future.timeout(const Duration(seconds: 2));
      if (info == null) throw StateError('Cannot start media reader');
      return _PublicMediaWorker(
        info.$1,
        worker,
        info.$2,
        exit.future,
        inbox,
        stats,
      );
    } catch (_) {
      inbox.close();
      worker?.kill(priority: Isolate.immediate);
      // Caller retains the original transport if spawning isn't supported.
      return null;
    }
  }

  static Future<void> _serve(
    (
      SendPort,
      Uri,
      Map<String, String>,
      bool,
      bool,
      Duration,
      VerifiedVodManifests?,
      _Mp4Index?,
    )
    args,
  ) async {
    final (
      parent,
      source,
      headers,
      publicHttpOnly,
      mp4,
      resumePosition,
      verifiedVod,
      previous,
    ) = args;
    final commands = ReceivePort();
    NativeMediaBridge? bridge;
    try {
      bridge = await NativeMediaBridge.start(
        source,
        headers: headers,
        manifestOnly: !mp4,
        readAheadPublicHls: !mp4,
        resumePosition: resumePosition,
        recoverPublicMp4: mp4,
        publicHttpOnly: publicHttpOnly,
        onFailure: parent.send,
      );
      bridge._segmentEvents = parent;
      if (mp4 && VerifiedVodManifests.isPlainResource(source, headers)) {
        bridge._mp4Opening = _Mp4Opening(previous, parent);
      }
      bridge._verifiedVod = verifiedVod;
      parent.send((bridge.uri, commands.sendPort));
      await for (final command in commands) {
        if (command is! Duration) break;
        bridge.updateBufferedAhead(command);
      }
    } finally {
      commands.close();
      await bridge?.dispose();
    }
  }

  Future<void> dispose() async {
    _commands.send(null);
    try {
      await _exit.timeout(const Duration(milliseconds: 350));
    } on TimeoutException {
      _worker.kill(priority: Isolate.immediate);
    } finally {
      _port.close();
    }
  }
}

final class _SegmentStats {
  bool reusedMp4Index = false;
  final sinceDelivery = Stopwatch();
  int deliveredKiB = 0;
  bool? firstRange;
  bool get receiving =>
      sinceDelivery.isRunning &&
      sinceDelivery.elapsed < const Duration(seconds: 2);
  int served = 0;
  int prepared = 0;
  int reusedManifests = 0;
  int manifestReconnects = 0;
  bool repeatedRootServed = false;
  int retries = 0;
  int recovered = 0;
  int resumedRanges = 0;
  int verifiedBreaks = 0;
}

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
  void reportHlsCorrection() => _commands.send((lateHlsSeek: true));
  final _lastBufferHint = Stopwatch();
  bool _hadReserve = false;

  void updateBufferedAhead(Duration ahead) {
    final reserve = ahead >= healthyPlaybackReserve;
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

  final Completer<void> _exit;
  bool get hasExited => _exit.isCompleted;
  final ReceivePort _port;
  final _SegmentStats stats;

  static Future<_PublicMediaWorker?> start(
    Uri source,
    Map<String, String> headers,
    bool publicHttpOnly, {
    required bool mp4,
    bool prime = false,
    required Duration resumePosition,
    required _Mp4Indexes indexes,
    required VerifiedVodManifests? verifiedVod,
    void Function(VerifiedHlsOrder)? onVariantOrder,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    final inbox = ReceivePort();
    final indexKey = mp4 ? _Mp4Indexes.key(source, headers) : null;
    final previous = indexKey == null ? null : indexes.read(indexKey);
    final ready = Completer<(Uri, SendPort)?>();
    final stats = _SegmentStats();
    // Only a fresh, admitted media manifest can select the cold pipeline.
    // A digest still needs a new response. A speculative worker signals
    // separately when it has actually acquired its first bytes.
    if (!prime &&
        verifiedVod?.opening?.text.contains('#EXT-X-DISCONTINUITY') == false) {
      stats.hlsReadyUntil = verifiedVod?.openingExpiry;
    }
    final exit = Completer<void>();
    Isolate? worker;
    inbox.listen((event) {
      if (event is (Uri, SendPort)) {
        if (!ready.isCompleted) ready.complete(event);
      } else if (event is (VerifiedHlsOrder, SendPort)) {
        try {
          onVariantOrder?.call(event.$1);
        } catch (_) {
          // Selection is optional. Keep the media worker responsive.
        } finally {
          event.$2.send(null);
        }
      } else if (event is MediaTransportFailure) {
        try {
          onFailure?.call(event);
        } catch (_) {
          // An observer must not interrupt the worker's control channel.
        }
      } else if (event is _Mp4Index && indexKey != null) {
        indexes.remember(indexKey, event);
      } else if (event is ({int openingBytes})) {
        stats.openingBytes = event.openingBytes;
      } else if (event is ({DateTime hlsReadyUntil})) {
        stats.hlsReadyUntil = event.hlsReadyUntil;
      } else if (event == 'mp4_index') {
        stats.reusedMp4Index = true;
      } else if (event is _SegmentHit) {
        stats.deliveries._record(event);
      } else if (event is ({int indexKiB})) {
        stats.indexKiB = event.indexKiB;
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
          prime,
          resumePosition,
          verifiedVod,
          previous,
        ),
        onExit: inbox.sendPort,
        onError: inbox.sendPort,
        debugName: 'Zeluna public media',
      );
      final info = await ready.future.timeout(const Duration(seconds: 2));
      if (info == null || exit.isCompleted) {
        throw StateError('Cannot start media reader');
      }
      return _PublicMediaWorker(info.$1, worker, info.$2, exit, inbox, stats);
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
      prime,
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
        liveActionReader: Platform.isAndroid && !mp4 && !prime,
        resumePosition: resumePosition,
        recoverPublicMp4: mp4,
        primeMp4: prime && mp4,
        primeHls: prime && !mp4,
        verifiedVod: prime ? verifiedVod : null,
        publicHttpOnly: publicHttpOnly,
        onFailure: parent.send,
      );
      bridge._segmentEvents = parent;
      if (mp4 && VerifiedVodManifests.isPlainResource(source, headers)) {
        bridge._mp4Opening = _Mp4Opening(previous, parent);
      }
      if (!prime) bridge._verifiedVod = verifiedVod;
      parent.send((bridge.uri, commands.sendPort));
      await for (final command in commands) {
        if (command == (lateHlsSeek: true)) {
          bridge.reportHlsCorrection();
          continue;
        }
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
      await _exit.future.timeout(const Duration(milliseconds: 350));
    } on TimeoutException {
      _worker.kill(priority: Isolate.immediate);
    } finally {
      _port.close();
    }
  }
}

/// A speculative open belongs to one selected route object, one transport
/// policy and one player. Only the consuming open may receive failures.
final class _NextOpening {
  _NextOpening(this.owner, this.key, this.publicHttpOnly, this.vod);
  final VerifiedVodRoot? vod;
  final Object owner;
  final String key;
  final bool publicHttpOnly;
  late final Future<_PublicMediaWorker?> worker;
  late final Timer expiry;
  void Function(MediaTransportFailure)? onFailure;
  void report(MediaTransportFailure failure) => onFailure?.call(failure);
  Future<void> cancel() async {
    expiry.cancel();
    await (await worker)?.dispose();
  }
}

final class _SegmentStats {
  int openingBytes = 0;
  DateTime? hlsReadyUntil;
  bool reusedMp4Index = false;
  final sinceDelivery = Stopwatch();
  // Count the header as delivered too: be conservative about outstanding data.
  int indexKiB = 0;
  int deliveredKiB = 0;
  bool? firstRange;
  bool get receiving =>
      sinceDelivery.isRunning &&
      sinceDelivery.elapsed < const Duration(seconds: 2);
  final deliveries = HlsDeliveryStats();
  int get served => deliveries.served;
  int get prepared => deliveries.complete;
  int reusedManifests = 0;
  int manifestReconnects = 0;
  bool repeatedRootServed = false;
  int retries = 0;
  int recovered = 0;
  int resumedRanges = 0;
  int verifiedBreaks = 0;
}

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../core/serial_queue.dart';

/// Milestones only. Never accept free text, media identifiers or URLs here.
enum PlaybackStep {
  requested,
  ended,
  skippedCredits,
  automaticCredits,
  endPause,
  nextRequested,
  stopBegin,
  stopped,
  stopFailed,
  open,
  firstFrame,
  leaving,
  disposed,
  controllerReturned,
  controllerQuarantined,
  releaseFailed,
}

/// Persist just enough of the previous process to locate an interrupted switch.
/// At most one disk write plus one coalesced update, independent of playback.
abstract final class PlaybackJournal {
  static const _limit = 64;
  static final _directories = SerialQueue();
  static final _lines = <String>[];
  static File? _file;
  static Future<void>? _pending;
  static bool _changed = false;
  static int _page = 0;
  static int _base = 0;
  static int newPage() => ++_page;
  static PlaybackStep? _previous;
  static PlaybackStep? get previous => _previous;

  static Future<void> initialize() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      final root = await getApplicationSupportDirectory();
      await start(root.path);
    } catch (_) {
      // Playback must also work with a read-only profile.
    }
  }

  @visibleForTesting
  static Future<void> start(String directory) => _directories.run(() async {
    await _close();
    final f = File('$directory/playback-steps.csv');
    _base = 0;
    try {
      if (await f.exists() && await f.length() <= 12288) {
        final names = {for (final s in PlaybackStep.values) s.name: s};
        var latestPage = -1;
        var latestSerial = -1;
        for (final line in await f.readAsLines()) {
          final fields = line.split(',');
          if (fields.length != 4 ||
              !names.containsKey(fields[0]) ||
              fields
                  .skip(1)
                  .any(
                    (n) => n.length > 15 || !RegExp(r'^[0-9]+$').hasMatch(n),
                  )) {
            continue;
          }
          _append(line);
          // Retain late callbacks in order, but only describe the newest
          // page/open in the next diagnostic. No wall-clock data is stored.
          final page = int.parse(fields[3]);
          final serial = int.parse(fields[2]);
          if (page > latestPage ||
              page == latestPage && serial >= latestSerial) {
            latestPage = page;
            latestSerial = serial;
            _previous = names[fields[0]];
          }
        }
        _base = latestPage + 1;
      }
    } catch (_) {
      _lines.clear();
      _previous = null;
    }
    _file = f;
  });

  static void _append(String line) {
    if (_lines.length == _limit) _lines.removeAt(0);
    _lines.add(line);
  }

  static void note(
    PlaybackStep step, {
    int? episode,
    int? serial,
    int page = 0,
  }) {
    final file = _file;
    if (file == null) return;
    _append([step.name, episode ?? 0, serial ?? 0, _base + page].join(','));
    _changed = true;
    _pending ??= _save(file);
  }

  static Future<void> _save(File file) async {
    final tmp = File('${file.path}.$pid.next');
    try {
      while (_changed) {
        _changed = false;
        final content = _lines.join('\n');
        await tmp.writeAsString(content, flush: true);
        await tmp.rename(file.path);
      }
    } catch (_) {
      _file = null;
    } finally {
      _pending = null;
    }
  }

  @visibleForTesting
  static Future<void> stop() => _directories.run(_close);

  static Future<void> _close() async {
    _file = null;
    await _pending;
    _changed = false;
    _lines.clear();
    _previous = null;
  }
}

import 'dart:convert';

import 'package:flutter/foundation.dart';

typedef PlaybackTraceSink = void Function(Map<String, Object?> event);

abstract final class PlaybackContinuityTraceEvent {
  static const nextWarmupStarted = 'next_warmup_started';
  static const nextWarmupPrimaryReady = 'next_warmup_primary_ready';
  static const nextWarmupFallbackReady = 'next_warmup_fallback_ready';
  static const nextWarmupRefreshStarted = 'next_warmup_refresh_started';
  static const nextWarmupRefreshCompleted = 'next_warmup_refresh_completed';
  static const nextWarmupFailed = 'next_warmup_failed';
  static const nextWarmupCancelled = 'next_warmup_cancelled';
  static const episodeTransitionWarmupHit = 'episode_transition_warmup_hit';
  static const episodeTransitionWarmupMiss = 'episode_transition_warmup_miss';
  static const episodeTransitionPrimaryOpen = 'episode_transition_primary_open';
  static const episodeTransitionPrimaryFailed =
      'episode_transition_primary_failed';
  static const episodeTransitionFallbackHit = 'episode_transition_fallback_hit';
  static const episodeTransitionFallbackFailed =
      'episode_transition_fallback_failed';

  static const values = <String>{
    nextWarmupStarted,
    nextWarmupPrimaryReady,
    nextWarmupFallbackReady,
    nextWarmupRefreshStarted,
    nextWarmupRefreshCompleted,
    nextWarmupFailed,
    nextWarmupCancelled,
    episodeTransitionWarmupHit,
    episodeTransitionWarmupMiss,
    episodeTransitionPrimaryOpen,
    episodeTransitionPrimaryFailed,
    episodeTransitionFallbackHit,
    episodeTransitionFallbackFailed,
  };
}

const _playbackContinuityTraceFieldKeys = <String>{
  'provider',
  'preferred_provider',
  'elapsed_ms',
  'remaining_ms_bucket',
  'cache_age_ms',
  'warmup_age_bucket',
  'line_count',
  'fallback_count',
  'reason_code',
};

/// Emits a small anonymous timeline for one playback attempt. It deliberately
/// excludes media URLs, titles, account identifiers and request headers.
class PlaybackPerformanceTrace {
  PlaybackPerformanceTrace({
    PlaybackTraceSink? sink,
    DateTime Function()? clock,
    String? attemptId,
    this.enabled = true,
    this.maxEvents = 128,
  }) : _sink = sink ?? _debugSink,
       attemptId = attemptId ?? _nextAttemptId(clock ?? DateTime.now) {
    if (clock == null) {
      final timer = Stopwatch()..start();
      _elapsed = () => timer.elapsedMilliseconds;
    } else {
      final start = clock();
      var last = 0;
      _elapsed = () {
        final ms = clock().difference(start).inMilliseconds;
        if (ms > last) last = ms;
        return last;
      };
    }
  }

  static int _sequence = 0;

  final PlaybackTraceSink _sink;
  late final int Function() _elapsed;
  final String attemptId;
  final bool enabled;
  final int maxEvents;
  int? _bufferingStartedAt;
  var _bufferingMs = 0;
  var _intervals = 0;
  int _mediaFailures = 0;
  int _repeatedFailures = 0;
  (String, int?, bool)? _lastFailure;
  final List<Map<String, Object?>> _events = [];

  /// User-initiated local export only. Reuse the same redaction for live traces
  /// and the export so secrets cannot take a different path through the UI.
  String diagnosticReport({Map<String, Object?> summary = const {}}) =>
      const JsonEncoder.withIndent('  ').convert({
        'schema': 1,
        if (_mediaFailures > 0) 'media_failures': _mediaFailures,
        if (_intervals > 0) 'buffering_count': _intervals,
        if (_intervals > 0) 'total_buffering_ms': _bufferingMs,
        'summary': _safeFields(summary),
        'events': _events,
      });

  void record(String event, {Map<String, Object?> fields = const {}}) {
    if (!enabled || maxEvents <= 0) return;
    if (event == 'line_open_requested') _lastFailure = null;
    if (event == 'media_request_failed') {
      // A demuxer may try many segments during a single interruption. Keep
      // the first two, powers of two, and every change of failure category.
      // Never let repeated warnings consume the entire recovery trace.
      final reason = fields['reason_code'];
      final status = fields['http_status'];
      final key = (
        const {
              'http',
              'timeout',
              'tls',
              'connection',
              'policy',
              'manifest',
            }.contains(reason)
            ? reason as String
            : 'unknown',
        status is int ? status : null,
        fields['resource_type'] == 'manifest',
      );
      _mediaFailures++;
      _repeatedFailures = key == _lastFailure ? _repeatedFailures + 1 : 1;
      _lastFailure = key;
      if ((_repeatedFailures & (_repeatedFailures - 1)) != 0) return;
      fields = {...fields, 'media_failures': _mediaFailures};
    }
    _emit(event, _elapsed(), fields);
  }

  void recordContinuity(
    String event, {
    Map<String, Object?> fields = const {},
  }) {
    if (!PlaybackContinuityTraceEvent.values.contains(event)) return;
    record(
      event,
      fields: <String, Object?>{
        for (final entry in fields.entries)
          if (_playbackContinuityTraceFieldKeys.contains(entry.key))
            entry.key: entry.value,
      },
    );
  }

  void recordBufferingChanged({
    required bool buffering,
    Map<String, Object?> fields = const {},
  }) {
    if (!enabled || maxEvents <= 0) return;
    final now = _elapsed();
    if (buffering) {
      if (_bufferingStartedAt != null) return;
      _bufferingStartedAt = now;
      _emit('buffering_started', now, fields);
      return;
    }
    final startedAt = _bufferingStartedAt;
    if (startedAt == null) return;
    _bufferingStartedAt = null;
    _intervals++;
    _bufferingMs += now - startedAt;
    _emit('buffering_ended', now, <String, Object?>{
      ...fields,
      'buffering_ms': now - startedAt,
    });
  }

  void _emit(String event, int now, Map<String, Object?> fields) {
    final full = _events.length >= maxEvents;
    if (full) {
      // Bound live output separately. Preserve the opening and recent
      // outcomes for a local report even during a very long episode.
      if (!const {
        'first_frame',
        'premature_media_end',
        'runtime_failure',
        'auto_switch_started',
        'recovery_started',
        'playback_recovered',
        'playback_failed',
        'native_startup_timeout',
        'buffering_ended',
      }.contains(event)) {
        return;
      }
      _events.removeAt(maxEvents ~/ 3);
    }
    final safe = <String, Object?>{
      ..._safeFields(fields),
      'attempt_id': attemptId,
      'event': event,
      'elapsed_ms': now,
    };
    _events.add(Map.unmodifiable(safe));
    if (!full) _sink(safe);
  }

  static Map<String, Object?> _safeFields(Map<String, Object?> fields) {
    const blockedMarkers = <String>{
      'url',
      'header',
      'cookie',
      'token',
      'authorization',
      'account',
      'email',
      'password',
      'referer',
      'origin',
      'user-agent',
      'signature',
      'secret',
      'private',
      'title',
      'credential',
      'exception',
      'message',
      'stack',
    };
    final safe = <String, Object?>{};
    for (final entry in fields.entries) {
      final key = entry.key.trim();
      final normalizedKey = key.toLowerCase();
      if (key.isEmpty || blockedMarkers.any(normalizedKey.contains)) continue;
      final value = entry.value;
      if (value is String) {
        final normalizedValue = value.trim();
        if (_containsSensitiveValue(normalizedValue)) continue;
        safe[key] = normalizedValue.length <= 160
            ? normalizedValue
            : normalizedValue.substring(0, 160);
      } else if (value == null || value is num || value is bool) {
        safe[key] = value;
      }
    }
    return safe;
  }

  static bool _containsSensitiveValue(String value) {
    final normalized = value.toLowerCase();
    if (normalized.contains('://') ||
        normalized.contains('http%3a%2f%2f') ||
        normalized.contains('https%3a%2f%2f')) {
      return true;
    }
    if (RegExp(r'[?&][^&=\s]+=').hasMatch(value)) return true;
    return RegExp(
      r'(^|[\s,;])(?:bearer\s+|(?:access[_-]?token|refresh[_-]?token|authorization|cookie|password|secret|signature)\s*[:=])',
      caseSensitive: false,
    ).hasMatch(value);
  }

  static String _nextAttemptId(DateTime Function() clock) {
    final sequence = _sequence++;
    return '${clock().microsecondsSinceEpoch.toRadixString(36)}-'
        '${sequence.toRadixString(36)}';
  }

  static void _debugSink(Map<String, Object?> event) {
    debugPrint('playback_trace ${jsonEncode(event)}');
  }
}

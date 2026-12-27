import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import '../../data/danmaku_repository.dart' show TransientDanmakuFailure;
import '../../domain/anime_models.dart';

enum LocalDanmakuSendResult { accepted, empty, disabled, blocked }

@immutable
final class LocalDanmakuEntry {
  const LocalDanmakuEntry({required this.id, required this.text});

  final int id;
  final String text;
}

/// Owns danmaku input, asynchronous episode loading and transient local
/// comment timers for one playback page.
final class DanmakuController extends ChangeNotifier {
  DanmakuController({
    Duration localCommentLifetime = const Duration(seconds: 24),
    DateTime Function()? now,
  }) : _localCommentLifetime = localCommentLifetime,
       _now = now ?? DateTime.now;

  final Duration _localCommentLifetime;
  final DateTime Function() _now;
  final TextEditingController input = TextEditingController();
  final List<LocalDanmakuEntry> _localComments = [];
  final Set<Timer> _localCommentTimers = {};

  List<DanmakuComment> _remoteComments = const [];
  int _loadSerial = 0;
  // A timeline started before a write was confirmed can still be in flight.
  Map<(String, String), DanmakuComment?>? _edits;
  int? _requestedEpisodeId;
  int? _commentsEpisodeId;
  int _lastLocalCommentId = 0;
  bool _disposed = false;

  List<LocalDanmakuEntry> get localComments =>
      List<LocalDanmakuEntry>.unmodifiable(_localComments);
  List<DanmakuComment> get remoteComments => _remoteComments;
  int? get requestedEpisodeId => _requestedEpisodeId;
  bool get isDisposed => _disposed;

  void _clearLocal() {
    for (final timer in _localCommentTimers) {
      timer.cancel();
    }
    _localCommentTimers.clear();
    _localComments.clear();
  }

  void changeEpisode() {
    if (_disposed) return;
    _loadSerial++;
    _edits = null;
    _requestedEpisodeId = null;
    _commentsEpisodeId = null;
    if (_remoteComments.isEmpty && _localComments.isEmpty) return;
    _clearLocal();
    _remoteComments = const [];
    notifyListeners();
  }

  void applyManualTimeline(int episodeId, DanmakuTimeline timeline) {
    if (_disposed) return;
    ++_loadSerial; // A pending automatic match must not replace the user's choice.
    _edits = null;
    _requestedEpisodeId = _commentsEpisodeId = episodeId;
    _remoteComments = List.unmodifiable(timeline.comments);
    notifyListeners();
  }

  Future<void> loadEpisode({
    required int episodeId,
    bool forceRefresh = false,
    required Future<DanmakuTimeline> Function() load,
  }) async {
    if (_disposed || (!forceRefresh && _requestedEpisodeId == episodeId)) {
      return;
    }
    _requestedEpisodeId = episodeId;
    final serial = ++_loadSerial;
    _edits = {};

    try {
      final timeline = await load();
      if (!_acceptsLoadResult(serial, episodeId)) return;
      final failedProviders = timeline.sources
          .whereType<TransientDanmakuFailure>()
          .map((source) => source.provider)
          .toSet();
      final comments = {
        if (_commentsEpisodeId == episodeId)
          for (final comment in _remoteComments)
            if (failedProviders.contains(comment.provider))
              (comment.provider, comment.id): comment,
        for (final comment in timeline.comments)
          (comment.provider, comment.id): comment,
        ...?_edits,
      }.values.nonNulls.toList()..sort(_order);
      _commentsEpisodeId = episodeId;
      _remoteComments = List<DanmakuComment>.unmodifiable(comments);
      if (failedProviders.isNotEmpty) _requestedEpisodeId = null;
      notifyListeners();
    } catch (error) {
      if (!_acceptsLoadResult(serial, episodeId)) return;
      _acceptFailedLoad(
        episodeId,
        transient: error is TimeoutException || error is http.ClientException,
      );
    } finally {
      if (_loadSerial == serial) _edits = null;
    }
  }

  void _acceptFailedLoad(int episodeId, {required bool transient}) {
    // Keep a usable same-episode timeline when refresh fails, but allow the
    // next request to retry. Never carry comments over to a different episode.
    _requestedEpisodeId = null;
    if (!transient || _commentsEpisodeId != episodeId) {
      final confirmed = _edits?.values.nonNulls.toList() ?? <DanmakuComment>[];
      _remoteComments = List.unmodifiable(confirmed..sort(_order));
      _commentsEpisodeId = _remoteComments.isEmpty ? null : episodeId;
    }
    notifyListeners();
  }

  LocalDanmakuSendResult sendLocal(
    String text, {
    required DanmakuSettings settings,
  }) {
    if (_disposed) return LocalDanmakuSendResult.empty;
    final value = text.trim();
    if (value.isEmpty) return LocalDanmakuSendResult.empty;
    if (!settings.enabled) return LocalDanmakuSendResult.disabled;
    if (settings.blockKeywords.any(value.contains)) {
      return LocalDanmakuSendResult.blocked;
    }

    final timestamp = _now().microsecondsSinceEpoch;
    final id = timestamp > _lastLocalCommentId
        ? timestamp
        : _lastLocalCommentId + 1;
    _lastLocalCommentId = id;
    final entry = LocalDanmakuEntry(id: id, text: value);
    _localComments.add(entry);
    input.clear();
    notifyListeners();

    late final Timer timer;
    timer = Timer(_localCommentLifetime, () {
      _localCommentTimers.remove(timer);
      if (_disposed) return;
      _localComments.removeWhere((item) => item.id == entry.id);
      notifyListeners();
    });
    _localCommentTimers.add(timer);
    return LocalDanmakuSendResult.accepted;
  }

  static int _order(DanmakuComment left, DanmakuComment right) {
    final time = left.time.compareTo(right.time);
    return time != 0 ? time : left.id.compareTo(right.id);
  }

  void addRemoteComment(DanmakuComment comment) {
    if (_disposed) return;
    final key = (comment.provider, comment.id);
    _edits?[key] = comment;
    final next = [
      for (final item in _remoteComments)
        if ((item.provider, item.id) != key) item,
      comment,
    ]..sort(_order);
    _remoteComments = List.unmodifiable(next);
    notifyListeners();
  }

  void removeRemoteComment(String id, {String? provider}) {
    if (_disposed) return;
    if (provider != null) _edits?[(provider, id)] = null;
    final next = <DanmakuComment>[];
    for (final item in _remoteComments) {
      if (item.id != id || provider != null && item.provider != provider) {
        next.add(item);
      } else if (provider == null) {
        _edits?[(item.provider, id)] = null;
      }
    }
    if (next.length == _remoteComments.length) return;
    _remoteComments = List.unmodifiable(next);
    notifyListeners();
  }

  bool _acceptsLoadResult(int serial, int episodeId) {
    return !_disposed &&
        serial == _loadSerial &&
        episodeId == _requestedEpisodeId;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _edits = null;
    _loadSerial++;
    _requestedEpisodeId = null;
    _clearLocal();
    input.dispose();
    super.dispose();
  }
}

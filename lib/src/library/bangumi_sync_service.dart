import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../accounts/local_account_repository.dart';
import '../core/identity/stable_identity.dart';
import '../data/anime_controller.dart';
import '../data/bangumi_metadata_repository.dart';
import '../domain/anime_models.dart';

class BangumiImportResult {
  const BangumiImportResult({
    required this.totalFetched,
    required this.newlyFollowed,
    required this.progressUpdated,
  });

  final int totalFetched;
  final int newlyFollowed;
  final int progressUpdated;
}

final bangumiSyncServiceProvider = Provider<BangumiSyncService>((ref) {
  ref.watch(
    animeControllerProvider.select(
      (state) => state.value?.accountSession.current?.id,
    ),
  );
  return BangumiSyncService(ref, ref.watch(bangumiMetadataRepositoryProvider));
});

class BangumiSyncService {
  BangumiSyncService(this._ref, this._repository);

  final Ref _ref;
  final BangumiMetadataRepository _repository;
  final _syncedEpisodeKeys = <(int, int), (int, int)>{};
  final _sending = <(int, int), bool Function()>{};
  Future<BangumiImportResult>? _importing;

  Future<BangumiImportResult> importWatchingToLibrary() =>
      _importing ??= _importWatching().whenComplete(() => _importing = null);

  Future<BangumiImportResult> _importWatching() async {
    final controller = _ref.read(animeControllerProvider.notifier);
    final version = controller.accountContextVersion;
    void checkOwner() {
      if (!_ref.mounted ||
          !controller.isAccountViewCurrent ||
          !controller.isAccountContextCurrent(version)) {
        throw const AccountException('账号已变更，已停止导入');
      }
    }

    checkOwner();
    final items = await _repository.fetchWatchingCollection();
    checkOwner();
    final (followed, updated) = await controller.importWatching(
      items.map((item) => (item.subject, item.watchedEpisodes)),
      version,
    );
    checkOwner();
    return BangumiImportResult(
      totalFetched: items.length,
      newlyFollowed: followed,
      progressUpdated: updated,
    );
  }

  Future<bool> syncEpisodeWatchedIfEnabled({
    required bool enabled,
    required AnimeSubject subject,
    required AnimeEpisode episode,
  }) async {
    if (!enabled ||
        !_ref.mounted ||
        subject.source != 'bangumi' ||
        subject.id <= 0 ||
        subject.identityKey != 'bangumi:${subject.id}' ||
        subject.id != episode.subjectId ||
        episode.id <= 0 ||
        episode.number <= 0) {
      return false;
    }
    final controller = _ref.read(animeControllerProvider.notifier);
    final account = controller.accountContextVersion;
    final credential = _repository.credentialVersion;
    // Keep listening even when this service was accessed via read() only.
    // Turning sync back on authorizes a new request, never a pending one.
    var revoked = false;
    final subscription = _ref.container.listen(
      animeControllerProvider.select(
        (state) => state.value?.misc.bangumiAutoSyncProgress,
      ),
      (_, next) {
        if (next != true) revoked = true;
      },
      fireImmediately: true,
    );
    bool current() =>
        !revoked &&
        _ref.mounted &&
        controller.isAccountViewCurrent &&
        controller.isAccountContextCurrent(account) &&
        _repository.credentialVersion == credential;
    try {
      return await _sendOnce(
        (subject.id, episode.id),
        current,
        () => _resolveAndMark(subject, episode, current),
      );
    } finally {
      subscription.close();
    }
  }

  Future<bool> _resolveAndMark(
    AnimeSubject subject,
    AnimeEpisode episode,
    bool Function() current,
  ) async {
    final number = episode.number;
    final localKey = stableEpisodeKey(
      subjectKey: 'bangumi:${subject.id}',
      normalizedNumber: number,
    );
    // Server catalogues and offline fallbacks assign local IDs. Resolve those
    // by exact episode number instead of PUTting one into someone else's show.
    final supplied = episode.stableKey?.trim();
    final officialKey = 'bangumi:${subject.id}:episode:${episode.id}';
    if (supplied != null &&
        supplied.startsWith('bangumi:') &&
        supplied != officialKey) {
      return false;
    }
    if ((supplied != null && supplied.isNotEmpty && supplied != officialKey) ||
        episode.id == stableInt63(localKey) ||
        episode.id == subject.id * 1000 + number) {
      if (!await _repository.hasPersonalCredential() || !current()) {
        return false;
      }
      final episodes = await _repository.episodesForSubject(
        subject,
        canContinue: current,
      );
      final matches = episodes.where(
        (e) =>
            e.subjectId == subject.id &&
            e.number == number &&
            (e.seasonNumber == null ||
                episode.seasonNumber == null ||
                e.seasonNumber == episode.seasonNumber) &&
            (e.seasonEpisodeNumber == null ||
                episode.seasonEpisodeNumber == null ||
                e.seasonEpisodeNumber == episode.seasonEpisodeNumber),
      );
      final official = matches.singleOrNull;
      if (!current() || official == null || official.id <= 0) {
        return false;
      }
      if (official.id != episode.id) {
        return _sendOnce(
          (subject.id, official.id),
          current,
          () => _repository.markEpisodeWatched(
            subjectId: subject.id,
            episodeId: official.id,
            canContinue: current,
          ),
        );
      }
    }
    return _repository.markEpisodeWatched(
      subjectId: subject.id,
      episodeId: episode.id,
      canContinue: current,
    );
  }

  Future<bool> _sendOnce(
    (int, int) key,
    bool Function() current,
    Future<bool> Function() send,
  ) async {
    if (!current()) return false;
    final owner = (
      _ref.read(animeControllerProvider.notifier).accountContextVersion,
      _repository.credentialVersion,
    );
    if (_syncedEpisodeKeys[key] == owner || _sending[key]?.call() == true) {
      return false;
    }
    // A canceled request may still be awaiting transport. A new intent can
    // take over its slot without the old completion clearing that slot.
    _sending[key] = current;
    try {
      if (!await send() || !current()) return false;
      _syncedEpisodeKeys[key] = owner;
      return true;
    } on Exception {
      // Public episode lookup may also fail while offline. Leave it retryable.
      return false;
    } finally {
      if (identical(_sending[key], current)) _sending.remove(key);
    }
  }
}

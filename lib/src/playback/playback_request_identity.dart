import '../domain/anime_models.dart';
import '../sources/media_library_adapter.dart';

// Only for automatic recovery: preserve every source card and manual choice.
// A private library may add its own credentials when it opens the same URL.
bool playbackRepeatsMediaRequest(PlaybackLine first, PlaybackLine second) {
  if (first.id == second.id) return true;
  if (first is MediaLibraryPlaybackLine || second is MediaLibraryPlaybackLine) {
    return false;
  }
  final url = first.url?.trim();
  return url != null &&
      url.isNotEmpty &&
      url == second.url?.trim() &&
      first.publicHttpOnly == second.publicHttpOnly &&
      samePlaybackLineHeaders(first.headers, second.headers);
}

bool samePlaybackLineHeaders(
  Map<String, String> left,
  Map<String, String> right,
) {
  return left.length == right.length &&
      left.entries.every((entry) => right[entry.key] == entry.value);
}

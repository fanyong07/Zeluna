import 'dart:io';
import 'dart:isolate';

import '../../data/offline_segment_io.dart';

/// Keep downloaded episodes entirely local. Only inspect the package layout
/// produced by the downloader, leaving ordinary user playlists unchanged.
Future<void> checkOfflinePlaylist(Uri source) async {
  if (source.host.isNotEmpty ||
      source.hasQuery ||
      source.hasFragment ||
      !source.path.endsWith('.hls/index.m3u8')) {
    return;
  }
  final folder = File.fromUri(source).parent;
  await Isolate.run(() => _validate(folder));
}

final _name = RegExp(
  r'^segments/(?:init_\d{5,}|segment_\d{6,})(\.[a-zA-Z0-9]{2,5})$',
);
final _reference = RegExp(r'\bURI\s*=', caseSensitive: false);
final _map = RegExp(r'^#EXT-X-MAP:URI="([^"]+)"$');

Future<void> _validate(Directory root) async {
  void requireType(String path, FileSystemEntityType type) {
    if (FileSystemEntity.typeSync(path, followLinks: false) != type) {
      throw const FormatException('本地文件缺失或已移动');
    }
  }

  List<String> manifest(Directory parent) {
    requireType(parent.path, FileSystemEntityType.directory);
    final file = File.fromUri(parent.uri.resolve('index.m3u8'));
    requireType(file.path, FileSystemEntityType.file);
    if (file.lengthSync() > 8 * 1024 * 1024) {
      throw const FormatException('离线清单过大');
    }
    final lines = file
        .readAsLinesSync()
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (lines.isEmpty || lines.first != '#EXTM3U') {
      throw const FormatException('离线清单无效');
    }
    return lines;
  }

  final master = manifest(root);
  final tracks = {'video'};
  for (final line in master) {
    if (line.startsWith('#EXT-X-MEDIA:') &&
        line.contains('URI="audio/index.m3u8"') &&
        _reference.allMatches(line).length == 1) {
      tracks.add('audio');
    } else if ((!line.startsWith('#') && line != 'video/index.m3u8') ||
        _reference.hasMatch(line)) {
      throw const FormatException('离线清单包含外部资源');
    }
  }
  if (!master.contains('video/index.m3u8')) {
    throw const FormatException('离线清单缺少视频');
  }

  for (final name in tracks) {
    final track = Directory.fromUri(root.uri.resolve(name));
    final lines = manifest(track);
    final segments = Directory.fromUri(track.uri.resolve('segments'));
    requireType(segments.path, FileSystemEntityType.directory);
    final files = segments
        .listSync(followLinks: false)
        .whereType<File>()
        .map((f) => f.uri.pathSegments.last)
        .toSet();
    final checked = <String>{};
    var found = false;
    for (final line in lines) {
      final map = _map.firstMatch(line);
      if (line.startsWith('#') && map == null) {
        if (_reference.hasMatch(line) ||
            line.startsWith('#EXT-X-MAP:') ||
            line.startsWith('#EXT-X-KEY:') &&
                line != '#EXT-X-KEY:METHOD=NONE') {
          throw const FormatException('离线清单包含未缓存的资源');
        }
        continue;
      }
      final relative = map?[1] ?? line;
      final extension = _name.firstMatch(relative)?[1];
      if (extension == null || !files.contains(relative.split('/').last)) {
        throw const FormatException('离线分片缺失或路径无效');
      }
      if (map == null) found = true;
      // Older packages kept the CDN suffix (for example .png). Check a
      // sample without renaming the files or changing the recorded size.
      if (!offlineMediaExtensions.contains(extension) &&
          checked.add(extension) &&
          await offlineSegmentType(File.fromUri(track.uri.resolve(relative))) ==
              null) {
        throw const FormatException('离线分片格式无效');
      }
    }
    if (!found) throw const FormatException('本地视频分片缺失');
  }
}

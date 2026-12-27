/// Converts a picker path to a player URL without treating Windows drive letters
/// as URI schemes. Already formed URLs (including web blob URLs) stay unchanged.
String localMediaPlaybackUrl(String path) {
  final isWindowsPath =
      RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path) || path.startsWith(r'\\');
  if (isWindowsPath) return Uri.file(path, windows: true).toString();
  if (Uri.tryParse(path)?.hasScheme ?? false) return path;
  return Uri.file(path, windows: false).toString();
}

/// Keeps Windows network shares intact at the native player boundary.
/// The engine's URI parser drops a UNC authority from a file URL, but accepts
/// the native UNC path. Keep the file URL unchanged for the resolver and Web.
String nativeMediaPlaybackResource(String url, {required bool windows}) {
  if (!windows) return url;
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.isScheme('file') || uri.host.isEmpty) return url;
  return uri.toFilePath(windows: true);
}

const videoFileExtensions = ['mp4', 'mkv', 'webm', 'mov', 'avi', 'm3u8', 'mpd'];

Map<String, String> parseMediaHeaders(String text) {
  final result = <String, String>{};
  for (final line in text.split(RegExp(r'[\r\n]+'))) {
    final separator = line.indexOf(':');
    if (separator <= 0) continue;
    final name = line.substring(0, separator).trim();
    final value = line.substring(separator + 1).trim();
    if (name.isNotEmpty && value.isNotEmpty) result[name] = value;
  }
  return result;
}

String directMediaFormat(String value, {required bool detailed}) {
  final path = value.toLowerCase().split('?').first;
  if (path.endsWith('.m3u8')) return 'HLS';
  if (path.endsWith('.mpd')) return 'DASH';
  if (path.endsWith('.mkv')) return 'MKV';
  if (path.endsWith('.webm')) return 'WebM';
  if (detailed && path.endsWith('.mov')) return 'MOV';
  if (detailed && path.endsWith('.avi')) return 'AVI';
  return 'MP4/媒体';
}

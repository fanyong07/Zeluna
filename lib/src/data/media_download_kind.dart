/// The queue and IO backend must agree before any request is issued.
/// A URL hint can be ambiguous even when the request is a real MP4.
enum DownloadMediaKind { file, checkMp4, hls, dash }

DownloadMediaKind downloadMediaKind(Uri? uri, String format) {
  final url = uri?.toString().toLowerCase() ?? '';
  final type = format.toLowerCase();
  if (RegExp(r'\.mpd(?:$|[?#])').hasMatch(url) ||
      url.contains('type=mpd') ||
      url.contains('format=mpd') ||
      type == 'dash' ||
      type.contains('mpeg-dash') ||
      type.contains('application/dash+xml')) {
    return DownloadMediaKind.dash;
  }
  if (type == 'hls' || type.contains('m3u8') || type.contains('mpegurl')) {
    return DownloadMediaKind.hls;
  }
  if (RegExp(r'\.m3u8(?:$|[?#])').hasMatch(url) ||
      url.contains('type=m3u8') ||
      url.contains('format=m3u8')) {
    if (uri != null &&
        uri.userInfo.isEmpty &&
        uri.path.toLowerCase().endsWith('.mp4') &&
        const {'', 'mp4', 'auto'}.contains(type.trim())) {
      return DownloadMediaKind.checkMp4;
    }
    return DownloadMediaKind.hls;
  }
  return DownloadMediaKind.file;
}

/// Require a complete ISO file-type box and room for the next box header.
/// Only the prefix must be resident when checking an existing partial.
bool hasMp4FileHeader(List<int> bytes, int length) {
  if (bytes.length < 8 || String.fromCharCodes(bytes, 4, 8) != 'ftyp') {
    return false;
  }
  final size = bytes[0] << 24 | bytes[1] << 16 | bytes[2] << 8 | bytes[3];
  return size >= 16 && size <= length - 8;
}

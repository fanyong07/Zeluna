import 'dart:io';

// Keep the remote URL and checkpoint identity independent of the extension
// used by a local HLS player. An image suffix alone is not proof of video.
const offlineMediaExtensions = {
  '.ts',
  '.m4s',
  '.mp4',
  '.m4a',
  '.m4v',
  '.aac',
  '.mp3',
  '.ac3',
  '.ec3',
};

Future<String?> offlineSegmentType(File file) async {
  final reader = await file.open();
  try {
    final bytes = await reader.read(8192);
    if (bytes.length >= 8) {
      final atom = String.fromCharCodes(bytes, 4, 8);
      if (const {
        'ftyp',
        'styp',
        'moof',
        'sidx',
        'moov',
        'emsg',
      }.contains(atom)) {
        return '.mp4';
      }
    }
    // Some CDNs prepend a short image header to the transport stream.
    // Require repeated packet sync, not just one incidental 0x47.
    for (var i = 0; i + 3 * 188 < bytes.length; i++) {
      if (bytes[i] == 0x47 &&
          bytes[i + 188] == 0x47 &&
          bytes[i + 376] == 0x47 &&
          bytes[i + 564] == 0x47) {
        return '.ts';
      }
    }
    if (bytes.length > 7 && bytes[0] == 0xff && (bytes[1] & 0xf6) == 0xf0) {
      return '.aac';
    }
    return null;
  } finally {
    await reader.close();
  }
}

/// Offsets belong to an individual resource within one HLS playlist.
/// A MAP may supply the starting offset for the first fragment in the
/// same file. Probe and offline download must agree on the bytes to read.
typedef HlsByteRange = ({int start, int length});

final class HlsByteRanges {
  HlsByteRanges([this._failure = FormatException.new]);
  final Exception Function(String) _failure;
  late final _next = <Uri, int>{};

  static int? lengthOf(String? value) =>
      value == null ? null : int.tryParse(value.split('@').first.trim());

  HlsByteRange? read(String? value, Uri uri) {
    if (value == null || value.trim().isEmpty) return null;
    final raw = value.replaceAll('"', '');
    final length = lengthOf(raw);
    if (length == null || length <= 0) {
      throw _failure('HLS BYTERANGE 长度无效');
    }
    final at = raw.indexOf('@');
    final start = at < 0
        ? _next[uri] ?? 0
        : int.tryParse(raw.substring(at + 1).trim());
    if (start == null || start < 0 || start + length <= start) {
      throw _failure('HLS BYTERANGE 偏移无效');
    }
    _next[uri] = start + length;
    return (start: start, length: length);
  }
}

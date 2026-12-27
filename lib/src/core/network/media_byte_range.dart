import 'package:http/http.dart' as http;

final _strong = RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$');

/// A matching length or date cannot authorize a byte splice. Offline files
/// may carry a quoted empty tag from an older checkpoint. Interactive stream
/// handoffs have always required a non-empty tag.
String? strongMediaTag(String? raw, {bool checkpoint = false}) {
  final tag = checkpoint ? raw?.trim() : raw;
  if (tag == null || (!checkpoint && tag == '""')) return null;
  return _strong.hasMatch(tag) ? tag : null;
}

final _stream = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');
final _download = RegExp(
  r'^bytes\s+(\d+)-(\d+)/(\d+|\*)$',
  caseSensitive: false,
);

/// Parse the interval once. The consumer must still prove that the requested
/// offset, final byte and resource (including request headers) match.
({int first, int last, int? total})? mediaRange(
  http.BaseResponse response, {
  bool download = false,
}) {
  final encoding = response.headers['content-encoding'];
  if (encoding != null && !(download && encoding.toLowerCase() == 'identity')) {
    return null;
  }
  final raw = response.headers['content-range'] ?? '';
  final match = download
      ? _download.firstMatch(raw.trim())
      : _stream.firstMatch(raw);
  if (match == null) return null;
  final first = int.tryParse(match[1]!);
  final last = int.tryParse(match[2]!);
  final total = int.tryParse(match[3]!);
  if (first == null ||
      last == null ||
      last < first ||
      (total == null ? match[3] != '*' : last >= total)) {
    return null;
  }
  final count = last - first + 1;
  if (count <= 0 ||
      response.contentLength != null && response.contentLength != count) {
    return null;
  }
  return (first: first, last: last, total: total);
}

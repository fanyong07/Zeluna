import 'dart:convert';

/// Keep line numbers stable. Playback uses the original pair to remove
/// rejected renditions from the exact manifest that was verified.
List<String> hlsLines(String text) => const LineSplitter()
    .convert(text)
    .map((s) => s.trim())
    .toList(growable: false);

/// A comment or blank line does not close EXT-X-STREAM-INF.
Iterable<(int, int)> hlsVariants(
  List<String> lines, {
  bool skipOrphans = false,
}) sync* {
  int? tag;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('#EXT-X-STREAM-INF:')) {
      if (tag != null && !skipOrphans) {
        throw const FormatException('Missing rendition URI.');
      }
      tag = i;
    } else if (tag != null && line.isNotEmpty && !line.startsWith('#')) {
      yield (tag, i);
      tag = null;
    }
  }
}

/// Quoted CODECS, URI and NAME values may contain commas and equals signs.
/// Callers editing MAP attributes own their dictionary.
Map<String, String> hlsAttributes(String line) {
  final fields = <String, String>{};
  var start = line.indexOf(':') + 1;
  var quoted = false;
  for (var i = start; i <= line.length; i++) {
    if (i < line.length) {
      final code = line.codeUnitAt(i);
      if (code == 34) quoted = !quoted;
      if (code != 44 || quoted) continue;
    }
    final pair = line.substring(start, i);
    start = i + 1;
    final eq = pair.indexOf('=');
    if (eq <= 0) continue;
    final name = pair.substring(0, eq).trim().toUpperCase();
    if (name.isEmpty) continue;
    final value = pair.substring(eq + 1).trim();
    fields[name] =
        value.length >= 2 && value.startsWith('"') && value.endsWith('"')
        ? value.substring(1, value.length - 1)
        : value;
  }
  return fields;
}

/// Readers tolerate a missing title. Rewrites and identity checks require
/// the delimiter so they never infer a timeline from a truncated tag.
double? parseHlsDuration(String line, {bool requireComma = false}) {
  final comma = line.indexOf(',');
  if (requireComma && comma < 0) return null;
  return double.tryParse(line.substring(8, comma < 0 ? null : comma));
}

double? hlsSegmentSeconds(String line, {bool requireComma = false}) {
  final seconds = parseHlsDuration(line, requireComma: requireComma);
  return seconds != null && seconds.isFinite && seconds > 0 ? seconds : null;
}

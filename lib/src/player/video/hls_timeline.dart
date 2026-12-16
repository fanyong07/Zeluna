/// Read the presentation timestamp of the first video PES in a small
/// MPEG-TS prefix. Never infer a timeline from audio or a partial header.
int? firstVideoPtsMillis(List<int> bytes) {
  for (var offset = 0; offset + 188 <= bytes.length; offset += 188) {
    if (bytes[offset] != 0x47) return null;
    if (bytes[offset + 1] & 0xc0 != 0x40) continue;
    final header = bytes[offset + 3];
    if (header & 0xd0 != 0x10) continue;
    final adaptation = header & 0x20 == 0 ? 0 : bytes[offset + 4] + 1;
    final p = offset + 4 + adaptation;
    if (p + 14 > offset + 188 ||
        bytes[p] != 0 ||
        bytes[p + 1] != 0 ||
        bytes[p + 2] != 1 ||
        bytes[p + 3] & 0xf0 != 0xe0) {
      continue;
    }
    final flag = bytes[p + 7] >> 6;
    final start = p + 9;
    if (bytes[p + 6] & 0xc0 != 0x80 ||
        flag < 2 ||
        bytes[p + 8] < 5 ||
        bytes[start] >> 4 != flag ||
        bytes[start] & bytes[start + 2] & bytes[start + 4] & 1 != 1) {
      return null;
    }
    final ticks =
        ((bytes[start] & 14) << 29) |
        (bytes[start + 1] << 22) |
        ((bytes[start + 2] & 254) << 14) |
        (bytes[start + 3] << 7) |
        (bytes[start + 4] >> 1);
    return (ticks / 90).round();
  }
  return null;
}

/// Accept only a consistent, increasing clock error, never isolated inserts,
/// timestamp resets, end credits with a different timebase or normal jitter.
double? hlsTimelineScale(List<(int, int)> samples) {
  if (samples.length != 4 || samples.first.$1 != 0) return null;
  final origin = samples.first.$2;
  final end = samples.last.$1;
  if (end < 900000) return null;
  final factor = (samples.last.$2 - origin) / end;
  if (factor < 1.01 || factor > 1.08) return null;
  var previous = 0;
  for (final (declared, actual) in samples.skip(1)) {
    if (declared - previous < end ~/ 6 ||
        (actual - origin - declared * factor).abs() > 650) {
      return null;
    }
    previous = declared;
  }
  return factor;
}

/// Some older 25 fps VOD encodes have a three-second GOP and understate
/// every EXTINF. Seeking then overshoots by minutes. Shortlist only this
/// shape and require four matching timestamps from the actual video.
Future<String> alignVodTimeline(
  String text, {
  required Uri base,
  required Future<List<int>?> Function(Uri) readPrefix,
}) async {
  if (!base.isScheme('https') ||
      base.host.isEmpty ||
      base.userInfo.isNotEmpty ||
      base.hasQuery ||
      base.hasFragment ||
      text.length > 512 * 1024 ||
      !text.trimRight().endsWith('#EXT-X-ENDLIST') ||
      !text.contains('#EXTINF:3.') ||
      RegExp(
        r'#EXT-X-(?:DISCONTINUITY|MAP|KEY|STREAM-INF|PART|BYTERANGE|GAP|SKIP|PROGRAM-DATE-TIME|DATERANGE|I-FRAMES-ONLY|START)\b',
      ).hasMatch(text)) {
    return text;
  }
  final lines = text.split('\n');
  if (lines.first.trimRight() != '#EXTM3U') return text;
  const targetTag = '#EXT-X-TARGETDURATION:';
  final segments = <({int index, int time, int length, Uri uri})>[];
  var total = 0, threes = 0, duration = 0, target = -1, tag = -1, maximum = 0;
  var ended = false;
  for (final (index, raw) in lines.indexed) {
    final line = raw.trimRight();
    if (line.isEmpty) continue;
    if (ended || line != line.trimLeft()) return text;
    if (line == '#EXT-X-ENDLIST') {
      ended = true;
      continue;
    }
    if (line.startsWith(targetTag)) {
      maximum = int.tryParse(line.substring(targetTag.length)) ?? 0;
      if (target != -1 || maximum < 1) {
        return text;
      }
      target = index;
    } else if (line.startsWith('#EXTINF:')) {
      if (duration != 0 || !line.contains(',')) return text;
      final seconds = double.tryParse(line.substring(8, line.indexOf(',')));
      if (seconds == null ||
          !seconds.isFinite ||
          seconds <= 0 ||
          seconds > 12) {
        return text;
      }
      duration = (seconds * 1000).round();
      tag = index;
      if (duration == 0 || duration % 40 != 0) return text;
    } else if (!line.startsWith('#')) {
      if (duration == 0 || segments.length >= 4096) {
        return text;
      }
      final ref = Uri.tryParse(line);
      if (ref == null) return text;
      final uri = base.resolveUri(ref);
      if (!uri.isScheme('https') ||
          uri.host.isEmpty ||
          uri.origin != base.origin ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment) {
        return text;
      }
      segments.add((index: tag, time: total, length: duration, uri: uri));
      if (duration == 3000) threes++;
      total += duration;
      duration = 0;
    }
  }
  final count = segments.length;
  if (!ended ||
      target < 0 ||
      duration != 0 ||
      total < 960000 ||
      count < 300 ||
      threes * 4 < count) {
    return text;
  }
  final points = [
    segments.first,
    segments[count ~/ 3],
    segments[2 * count ~/ 3],
    segments.lastWhere((item) => item.time <= total - 33000),
  ];
  final targets = points.map((p) => p.uri).toList();
  if (targets.toSet().length != 4) return text;
  final samples = <(int, int)>[];
  final prefixes = await Future.wait(targets.map(readPrefix));
  for (final (i, bytes) in prefixes.indexed) {
    final pts = bytes == null ? null : firstVideoPtsMillis(bytes);
    if (pts == null) return text;
    samples.add((points[i].time, pts));
  }
  final scale = hlsTimelineScale(samples);
  if (scale == null) return text;
  for (final segment in segments) {
    final seconds = segment.length * scale / 1000;
    if (seconds.ceil() > maximum) maximum = seconds.ceil();
    final line = lines[segment.index];
    lines[segment.index] =
        '#EXTINF:${seconds.toStringAsFixed(6)}${line.substring(line.indexOf(','))}';
  }
  final cr = lines[target].endsWith('\r') ? '\r' : '';
  lines[target] = '$targetTag$maximum$cr';
  return lines.join('\n');
}

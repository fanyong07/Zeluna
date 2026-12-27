import 'dart:convert';
import 'dart:math' as math;

part 'hls_verified_breaks.dart';

/// Result of cleaning an HLS media playlist on-device.
final class HlsCleanReport {
  const HlsCleanReport({
    this.groupsCut = 0,
    this.segmentsCut = 0,
    this.microCut = 0,
    this.secondsCut = 0.0,
    this.segmentsKept = 0,
    this.verifiedBreaks = 0,
  });

  final int groupsCut;
  final int segmentsCut;
  final int microCut;
  final double secondsCut;
  final int segmentsKept;
  final int verifiedBreaks;

  bool get changed => segmentsCut > 0 || microCut > 0;
}

final class HlsCleanResult {
  const HlsCleanResult({required this.playlist, required this.report});

  final String playlist;
  final HlsCleanReport report;
}

final _uriAttrRe = RegExp(r'URI="([^"]+)"');
final _hexTokenRe = RegExp(r'[0-9a-f]{12,}', caseSensitive: false);
final _digitsRe = RegExp(r'\d+');
final _segmentNumber = RegExp(r'(\d{1,12})(?:\.[a-zA-Z0-9]{1,8})?$');
final _adPath = RegExp(
  r'(?:^|[/._-])(?:ads?|advert(?:s|ising)?|promo|sponsor|commercial|adjump)(?:[/._-]|$)',
  caseSensitive: false,
);
final _layoutTag = RegExp(
  r'^#EXT-X-(ENDLIST|DISCONTINUITY|CUE-OUT|STREAM-INF|BYTERANGE|SKIP|PART)(?=[:\r\n]|$)',
  multiLine: true,
);
final _segmentTag = RegExp(r'^#EXTINF:', multiLine: true);

/// A single structural scan is shared with the verified-break path. Most
/// VOD has no edit points. Live, master and offset-dependent playlists
/// cannot safely lose any segments.
HlsCleanResult? _passthrough(String text) {
  var finite = false;
  var candidate = false;
  for (final tag in _layoutTag.allMatches(text)) {
    switch (tag[1]) {
      case 'ENDLIST':
        finite = true;
      case 'DISCONTINUITY' || 'CUE-OUT':
        candidate = true;
      default:
        return HlsCleanResult(playlist: text, report: const HlsCleanReport());
    }
  }
  if (finite && candidate) return null;
  return HlsCleanResult(
    playlist: text,
    report: HlsCleanReport(
      segmentsKept: finite ? _segmentTag.allMatches(text).length : 0,
    ),
  );
}

/// Cleans pre-roll / mid-roll / post-roll ad segments from an HLS media
/// playlist without proxying any media bytes.
///
/// Only remove closed cue ranges, confirmed signatures, and isolated breaks
/// with ad-specific path + filename or key evidence. Segment duration and
/// CDN changes alone cannot distinguish a programme from a promotion.
/// Unchanged input is returned verbatim. The bridge resolves every URI when
/// registering a playlist, independent of whether cleaning was necessary.
HlsCleanResult cleanHlsPlaylist(String text, {Uri? baseUri}) =>
    _passthrough(text) ?? _cleanHlsPlaylist(text, baseUri: baseUri);

HlsCleanResult _cleanHlsPlaylist(
  String text, {
  Uri? baseUri,
  _ParsedPlaylist? prepared,
  Set<int> verified = const {},
  Set<int> needsProof = const {},
  int verifiedBreaks = 0,
}) {
  final parsed = prepared ?? _parseMediaPlaylist(text.split(RegExp(r'\r?\n')));
  final groups = parsed.groups;
  if (!parsed.canEdit || groups.isEmpty) {
    return HlsCleanResult(playlist: text, report: const HlsCleanReport());
  }

  var totalDuration = 0.0;
  final totalEntries = groups.fold<int>(0, (sum, g) => sum + g.length);
  HlsCleanResult unchanged() => HlsCleanResult(
    playlist: text,
    report: HlsCleanReport(segmentsKept: totalEntries),
  );
  if (groups
      .expand((g) => g)
      .any(
        (entry) =>
            entry.uris.length != 1 ||
            entry.duration == null ||
            !entry.duration!.isFinite ||
            entry.duration! < 0 ||
            entry.preTags.any(
              (tag) => tag.trimLeft().startsWith('#EXT-X-MAP:'),
            ),
      )) {
    return unchanged();
  }
  final keys = text.contains('#EXT-X-KEY:')
      ? _keyTimeline(parsed)
      : const <_PlaylistEntry, _SegmentKey>{};
  if (keys == null) return unchanged();
  final islandMaxSegments = math.max(2, (totalEntries * 0.15).floor());

  var groupsCut = 0;
  var segmentsCut = 0;
  var secondsCut = 0.0;
  final keptGroups = <({int index, List<_PlaylistEntry> entries})>[];

  for (var i = 0; i < groups.length; i++) {
    final group = groups[i];
    final groupTotal = group.fold<double>(0, (sum, e) => sum + e.duration!);
    totalDuration += groupTotal;

    var cut = false;
    if (verified.contains(i) || group.every((e) => e.inCue)) {
      cut = true;
    } else if (needsProof.contains(i)) {
      keptGroups.add((index: i, entries: group));
      continue;
    } else if (i > 0 &&
        i + 1 < groups.length &&
        groupTotal >= 2.0 &&
        groupTotal <= 50.0 &&
        group.length <= islandMaxSegments) {
      cut = _isolatedInsert(
        groups[i - 1].last,
        group,
        groups[i + 1].first,
        keys,
        baseUri,
      );
    }

    if (cut) {
      groupsCut++;
      segmentsCut += group.length;
      secondsCut += groupTotal;
    } else {
      keptGroups.add((index: i, entries: group));
    }
  }

  if (groupsCut == 0 && !text.contains('#EXT-X-CUE-OUT')) return unchanged();
  final flat = <({int groupIndex, _PlaylistEntry entry})>[
    for (final kept in keptGroups)
      for (final entry in kept.entries) (groupIndex: kept.index, entry: entry),
  ];
  var microCut = 0;
  var segmentsKept = 0;
  var keptDuration = 0.0;
  int? lastGroupIndex;
  String? lastKey;
  final body = <String>[];

  for (var i = 0; i < flat.length; i++) {
    final item = flat[i];
    final entry = item.entry;
    if (entry.inCue) {
      microCut++;
      secondsCut += entry.duration ?? 0.0;
      continue;
    }
    if (lastGroupIndex != null && item.groupIndex == lastGroupIndex + 1) {
      body.add('#EXT-X-DISCONTINUITY');
    }
    lastGroupIndex = item.groupIndex;
    final key = keys[entry];
    final shifted = key != null && key.index != segmentsKept;
    final needsIv = shifted && key.implicitIv;
    for (final tag in entry.preTags) {
      if (needsIv && tag.trimLeft().startsWith('#EXT-X-KEY:')) continue;
      body.add(_rewriteUriAttr(tag, baseUri));
    }
    if (key != null) {
      // The implicit AES-128 IV is the original media sequence number. A cut
      // before this segment changes it, including across key rotations.
      if (needsIv) {
        final iv = key.sequence.toRadixString(16).padLeft(32, '0');
        body.add(_rewriteUriAttr('${key.tag},IV=0x$iv', baseUri));
      } else if (shifted &&
          key.tag != lastKey &&
          !entry.preTags.any((tag) => tag.trim() == key.tag)) {
        // A key rotation or METHOD=NONE may have been inside the cut.
        body.add(_rewriteUriAttr(key.tag, baseUri));
      }
      lastKey = key.tag;
    }
    body.add(entry.extinf);
    for (final tag in entry.tags) {
      body.add(_rewriteUriAttr(tag, baseUri));
    }
    for (final uri in entry.uris) {
      body.add(_resolveUri(baseUri, uri));
    }
    segmentsKept++;
    keptDuration += entry.duration ?? 0.0;
  }

  final report = HlsCleanReport(
    groupsCut: groupsCut,
    segmentsCut: segmentsCut,
    microCut: microCut,
    secondsCut: secondsCut,
    segmentsKept: segmentsKept,
    verifiedBreaks: verifiedBreaks,
  );

  // Conservative guardrail: never wipe out more than half of a playlist.
  if (report.changed &&
      totalEntries > 0 &&
      (segmentsKept < totalEntries * 0.5 ||
          (totalDuration > 60.0 && keptDuration < 30.0))) {
    return unchanged();
  }

  if (!report.changed) return unchanged();
  final outLines = <String>[
    for (final line in parsed.header) _rewriteUriAttr(line, baseUri),
    ...body,
    ...parsed.trailer,
    '#EXT-X-ENDLIST',
  ];
  return HlsCleanResult(playlist: '${outLines.join('\n')}\n', report: report);
}

typedef _SegmentKey = ({String tag, int index, int sequence, bool implicitIv});

// Only identity AES-128 uses a sequence-derived IV here. Leave playlists
// with another key format or invalid sequence untouched for the decoder.
Map<_PlaylistEntry, _SegmentKey>? _keyTimeline(_ParsedPlaylist parsed) {
  final keys = <_PlaylistEntry, _SegmentKey>{};
  var first = 0;
  String? key;
  bool readTag(String line) {
    final tag = line.trim();
    if (tag.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
      first = int.tryParse(tag.split(':').last) ?? -1;
      return first >= 0;
    }
    if (!tag.startsWith('#EXT-X-KEY:')) return true;
    if (tag != '#EXT-X-KEY:METHOD=NONE' &&
        (!tag.contains('METHOD=AES-128') ||
            tag.contains('KEYFORMAT=') ||
            !_uriAttrRe.hasMatch(tag))) {
      return false;
    }
    key = tag;
    return true;
  }

  if (!parsed.header.every(readTag)) return null;
  var index = 0;
  for (final entry in parsed.groups.expand((group) => group)) {
    if (!entry.preTags.every(readTag)) return null;
    final tag = key;
    if (tag != null) {
      if (first + index < 0) return null;
      keys[entry] = (
        tag: tag,
        index: index,
        sequence: first + index,
        implicitIv: tag != '#EXT-X-KEY:METHOD=NONE' && !tag.contains(',IV='),
      );
    }
    index++;
  }
  return keys;
}

_ParsedPlaylist _parseMediaPlaylist(List<String> lines) {
  final header = <String>[];
  final groups = <List<_PlaylistEntry>>[];
  _PlaylistEntry? currentEntry;
  List<_PlaylistEntry>? currentGroup;
  var pendingTags = <String>[];
  var seenMedia = false;
  var hasEndlist = false;
  var validCues = true;
  var inCue = false;

  void flushEntry() {
    if (currentEntry != null) {
      currentGroup ??= <_PlaylistEntry>[];
      currentGroup!.add(currentEntry!);
      currentEntry = null;
    }
  }

  void flushGroup() {
    flushEntry();
    if (currentGroup != null && currentGroup!.isNotEmpty) {
      groups.add(currentGroup!);
    }
    currentGroup = null;
  }

  for (final raw in lines) {
    final stripped = raw.trim();
    if (stripped.isEmpty) continue;
    final upper = stripped.toUpperCase();
    // A successful cut also removes its paired splice markers. When no edit
    // is made the original text (including all delimiters) is used instead.
    final cueOut =
        upper == '#EXT-X-CUE-OUT' || upper.startsWith('#EXT-X-CUE-OUT:');
    if (cueOut ||
        upper == '#EXT-X-CUE-IN' ||
        upper.startsWith('#EXT-X-CUE-IN:')) {
      if (inCue == cueOut ||
          currentEntry != null && currentEntry!.uris.isEmpty) {
        validCues = false;
      }
      inCue = cueOut;
      continue;
    }
    if (upper == '#EXT-X-DISCONTINUITY') {
      flushGroup();
      continue;
    }
    if (upper == '#EXT-X-ENDLIST') {
      hasEndlist = true;
      continue;
    }
    if (upper.startsWith('#EXTINF')) {
      flushEntry();
      seenMedia = true;
      double? duration;
      final colon = stripped.indexOf(':');
      if (colon >= 0) {
        final rawDur = stripped.substring(colon + 1).split(',').first.trim();
        duration = double.tryParse(rawDur);
      }
      currentEntry = _PlaylistEntry(
        extinf: raw,
        duration: duration,
        inCue: inCue,
        preTags: pendingTags,
      );
      pendingTags = <String>[];
    } else if (stripped.startsWith('#')) {
      // Once a URI has closed a segment, subsequent tags belong to the
      // next one. In particular GAP must never move to the preceding URI.
      if (currentEntry != null && currentEntry!.uris.isEmpty) {
        if (upper.startsWith('#EXT-X-KEY') || upper.startsWith('#EXT-X-MAP')) {
          currentEntry!.preTags.add(raw);
        } else {
          currentEntry!.tags.add(raw);
        }
      } else if (seenMedia ||
          upper == '#EXT-X-GAP' ||
          upper.startsWith('#EXT-X-PROGRAM-DATE-TIME:')) {
        pendingTags.add(raw);
      } else {
        header.add(raw);
      }
    } else {
      if (currentEntry != null) {
        currentEntry!.uris.add(stripped);
      } else {
        header.add(raw);
      }
    }
  }
  flushGroup();
  return _ParsedPlaylist(
    header: header,
    groups: groups,
    canEdit: hasEndlist && validCues && !inCue,
    trailer: pendingTags,
  );
}

String _resolveUri(Uri? baseUri, String uri) {
  if (baseUri == null ||
      uri.startsWith('http://') ||
      uri.startsWith('https://')) {
    return uri;
  }
  return baseUri.resolve(uri).toString();
}

String _rewriteUriAttr(String tag, Uri? baseUri) {
  if (baseUri == null || !tag.contains('URI="')) return tag;
  return tag.replaceAllMapped(
    _uriAttrRe,
    (match) => 'URI="${_resolveUri(baseUri, match.group(1)!)}"',
  );
}

String _dirPrefixOf(String path) {
  final slash = path.lastIndexOf('/');
  return slash <= 0 ? '' : path.substring(0, slash);
}

String _filenameSkeletonOf(String path) {
  final name = path.split('/').last;
  if (name.isEmpty) return '';
  return name.replaceAll(_hexTokenRe, 'H').replaceAll(_digitsRe, '#');
}

/// A short independent chapter can change both the naming convention and
/// encryption. Require that the original sequence actually rejoins on the
/// next numbered segment, plus an independent path or encryption break.
/// Unknown numbering is ambiguous: keep it unless a cue or signature proved it.
bool _isolatedInsert(
  _PlaylistEntry before,
  List<_PlaylistEntry> middle,
  _PlaylistEntry after,
  Map<_PlaylistEntry, _SegmentKey> keys,
  Uri? base,
) {
  Uri? target(_PlaylistEntry e) =>
      Uri.tryParse(_resolveUri(base, e.uris.single));
  final left = target(before);
  final right = target(after);
  if (left == null ||
      right == null ||
      left.scheme != right.scheme ||
      left.authority != right.authority) {
    return false;
  }
  final n = _segmentNumber.firstMatch(left.path);
  if (n == null) return false;
  final index = int.tryParse(n[1]!);
  if (index == null) return false;
  final expected = (index + 1).toString().padLeft(n[1]!.length, '0');
  if (right.path !=
      left.path.replaceRange(n.start, n.start + n[1]!.length, expected)) {
    return false;
  }
  final dir = _dirPrefixOf(left.path);
  final name = _filenameSkeletonOf(left.path);
  var differentPath = dir.isNotEmpty && name.isNotEmpty;
  final key = keys[before]?.tag;
  const none = '#EXT-X-KEY:METHOD=NONE';
  var clearIsland = key != null && key != none && keys[after]?.tag == key;
  for (final item in middle) {
    final path = target(item)?.path;
    if (path == null || path == left.path || path == right.path) return false;
    if (_dirPrefixOf(path) == dir ||
        _filenameSkeletonOf(path) == name ||
        !_adPath.hasMatch(path)) {
      differentPath = false;
    }
    if (keys[item]?.tag != none) clearIsland = false;
  }
  return differentPath || clearIsland;
}

final class _ParsedPlaylist {
  const _ParsedPlaylist({
    required this.header,
    required this.trailer,
    required this.groups,
    required this.canEdit,
  });

  final List<String> header;
  final List<String> trailer;
  final List<List<_PlaylistEntry>> groups;
  final bool canEdit;
}

final class _PlaylistEntry {
  _PlaylistEntry({
    required this.extinf,
    required this.duration,
    required this.inCue,
    required this.preTags,
  });

  final String extinf;
  final double? duration;
  final bool inCue;
  final List<String> preTags;
  final List<String> tags = <String>[];
  final List<String> uris = <String>[];
}

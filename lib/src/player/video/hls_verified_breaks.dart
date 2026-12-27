part of 'hls_ad_cleaner.dart';

bool _hasRegularBlocks(List<List<_PlaylistEntry>> groups) {
  if (groups.length < 12) return false;
  final regular = groups.where((g) => g.length == 5 || g.length == 6);
  return regular.length * 5 >= groups.length * 4;
}

/// SHA-256 of the first 8 KiB of each confirmed inserted clip. The same
/// prefixes were observed in otherwise unrelated VOD titles, with identical
/// segment lengths and an independent clock. No URL or footage is retained.
const hlsSignatureBytes = 8192;
const _verifiedBreaks = {
  '4000,4000,4000,4000,3000':
      '9530270649e9ab9112f6f7ad99db7fcd29d05791becc43ddc5950b76bad5b90d',
  '4000,4000,4000,4000,3880':
      '33c7bcf6bae687a75cf2ca8546287860c0fab4449b82800b4972562f4bf8dc8e',
  '4000,4000,4000,4000,4000,1000':
      '66981014964bc3d74d5b4ae0e77b86806728dbf8b1a3e690e3783383f497cc3d',
};

// Mid-rolls with their own video clock, confirmed in two unrelated shows.
// A match at the end cannot prove there is no remaining programme material.
const _internalBreaks = {
  '5567,2933,5700,3333,1533':
      'c4f50ab2996cfacb4528d96b5eb504ba6f9909479e2357a02216421b7636f515',
  '6667,2133,3233,5433':
      '728dd30500e7db9cf85ae59f726f23edf38c610057c5d034521e99b48f5aa906',
};

String? _breakPattern(List<_PlaylistEntry> group) {
  for (final entry in group) {
    final d = entry.duration;
    if (d == null ||
        !d.isFinite ||
        d <= 0 ||
        d > 7 ||
        entry.uris.length != 1 ||
        entry.tags.isNotEmpty ||
        entry.preTags.isNotEmpty) {
      return null;
    }
  }
  return group.map((e) => (e.duration! * 1000).round()).join(',');
}

// This is a scheduling hint only. Even a perfect match still requires
// the normal independent content check before a single URI can be removed.
List<Uri>? openingBreakChecks(String text, Uri base) {
  if (!text.contains('#EXT-X-DISCONTINUITY')) return const [];
  if (!base.isScheme('https') ||
      base.host.isEmpty ||
      base.userInfo.isNotEmpty) {
    return null;
  }
  final parsed = _parseMediaPlaylist(const LineSplitter().convert(text));
  final groups = parsed.groups;
  if (!parsed.canEdit || groups.length != 5) return null;
  final checks = <Uri>[];
  for (final (i, group) in groups.indexed) {
    if (i.isEven) {
      if (group.length <= 6) return null;
      continue;
    }
    final pattern = _breakPattern(group);
    if (!_internalBreaks.containsKey(pattern)) return null;
    for (final segment in group) {
      final uri = base.resolve(segment.uris.single);
      if (!uri.isScheme('https') ||
          uri.host.isEmpty ||
          uri.origin != base.origin ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          !uri.path.toLowerCase().endsWith('.ts')) {
        return null;
      }
    }
    checks.add(base.resolve(group.first.uris.single));
  }
  return checks.first != checks.last ? checks : null;
}

// These isolated spots also appear immediately after the final scene. Only
// the exact sequence AND the payload fingerprint qualify at that boundary.
const _standaloneBreaks = {
  '6633,3333,4800,1700':
      '39209521f18d337a1062a0def2cd0c0401b9e042280fbed2edd6da69d22ce5c5',
  '5933,3333,2800,5300,300':
      '47c5079cd6cca36ff68032b2898124385fe340124de0325397e097f387df37e4',
};

// One encoder carries the same insert either in a single discontinuity
// group or across two adjacent groups. Require the entire duration sequence
// and verify each group's own first segment before removing either half.
const _splitBreaks = {
  '4867,3333,5600,2867,2967': (
    first: '467f92139bb9dcd44643cda2c470781865ca0a409217d2ce5561a9b6be506a83',
    second: '6105f80176f47e572ab455e79ea85d59a5dcea6e7824a280b4ae9008b4d77361',
  ),
  '6033,3333,5767,2233': (
    first: '061434369da9e7a602c706c74ca4177798012b28d3e85b15d1140bfcb7da4a57',
    second: 'ab347becf024cd6e2fa117b1283ca507a487a51c054052dae7804b34cd038522',
  ),
};

/// Check only exact VOD breaks after the opening group. A missing
/// sample, an unknown prefix or a similar duration never confirms a break.
/// The caller supplies an origin-restricted, bounded public range reader.
Future<HlsCleanResult> cleanVerifiedHlsPlaylist(
  String text, {
  required Uri baseUri,
  required Future<String?> Function(Uri) prefixDigest,
}) async {
  final original = _passthrough(text);
  if (original != null) return original;
  if (!text.contains('#EXT-X-DISCONTINUITY') ||
      text.contains('#EXT-X-KEY:') ||
      text.contains('#EXT-X-MAP:') ||
      !baseUri.isScheme('https') ||
      baseUri.userInfo.isNotEmpty) {
    return _cleanHlsPlaylist(text, baseUri: baseUri);
  }
  final parsed = _parseMediaPlaylist(text.split(RegExp(r'\r?\n')));
  final groups = parsed.groups;
  final verified = <int>{};
  final needsProof = <int>{};
  var breaks = 0;
  if (parsed.canEdit && groups.length >= 3) {
    final regular = _hasRegularBlocks(groups);
    final pending = <Future<void>>[];
    final reads = <Uri, Future<String?>>{};
    for (var i = 1; i < groups.length; i++) {
      final first = groups[i];
      final split =
          (first.length == 1 || first.length == 2) &&
          i + 2 < groups.length &&
          groups[i + 1].length == 3;
      if (!split && (first.length < 4 || first.length > 6)) continue;
      final group = split ? [...first, ...groups[i + 1]] : first;
      final pattern = _breakPattern(group);
      if (pattern == null) continue;
      final last = i == groups.length - 1;
      final pair = last ? null : _splitBreaks[pattern];
      final signature =
          pair?.first ??
          (!split ? _standaloneBreaks[pattern] : null) ??
          (!split && !last ? _internalBreaks[pattern] : null) ??
          (regular && !split && !last ? _verifiedBreaks[pattern] : null);
      if (signature == null) continue;
      // Timeout, a foreign origin or an exhausted probe budget must not
      // silently fall through to a less specific filename or timing guess.
      needsProof.add(i);
      if (split) needsProof.add(i + 1);
      if (pending.length >= 4) continue;
      final segments = group
          .map((e) => baseUri.resolve(e.uris.single))
          .toList();
      if (segments.any(
        (uri) =>
            !uri.isScheme('https') ||
            uri.origin != baseUri.origin ||
            uri.userInfo.isNotEmpty ||
            !uri.path.toLowerCase().endsWith('.ts'),
      )) {
        continue;
      }
      final signatures = {
        segments.first: signature,
        if (split) segments[first.length]: pair!.second,
      };
      if (split && signatures.length != 2 ||
          reads.length +
                  signatures.keys
                      .where((key) => !reads.containsKey(key))
                      .length >
              4) {
        continue;
      }
      pending.add(() async {
        try {
          final matches = await Future.wait(
            signatures.entries.map((entry) async {
              final actual = await reads.putIfAbsent(
                entry.key,
                () => prefixDigest(entry.key),
              );
              return actual == entry.value;
            }),
          );
          if (matches.every((match) => match)) {
            verified.add(i);
            if (split) verified.add(i + 1);
            breaks++;
          }
        } catch (_) {
          // Optional evidence must never turn a playable stream into an error.
        }
      }());
    }
    await Future.wait(pending);
  }
  return _cleanHlsPlaylist(
    text,
    baseUri: baseUri,
    prepared: parsed,
    verified: verified,
    needsProof: needsProof,
    verifiedBreaks: breaks,
  );
}

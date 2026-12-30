part of '../rule_playback_resolver.dart';

// Follow the verified observation through display copies without retaining
// URLs or applying an old sample to a fresh measurement of the same line.
final _pendingHlsSample = Expando<bool>();

extension AnimeHlsMeasurement on PlaybackLine {
  bool get needsAnimeHlsPanelSample =>
      available &&
      clientVerified &&
      !isLive &&
      sizeBytes == null &&
      _pendingHlsSample[probeReceipt] == true;
}

// Availability is decided by the normal opening check. Everything below is
// optional and is used only for a completed VOD selected for measurement.
typedef _SizeFragment = ({
  String ref,
  double duration,
  double end,
  bool encrypted,
  bool opening,
});

final class _SizeTimeline {
  final fragments = <_SizeFragment>[];
  double seconds = 0;
  int? rangeTotal;

  static final _ad = RegExp(
    r'^(?:ad|ads|advertisement|广告|廣告)(?:\b|[ :：_-]|$)',
    caseSensitive: false,
  );

  // An unknown timeline is different from an unknown byte length. In the
  // former case even a declared bitrate cannot justify a total.
  static _SizeTimeline? read(List<String> lines) {
    final timeline = _SizeTimeline();
    double? duration;
    int? range;
    var ranged = 0;
    var first = true;
    var encrypted = false;
    var cue = false;
    var skip = false;
    var ended = false;
    for (final line in lines) {
      if (line.isEmpty) continue;
      if (line == '#EXT-X-ENDLIST') {
        ended = true;
      } else if (line.startsWith('#EXT-X-SKIP:') ||
          line.startsWith('#EXT-X-SERVER-CONTROL:') ||
          line.startsWith('#EXT-X-RENDITION-REPORT:') ||
          line.startsWith('#EXT-X-PART:') ||
          line.startsWith('#EXT-X-PRELOAD-HINT:') ||
          line == '#EXT-X-I-FRAMES-ONLY' ||
          line.startsWith('#EXT-X-DATERANGE:') && line.contains('SCTE35-')) {
        return null;
      } else if (line == '#EXT-X-CUE-OUT' ||
          line.startsWith('#EXT-X-CUE-OUT:') ||
          line.startsWith('#EXT-X-CUE-OUT-CONT:')) {
        cue = true;
      } else if (line == '#EXT-X-CUE-IN' || line.startsWith('#EXT-X-CUE-IN:')) {
        cue = false;
      } else if (line == '#EXT-X-GAP') {
        skip = true;
      } else if (line.startsWith('#EXT-X-KEY:')) {
        encrypted = hlsAttributes(line)['METHOD']?.toUpperCase() == 'AES-128';
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        if (range != null) return null;
        final value = line.substring('#EXT-X-BYTERANGE:'.length).trim();
        range = HlsByteRanges.lengthOf(value);
        if (range == null || range <= 0) return null;
        final at = value.indexOf('@');
        if (at >= 0) {
          final offset = int.tryParse(value.substring(at + 1));
          if (offset == null || offset < 0 || offset + range <= offset) {
            return null;
          }
        }
      } else if (line.startsWith('#EXTINF:')) {
        if (duration != null || ended) return null;
        duration = hlsSegmentSeconds(line);
        if (duration == null) return null;
        final comma = line.indexOf(',');
        if (comma >= 0 && _ad.hasMatch(line.substring(comma + 1).trimLeft())) {
          skip = true;
        }
      } else if (!line.startsWith('#')) {
        if (duration == null || ended) return null;
        if (!cue && !skip) {
          timeline.seconds += duration;
          timeline.fragments.add((
            ref: line,
            duration: duration,
            end: timeline.seconds,
            encrypted: encrypted,
            opening: first,
          ));
          if (range != null) {
            ranged++;
            timeline.rangeTotal = (timeline.rangeTotal ?? 0) + range;
            if (timeline.rangeTotal! <= 0) return null;
          }
        }
        first = false;
        duration = null;
        range = null;
        skip = false;
      }
    }
    if (!ended ||
        duration != null ||
        range != null ||
        cue ||
        timeline.fragments.isEmpty ||
        !timeline.seconds.isFinite ||
        timeline.seconds > 86400 ||
        ranged > 0 && ranged != timeline.fragments.length) {
      return null;
    }
    return timeline;
  }

  // Pick by elapsed media time, never by segment count. Choose another
  // fragment if a very long opening straddles the midpoint.
  _SizeFragment? at(double fraction, Set<String> used) {
    _SizeFragment? fallback;
    for (final fragment in fragments) {
      if (used.contains(fragment.ref)) continue;
      if (fragment.end > seconds * fraction) return fragment;
      fallback = fragment;
    }
    return fallback;
  }
}

final _sizeContentRange = RegExp(
  r'^bytes\s+0-(\d+)/(\d+)$',
  caseSensitive: false,
);

int? _hlsFragmentBytes(_PlayableProbeResponse sample) {
  final response = sample.response;
  final encoding = response.headers['content-encoding']?.toLowerCase();
  if (encoding != null && encoding != 'identity') return null;
  final total = _responseTotalBytes(response);
  if (total == null || total < sample.sample.length) return null;
  final header = response.headers['content-range'];
  // A complete request prefix may be shorter than the whole object. A
  // premature EOF before even that prefix is not a reliable length sample.
  bool readPrefix(int length) =>
      sample.sample.length >= length.clamp(1, _initialProbeRangeEnd + 1);
  if (response.statusCode == 200) {
    return header == null && readPrefix(total) ? total : null;
  }
  if (response.statusCode != 206 || header == null) return null;
  final match = _sizeContentRange.firstMatch(header.trim());
  final end = int.tryParse(match?[1] ?? '');
  if (end == null ||
      end < sample.sample.length - 1 ||
      end >= total ||
      !readPrefix(end + 1) ||
      response.contentLength != null && response.contentLength != end + 1) {
    return null;
  }
  return total;
}

extension _AnimeHlsSize on _MediaRequest {
  Future<int?> _estimateAnimeHlsSize({
    required _PlayableProbeResponse root,
    required Uri rootUri,
    required Map<String, String> rootHeaders,
    required _HlsProbeSamples samples,
    required List<_HlsProbeVariant> variants,
  }) async {
    final child = samples.variant;
    final playlist = child?.sample ?? root;
    if (!root.sampleComplete || !playlist.sampleComplete) return null;
    final timeline = _SizeTimeline.read(playlist.lines);
    if (timeline == null || timeline.rangeTotal != null) {
      return timeline?.rangeTotal;
    }

    // The selected child may live on a different origin or redirect again.
    // Never restore a header dropped at a previous playlist hop.
    final hop = playlist.playlistHop;
    final base = hop?.uri ?? child?.uri ?? rootUri;
    final headers =
        hop?.headers ??
        (child == null
            ? rootHeaders
            : _probeChildHeaders(rootUri, child.uri, rootHeaders));
    final clock = Stopwatch()..start();
    final used = <String>{};
    final seen = <Uri>{};
    var bytes = 0;
    var seconds = 0.0;
    var low = double.infinity;
    var high = 0.0;
    var extraReads = 0;

    Future<bool> sample(_SizeFragment? fragment) async {
      if (fragment == null || cancellationToken?.isCancelled == true) {
        return false;
      }
      final uri = _safeHttpPlaylistReference(base, fragment.ref);
      if (uri == null || !seen.add(uri)) return false;
      used.add(fragment.ref);
      int? length;
      if (fragment.opening) {
        if (samples.segment?.uri != uri) return false;
        length = samples.segment?.bytes;
      } else {
        final left = _metadataEnrichmentBudget - clock.elapsed;
        if (left <= Duration.zero || ++extraReads > 2) return false;
        final sample = await resolver._metadataProbeLimiter.runIfAvailable(
          () => _MediaProbe(
            this,
          )._probeChildResource(base, uri, headers, sizeBudget: left),
        );
        if (sample == null ||
            !sample.part(null).isMedia(uri, encrypted: fragment.encrypted)) {
          return false;
        }
        length = _hlsFragmentBytes(sample);
      }
      if (length == null) return false;
      final rate = length / fragment.duration;
      // A tiny placeholder or a huge object masquerading as a fragment
      // cannot establish a useful video bitrate.
      if (rate < 1024 || rate > 64 * 1024 * 1024) return false;
      if (rate < low) low = rate;
      if (rate > high) high = rate;
      bytes += length;
      seconds += fragment.duration;
      return true;
    }

    // A declared average can salvage a missing length. BANDWIDTH on its
    // own is a peak, not the selected rendition's average file rate.
    int? declaredAverage() {
      if (child == null) return null;
      final variant = variants.where((v) => v.uri == child.uri).firstOrNull;
      if (variant == null) return null;
      final attrs = hlsAttributes(root.lines[variant.lines.$1]);
      final rate = int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? '');
      if (rate == null || rate <= 0 || rate > 512 * 1024 * 1024) return null;
      return (rate / 8 * timeline.seconds).round();
    }

    try {
      if (!await sample(timeline.fragments.first)) return declaredAverage();
      if (timeline.fragments.length == 1) return bytes;
      if (!await sample(timeline.at(.5, used))) return declaredAverage();
      const thirdSampleSpread = 1.75;
      const maxRateSpread = 6;
      if (high > low * thirdSampleSpread && timeline.fragments.length > 2) {
        // The dispersion can only increase with another observation.
        // Don't queue a panel request already outside the confidence limit.
        if (high > low * maxRateSpread) return declaredAverage();
        final third = timeline.at(.75, used);
        if (cancellationToken?.allowExtraAnimeSample != true) {
          final average = declaredAverage();
          if (average == null && third != null && extraReads < 2) {
            final uri = _safeHttpPlaylistReference(base, third.ref);
            samples.pendingPanelSample = uri != null && !seen.contains(uri);
          }
          return average;
        }
        if (!await sample(third) || high > low * maxRateSpread) {
          return declaredAverage();
        }
      }
      return (bytes / seconds * timeline.seconds).round();
    } on Exception {
      // A slow or rejected optional read cannot invalidate a playable line.
      return declaredAverage();
    }
  }
}

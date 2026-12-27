import 'reviewed_hls.dart';

/// Lower risk first. A site promotion must never push the player onto a
/// mirror with verified recurring captions. Keep the viewer's own verdict.
enum RouteAdRisk {
  unknown,
  promotion,
  fallbackOnly,
  burnedIn,
  recurringOverlay,
  reported;

  RouteAdRisk merge(RouteAdRisk other) => index < other.index ? other : this;

  bool requiresManualChoice({required bool allowBurnedInFallback}) =>
      switch (this) {
        reported || recurringOverlay => true,
        fallbackOnly || burnedIn => !allowBurnedInFallback,
        unknown || promotion => false,
      };

  static const _reviewed = {
    2502291: 'b32fd0f926163f00f5f24275308ea33cc224acf2cf4ffcd23d4ef1da027a69de',
    2769821: 'f9fd69a1a36a1e0da6b5545c109cd42ee800b26f568cbb5a0fe31cc2f8d4b624',
    6176250: 'd51679ccb25e2aa788772ab1ed401199709e7d444deb118c19cfa49265116bdf',
    7921709: '879778dbb9d7d5fa57d690cbf2b973eaaee528883b414e63a9f2c66f152d5ced',
    2754167: 'ecf51aa3a30a21dac4993489652a8c58fbd3883297b4ad082e0bfc6bb9af6d97',
    2936708: 'e9b9f78af631991ace8db08d93e2b23116b7508b0aafe95c7ddce452ef2abf98',
    5250897: '535f7be66ed1ae494f779af4d3acceadb77e32ba0cb2a5b603145e7be0f0f0c1',
    5268464: 'ce48fb193ac19cd55841e11c5071b1dbcb2a8aee6833d5249e74837c804b18af',
    5352208: 'c59a69a1ca994ccc019b2ee65f9d35b6e5d0414fb2046d797e9270555269a22b',
    7057167: '837e63857407903e7488e875cfdb0ebaab35d0d316b0a563f70abc3344c7261b',
  };

  static int? _clock(double? seconds) =>
      seconds != null && seconds.isFinite && seconds > 0 && seconds <= 43200
      ? (seconds * 1000).round()
      : null;

  // Exact lookup for a known measured clock. When checking a real manifest,
  // rounding every EXTINF and rounding their sum can differ by half a
  // millisecond per segment. Only the complete ordered digest can confirm it.
  static String? reviewedTimeline(
    double? seconds, {
    String? Function()? confirm,
  }) {
    final ms = _clock(seconds);
    if (ms == null) return null;
    if (confirm == null) return _reviewed[ms];
    late final actual = confirm();
    for (final entry in _reviewed.entries) {
      if ((entry.key - ms).abs() <= ReviewedHls.maxSegments ~/ 2 &&
          entry.value == actual) {
        return entry.value;
      }
    }
    return null;
  }

  // These two reviewed clocks shared a requested segment host and opening
  // bytes even when the ordered duration vector changed.
  static bool _variableOpening(double? seconds) {
    final ms = _clock(seconds);
    return ms == 5250897 || ms == 5268464;
  }

  static bool canCheckOpening(double? seconds, int bytes, String? range) =>
      _variableOpening(seconds) && ReviewedHls.coversOpening(bytes, range);

  static bool reviewedOpening(
    double? seconds,
    ({String host, String prefix}) Function() fingerprint,
  ) {
    if (!_variableOpening(seconds)) return false;
    final proof = fingerprint();
    return proof.host.startsWith('441876ee754f859e') &&
        proof.prefix ==
            '12b448c63f7a4770f062f3a5415c160a0e6137719a458cc9dff742f5a19622c1';
  }

  static String? timelineDigest(List<String> lines) =>
      ReviewedHls.timelineDigest(lines);

  static RouteAdRisk observedPlaylist(
    double? seconds,
    List<String> lines, {
    ({String host, String prefix})? opening,
  }) {
    // A complete HTTP response may still contain dangling or duplicate
    // durations. A variable insertion order never waives playlist validation.
    late final digest = timelineDigest(lines);
    return reviewedTimeline(seconds, confirm: () => digest) != null ||
            (opening != null &&
                reviewedOpening(seconds, () => opening) &&
                digest != null)
        ? recurringOverlay
        : unknown;
  }

  // Exact delivery hosts, never provider names. Repeated Windows samples on
  // multiple programmes show gambling captions on these three origins.
  static RouteAdRisk? observedHost(String digest, {num? seconds}) {
    if (digest.startsWith('cbd8ac90266d6c59') ||
        digest.startsWith('10aaee5aa51b73fb') ||
        digest.startsWith('31cdd8a71559300b')) {
      return recurringOverlay;
    }
    // A single positive edition cannot implicate all films on its host.
    // Require a measured finite playlist length, never a catalogue estimate.
    if (seconds != null &&
        (digest.startsWith('401b039492aff96b') &&
                (seconds - 6698.162).abs() < 0.5 ||
            digest.startsWith('ea3d41576f5420ab') &&
                (seconds - 3388.407).abs() < 0.5)) {
      return recurringOverlay;
    }
    if (digest.startsWith('838e324deea7')) return burnedIn;
    return null;
  }
}

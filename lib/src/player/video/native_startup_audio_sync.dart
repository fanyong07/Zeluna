/// On Windows libmpv 652a1dd counts a delayed audio start twice. When audio
/// is first played, its clock is already on time but video stops for the
/// entire lead-in, then rushes to catch up. Track only this startup case.
/// Keep the normal decoder, audio output, playback speed and PTS correction.
/// The player can use video timing briefly until mpv has absorbed the gap.
final class NativeStartupAudioSync {
  // Both origins served HLS with 4–5 s of video before the first audio
  // packet. This permits clock sampling only. Many other episodes on these
  // same hosts have normal audio, so require the measured signature below.
  static bool mayHaveDelayedAudio(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isScheme('https')) return false;
    final labels = uri.host.split('.');
    final index = labels.length - (labels.last.isEmpty ? 3 : 2);
    return index >= 0 && const {'ryplay3', 'ryplay9'}.contains(labels[index]);
  }

  bool _observing = false;
  bool _usingVideoClock = false;
  int _lastMs = 0;
  int? _silentAt;
  int? _audioAt;
  int? _previousCorrection;
  int _stable = 0;

  bool get observing => _observing;
  bool get usingVideoClock => _usingVideoClock;
  bool activated = false;

  void begin() {
    _observing = true;
    activated = false;
    _lastMs = 0;
    _silentAt = _audioAt = _previousCorrection = null;
    _stable = 0;
    _usingVideoClock = false;
  }

  /// Called on position events. Throttle property reads and ignore paused
  /// or buffering time. The user can pause during the silent opening.
  bool needsSample(int positionMs) =>
      _observing && positionMs >= 550 && positionMs - _lastMs >= 220;

  /// Returns a file-local property change, or null when no action is needed.
  String? sample({
    required int positionMs,
    required int? audioMs,
    required int? correctionMs,
  }) {
    if (!_observing) return null;
    _lastMs = positionMs;
    if (correctionMs == null || positionMs >= 30000) return end();
    if (!_usingVideoClock) {
      if (audioMs != null || positionMs > 2000 || correctionMs.abs() > 50) {
        return end();
      }
      _silentAt ??= positionMs;
      if (positionMs - _silentAt! < 200) return null;
      _usingVideoClock = activated = true;
      return 'desync';
    }

    // A different track, seek or missing audio timestamp must not leave
    // this file playing indefinitely on the video clock.
    if (audioMs == null) {
      if (_audioAt != null || positionMs >= 7500) return end();
      return null;
    }
    _audioAt ??= positionMs;
    if ((audioMs - positionMs).abs() > 250) return end();
    final previous = _previousCorrection;
    _previousCorrection = correctionMs;
    if (previous != null &&
        positionMs - _audioAt! > 1000 &&
        (correctionMs - _audioAt!).abs() < 500 &&
        (correctionMs - previous).abs() < 3) {
      _stable++;
      if (_stable >= 3) return end();
    } else {
      _stable = 0;
    }
    return null;
  }

  String? end() {
    final restore = _usingVideoClock;
    _usingVideoClock = _observing = false;
    return restore ? 'audio' : null;
  }
}

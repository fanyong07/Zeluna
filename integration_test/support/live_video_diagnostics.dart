// Windows live QA only. Emit closed labels, never native text or identifiers.
String? liveVideoIssue(String prefix, String level, String text) {
  if (level != 'error' && level != 'fatal') {
    return null;
  }
  final msg = text.toLowerCase();
  if (prefix == 'vo/libmpv' && msg.startsWith('no render context set')) {
    return 'output_context';
  }
  if (prefix == 'cplayer' &&
      (msg.startsWith('error opening/initializing the selected video_out') ||
          msg.startsWith('could not initialize video chain'))) {
    return 'output_init';
  }
  if (prefix != 'vd') {
    return null;
  }
  if (msg.startsWith('failed to initialize a decoder for codec')) {
    return 'decoder_init';
  }
  if (msg.startsWith('could not copy back hardware decoded frame') ||
      msg.startsWith('could not copy hardware frame to cpu memory')) {
    return 'hardware_copy';
  }
  if (msg.startsWith('error while decoding frame')) {
    return 'frame_decode';
  }
  if (msg.startsWith('software decoding fallback is disabled')) {
    return 'fallback_disabled';
  }
  if (msg.startsWith('unsupported hwdec') ||
      msg.startsWith('d3d11 video decoding not supported')) {
    return 'hardware_unsupported';
  }
  if (msg.startsWith('video output initialization failed')) {
    return 'output_init';
  }
  if (msg.startsWith('no video pts') ||
      msg.startsWith('invalid video timestamp')) {
    return 'timing';
  }
  return 'vd_other';
}

// "no" describes acceleration, not proof that software has produced a frame.
String liveAcceleration(String value) => switch (value) {
  'no' => 'none',
  'd3d11va' => 'd3d11_direct',
  'd3d11va-copy' => 'd3d11_copy',
  'dxva2' || 'dxva2-copy' => 'dxva2',
  'nvdec' || 'nvdec-copy' => 'nvdec',
  _ => 'unknown',
};

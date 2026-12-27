import 'package:flutter_test/flutter_test.dart';

import '../integration_test/support/live_video_diagnostics.dart';

void main() {
  test(
    'Windows decoder diagnostics separate severity and output failure from vd init',
    () {
      const init = "Failed to initialize a decoder for codec 'h264'.";
      expect(liveVideoIssue('vd', 'error', init), 'decoder_init');
      expect(
        liveVideoIssue('vo/libmpv', 'fatal', 'No render context set.'),
        'output_context',
      );
      expect(
        liveVideoIssue('vd', 'warn', 'No video PTS! Making something up.'),
        isNull,
      );
      expect(
        liveVideoIssue('vd', 'warn', 'Error while decoding frame!'),
        isNull,
      );
      expect(
        liveVideoIssue('ffmpeg/video', 'error', 'h264: Invalid level prefix'),
        isNull,
      );
      expect(
        liveVideoIssue(
          'vd',
          'error',
          'Could not copy back hardware decoded frame.',
        ),
        'hardware_copy',
      );
    },
  );
  test('unknown video messages and property values never pass through', () {
    const raw = 'https://example.invalid/path?private=fixture';
    expect(liveVideoIssue('vd', 'error', raw), 'vd_other');
    expect(liveVideoIssue('other', 'error', raw), isNull);
    expect(liveAcceleration(raw), 'unknown');
    expect(liveAcceleration('d3d11va-copy'), 'd3d11_copy');
    expect(liveAcceleration('d3d11va'), 'd3d11_direct');
    expect(liveAcceleration('no'), 'none');
    expect(liveAcceleration(''), 'unknown');
  });
}

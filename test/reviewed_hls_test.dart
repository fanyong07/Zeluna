import 'package:anime/src/domain/anime_models.dart';
import 'package:anime/src/domain/reviewed_hls.dart';
import 'package:anime/src/player/lines/playback_line_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const first =
      'ed34e0505053a4425e91706cfdbe739549ceadd35ab8761afe78519b396c0147';
  const other =
      '0d34e0505053a4425e91706cfdbe739549ceadd35ab8761afe78519b396c0147';
  // Reproduce the segment clock without storing video or network details.
  int boundary(int n) => (1600 * n + 1000) ~/ 1001;
  final list = [
    '#EXTM3U',
    for (var i = 0; i < 1684; i++) ...[
      '#EXTINF:${(boundary(i + 1) - boundary(i)) * 2.5025},',
      'segment-$i.ts',
    ],
    '#EXTINF:3.253,',
    'last.ts',
    '#EXT-X-ENDLIST',
  ];
  final cut = ReviewedHls.inspect(list, first);

  test('a borrowed finding cannot outlast its owner or renew itself', () {
    const catalog = 'bangumi:311673';
    final now = DateTime.now();
    final late = now.add(const Duration(hours: 1));
    final valid = cut!.until(late);
    final stale = valid.until(now.subtract(const Duration(minutes: 1)));
    expect(valid.active, isTrue);
    expect(valid.conflictsWith(catalog), isTrue);
    expect(stale.active, isFalse);
    expect(stale.conflictsWith(catalog), isFalse);
    expect(stale.until(late), same(stale));
    expect(stale.until(null), same(stale));
    expect(ReviewedHls.other.until(now), same(ReviewedHls.other));
    expect(cut.conflictsWith(catalog), isTrue);
  });

  test('complete ordered times and the opening must both match', () {
    expect(
      ReviewedHls.timelineDigest(list),
      '5c2190d69b358fd701bbd48904d23a175482830f8ccc898d6d9d6d40e7e89edf',
    );
    expect(cut, isNotNull);
    expect(cut, isNot(ReviewedHls.other));
    expect(ReviewedHls.inspect(list, other), ReviewedHls.other);
    expect(ReviewedHls.inspect(list, null), isNull);
    final alternative = List.of(list);
    alternative[1] = list[5];
    alternative[5] = list[1];
    expect(ReviewedHls.inspect(alternative, first), ReviewedHls.other);
    expect(
      ReviewedHls.inspect(list.sublist(0, list.length - 1), first),
      isNull,
    );
    for (final tag in [
      '#EXT-X-SKIP:SKIPPED-SEGMENTS=2',
      '#EXT-X-STREAM-INF:BANDWIDTH=1',
      '#EXT-X-PART:DURATION=0.3',
    ]) {
      expect(ReviewedHls.inspect([...list]..insert(1, tag), first), isNull);
    }
  });

  test(
    'only the reviewed misfilings are manual and the same film stays playable',
    () {
      final line = PlaybackLine(
        id: 'clip',
        episodeId: 1,
        providerId: 'public',
        providerName: '源A-3',
        title: '',
        quality: 'HD',
        format: 'HLS',
        url: 'https://example.com/media.m3u8',
        available: true,
        clientVerified: true,
        vodSeconds: 6739.983,
        reviewedHls: cut,
      );
      for (final id in [
        'tmdb:movie:615453',
        'bangumi:231261',
        'bangumi:311673',
      ]) {
        final control = PlaybackLineController(catalogKey: id);
        expect(control.preferredPlayableLine([line]), isNull);
        expect(control.canRememberDecoded(line), isFalse);
        expect(control.hasFailed(line), isFalse);
        expect(line.available, isTrue);
        expect(line.captionAdRisk, isFalse);
        expect(
          control.manualOnly(
            line.withEvidence(outcome: ClientProbeOutcome.passed),
          ),
          isTrue,
        );
        expect(
          control.manualOnly(line.withEvidence(reviewedHls: ReviewedHls.other)),
          isFalse,
        );
        expect(line.withEvidence(replaceRendition: true).reviewedHls, isNull);
        expect(line.withEvidence(isLive: true).reviewedHls, isNull);
        expect(
          line.withEvidence(outcome: ClientProbeOutcome.rejected).reviewedHls,
          isNull,
        );
      }
      for (final key in [
        'tmdb:movie:568160',
        'bangumi:269235',
        'tmdb:movie:77',
        'direct',
        '',
      ]) {
        final control = PlaybackLineController(catalogKey: key);
        expect(control.preferredPlayableLine([line]), line);
      }
      expect(
        PlaybackLineController(
          catalogKey: 'bangumi:231261',
          onlineCatalog: false,
        ).manualOnly(line),
        isFalse,
      );
    },
  );
}

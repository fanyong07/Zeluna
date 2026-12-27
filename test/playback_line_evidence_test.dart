import 'package:anime/src/domain/anime_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final pending = PlaybackLine(
    id: 'request',
    providerId: 'public',
    episodeId: 71,
    providerName: '源A-3',
    title: 'EP 7',
    quality: '720p',
    format: 'HLS',
    sourceInventoryId: 'catalog-1',
    url: 'https://media.example/ep7.m3u8',
    headers: const {'Accept': '*/*'},
    animeMirror: true,
    publicHttpOnly: true,
    requiresClientProbe: true,
    expiresAt: DateTime.utc(2035),
    sourceName: 'source',
    sourceAddress: 'registered',
    queryLocation: 'local',
    clientQuerySupported: true,
    adaptive: true,
    captionAdRisk: true,
    adFallback: true,
    catalogRuntime: '00:24:00',
    sizeBytes: 999,
    sizeEstimated: true,
    bitrate: 2345,
    videoWidth: 1280,
    videoHeight: 720,
    vodSeconds: 1440,
    codecs: 'hevc',
    startupProfile: PlaybackStartupProfile.hlsLargeOpening,
  );

  for (final outcome in <ClientProbeOutcome?>[
    null,
    ...ClientProbeOutcome.values,
  ]) {
    test('probe preserves identity, policy and authority ($outcome)', () {
      final row = pending.withEvidence(outcome: outcome);
      final rejected = outcome == ClientProbeOutcome.rejected;
      final verified = outcome == ClientProbeOutcome.passed;
      expect(
        [
          row.id,
          row.providerId,
          row.episodeId,
          row.providerName,
          row.sourceInventoryId,
          row.sourceName,
          row.sourceAddress,
          row.queryLocation,
          row.expiresAt,
          row.headers,
        ],
        [
          pending.id,
          pending.providerId,
          pending.episodeId,
          pending.providerName,
          pending.sourceInventoryId,
          pending.sourceName,
          pending.sourceAddress,
          pending.queryLocation,
          pending.expiresAt,
          pending.headers,
        ],
      );
      expect(row.url, rejected ? null : pending.url);
      expect(row.clientVerified, verified);
      expect(row.available, verified);
      expect(row.serverVerified, isFalse);
      expect(
        row.requiresClientProbe,
        outcome == null || outcome == ClientProbeOutcome.retryable,
      );
      expect(
        row.animeMirror &&
            row.publicHttpOnly &&
            row.captionAdRisk &&
            row.adFallback &&
            row.clientQuerySupported &&
            row.adaptive,
        isTrue,
      );
      expect(row.catalogRuntime, pending.catalogRuntime);
      expect(row.vodSeconds, rejected ? null : 1440);
    });
  }

  test(
    'a terminally rejected request cannot be resurrected by a late result',
    () {
      final rejected = pending.withEvidence(
        outcome: ClientProbeOutcome.rejected,
      );
      final stale = rejected.withEvidence(outcome: ClientProbeOutcome.passed);
      expect(stale.url, isNull);
      expect(
        stale.available || stale.clientVerified || stale.requiresClientProbe,
        isFalse,
      );
    },
  );

  test('a live rendition cannot inherit a finite movie clock', () {
    final live = pending.withEvidence(isLive: true, vodSeconds: 1300);
    expect(live.isLive, isTrue);
    expect(live.vodSeconds, isNull);
    expect(live.withEvidence(vodSeconds: 1234).vodSeconds, isNull);
  });

  test(
    'a new rendition drops every stale measurement, keeps catalogue time',
    () {
      final row = pending.withEvidence(
        outcome: ClientProbeOutcome.passed,
        replaceRendition: true,
        videoHeight: 1080,
      );
      expect(row.videoHeight, 1080);
      expect(row.sizeEstimated, isFalse);
      expect([
        row.videoWidth,
        row.sizeBytes,
        row.bitrate,
        row.vodSeconds,
        row.codecs,
      ], everyElement(isNull));
      expect(row.startupProfile, PlaybackStartupProfile.unknown);
      expect(row.catalogRuntime, pending.catalogRuntime);
    },
  );
}

import 'package:media_kit/media_kit.dart';

import '../../core/network/media_request_headers.dart';
import '../../playback/verified_vod_manifests.dart';
import 'media_transport_failure.dart';

/// Non-IO platforms retain their existing playback transport.
class NativeMediaTransport {
  Future<void> stopForSwitch(Future<void> Function() stop) => stop();

  bool get reusedMp4Index => false;
  int get openingBytes => 0;
  bool get preparedHls => false;
  void prepareNextOpening(
    Object owner,
    String url,
    Map<String, String> headers, {
    required bool publicHttpOnly,
    VerifiedVodManifests? verifiedVod,
  }) {}
  void cancelNextOpening() {}
  void prepareNextIndex(String url, Map<String, String> headers) {}
  void cancelNextIndex() {}
  bool get usesPublicWorker => false;
  void Function()? get hlsCorrection => null;
  int get pendingIndexKiB => 0;
  bool get receivingMedia => false;
  void updateBufferedAhead(Duration ahead) {}
  int get deliveredKiB => 0;
  bool? get firstSegmentRanged => null;
  int get segmentsServed => 0;
  int get segmentsPrepared => 0;
  int get reusedManifests => 0;
  int get manifestReconnects => 0;
  bool get repeatedRootServed => false;
  int get segmentRetries => 0;
  int get segmentRecoveries => 0;
  int get resumedRanges => 0;
  int get verifiedBreaks => 0;

  Future<Media> prepare(
    String resource, {
    required Map<String, String> headers,
    String format = '',
    bool publicHttpOnly = false,
    Uri? privateLibraryOrigin,
    bool forceLocalBridge = false,
    bool cleanHlsManifest = true,
    bool readAheadPublicHls = false,
    bool serverVerified = false,
    bool recoverPublicMp4 = false,
    VerifiedVodManifests? verifiedVod,
    void Function(VerifiedHlsOrder)? onVariantOrder,
    Object? openingOwner,
    bool fromStart = false,
    bool reuseOpeningConnection = false,
    Duration resumePosition = Duration.zero,
    void Function(MediaTransportFailure)? onFailure,
  }) async {
    if (privateLibraryOrigin != null) {
      throw UnsupportedError(
        'Private media libraries require a native client.',
      );
    }
    return Media(resource, httpHeaders: effectiveMediaRequestHeaders(headers));
  }

  Future<void> dispose() async {}
}

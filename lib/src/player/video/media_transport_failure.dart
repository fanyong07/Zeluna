enum MediaTransportFailureKind {
  http,
  timeout,
  tls,
  connection,
  policy,
  manifest,
  unknown,
}

final class MediaTransportFailure {
  const MediaTransportFailure(
    this.kind, {
    required this.manifest,
    this.status,
    this.segmentBlocked = false,
  });
  final MediaTransportFailureKind kind;
  final bool manifest;
  final int? status;

  /// The public VOD worker has suspended further reads of this origin.
  final bool segmentBlocked;

  MediaTransportFailure asBlockedSegment() => MediaTransportFailure(
    kind,
    manifest: false,
    status: status,
    segmentBlocked: true,
  );
  // The transport reports a failed decoder request only after its
  // internal retry. Manifests and speculative reads have no such authority.
  bool get mediaUnavailable =>
      !manifest &&
      kind == MediaTransportFailureKind.http &&
      status != null &&
      status! >= 500 &&
      status! < 600;

  bool get denied =>
      kind == MediaTransportFailureKind.policy ||
      kind == MediaTransportFailureKind.tls ||
      kind == MediaTransportFailureKind.http &&
          const {401, 403, 429, 451}.contains(status);

  Map<String, Object?> get safeFields => {
    'reason_code': kind.name,
    'resource_type': manifest ? 'manifest' : 'media',
    if (segmentBlocked) 'segment_blocked': true,
    if (status != null) 'http_status': status,
  };
}

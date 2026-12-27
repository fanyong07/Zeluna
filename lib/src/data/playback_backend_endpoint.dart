import '../core/network/network_security.dart';
import '../domain/anime_models.dart';

/// Configuration can be valid while offline mode keeps the backend inactive.
extension PlaybackBackendEndpoint on ExternalServiceSettings {
  NetworkServiceKind get backendService => playbackBackendSelfHosted
      ? NetworkServiceKind.selfHostedPlaybackBackend
      : NetworkServiceKind.officialPlaybackBackend;

  bool get insecureBackendAllowed =>
      playbackBackendSelfHosted && allowInsecurePlaybackBackend;

  Uri? get activeBackendUri =>
      playbackBackendEnabled ? configuredBackendUri : null;

  Uri? get configuredBackendUri => normalizeBaseUrl(
    playbackBackendEndpoint,
    service: backendService,
    allowInsecureSelfHosted: allowInsecurePlaybackBackend,
  );

  static Uri? normalizeBaseUrl(
    String value, {
    NetworkServiceKind service = NetworkServiceKind.officialPlaybackBackend,
    bool allowInsecureSelfHosted = false,
  }) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || uri.query.isNotEmpty || uri.fragment.isNotEmpty) {
      return null;
    }
    if (service != NetworkServiceKind.officialPlaybackBackend &&
        service != NetworkServiceKind.selfHostedPlaybackBackend) {
      return null;
    }
    try {
      NetworkRequestPolicy.forService(
        service,
        allowInsecureSelfHosted: allowInsecureSelfHosted,
      ).ensureUriAllowed(uri);
    } on NetworkSecurityException {
      return null;
    }
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
  }
}

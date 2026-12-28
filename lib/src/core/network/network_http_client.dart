import 'dart:async';

import 'package:http/http.dart' as http;

import 'connection_race.dart';
import 'network_http_client_stub.dart'
    if (dart.library.io) 'network_http_client_io.dart'
    as platform;
import 'network_security.dart';

/// Closing the policy wrapper never closes a caller-owned transport.
http.Client createNetworkHttpClient(
  NetworkRequestPolicy policy, {
  http.Client? borrowed,
}) => borrowed == null
    ? platform.createNetworkHttpClient(policy)
    : PolicyHttpClient(inner: borrowed, ownsInner: false, policy: policy);

/// Only the public, read-only catalogue and managed rule seed use this path.
/// The TCP/TLS winner may still stop answering before the body is complete.
/// Stagger one extra GET inside the same deadline. Neither attempt bypasses
/// normal origin, redirect, size or TLS policy, or closes the shared client.
Future<http.Response> getPublicMetadata(
  http.Client client,
  Uri uri,
  Duration timeout, {
  bool sendAcceptHeader = false,
  Future<void>? abortTrigger,
}) {
  final headers = sendAcceptHeader
      ? const {'Accept': 'application/json'}
      : null;
  if (client is! PolicyHttpClient ||
      client.policy.service != NetworkServiceKind.officialPlaybackBackend) {
    return client.get(uri, headers: headers).timeout(timeout);
  }

  Future<ConnectionAttempt<http.Response>> start({bool spare = false}) async {
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: abort.future,
    );
    if (headers != null) request.headers.addAll(headers);
    Future<http.Response> read() async {
      final response = await client.send(request);
      // A response status is authoritative even if its error body stalls.
      // No caller consumes non-200 metadata. Stop before a throttle retry.
      if (response.statusCode != 200) {
        // Some HTTP adapters complete cancellation only after peer close.
        response.stream.listen(null).cancel().ignore();
        if (spare && response.statusCode >= 500) {
          throw http.ClientException('Metadata unavailable');
        }
        return http.Response('', response.statusCode);
      }
      return http.Response.fromStream(response);
    }

    return ConnectionAttempt(read(), abort.complete);
  }

  final attempt = raceConnections<http.Response>(
    candidates: [
      start,
      if (timeout >= const Duration(seconds: 5)) () => start(spare: true),
    ],
    timeout: timeout,
    stagger: const Duration(milliseconds: 2600),
    retryable: (e) =>
        e is TimeoutException ||
        (e is http.ClientException && e is! http.RequestAbortedException),
    close: (_) {},
  );
  unawaited(abortTrigger?.then((_) => attempt.cancel()));
  return attempt.value;
}

http.Client createUntrustedSourceHttpClient({
  int maxResponseBytes = 4 * 1024 * 1024,
  Duration timeout = const Duration(seconds: 12),
}) => createNetworkHttpClient(
  NetworkRequestPolicy(
    service: NetworkServiceKind.rulePage,
    httpsOnly: false,
    allowPrivateNetwork: false,
    maxResponseBytes: maxResponseBytes,
    requestTimeout: timeout,
    // Only hostname HTTPS connections can use VPN synthetic DNS. The IO
    // transport still verifies TLS/SNI and rejects literal or LAN targets.
    allowSyntheticDns: true,
    rejectRedirects: false,
    // Actual read bytes remain strictly bounded by `_boundedStream`, while
    // media probes can sample 64 KiB from HTTP 200 streams whose CDNs ignore
    // Range headers and advertise full Content-Length.
    enforceContentLengthHeader: false,
  ),
);

http.Client createTrustedMediaProbeHttpClient() => createNetworkHttpClient(
  const NetworkRequestPolicy(
    service: NetworkServiceKind.mediaResource,
    httpsOnly: false,
    allowPrivateNetwork: false,
    maxResponseBytes: 512 * 1024,
    requestTimeout: Duration(seconds: 12),
    allowSyntheticDns: true,
    allowLiteralBenchmarkAddress: true,
    rejectRedirects: false,
    // CDNs that ignore Range headers return HTTP 200 with full Content-Length
    // (e.g. 10-500 MB) while the probe only reads a 64 KiB stream prefix and
    // cancels immediately. Actual read bytes remain strictly bounded by
    // `_boundedStream(response.stream, maxResponseBytes)`.
    enforceContentLengthHeader: false,
  ),
);

const mediaDownloadMaxResponseBytes = 64 * 1024 * 1024 * 1024;

/// Creates a public-only streaming client for full media and HLS downloads.
///
/// Downloads must not inherit the 512 KB playback-probe limit, but remain
/// bounded so a single response cannot grow without limit.
http.Client createMediaDownloadHttpClient({http.Client? inner}) {
  const policy = NetworkRequestPolicy(
    service: NetworkServiceKind.mediaResource,
    httpsOnly: false,
    allowPrivateNetwork: false,
    maxResponseBytes: mediaDownloadMaxResponseBytes,
    requestTimeout: Duration(seconds: 30),
    allowSyntheticDns: true,
    allowLiteralBenchmarkAddress: true,
    rejectRedirects: false,
  );
  final policyClient = inner == null
      ? createNetworkHttpClient(policy)
      : PolicyHttpClient(inner: inner, policy: policy);
  return RedirectingNetworkHttpClient(inner: policyClient, policy: policy);
}

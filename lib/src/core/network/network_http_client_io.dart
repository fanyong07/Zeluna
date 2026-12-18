import 'dart:async';
import 'dart:io';

import 'connection_race.dart';
import 'network_address_cache.dart';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'network_security.dart';

final _addressCache = NetworkAddressCache();

http.Client createNetworkHttpClient(NetworkRequestPolicy policy) =>
    PolicyHttpClient(inner: _ScopedIOClient(policy), policy: policy);

/// Dart's HttpClient.close attaches a listener to each pending socket before
/// cancelling it. Errors cannot cross Dart error zones. Closing a pool in a
/// different zone therefore produces an uncaught SocketException in addition
/// to the expected request error. Keep each pool with its originating zone.
final class _ScopedIOClient extends http.BaseClient {
  _ScopedIOClient(this.policy);
  final NetworkRequestPolicy policy;
  final _clients = <Zone, IOClient>{};
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (_closed) throw http.ClientException('Client closed', request.url);
    return _clients
        .putIfAbsent(
          Zone.current.errorZone,
          () => _createIOClient(policy, () => _closed),
        )
        .send(request);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final entry in _clients.entries) {
      entry.key.run(entry.value.close);
    }
    _clients.clear();
  }
}

IOClient _createIOClient(NetworkRequestPolicy policy, bool Function() closed) {
  final ioClient = HttpClient()
    ..autoUncompress = true
    ..connectionTimeout = policy.requestTimeout
    ..findProxy = (_) => 'DIRECT';
  if (!policy.allowPrivateNetwork || policy.allowCrossOriginPublicRedirect) {
    ioClient.connectionFactory = (uri, proxyHost, proxyPort) async {
      if (proxyHost != null || proxyPort != null) {
        throw const SocketException('Network proxies are disabled.');
      }
      policy.ensureUriAllowed(uri);
      final publicValidation =
          !policy.allowPrivateNetwork ||
          policy.requiresPublicDnsValidation(uri);
      final addresses = publicValidation
          ? await _publicAddresses(uri, policy)
          : await InternetAddress.lookup(uri.host);
      // A pending DNS lookup is not yet tracked by HttpClient.close.
      if (closed()) throw const SocketException('Connection cancelled');
      final port = uri.hasPort
          ? uri.port
          : uri.scheme.toLowerCase() == 'https'
          ? 443
          : 80;
      final race = raceConnections<Socket>(
        timeout: policy.requestTimeout,
        // ConnectionTask.cancel must fail with SocketException so IOClient
        // and callers can handle shutdown as a request failure, not StateError.
        cancellationError: const SocketException('Connection cancelled'),
        close: (socket) => socket.destroy(),
        candidates: [
          for (final address in addresses)
            () async {
              final task = await Socket.startConnect(address, port);
              var cancelled = false;
              Socket? connected;
              final value = () async {
                final socket = await task.socket;
                connected = socket;
                if (cancelled) {
                  socket.destroy();
                  throw const SocketException('Connection cancelled.');
                }
                if (uri.scheme.toLowerCase() != 'https') return socket;
                // Preserve the original hostname for SNI and certificate checks.
                final secure = await SecureSocket.secure(
                  socket,
                  host: uri.host,
                );
                connected = secure;
                if (cancelled) {
                  secure.destroy();
                  throw const SocketException('Connection cancelled.');
                }
                return secure;
              }();
              return ConnectionAttempt<Socket>(value, () {
                cancelled = true;
                task.cancel();
                connected?.destroy();
              });
            },
        ],
      );
      final connected = race.value.onError((Object error, StackTrace stack) {
        // A VPN/network/CDN answer can change within the short cache window.
        // Evict on a failed address race so the next attempt asks system DNS.
        _addressCache.evict(uri.host);
        Error.throwWithStackTrace(error, stack);
      });
      return ConnectionTask.fromSocket(connected, race.cancel);
    };
  }
  return IOClient(ioClient);
}

Future<List<InternetAddress>> _publicAddresses(
  Uri uri,
  NetworkRequestPolicy policy,
) async {
  final host = uri.host;
  final literal = InternetAddress.tryParse(host);
  final addresses = literal == null
      ? await _addressCache.resolve(host)
      : [literal];
  if (addresses.isEmpty ||
      addresses.any(
        (address) => !isResolvedNetworkAddressAllowed(uri, policy, address),
      )) {
    _addressCache.evict(host);
    throw const NetworkSecurityException(
      'DNS resolved to a private or special-purpose address.',
    );
  }
  final v4 = addresses
      .where((a) => a.type == InternetAddressType.IPv4)
      .toList();
  final v6 = addresses
      .where((a) => a.type == InternetAddressType.IPv6)
      .toList();
  // Interleave families; retain every validated address, not just the first A.
  return [
    for (var i = 0; i < v4.length || i < v6.length; i++) ...[
      if (i < v4.length) v4[i],
      if (i < v6.length) v6[i],
    ],
  ];
}

/// A VPN's synthetic answer is accepted only for a TLS-checked hostname.
/// URL literals, LAN destinations and cleartext synthetic DNS remain blocked.
bool isResolvedNetworkAddressAllowed(
  Uri uri,
  NetworkRequestPolicy policy,
  InternetAddress address,
) {
  try {
    policy.ensureUriAllowed(uri);
  } on NetworkSecurityException {
    return false;
  }
  final synthetic =
      policy.allowSyntheticDns &&
      uri.scheme.toLowerCase() == 'https' &&
      InternetAddress.tryParse(uri.host) == null;
  return !_isBlockedAddress(address, allowSyntheticDns: synthetic);
}

bool _isBlockedAddress(
  InternetAddress address, {
  required bool allowSyntheticDns,
}) {
  if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
    return true;
  }
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4 && bytes.length == 4) {
    return _isBlockedIpv4(bytes, allowSyntheticDns: allowSyntheticDns);
  }
  if (address.type == InternetAddressType.IPv6 && bytes.length == 16) {
    final mapped =
        bytes.take(10).every((value) => value == 0) &&
        bytes[10] == 0xff &&
        bytes[11] == 0xff;
    if (mapped) {
      return _isBlockedIpv4(
        bytes.sublist(12),
        allowSyntheticDns: allowSyntheticDns,
      );
    }
    final allZero = bytes.every((value) => value == 0);
    final loopback =
        bytes.take(15).every((value) => value == 0) && bytes.last == 1;
    final uniqueLocal = (bytes[0] & 0xfe) == 0xfc;
    final linkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80;
    return allZero || loopback || uniqueLocal || linkLocal || bytes[0] == 0xff;
  }
  return true;
}

bool _isBlockedIpv4(List<int> bytes, {required bool allowSyntheticDns}) {
  final first = bytes[0];
  final second = bytes[1];
  final third = bytes[2];
  return first == 0 ||
      first == 10 ||
      first == 127 ||
      (first == 100 && second >= 64 && second <= 127) ||
      (first == 169 && second == 254) ||
      (first == 172 && second >= 16 && second <= 31) ||
      (first == 192 && second == 0 && third == 0) ||
      (first == 192 && second == 0 && third == 2) ||
      (first == 192 && second == 168) ||
      (!allowSyntheticDns && first == 198 && (second == 18 || second == 19)) ||
      (first == 198 && second == 51 && third == 100) ||
      (first == 203 && second == 0 && third == 113) ||
      first >= 224;
}

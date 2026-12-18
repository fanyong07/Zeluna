import 'dart:io';
import 'package:anime/src/core/network/network_http_client_io.dart'
    show isResolvedNetworkAddressAllowed;
import 'package:anime/src/core/network/network_http_client.dart';
import 'package:anime/src/core/network/network_security.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('DNS validation permits only TLS hostname synthetic answers', () {
    final client = createUntrustedSourceHttpClient() as PolicyHttpClient;
    addTearDown(client.close);
    bool allowed(String url, String ip) => isResolvedNetworkAddressAllowed(
      Uri.parse(url),
      client.policy,
      InternetAddress(ip),
    );
    expect(allowed('https://source.example/video', '198.18.0.1'), isTrue);
    expect(
      allowed('https://source.example/video', '::ffff:198.19.0.1'),
      isTrue,
    );
    expect(allowed('http://source.example/video', '198.18.0.1'), isFalse);
    expect(allowed('https://198.18.0.1/video', '198.18.0.1'), isFalse);
    for (final ip in [
      '10.0.0.1',
      '192.168.1.1',
      '127.0.0.1',
      '::1',
      'fd00::1',
    ]) {
      expect(allowed('https://source.example/video', ip), isFalse);
    }
  });

  test(
    'rule HTTPS transport supports proxy DNS without allowing literal private destinations',
    () {
      final client = createUntrustedSourceHttpClient() as PolicyHttpClient;
      addTearDown(client.close);
      expect(
        client.policy.allowSyntheticDns,
        isTrue,
        reason:
            'VPN synthetic DNS for certificate-checked hostnames is not an IP URL',
      );
      expect(client.policy.allowLiteralBenchmarkAddress, isFalse);
      for (final host in ['198.18.0.1', '192.168.1.1', '127.0.0.1']) {
        expect(
          () => client.policy.ensureUriAllowed(Uri.parse('https://$host/a')),
          throwsA(isA<NetworkSecurityException>()),
        );
      }
    },
  );

  test(
    'rulePage service policy allows TLS synthetic DNS for Fake-IP proxies while blocking private IPs',
    () {
      final policy = NetworkRequestPolicy.forService(
        NetworkServiceKind.rulePage,
      );
      expect(policy.allowSyntheticDns, isTrue);
      expect(
        isResolvedNetworkAddressAllowed(
          Uri.parse('https://sub.creamycake.org/v1/css1.json'),
          policy,
          InternetAddress('198.18.0.42'),
        ),
        isTrue,
      );
      expect(
        isResolvedNetworkAddressAllowed(
          Uri.parse('https://sub.creamycake.org/v1/css1.json'),
          policy,
          InternetAddress('127.0.0.1'),
        ),
        isFalse,
      );
      expect(
        () => policy.ensureUriAllowed(Uri.parse('https://198.18.0.42/v1.json')),
        throwsA(isA<NetworkSecurityException>()),
      );
    },
  );

  test('private library validates DNS on public cross-origin CDN targets', () {
    final origin = Uri.parse('http://192.168.1.10:5244/alist/');
    final policy = NetworkRequestPolicy.privateMediaLibrary(
      origin: origin,
      maxResponseBytes: 1024,
      requestTimeout: const Duration(seconds: 1),
      allowCrossOriginPublicRedirect: true,
    );
    expect(
      policy.requiresPublicDnsValidation(
        Uri.parse('https://cdn.example.test/video.mkv'),
      ),
      isTrue,
    );
    expect(
      policy.requiresPublicDnsValidation(origin.resolve('api/fs/get')),
      isFalse,
    );
    expect(
      isResolvedNetworkAddressAllowed(
        Uri.parse('https://cdn.example.test/video.mkv'),
        policy,
        InternetAddress('169.254.169.254'),
      ),
      isFalse,
    );
  });
}

import 'dart:async';
import 'dart:io';
import 'package:anime/src/core/network/connection_race.dart';
import 'package:anime/src/rules/drpy_runtime_io.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final duringDns in [false, true]) {
    test(
      'closing a shared rule client from another error zone '
      'during ${duringDns ? "DNS" : "connection"} cannot leak or reopen sockets',
      () async {
        final resolving = Completer<void>();
        final release = Completer<void>();
        final httpDone = Completer<void>();
        final exceptions = <Object>[];
        Object? failure;
        var starts = 0;
        var cancelled = 0;
        final client = createDrpyPublicHttpClient(
          addressLookup: (_) async {
            resolving.complete();
            if (duringDns) await release.future;
            return [InternetAddress('1.1.1.1')];
          },
        );
        runZonedGuarded(() {
          IOOverrides.runZoned(
            () async {
              try {
                await client.get(Uri.parse('https://rule.invalid/video'));
              } catch (error) {
                failure = error;
              } finally {
                httpDone.complete();
              }
            },
            socketStartConnect: (_, _, {sourceAddress, sourcePort = 0}) async {
              starts++;
              if (duringDns) throw const SocketException('unexpected attempt');
              final pending = Completer<Socket>();
              return ConnectionTask.fromSocket(pending.future, () {
                cancelled++;
                pending.completeError(
                  const SocketException('Connection attempt cancelled'),
                );
              });
            },
          );
        }, (error, _) => exceptions.add(error));
        await resolving.future;
        await Future<void>.delayed(Duration.zero);
        client.close();
        release.complete();
        await httpDone.future.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(Duration.zero);
        expect(failure, isA<http.ClientException>());
        expect(starts, duringDns ? 0 : 1);
        expect(cancelled, starts);
        expect(exceptions, isEmpty);
      },
    );
  }
  test(
    'closing an HTTP connection race reports a catchable client exception',
    () async {
      final started = Completer<void>();
      final raw = HttpClient()
        ..connectionFactory = (uri, proxyHost, proxyPort) async {
          final race = raceConnections<Socket>(
            cancellationError: const SocketException('Connection cancelled'),
            candidates: [
              () async => ConnectionAttempt(Completer<Socket>().future, () {}),
            ],
            close: (socket) => socket.destroy(),
          );
          started.complete();
          return ConnectionTask.fromSocket(race.value, race.cancel);
        };
      final client = IOClient(raw);
      final request = client.get(Uri.parse('https://example.test/image'));
      final assertion = expectLater(
        request,
        throwsA(isA<http.ClientException>()),
      );
      await started.future;
      await Future<void>.delayed(Duration.zero);
      client.close();
      await assertion;
    },
  );
}

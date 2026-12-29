import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_inappwebview_windows/flutter_inappwebview_windows.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final rejected in ['run', 'dispose', 'neither']) {
    test('Windows headless callbacks retire after $rejected fails', () async {
      const prefix = 'com.pichillilorenzo/flutter_headless_inappwebview';
      const codec = StandardMethodCodec();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final previous = InAppWebViewPlatform.instance;
      WindowsInAppWebViewPlatform.registerWith();
      addTearDown(() {
        messenger.allMessagesHandler = null;
        if (previous != null) InAppWebViewPlatform.instance = previous;
      });
      late String id;
      var created = 0;
      var nativeDisposals = 0;
      messenger.allMessagesHandler = (channel, handler, message) async {
        if (!channel.startsWith(prefix)) return handler?.call(message);
        final call = codec.decodeMethodCall(message!);
        if (call.method == 'run') id = call.arguments['id'].toString();
        if (call.method == 'dispose') nativeDisposals++;
        if (call.method == rejected) {
          return codec.encodeErrorEnvelope(code: 'fixture_failure');
        }
        return codec.encodeSuccessEnvelope(null);
      };
      Future<void> notifyCreated() {
        final done = Completer<void>();
        messenger.handlePlatformMessage(
          '${prefix}_$id',
          codec.encodeMethodCall(const MethodCall('onWebViewCreated')),
          (_) => done.complete(),
        );
        return done.future.timeout(const Duration(seconds: 2));
      }

      final view = HeadlessInAppWebView(
        initialUrlRequest: URLRequest(url: WebUri('about:blank')),
        onWebViewCreated: (_) => created++,
      );
      if (rejected == 'run') {
        await expectLater(view.run(), throwsA(isA<PlatformException>()));
      } else {
        await view.run();
        await notifyCreated();
        expect(created, 1);
        if (rejected == 'dispose') {
          await expectLater(view.dispose(), throwsA(isA<PlatformException>()));
        }
      }
      await view.dispose();
      expect(view.isRunning(), isFalse);
      await notifyCreated();
      expect(created, rejected == 'run' ? 0 : 1);
      expect(nativeDisposals, rejected == 'run' ? 0 : 1);
    });
  }
}

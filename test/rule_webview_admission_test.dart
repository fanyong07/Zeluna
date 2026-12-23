import 'dart:convert';
import 'package:anime/src/rules/animeko_webview_sniffer.dart';
import 'package:anime/src/rules/animeko_webview_sniffer_io.dart';
import 'package:anime/src/rules/rule_importer.dart';
import 'package:anime/src/rules/rule_models.dart';
import 'package:anime/src/rules/rule_plugin_repository.dart';
import 'package:anime/src/rules/rule_security.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> ruleJson({bool captcha = false}) => {
  'name': 'dynamic-fixture',
  'api': '9',
  'version': '1.0',
  'type': 'anime',
  'baseURL': 'https://page.example/',
  'searchURL': 'https://page.example/search?wd=@keyword',
  'useWebview': true,
  'useNativePlayer': true,
  'searchList': '//article',
  'searchName': '//a',
  'searchResult': '//a',
  'chapterRoads': '//ul',
  'chapterResult': '//a',
  'antiCrawlerConfig': {'enabled': captcha, 'captchaType': 1},
};
void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);
  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    test(
      'approved normal WebView rule participates in playback on ${platform.name}',
      () {
        debugDefaultTargetPlatformOverride = platform;
        final rule = const RuleImporter()
            .importFromText(jsonEncode(ruleJson()))
            .rules
            .single;
        final repository = RulePluginRepository(extraRules: [rule]);
        final state = RulePluginState(
          installedIds: {rule.id},
          enabledIds: {rule.id},
          approvedPermissionDigests: {
            rule.id: rule.effectiveManifest.permissionDigest,
          },
        );
        expect(rule.executionStatus, RuleExecutionStatus.executable);
        expect(
          repository
              .playbackRulesFor(state, RuleContentType.anime)
              .map((r) => r.id),
          contains(rule.id),
        );
        expect(
          repository.playbackRulesFor(
            state.copyWith(approvedPermissionDigests: {}),
            RuleContentType.anime,
          ),
          isEmpty,
        );
      },
    );
  }
  test(
    'actual anti-crawler challenge stays blocked; false does not mean a challenge',
    () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final rule = const RuleImporter()
          .importFromText(jsonEncode(ruleJson(captcha: true)))
          .rules
          .single;
      expect(rule.executionStatus, RuleExecutionStatus.needsWebView);
    },
  );
  test('no WebView runtime remains a real blocker', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    final rule = const RuleImporter()
        .importFromText(jsonEncode(ruleJson()))
        .rules
        .single;
    expect(rule.executionStatus, RuleExecutionStatus.needsWebView);
  });

  test(
    'WebView sniffer subresource policy blocks data HTML navigation, unsafe blob origins, and private hosts',
    () async {
      final request = AnimekoWebViewSniffRequest(
        pageUrl: Uri.parse('https://page.example/play/1'),
        headers: const {},
        manifest: const RulePermissionManifest.official(
          id: 'test:webview:policy',
          name: 'PolicyTest',
          version: '1',
          engine: 'animeko-web-selector',
          contentTypes: ['anime'],
          pageDomains: ['page.example'],
          mediaDomains: ['cdn.example'],
          javascript: true,
          webViewSniffing: true,
        ),
        matchVideo: (_, _) async => null,
        matchNested: (_, _) async => null,
      );
      Future<bool> publicLookup(String host) async =>
          host == 'page.example' || host == 'cdn.example';

      // Safe inline data subresource allowed, but HTML data & navigation blocked.
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'data:image/png;base64,AAAA',
          allowInlineData: true,
          publicHostLookup: publicLookup,
        ),
        isTrue,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'data:image/png;base64,AAAA',
          allowInlineData: false,
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'data:text/html,<script>alert(1)</script>',
          allowInlineData: true,
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'data:image/svg+xml,<svg onload=alert(1)>',
          allowInlineData: true,
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );

      // Protocol-relative cross-origin player iframes resolve properly while
      // same-origin frames and ad/analytics iframes are skipped.
      expect(
        debugPickCrossOriginPlayerIframe(const [
          '/same-origin/player.html',
          'https://umeng.example/analytics.html',
          '//jx.player.example/embed?url=ep1',
        ], Uri.parse('https://page.example/play/1')),
        'https://jx.player.example/embed?url=ep1',
      );

      // Blob URIs must bind to an already-allowed public origin.
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'blob:https://page.example/1234-uuid',
          allowedOrigins: const ['https://page.example'],
          publicHostLookup: publicLookup,
        ),
        isTrue,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'blob:https://unseen.example/1234-uuid',
          allowedOrigins: const ['https://page.example'],
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'blob:null/1234-uuid',
          allowedOrigins: const ['https://page.example'],
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'blob:http://127.0.0.1/1234-uuid',
          allowedOrigins: const ['https://page.example'],
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
      expect(
        await debugCheckWebViewSniffSubresource(
          request: request,
          url: 'https://169.254.169.254/latest/meta-data/',
          publicHostLookup: publicLookup,
        ),
        isFalse,
      );
    },
  );
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'android_webview_task_queue.dart';
import 'animeko_webview_sniffer_base.dart';
import 'rule_playback_cancellation.dart';
import 'rule_security.dart';

AnimekoWebViewSniffer createAnimekoWebViewSniffer() => Platform.isWindows
    ? _WindowsAnimekoWebViewSniffer.instance
    : _NativeAnimekoWebViewSniffer();

class _WindowsAnimekoWebViewSniffer implements AnimekoWebViewSniffer {
  _WindowsAnimekoWebViewSniffer._();

  static final instance = _WindowsAnimekoWebViewSniffer._();

  final _tasks = WebViewTaskQueue();
  Future<InAppWebViewController?>? _initialization;
  HeadlessInAppWebView? _webView;
  InAppWebViewController? _controller;
  _SniffSession? _activeSession;
  Completer<void>? _blankPageLoaded;
  int _inFlightCallbacks = 0;
  Completer<void>? _callbacksDrained;

  Future<T> _trackCallback<T>(Future<T> Function() action) async {
    _inFlightCallbacks++;
    try {
      return await action();
    } finally {
      _inFlightCallbacks--;
      if (_inFlightCallbacks == 0) {
        final drained = _callbacksDrained;
        _callbacksDrained = null;
        if (drained != null && !drained.isCompleted) drained.complete();
      }
    }
  }

  Future<bool> _waitCallbacksDrained(Duration timeout) async {
    if (_inFlightCallbacks <= 0) return true;
    final completer = _callbacksDrained ??= Completer<void>();
    try {
      await completer.future.timeout(timeout);
      return _inFlightCallbacks <= 0;
    } catch (_) {
      return _inFlightCallbacks <= 0;
    }
  }

  @override
  bool get supported => Platform.isWindows;

  @override
  Future<AnimekoWebViewSniffResult?> sniff(AnimekoWebViewSniffRequest request) {
    if (!request.manifest.webViewSniffing) return Future.value(null);
    return _tasks.run(
      timeout: request.timeout,
      cancellationToken: request.cancellationToken,
      task: (token) => _sniffSerial(request, token),
    );
  }

  Future<AnimekoWebViewSniffResult?> _sniffSerial(
    AnimekoWebViewSniffRequest request,
    RulePlaybackCancellationToken cancellation,
  ) async {
    if (cancellation.isCancelled || _inFlightCallbacks != 0) return null;
    final controller = await _ensureController(request);
    if (controller == null) return null;

    final session = _SniffSession(
      request,
      _SniffNetworkPolicy(request),
      () => controller,
      cancellation,
      trackNative: _trackCallback<void>,
    );
    try {
      if (!session.active() ||
          !await session.network.allows(
            request.pageUrl.toString(),
            RuleUrlPurpose.page,
          ) ||
          !session.active()) {
        return null;
      }
      // A failed blank reset retains the native controller. Its permissions
      // belong to the previous rule until this task reapplies and confirms them.
      // Round-trip the existing settings: a JS-only settings object would reset
      // the Windows plugin's other flags, including navigation interception.
      final settings = await controller.getSettings();
      if (settings == null || !session.active()) return null;
      settings.javaScriptEnabled = request.manifest.javascript;
      await controller.setSettings(settings: settings);
      if (!session.active()) return null;
      final appliedSettings = await controller.getSettings();
      if (!session.active() ||
          appliedSettings?.javaScriptEnabled != request.manifest.javascript) {
        return null;
      }
      _activeSession = session;
      await clearAnimekoWebViewTaskStorage(
        controller,
        shouldContinue: session.active,
      );
      if (!session.active()) return null;
      await session.seedCookies();
      if (!session.active()) return null;
      await controller.loadUrl(
        urlRequest: URLRequest(
          url: WebUri(request.pageUrl.toString()),
          headers: filterRuleRequestHeaders(request.headers, request.manifest),
        ),
      );
      return await session.result.future;
    } catch (_) {
      return null;
    } finally {
      session.close();
      if (identical(_activeSession, session)) _activeSession = null;
      await _resetToBlank(controller);
    }
  }

  Future<InAppWebViewController?> _ensureController(
    AnimekoWebViewSniffRequest request,
  ) {
    final controller = _controller;
    if (_webView != null && controller != null) return Future.value(controller);
    return _initialization ??= _initializeController(request);
  }

  Future<InAppWebViewController?> _initializeController(
    AnimekoWebViewSniffRequest request,
  ) async {
    final created = Completer<InAppWebViewController>();
    late final HeadlessInAppWebView webView;
    webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
      initialSettings: _sniffSettings(request),
      onWebViewCreated: (controller) {
        if (!identical(_webView, webView)) return;
        _controller = controller;
        if (!created.isCompleted) created.complete(controller);
      },
      onLoadStart: (_, url) => _activeSession?.inspect(url?.toString()),
      onLoadResource: (_, resource) =>
          _activeSession?.inspect(resource.url.toString()),
      onDownloadStartRequest: (_, _) {},
      onCreateWindow: (_, _) async => false,
      onPermissionRequest: (_, request) async => PermissionResponse(
        resources: request.resources,
        action: PermissionResponseAction.DENY,
      ),
      onUpdateVisitedHistory: (_, url, _) =>
          _activeSession?.inspect(url?.toString()),
      shouldOverrideUrlLoading: (_, action) =>
          _trackCallback(() => _activeSession.navigate(action)),
      shouldInterceptRequest: (_, resource) =>
          _trackCallback(() => _activeSession.intercept(resource)),
      shouldInterceptAjaxRequest: (_, ajax) =>
          _trackCallback(() => _activeSession.interceptAjax(ajax)),
      onAjaxReadyStateChange: (_, ajax) =>
          _trackCallback(() => _activeSession.observeAjax(ajax)),
      shouldInterceptFetchRequest: (_, fetch) =>
          _trackCallback(() => _activeSession.interceptFetch(fetch)),
      onLoadStop: (controller, url) async {
        if (url?.toString() == 'about:blank') {
          final blankPageLoaded = _blankPageLoaded;
          if (blankPageLoaded != null && !blankPageLoaded.isCompleted) {
            blankPageLoaded.complete();
          }
          return;
        }
        _activeSession?.onPageLoaded(controller, url?.toString());
      },
    );
    _webView = webView;
    try {
      await webView.run();
      return await created.future.timeout(const Duration(seconds: 10));
    } catch (_) {
      // If run succeeded but the creation callback timed out, the native
      // instance already exists. Retire it before admitting a new one.
      if (webView.isRunning()) {
        try {
          await webView.dispose();
        } catch (_) {
          _tasks.quarantine();
        }
      }
      _webView = null;
      _controller = null;
      _initialization = null;
      return null;
    }
  }

  Future<void> _resetToBlank(InAppWebViewController controller) async {
    await clearAnimekoWebViewTaskStorage(controller);
    final loaded = Completer<void>();
    _blankPageLoaded = loaded;
    var blankLoaded = false;
    try {
      try {
        await controller.stopLoading();
      } catch (_) {}
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri('about:blank')),
      );
      await loaded.future.timeout(const Duration(seconds: 2));
      blankLoaded = true;
    } catch (_) {
      // Keep the controller alive when blank navigation cannot be confirmed;
      // destroying it with pending WebView2 callbacks can crash the process.
    } finally {
      if (identical(_blankPageLoaded, loaded)) _blankPageLoaded = null;
    }
    if (!blankLoaded) return;

    // Drain any in-flight shouldInterceptRequest / shouldOverrideUrlLoading
    // DNS checks before releasing the native WebView2 object.
    if (!await _waitCallbacksDrained(const Duration(seconds: 4))) return;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    if (_inFlightCallbacks > 0) return;
    final webView = _webView;
    if (webView == null || !identical(_controller, controller)) return;
    try {
      await webView.dispose();
    } catch (_) {
      _tasks.quarantine();
      return;
    }
    _webView = null;
    _controller = null;
    _initialization = null;
    // The vendored plugin performs the native erase on the next Win32 message.
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

InAppWebViewSettings _sniffSettings(AnimekoWebViewSniffRequest request) =>
    InAppWebViewSettings(
      javaScriptEnabled: request.manifest.javascript,
      javaScriptCanOpenWindowsAutomatically: false,
      supportMultipleWindows: false,
      allowContentAccess: false,
      allowFileAccess: false,
      allowFileAccessFromFileURLs: false,
      allowUniversalAccessFromFileURLs: false,
      geolocationEnabled: false,
      useOnDownloadStart: true,
      thirdPartyCookiesEnabled: false,
      saveFormData: false,
      incognito: true,
      cacheEnabled: false,
      clearSessionCache: true,
      mediaPlaybackRequiresUserGesture: false,
      useOnLoadResource: true,
      useShouldInterceptRequest: true,
      useShouldInterceptAjaxRequest: true,
      useShouldInterceptFetchRequest: true,
      isInspectable: kDebugMode,
    );

// A Windows controller can receive callbacks between tasks. A missing or
// closed session always denies a new request, including after asynchronous
// policy checks. Neither platform may rebind a callback to the next task.
extension on _SniffSession? {
  Future<NavigationActionPolicy> navigate(NavigationAction action) async {
    final session = this;
    if (session == null || !session.active()) {
      return NavigationActionPolicy.CANCEL;
    }
    final url = action.request.url?.toString();
    final followed = url != null && session.isFollowedIframeUrl(url);
    final allowed = action.isForMainFrame && !followed
        ? await session.network.allows(url, RuleUrlPurpose.page)
        : await session.network.allowsSubresource(url, allowInlineData: false);
    if (!allowed || !session.active()) return NavigationActionPolicy.CANCEL;
    unawaited(session.inspect(url));
    return session.active()
        ? NavigationActionPolicy.ALLOW
        : NavigationActionPolicy.CANCEL;
  }

  Future<T> _subresource<T>(String? url, T Function(bool) reply) async {
    final session = this;
    if (session == null ||
        !session.active() ||
        !await session.network.allowsSubresource(url) ||
        !session.active()) {
      return reply(false);
    }
    unawaited(session.inspect(url));
    // Matching may itself close the current lookup synchronously.
    return reply(session.active());
  }

  Future<WebResourceResponse?> intercept(WebResourceRequest resource) =>
      _subresource(
        resource.url.toString(),
        (allowed) => allowed ? null : _blockedWebResourceResponse(),
      );

  Future<AjaxRequest> interceptAjax(AjaxRequest ajax) =>
      _subresource(ajax.url?.toString(), (allowed) {
        ajax.action = allowed
            ? AjaxRequestAction.PROCEED
            : AjaxRequestAction.ABORT;
        return ajax;
      });

  Future<FetchRequest> interceptFetch(FetchRequest fetch) =>
      _subresource(fetch.url?.toString(), (allowed) {
        fetch.action = allowed
            ? FetchRequestAction.PROCEED
            : FetchRequestAction.ABORT;
        return fetch;
      });

  Future<AjaxRequestAction> observeAjax(AjaxRequest ajax) async {
    final session = this;
    if (session != null && session.active()) {
      final url = ajax.responseURL?.toString() ?? ajax.url?.toString();
      unawaited(session.inspect(url));
      session.inspectDynamic(ajax.responseText, baseUrl: url);
      session.inspectDynamic(ajax.response, baseUrl: url);
    }
    return AjaxRequestAction.PROCEED;
  }
}

// Own matching and timers for one page lookup. The cancellation token may
// belong to the caller (Windows) or to a bounded queue lease (Android).
final class _SniffSession {
  _SniffSession(
    this.request,
    this.network,
    this._storageController,
    RulePlaybackCancellationToken? cancellation, {
    this.trackNative,
  }) {
    _unlink = cancellation?.register(close);
  }

  final AnimekoWebViewSniffRequest request;
  final _SniffNetworkPolicy network;
  final InAppWebViewController? Function() _storageController;
  final result = Completer<AnimekoWebViewSniffResult?>();
  void Function()? _unlink;

  bool active() => !result.isCompleted;

  final Future<void> Function(Future<void> Function())? trackNative;
  bool _polling = false;

  void _schedule(Future<void> Function() run) {
    unawaited(trackNative?.call(run) ?? run());
  }

  void _poll(InAppWebViewController controller, String? url) {
    if (_polling || !active()) return;
    _polling = true;
    _schedule(() async {
      try {
        await _pollDomResources(controller, url);
      } finally {
        _polling = false;
      }
    });
  }

  Timer? nestedSettleTimer;
  Timer? pollTimer;
  Timer? iframeFollowTimer;
  String? nestedUrl;
  String? followedIframeUrl;
  final Set<String> _inspectedDomUrls = <String>{};
  bool _iframeFollowScheduled = false;

  bool isFollowedIframeUrl(String url) =>
      _isSameFollowedIframeOrigin(url, followedIframeUrl);

  void onPageLoaded(InAppWebViewController controller, String? currentUrl) {
    if (!active()) return;
    unawaited(inspect(currentUrl));
    if (!active()) return;
    _poll(controller, currentUrl);
    pollTimer?.cancel();
    var ticks = 0;
    pollTimer = Timer.periodic(const Duration(milliseconds: 600), (timer) {
      ticks++;
      if (!active() || ticks > 10) {
        timer.cancel();
        return;
      }
      _poll(controller, currentUrl);
    });
  }

  Future<void> _pollDomResources(
    InAppWebViewController controller,
    String? currentUrl,
  ) async {
    if (!active()) return;
    try {
      final raw = await controller.evaluateJavascript(
        source: _domResourceCollectorJs,
      );
      if (!active() || raw is! String || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final urls = decoded['urls'];
      if (urls is List) {
        for (final entry in urls) {
          if (!active()) return;
          final text = entry?.toString().trim() ?? '';
          if (text.isNotEmpty && _inspectedDomUrls.add(text)) {
            await inspect(text, baseUrl: currentUrl);
          }
        }
      }
      if (!active() || _iframeFollowScheduled) return;
      final iframes = decoded['iframes'];
      if (iframes is List && iframes.isNotEmpty) {
        final candidate = _pickCrossOriginPlayerIframe(
          iframes.map((e) => e?.toString() ?? ''),
          request.pageUrl,
        );
        if (candidate != null) {
          _iframeFollowScheduled = true;
          iframeFollowTimer = Timer(
            const Duration(milliseconds: 800),
            () => _schedule(() => _followPlayerIframe(controller, candidate)),
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _followPlayerIframe(
    InAppWebViewController controller,
    String iframeUrl,
  ) async {
    if (!active()) return;
    if (!await network.allowsSubresource(iframeUrl, allowInlineData: false)) {
      return;
    }
    if (!active()) return;
    followedIframeUrl = iframeUrl;
    final headers = <String, String>{'Referer': request.pageUrl.toString()};
    final ua = _headerValue(
      filterRuleRequestHeaders(request.headers, request.manifest),
      'user-agent',
    );
    if (ua.isNotEmpty) headers['User-Agent'] = ua;
    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri(iframeUrl), headers: headers),
      );
    } catch (_) {}
  }

  Future<void> seedCookies() async {
    final cookieHeader = _headerValue(
      filterRuleRequestHeaders(request.headers, request.manifest),
      'cookie',
    );
    if (cookieHeader.isEmpty) return;
    for (final pair in cookieHeader.split(';')) {
      if (!active()) return;
      final separator = pair.indexOf('=');
      if (separator <= 0) continue;
      final name = pair.substring(0, separator).trim();
      final value = pair.substring(separator + 1).trim();
      if (name.isEmpty) continue;
      await CookieManager.instance().setCookie(
        url: WebUri(request.pageUrl.toString()),
        name: name,
        value: value,
        webViewController: _storageController(),
      );
    }
  }

  Future<String> readCookies() async {
    if (request.manifest.cookiePolicy != RuleCookiePolicy.taskScoped) {
      return '';
    }
    try {
      final cookies = await CookieManager.instance().getCookies(
        url: WebUri(request.pageUrl.toString()),
        webViewController: _storageController(),
      );
      return cookies
          .map((cookie) => '${cookie.name}=${cookie.value}')
          .join('; ');
    } catch (_) {
      return '';
    }
  }

  Future<void> finish({String? videoUrl, String? nested}) async {
    if (!active()) return;
    nestedSettleTimer?.cancel();
    final cookieHeader = await readCookies();
    if (!active()) return;
    result.complete(
      AnimekoWebViewSniffResult(
        videoUrl: videoUrl,
        nestedUrl: nested,
        cookieHeader: cookieHeader,
      ),
    );
  }

  Future<void> inspect(String? value, {String? baseUrl}) async {
    final candidate = value?.trim() ?? '';
    if (candidate.isEmpty || !active()) return;
    final base = baseUrl?.trim().isNotEmpty == true
        ? baseUrl!.trim()
        : request.pageUrl.toString();
    final video = await request.matchVideo(candidate, base);
    if (!active()) return;
    if (video != null &&
        video.trim().isNotEmpty &&
        network.allowsDeclared(video.trim(), RuleUrlPurpose.media)) {
      unawaited(finish(videoUrl: video.trim()));
      return;
    }
    final nested = await request.matchNested(candidate, base);
    if (!active() ||
        nested == null ||
        nested.trim().isEmpty ||
        !network.allowsDeclared(nested.trim(), RuleUrlPurpose.page)) {
      return;
    }
    nestedUrl = nested.trim();
    nestedSettleTimer?.cancel();
    nestedSettleTimer = Timer(
      const Duration(seconds: 2),
      () => unawaited(finish(nested: nestedUrl)),
    );
  }

  void inspectDynamic(Object? value, {String? baseUrl}) {
    if (value == null || !active()) return;
    if (value is String) {
      inspect(value, baseUrl: baseUrl);
      return;
    }
    try {
      inspect(jsonEncode(value), baseUrl: baseUrl);
    } catch (_) {}
  }

  void close() {
    // Mark the session closed before cancelling timers. Pending DOM reads
    // and matcher continuations must not arm a timer after a setup failure.
    if (active()) result.complete(null);
    _unlink?.call();
    _unlink = null;
    nestedSettleTimer?.cancel();
    pollTimer?.cancel();
    iframeFollowTimer?.cancel();
  }
}

const _domResourceCollectorJs = r'''
(() => {
  const urls = [];
  const iframes = [];
  const collect = (doc, win) => {
    try {
      for (const node of doc.querySelectorAll('video,source')) {
        if (node.src) urls.push(node.src);
        if (node.currentSrc) urls.push(node.currentSrc);
        const attr = node.getAttribute('src');
        if (attr) urls.push(attr);
      }
      for (const frame of doc.querySelectorAll('iframe')) {
        const src = frame.src || frame.getAttribute('src');
        if (src) {
          urls.push(src);
          iframes.push(src);
        }
        try {
          if (frame.contentDocument && frame.contentWindow) {
            collect(frame.contentDocument, frame.contentWindow);
          }
        } catch (_) {}
      }
      if (win && win.performance && win.performance.getEntriesByType) {
        for (const entry of win.performance.getEntriesByType('resource')) {
          if (entry && entry.name) urls.push(entry.name);
        }
      }
    } catch (_) {}
  };
  collect(document, window);
  return JSON.stringify({urls, iframes});
})();
''';

bool _isSameFollowedIframeOrigin(String url, String? followedIframeUrl) {
  final target = followedIframeUrl;
  if (target == null) return false;
  if (url == target) return true;
  final a = Uri.tryParse(url);
  final b = Uri.tryParse(target);
  return a != null &&
      b != null &&
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;
}

@visibleForTesting
String? debugPickCrossOriginPlayerIframe(
  Iterable<String> rawUrls,
  Uri pageUrl,
) => _pickCrossOriginPlayerIframe(rawUrls, pageUrl);

String? _pickCrossOriginPlayerIframe(Iterable<String> rawUrls, Uri pageUrl) {
  String? fallback;
  final pageHost = pageUrl.host.toLowerCase();
  for (final raw in rawUrls) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == 'about:blank') continue;
    Uri uri;
    try {
      uri = pageUrl.resolve(trimmed);
    } on FormatException {
      continue;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') continue;
    final host = uri.host.toLowerCase();
    if (host.isEmpty || host == pageHost) continue;
    final lower = uri.toString().toLowerCase();
    if (const [
      'google',
      'doubleclick',
      'baidu.com',
      'recaptcha',
      'hcaptcha',
      'turnstile',
      'verify',
      'qrcode',
      'cnzz',
      '51.la',
      'analytics',
      'umeng',
      'adservice',
      'ads.',
      '/ads/',
      'cloudflareinsights',
      'disqus',
      'comment',
    ].any(lower.contains)) {
      continue;
    }
    if (const [
      'url=',
      'player',
      'play',
      'jx',
      'parse',
      'embed',
      'vid=',
      'vod',
      'm3u8',
    ].any(lower.contains)) {
      return uri.toString();
    }
    fallback ??= uri.toString();
  }
  return fallback;
}

/// Use a separate desktop owner when exercising recorded plugin channels.
@visibleForTesting
AnimekoWebViewSniffer createWindowsAnimekoWebViewSnifferForTesting() =>
    _WindowsAnimekoWebViewSniffer._();

/// Exercises the real Android plugin channels on desktop unit-test hosts.
@visibleForTesting
AnimekoWebViewSniffer createAndroidAnimekoWebViewSnifferForTesting() =>
    _NativeAnimekoWebViewSniffer(androidHost: true);

class _NativeAnimekoWebViewSniffer implements AnimekoWebViewSniffer {
  _NativeAnimekoWebViewSniffer({bool? androidHost})
    : _androidHost = androidHost ?? Platform.isAndroid;

  // Android CookieManager/WebStorage are process-wide, not per sniffer instance.
  static final _tasks = WebViewTaskQueue();
  final bool _androidHost;

  @override
  bool get supported => _androidHost;

  @override
  Future<AnimekoWebViewSniffResult?> sniff(
    AnimekoWebViewSniffRequest request,
  ) async {
    if (!supported || !request.manifest.webViewSniffing) return null;
    return _tasks.run(
      timeout: request.timeout,
      cancellationToken: request.cancellationToken,
      task: (token) => _sniffSerial(request, token),
    );
  }

  Future<AnimekoWebViewSniffResult?> _sniffSerial(
    AnimekoWebViewSniffRequest request,
    RulePlaybackCancellationToken cancellation,
  ) async {
    if (cancellation.isCancelled) return null;
    final network = _SniffNetworkPolicy(request);
    if (!await network.allows(
      request.pageUrl.toString(),
      RuleUrlPurpose.page,
    )) {
      return null;
    }

    if (cancellation.isCancelled) return null;
    HeadlessInAppWebView? webView;
    Future<void> setup = Future<void>.value();
    var rendererGone = false;
    final session = _SniffSession(
      request,
      network,
      () => webView?.webViewController,
      cancellation,
    );

    try {
      webView = HeadlessInAppWebView(
        initialUrlRequest: URLRequest(url: WebUri('about:blank')),
        initialSettings: _sniffSettings(request)
          ..userAgent = _headerValue(
            filterRuleRequestHeaders(request.headers, request.manifest),
            'user-agent',
          )
          ..useOnRenderProcessGone = true,
        onWebViewCreated: (controller) {
          if (!session.active()) return;
          setup = () async {
            try {
              // This controller starts at about:blank; there is no task JS
              // storage to clear yet. Global APIs are protected by the lease.
              await clearAnimekoWebViewTaskStorage(
                controller,
                skipJavaScript: true,
                shouldContinue: session.active,
              );
              if (!session.active()) return;
              await session.seedCookies();
              if (!session.active()) return;
              await controller.loadUrl(
                urlRequest: URLRequest(
                  url: WebUri(request.pageUrl.toString()),
                  headers: filterRuleRequestHeaders(
                    request.headers,
                    request.manifest,
                  ),
                ),
              );
            } catch (_) {
              session.close();
            }
          }();
        },
        onRenderProcessGone: (_, _) {
          rendererGone = true;
          // End the caller immediately even if an initialization channel reply
          // is still pending; teardown keeps ownership of the queue lease.
          cancellation.cancel();
        },
        onLoadStart: (_, url) => session.inspect(url?.toString()),
        onLoadResource: (_, resource) =>
            session.inspect(resource.url.toString()),
        onDownloadStartRequest: (_, _) {},
        onCreateWindow: (_, _) async => false,
        onPermissionRequest: (_, request) async => PermissionResponse(
          resources: request.resources,
          action: PermissionResponseAction.DENY,
        ),
        onUpdateVisitedHistory: (_, url, _) => session.inspect(url?.toString()),
        shouldOverrideUrlLoading: (_, action) => session.navigate(action),
        shouldInterceptRequest: (_, resource) => session.intercept(resource),
        shouldInterceptAjaxRequest: (_, ajax) => session.interceptAjax(ajax),
        onAjaxReadyStateChange: (_, ajax) => session.observeAjax(ajax),
        shouldInterceptFetchRequest: (_, fetch) =>
            session.interceptFetch(fetch),
        onLoadStop: (controller, url) async {
          session.onPageLoaded(controller, url?.toString());
        },
      );
      try {
        await webView.run();
      } catch (_) {
        // A native creation error can arrive after partial allocation. The
        // plugin skips dispose before run acknowledges; do not create peers.
        _tasks.quarantine();
        rethrow;
      }
      return await session.result.future;
    } catch (_) {
      return null;
    } finally {
      session.close();
      // run must settle before dispose: Android's plugin ignores dispose while
      // its native creation acknowledgement is still pending. Dispose even if
      // setup is waiting on a callback; then drain setup before releasing the
      // process-wide storage lease. Every continuation checks the session.
      final controller = webView?.webViewController;
      try {
        if (controller != null && !rendererGone && !cancellation.isCancelled) {
          await clearAnimekoWebViewTaskStorage(
            controller,
            javaScriptTimeout: const Duration(milliseconds: 500),
            skipGlobal: true,
          );
        }
      } finally {
        try {
          await webView?.dispose();
        } catch (_) {
          // An unacknowledged teardown must not permit another native instance.
          _tasks.quarantine();
        }
        await setup;
        if (controller != null) {
          await clearAnimekoWebViewTaskStorage(
            controller,
            skipJavaScript: true,
          );
        }
      }
    }
  }
}

String _headerValue(Map<String, String> headers, String name) {
  final normalized = name.toLowerCase();
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() == normalized) return entry.value.trim();
  }
  return '';
}

class _SniffNetworkPolicy {
  _SniffNetworkPolicy(this.request) : _policy = RuleUrlPolicy(request.manifest);

  static const _dnsCheckTtl = Duration(seconds: 2);
  static const _safeInlineDataPrefixes = <String>[
    // Explicit raster image formats only; never allow data:image/svg+xml
    // which can execute active script content.
    'data:image/png',
    'data:image/jpeg',
    'data:image/jpg',
    'data:image/gif',
    'data:image/webp',
    'data:image/x-icon',
    'data:image/vnd.microsoft.icon',
    'data:image/avif',
    'data:image/bmp',
    'data:font/',
    'data:audio/',
    'data:video/',
    'data:text/css',
    'data:application/octet-stream',
    'data:application/vnd.apple.mpegurl',
    'data:application/x-mpegurl',
  ];

  final AnimekoWebViewSniffRequest request;
  final RuleUrlPolicy _policy;
  final Map<String, ({Future<bool> check, DateTime expiresAt})>
  _publicHostChecks = {};
  final Set<String> _allowedOrigins = {};

  bool allowsDeclared(String? value, RuleUrlPurpose purpose) {
    final uri = Uri.tryParse(value?.trim() ?? '');
    return uri != null && _policy.allows(uri, purpose);
  }

  Future<bool> allows(String? value, RuleUrlPurpose purpose) async {
    final uri = Uri.tryParse(value?.trim() ?? '');
    if (uri == null || !_policy.allows(uri, purpose)) return false;
    if (uri.toString() == 'about:blank') return true;
    final host = _normalizedHost(uri);
    final allowed = await _checkPublicHost(host);
    if (allowed) _rememberOrigin(uri);
    return allowed;
  }

  /// Allows subframes and subresources (player iframes, JS player libraries,
  /// decrypt XHR/fetch endpoints, media requests) inside the incognito,
  /// third-party-cookie-disabled headless sniffer while strictly enforcing
  /// scheme, credential, origin-bound blob/data rules, and short-TTL
  /// DNS-verified public-host (SSRF) protection.
  Future<bool> allowsSubresource(
    String? value, {
    bool allowInlineData = true,
  }) async {
    final text = value?.trim() ?? '';
    if (text.isEmpty) return false;
    if (text == 'about:blank') return true;
    final uri = Uri.tryParse(text);
    if (uri == null || uri.userInfo.isNotEmpty) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme == 'data') {
      if (!allowInlineData) return false;
      final lowered = text.toLowerCase();
      return _safeInlineDataPrefixes.any(lowered.startsWith);
    }
    if (scheme == 'blob') {
      final inner = Uri.tryParse(text.substring(5));
      if (inner == null || inner.userInfo.isNotEmpty) return false;
      final innerScheme = inner.scheme.toLowerCase();
      if (innerScheme != 'https' &&
          !(innerScheme == 'http' && request.manifest.cleartextHttp)) {
        return false;
      }
      final innerHost = _normalizedHost(inner);
      if (innerHost.isEmpty || isForbiddenRuleHost(innerHost)) return false;
      final innerOrigin = _originKey(inner);
      if (!_allowedOrigins.contains(innerOrigin)) return false;
      return _checkPublicHost(innerHost);
    }
    if (scheme != 'https' &&
        !(scheme == 'http' && request.manifest.cleartextHttp)) {
      return false;
    }
    final host = _normalizedHost(uri);
    if (host.isEmpty || isForbiddenRuleHost(host)) return false;
    final allowed = await _checkPublicHost(host);
    if (allowed) _rememberOrigin(uri);
    return allowed;
  }

  static String _normalizedHost(Uri uri) =>
      uri.host.toLowerCase().trim().replaceFirst(RegExp(r'\.$'), '');

  static String _originKey(Uri uri) =>
      '${uri.scheme.toLowerCase()}://${_normalizedHost(uri)}:${uri.port}';

  void _rememberOrigin(Uri uri) {
    final host = _normalizedHost(uri);
    if (host.isNotEmpty) _allowedOrigins.add(_originKey(uri));
  }

  Future<bool> _checkPublicHost(String host) {
    final now = DateTime.now();
    final cached = _publicHostChecks[host];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return cached.check;
    }
    final check = _hostIsPublic(host);
    _publicHostChecks[host] = (check: check, expiresAt: now.add(_dnsCheckTtl));
    return check;
  }

  Future<bool> _hostIsPublic(String host) async {
    if (isForbiddenRuleHost(host)) return false;
    try {
      final addresses = await InternetAddress.lookup(
        host,
      ).timeout(const Duration(seconds: 2));
      return addresses.isNotEmpty &&
          addresses.every((address) => !isForbiddenRuleHost(address.address));
    } catch (_) {
      return false;
    }
  }
}

@visibleForTesting
Future<bool> debugCheckWebViewSniffSubresource({
  required AnimekoWebViewSniffRequest request,
  required String? url,
  bool allowInlineData = true,
  Iterable<String> allowedOrigins = const [],
  Future<bool> Function(String host)? publicHostLookup,
}) {
  final policy = _TestSniffNetworkPolicy(
    request,
    publicHostLookup: publicHostLookup,
  );
  for (final origin in allowedOrigins) {
    final uri = Uri.tryParse(origin);
    if (uri != null) policy._rememberOrigin(uri);
  }
  return policy.allowsSubresource(url, allowInlineData: allowInlineData);
}

final class _TestSniffNetworkPolicy extends _SniffNetworkPolicy {
  _TestSniffNetworkPolicy(super.request, {this.publicHostLookup});

  final Future<bool> Function(String host)? publicHostLookup;

  @override
  Future<bool> _hostIsPublic(String host) {
    final override = publicHostLookup;
    if (override != null) return override(host);
    return super._hostIsPublic(host);
  }
}

WebResourceResponse _blockedWebResourceResponse() => WebResourceResponse(
  contentType: 'text/plain',
  contentEncoding: 'utf-8',
  data: Uint8List(0),
  headers: const {'Cache-Control': 'no-store'},
  statusCode: 403,
  reasonPhrase: 'Forbidden',
);

@visibleForTesting
Future<void> clearAnimekoWebViewTaskStorage(
  InAppWebViewController controller, {
  bool skipJavaScript = false,
  bool skipGlobal = false,
  bool Function()? shouldContinue,
  Duration? javaScriptTimeout,
}) async {
  if (shouldContinue?.call() == false) return;
  if (!skipJavaScript) {
    try {
      final script = controller.callAsyncJavaScript(
        functionBody: '''
        try { localStorage.clear(); } catch (_) {}
        try { sessionStorage.clear(); } catch (_) {}
        try {
          if (indexedDB.databases) {
            const databases = await indexedDB.databases();
            await Promise.all(databases.map((db) => db.name && new Promise(
              (resolve) => {
                const request = indexedDB.deleteDatabase(db.name);
                request.onsuccess = request.onerror = request.onblocked = resolve;
              }
            )));
          }
        } catch (_) {}
        try {
          if (navigator.serviceWorker) {
            const registrations = await navigator.serviceWorker.getRegistrations();
            await Promise.all(registrations.map((registration) => registration.unregister()));
          }
        } catch (_) {}
        return true;
      ''',
      );
      if (javaScriptTimeout == null) {
        await script;
      } else {
        // Bound renderer JS only. Global clear calls below retain the queue lease
        // until acknowledged, so a late global clear cannot hit the next task.
        await script.timeout(javaScriptTimeout);
      }
    } catch (_) {}
  }
  if (skipGlobal || shouldContinue?.call() == false) return;
  try {
    await WebStorageManager.instance().deleteAllData();
  } catch (_) {}
  if (shouldContinue?.call() == false) return;
  try {
    await CookieManager.instance().deleteAllCookies();
  } catch (_) {}
  if (shouldContinue?.call() == false) return;
  try {
    await InAppWebViewController.clearAllCache(includeDiskFiles: true);
  } catch (_) {}
}

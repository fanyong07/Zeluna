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

  Future<void> _queue = Future<void>.value();
  Future<InAppWebViewController?>? _initialization;
  HeadlessInAppWebView? _webView;
  InAppWebViewController? _controller;
  _WindowsSniffSession? _activeSession;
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
    final operation = _queue.then((_) => _sniffSerial(request));
    _queue = operation.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return operation;
  }

  Future<AnimekoWebViewSniffResult?> _sniffSerial(
    AnimekoWebViewSniffRequest request,
  ) async {
    if (request.cancellationToken?.isCancelled == true) return null;
    final controller = await _ensureController(request);
    if (controller == null) return null;

    final session = _WindowsSniffSession(request, controller);
    final unlink = request.cancellationToken?.register(() {
      if (!session.result.isCompleted) session.result.complete(null);
    });
    try {
      if (!await session.network.allows(
        request.pageUrl.toString(),
        RuleUrlPurpose.page,
      )) {
        return null;
      }
      // A failed blank reset retains the native controller. Its permissions
      // belong to the previous rule until this task reapplies and confirms them.
      // Round-trip the existing settings: a JS-only settings object would reset
      // the Windows plugin's other flags, including navigation interception.
      final settings = await controller.getSettings();
      if (settings == null) return null;
      settings.javaScriptEnabled = request.manifest.javascript;
      await controller.setSettings(settings: settings);
      final appliedSettings = await controller.getSettings();
      if (appliedSettings?.javaScriptEnabled != request.manifest.javascript) {
        return null;
      }
      _activeSession = session;
      await clearAnimekoWebViewTaskStorage(controller);
      await session.seedCookies();
      session.startTimeout();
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
      unlink?.call();
      session.cancel();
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
    final webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
      initialSettings: InAppWebViewSettings(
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
      ),
      onWebViewCreated: (controller) {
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
      shouldOverrideUrlLoading: (_, action) => _trackCallback(() async {
        final session = _activeSession;
        if (session == null) return NavigationActionPolicy.CANCEL;
        final url = action.request.url?.toString();
        final isMainFrame = action.isForMainFrame;
        final isFollowedIframe =
            url != null && session.isFollowedIframeUrl(url);
        final allowed = isMainFrame && !isFollowedIframe
            ? await session.network.allows(url, RuleUrlPurpose.page)
            : await session.network.allowsSubresource(
                url,
                allowInlineData: false,
              );
        if (!allowed || !identical(_activeSession, session)) {
          return NavigationActionPolicy.CANCEL;
        }
        session.inspect(url);
        return NavigationActionPolicy.ALLOW;
      }),
      shouldInterceptRequest: (_, resource) => _trackCallback(() async {
        final session = _activeSession;
        if (session == null ||
            !await session.network.allowsSubresource(resource.url.toString()) ||
            !identical(_activeSession, session)) {
          return _blockedWebResourceResponse();
        }
        session.inspect(resource.url.toString());
        return null;
      }),
      shouldInterceptAjaxRequest: (_, ajax) => _trackCallback(() async {
        final session = _activeSession;
        if (session == null ||
            !await session.network.allowsSubresource(ajax.url?.toString()) ||
            !identical(_activeSession, session)) {
          ajax.action = AjaxRequestAction.ABORT;
          return ajax;
        }
        session.inspect(ajax.url?.toString());
        ajax.action = AjaxRequestAction.PROCEED;
        return ajax;
      }),
      onAjaxReadyStateChange: (_, ajax) => _trackCallback(() async {
        final session = _activeSession;
        if (session != null) {
          final responseUrl =
              ajax.responseURL?.toString() ?? ajax.url?.toString();
          session.inspect(responseUrl);
          session.inspectDynamic(ajax.responseText, baseUrl: responseUrl);
          session.inspectDynamic(ajax.response, baseUrl: responseUrl);
        }
        return AjaxRequestAction.PROCEED;
      }),
      shouldInterceptFetchRequest: (_, fetch) => _trackCallback(() async {
        final session = _activeSession;
        if (session == null ||
            !await session.network.allowsSubresource(fetch.url?.toString()) ||
            !identical(_activeSession, session)) {
          fetch.action = FetchRequestAction.ABORT;
          return fetch;
        }
        session.inspect(fetch.url?.toString());
        fetch.action = FetchRequestAction.PROCEED;
        return fetch;
      }),
      onLoadStop: (controller, url) async {
        if (url?.toString() == 'about:blank') {
          final blankPageLoaded = _blankPageLoaded;
          if (blankPageLoaded != null && !blankPageLoaded.isCompleted) {
            blankPageLoaded.complete();
          }
          return;
        }
        final session = _activeSession;
        if (session == null) return;
        final currentUrl = url?.toString();
        session.inspect(currentUrl);
        if (identical(session, _activeSession)) {
          session.onPageLoaded(currentUrl);
        }
      },
    );
    _webView = webView;
    try {
      await webView.run();
      return await created.future.timeout(const Duration(seconds: 10));
    } catch (_) {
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
      return;
    }
    _webView = null;
    _controller = null;
    _initialization = null;
    // The vendored plugin performs the native erase on the next Win32 message.
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

class _WindowsSniffSession {
  _WindowsSniffSession(this.request, this.controller)
    : network = _SniffNetworkPolicy(request);

  final AnimekoWebViewSniffRequest request;
  final InAppWebViewController controller;
  final _SniffNetworkPolicy network;
  final result = Completer<AnimekoWebViewSniffResult?>();
  Timer? timeoutTimer;
  Timer? nestedSettleTimer;
  Timer? pollTimer;
  Timer? iframeFollowTimer;
  String? nestedUrl;
  String? followedIframeUrl;
  final Set<String> _inspectedDomUrls = <String>{};
  bool _iframeFollowScheduled = false;

  bool isFollowedIframeUrl(String url) =>
      _isSameFollowedIframeOrigin(url, followedIframeUrl);

  void onPageLoaded(String? currentUrl) {
    if (result.isCompleted || request.cancellationToken?.isCancelled == true) {
      return;
    }
    unawaited(_pollDomResources(currentUrl));
    pollTimer?.cancel();
    var ticks = 0;
    pollTimer = Timer.periodic(const Duration(milliseconds: 600), (timer) {
      ticks++;
      if (result.isCompleted ||
          request.cancellationToken?.isCancelled == true ||
          ticks > 10) {
        timer.cancel();
        return;
      }
      unawaited(_pollDomResources(currentUrl));
    });
  }

  Future<void> _pollDomResources(String? currentUrl) async {
    if (result.isCompleted || request.cancellationToken?.isCancelled == true) {
      return;
    }
    try {
      final raw = await controller.evaluateJavascript(
        source: _domResourceCollectorJs,
      );
      if (result.isCompleted ||
          request.cancellationToken?.isCancelled == true) {
        return;
      }
      if (raw is! String || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final urls = decoded['urls'];
      if (urls is List) {
        for (final entry in urls) {
          if (result.isCompleted) return;
          final text = entry?.toString().trim() ?? '';
          if (text.isNotEmpty && _inspectedDomUrls.add(text)) {
            await inspect(text, baseUrl: currentUrl);
          }
        }
      }
      if (result.isCompleted || _iframeFollowScheduled) return;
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
            () => unawaited(_followPlayerIframe(candidate)),
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _followPlayerIframe(String iframeUrl) async {
    if (result.isCompleted || request.cancellationToken?.isCancelled == true) {
      return;
    }
    if (!await network.allowsSubresource(iframeUrl, allowInlineData: false)) {
      return;
    }
    if (result.isCompleted || request.cancellationToken?.isCancelled == true) {
      return;
    }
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

  void startTimeout() {
    timeoutTimer = Timer(
      request.timeout,
      () => unawaited(finish(nested: nestedUrl)),
    );
  }

  Future<void> seedCookies() async {
    final cookieHeader = _headerValue(
      filterRuleRequestHeaders(request.headers, request.manifest),
      'cookie',
    );
    if (cookieHeader.isEmpty) return;
    for (final pair in cookieHeader.split(';')) {
      final separator = pair.indexOf('=');
      if (separator <= 0) continue;
      final name = pair.substring(0, separator).trim();
      final value = pair.substring(separator + 1).trim();
      if (name.isEmpty) continue;
      await CookieManager.instance().setCookie(
        url: WebUri(request.pageUrl.toString()),
        name: name,
        value: value,
        webViewController: controller,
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
        webViewController: controller,
      );
      return cookies
          .map((cookie) => '${cookie.name}=${cookie.value}')
          .join('; ');
    } catch (_) {
      return '';
    }
  }

  Future<void> finish({String? videoUrl, String? nested}) async {
    if (result.isCompleted) return;
    nestedSettleTimer?.cancel();
    final cookieHeader = await readCookies();
    if (result.isCompleted) return;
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
    if (candidate.isEmpty || result.isCompleted) return;
    final base = baseUrl?.trim().isNotEmpty == true
        ? baseUrl!.trim()
        : request.pageUrl.toString();
    final video = await request.matchVideo(candidate, base);
    if (result.isCompleted || request.cancellationToken?.isCancelled == true) {
      return;
    }
    if (video != null &&
        video.trim().isNotEmpty &&
        network.allowsDeclared(video.trim(), RuleUrlPurpose.media)) {
      unawaited(finish(videoUrl: video.trim()));
      return;
    }
    final nested = await request.matchNested(candidate, base);
    if (result.isCompleted ||
        request.cancellationToken?.isCancelled == true ||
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
    if (value == null) return;
    if (value is String) {
      inspect(value, baseUrl: baseUrl);
      return;
    }
    try {
      inspect(jsonEncode(value), baseUrl: baseUrl);
    } catch (_) {}
  }

  void cancel() {
    timeoutTimer?.cancel();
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

/// Exercises the real Android plugin channels on desktop unit-test hosts.
@visibleForTesting
AnimekoWebViewSniffer createAndroidAnimekoWebViewSnifferForTesting() =>
    _NativeAnimekoWebViewSniffer(androidHost: true);

class _NativeAnimekoWebViewSniffer implements AnimekoWebViewSniffer {
  _NativeAnimekoWebViewSniffer({bool? androidHost})
    : _androidHost = androidHost ?? Platform.isAndroid;

  // Android CookieManager/WebStorage are process-wide, not per sniffer instance.
  static final _tasks = AndroidWebViewTaskQueue();
  final bool _androidHost;

  @override
  bool get supported => _androidHost;

  @override
  Future<AnimekoWebViewSniffResult?> sniff(
    AnimekoWebViewSniffRequest request,
  ) async {
    if (!supported || !request.manifest.webViewSniffing) return null;
    final lease = await _tasks.acquire(
      timeout: request.timeout,
      cancellationToken: request.cancellationToken,
    );
    if (lease == null) return null;
    final cancelled = Completer<AnimekoWebViewSniffResult?>();
    final unlink = lease.cancellation.register(() => cancelled.complete(null));
    // Cancelled callers return promptly. The lane stays occupied until native
    // run/setup/dispose acknowledge completion, so a late callback cannot clear
    // another task's storage or create a second active WebView.
    final operation = _sniffSerial(request, lease.cancellation).whenComplete(
      () {
        unlink();
        lease.release();
      },
    );
    return Future.any([operation, cancelled.future]);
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
    final result = Completer<AnimekoWebViewSniffResult?>();
    final unlink = cancellation.register(() {
      if (!result.isCompleted) result.complete(null);
    });
    HeadlessInAppWebView? webView;
    Future<void> setup = Future<void>.value();
    Timer? nestedSettleTimer;
    Timer? pollTimer;
    Timer? iframeFollowTimer;
    String? nestedUrl;
    String? followedIframeUrl;
    final inspectedDomUrls = <String>{};
    var iframeFollowScheduled = false;
    var closing = false;
    var rendererGone = false;
    bool active() =>
        !closing &&
        !rendererGone &&
        !result.isCompleted &&
        !cancellation.isCancelled;

    Future<String> readCookies() async {
      if (request.manifest.cookiePolicy != RuleCookiePolicy.taskScoped) {
        return '';
      }
      try {
        final cookies = await CookieManager.instance().getCookies(
          url: WebUri(request.pageUrl.toString()),
          webViewController: webView?.webViewController,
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
      if (active()) {
        result.complete(
          AnimekoWebViewSniffResult(
            videoUrl: videoUrl,
            nestedUrl: nested,
            cookieHeader: cookieHeader,
          ),
        );
      }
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
      if (value == null) return;
      if (value is String) {
        inspect(value, baseUrl: baseUrl);
        return;
      }
      try {
        inspect(jsonEncode(value), baseUrl: baseUrl);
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
          webViewController: webView?.webViewController,
        );
      }
    }

    try {
      webView = HeadlessInAppWebView(
        initialUrlRequest: URLRequest(url: WebUri('about:blank')),
        initialSettings: InAppWebViewSettings(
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
          userAgent: _headerValue(
            filterRuleRequestHeaders(request.headers, request.manifest),
            'user-agent',
          ),
          isInspectable: kDebugMode,
          useOnRenderProcessGone: true,
        ),
        onWebViewCreated: (controller) {
          if (!active()) return;
          setup = () async {
            try {
              // This controller starts at about:blank; there is no task JS
              // storage to clear yet. Global APIs are protected by the lease.
              await clearAnimekoWebViewTaskStorage(
                controller,
                skipJavaScript: true,
                shouldContinue: active,
              );
              if (!active()) return;
              await seedCookies();
              if (!active()) return;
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
              if (!result.isCompleted) result.complete(null);
            }
          }();
        },
        onRenderProcessGone: (_, _) {
          rendererGone = true;
          // End the caller immediately even if an initialization channel reply
          // is still pending; teardown keeps ownership of the queue lease.
          cancellation.cancel();
          if (!result.isCompleted) result.complete(null);
        },
        onLoadStart: (_, url) => inspect(url?.toString()),
        onLoadResource: (_, resource) => inspect(resource.url.toString()),
        onDownloadStartRequest: (_, _) {},
        onCreateWindow: (_, _) async => false,
        onPermissionRequest: (_, request) async => PermissionResponse(
          resources: request.resources,
          action: PermissionResponseAction.DENY,
        ),
        onUpdateVisitedHistory: (_, url, _) => inspect(url?.toString()),
        shouldOverrideUrlLoading: (_, action) async {
          final url = action.request.url?.toString();
          final isMainFrame = action.isForMainFrame;
          final isFollowedIframe =
              url != null &&
              _isSameFollowedIframeOrigin(url, followedIframeUrl);
          final allowed = isMainFrame && !isFollowedIframe
              ? await network.allows(url, RuleUrlPurpose.page)
              : await network.allowsSubresource(url, allowInlineData: false);
          if (!active() || !allowed || !active()) {
            return NavigationActionPolicy.CANCEL;
          }
          inspect(url);
          return NavigationActionPolicy.ALLOW;
        },
        shouldInterceptRequest: (_, resource) async {
          if (!active() ||
              !await network.allowsSubresource(resource.url.toString()) ||
              !active()) {
            return _blockedWebResourceResponse();
          }
          inspect(resource.url.toString());
          return null;
        },
        shouldInterceptAjaxRequest: (_, ajax) async {
          if (!active() ||
              !await network.allowsSubresource(ajax.url?.toString()) ||
              !active()) {
            ajax.action = AjaxRequestAction.ABORT;
            return ajax;
          }
          inspect(ajax.url?.toString());
          ajax.action = AjaxRequestAction.PROCEED;
          return ajax;
        },
        onAjaxReadyStateChange: (_, ajax) async {
          final responseUrl =
              ajax.responseURL?.toString() ?? ajax.url?.toString();
          inspect(responseUrl);
          inspectDynamic(ajax.responseText, baseUrl: responseUrl);
          inspectDynamic(ajax.response, baseUrl: responseUrl);
          return AjaxRequestAction.PROCEED;
        },
        shouldInterceptFetchRequest: (_, fetch) async {
          if (!active() ||
              !await network.allowsSubresource(fetch.url?.toString()) ||
              !active()) {
            fetch.action = FetchRequestAction.ABORT;
            return fetch;
          }
          inspect(fetch.url?.toString());
          fetch.action = FetchRequestAction.PROCEED;
          return fetch;
        },
        onLoadStop: (controller, url) async {
          if (!active()) return;
          final currentUrl = url?.toString();
          inspect(currentUrl);
          Future<void> followPlayerIframe(String iframeUrl) async {
            if (!active()) return;
            if (!await network.allowsSubresource(
              iframeUrl,
              allowInlineData: false,
            )) {
              return;
            }
            if (!active()) return;
            followedIframeUrl = iframeUrl;
            final headers = <String, String>{
              'Referer': request.pageUrl.toString(),
            };
            final ua = _headerValue(
              filterRuleRequestHeaders(request.headers, request.manifest),
              'user-agent',
            );
            if (ua.isNotEmpty) headers['User-Agent'] = ua;
            try {
              await controller.loadUrl(
                urlRequest: URLRequest(
                  url: WebUri(iframeUrl),
                  headers: headers,
                ),
              );
            } catch (_) {}
          }

          Future<void> pollDom() async {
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
                  if (text.isNotEmpty && inspectedDomUrls.add(text)) {
                    await inspect(text, baseUrl: currentUrl);
                  }
                }
              }
              if (!active() || iframeFollowScheduled) return;
              final iframes = decoded['iframes'];
              if (iframes is List && iframes.isNotEmpty) {
                final candidate = _pickCrossOriginPlayerIframe(
                  iframes.map((e) => e?.toString() ?? ''),
                  request.pageUrl,
                );
                if (candidate != null) {
                  iframeFollowScheduled = true;
                  iframeFollowTimer = Timer(
                    const Duration(milliseconds: 800),
                    () => unawaited(followPlayerIframe(candidate)),
                  );
                }
              }
            } catch (_) {}
          }

          unawaited(pollDom());
          pollTimer?.cancel();
          var ticks = 0;
          pollTimer = Timer.periodic(const Duration(milliseconds: 600), (
            timer,
          ) {
            ticks++;
            if (!active() || ticks > 10) {
              timer.cancel();
              return;
            }
            unawaited(pollDom());
          });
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
      return await result.future;
    } catch (_) {
      return null;
    } finally {
      closing = true;
      unlink();
      nestedSettleTimer?.cancel();
      pollTimer?.cancel();
      iframeFollowTimer?.cancel();
      // run must settle before dispose: Android's plugin ignores dispose while
      // its native creation acknowledgement is still pending. Dispose even if
      // setup is waiting on a callback; then drain setup before releasing the
      // process-wide storage lease. Every continuation checks active().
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

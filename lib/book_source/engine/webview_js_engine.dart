// [book-source] JS engine backed by a headless InAppWebView.
// Runs the source jsLib + script with Legado-style globals:
//   result, baseUrl, key, page, java.toast, java.startBrowserAwait,
//   source.getLoginInfo() (JSON string, from SharedPreferences or context).
// Incremental compat (added without changing existing semantics):
//   java.ajax / java.ajaxAll / java.connect via two-pass execution: the JS
//   side throws a marker on cache miss, Dart fetches through SourceHttp
//   (source headers/cookies) and re-runs the script with the body cached.
//   java.get/put, source.get/put/getVariable/putVariable/getKey/getTag,
//   cookie.getCookie/setCookie, cache.get/put, book/chapter variables,
//   persisted per source in SharedPreferences. Unknown java/source/etc.
//   members fall back to a no-op function instead of undefined errors.
import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../network/source_http.dart';
import 'analyze_url.dart';
import 'js_engine.dart';

class WebViewJsEngine implements JsEngine {
  WebViewJsEngine({this.onToast, this.onStartBrowser, SourceHttp? http})
      : http = http ?? SourceHttp();

  final void Function(String message)? onToast;
  final Future<void> Function(String url, String title)? onStartBrowser;

  /// Used by java.ajax; share the SourceService instance so cookies and
  /// throttling are common (see book_source_scope).
  final SourceHttp http;

  HeadlessInAppWebView? _webView;
  InAppWebViewController? _controller;
  Future<void>? _starting;
  Future<void> _queue = Future.value();

  static String loginInfoKey(String sourceUrl) =>
      'book_source_login_$sourceUrl';

  static String _varsKey(String sourceUrl) => 'book_source_vars_$sourceUrl';

  /// Per-source variable store, shared across engine instances:
  /// {java:{}, source:{}, cache:{}, book:{}, chapter:{}, cookie:{host:str}}
  static final Map<String, Map<String, dynamic>> _stores = {};

  Future<Map<String, dynamic>> _loadStore(String sourceUrl) async {
    final cached = _stores[sourceUrl];
    if (cached != null) return cached;
    var store = <String, dynamic>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_varsKey(sourceUrl));
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          store = decoded.map((k, v) => MapEntry('$k', v));
        }
      }
    } catch (_) {}
    return _stores[sourceUrl] = store;
  }

  Future<void> _saveStore(String sourceUrl, Map<String, dynamic> store,
      String beforeJson) async {
    final afterJson = jsonEncode(store);
    if (afterJson == beforeJson) return;
    _stores[sourceUrl] = store;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_varsKey(sourceUrl), afterJson);
    } catch (_) {}
  }

  Future<void> _ensureStarted() {
    if (_controller != null) return Future.value();
    return _starting ??= () async {
      final ready = Completer<void>();
      _webView = HeadlessInAppWebView(
        initialData: InAppWebViewInitialData(
            data: '<html><head><meta charset="utf-8"></head><body></body></html>'),
        initialSettings: InAppWebViewSettings(javaScriptEnabled: true),
        onWebViewCreated: (controller) {
          _controller = controller;
          controller.addJavaScriptHandler(
            handlerName: 'wanxToast',
            callback: (args) {
              if (args.isNotEmpty) onToast?.call('${args.first}');
              return null;
            },
          );
          controller.addJavaScriptHandler(
            handlerName: 'wanxStartBrowser',
            callback: (args) async {
              final url = args.isNotEmpty ? '${args.first}' : '';
              final title = args.length > 1 ? '${args[1]}' : '';
              if (onStartBrowser != null) {
                await onStartBrowser!(url, title);
              } else if (url.isNotEmpty) {
                await launchUrl(Uri.parse(url),
                    mode: LaunchMode.externalApplication);
              }
              return '';
            },
          );
        },
        onLoadStop: (controller, url) {
          if (!ready.isCompleted) ready.complete();
        },
      );
      await _webView!.run();
      await ready.future.timeout(const Duration(seconds: 15),
          onTimeout: () {});
    }();
  }

  @override
  Future<String> eval(String script, JsContext context) {
    final run = _queue.then((_) => _evalNow(script, context));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<String> _evalNow(String script, JsContext context) async {
    await _ensureStarted();
    final controller = _controller;
    if (controller == null) {
      throw const JsNotSupported('WebView JS 引擎启动失败');
    }
    var loginInfo = context.loginInfo;
    if (loginInfo.isEmpty) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(loginInfoKey(context.source.bookSourceUrl));
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            loginInfo =
                decoded.map((k, v) => MapEntry('$k', '${v ?? ''}'));
          }
        } catch (_) {}
      }
    }
    final sourceUrl = context.source.bookSourceUrl;
    final store = await _loadStore(sourceUrl);
    final storeBefore = jsonEncode(store);
    // Bodies fetched for java.ajax during this eval, keyed by request JSON.
    final ajaxCache = <String, String>{};
    // URLs already shown in the in-app browser during this eval.
    final browserDone = <String>{};

    // Two-pass: a cache miss aborts the script with a marker; fetch the
    // missing bodies, then re-run. Scripts are expected to be idempotent
    // up to the ajax call (same assumption as other two-pass engines).
    for (var pass = 0; pass < 12; pass++) {
      final wrapped = _wrap(script, context,
          loginInfo: loginInfo,
          store: store,
          ajaxCache: ajaxCache,
          browserDone: browserDone);
      final raw = await controller
          .evaluateJavascript(source: wrapped)
          .timeout(const Duration(seconds: 30));
      if (raw == null) return '';
      var text = raw.toString();
      // Android may return the JS string JSON-quoted.
      if (text.startsWith('"') && text.endsWith('"')) {
        try {
          text = jsonDecode(text) as String;
        } catch (_) {}
      }
      Map<dynamic, dynamic>? decoded;
      try {
        final d = jsonDecode(text);
        if (d is Map) decoded = d;
      } catch (_) {}
      if (decoded == null) return text;

      // Persist variable/cookie writes from this pass, even when the
      // script then aborted on an ajax miss or an error.
      final newStore = decoded['store'];
      if (newStore is Map) {
        store
          ..clear()
          ..addAll(newStore.map((k, v) => MapEntry('$k', v)));
        _applyCookies(store);
      }

      if (decoded['ok'] == true) {
        await _saveStore(sourceUrl, store, storeBefore);
        return '${decoded['value'] ?? ''}';
      }
      final browser = decoded['browser'];
      if (browser is Map) {
        final url = '${browser['url'] ?? ''}';
        final title = '${browser['title'] ?? ''}';
        if (url.isNotEmpty && browserDone.add(url)) {
          if (onStartBrowser != null) {
            // In-app WebView login page; it syncs cookies into http.
            await onStartBrowser!(url, title);
          } else {
            // No UI callback registered: previous external behaviour.
            await launchUrl(Uri.parse(url),
                mode: LaunchMode.externalApplication);
          }
          await _syncLoginState(context, store, url);
        }
        continue;
      }
      final missing = decoded['ajax'];
      if (missing is List && missing.isNotEmpty) {
        for (final req in missing) {
          if (req is! Map) continue;
          final cacheKey = '${req['key'] ?? ''}';
          if (cacheKey.isEmpty || ajaxCache.containsKey(cacheKey)) continue;
          ajaxCache[cacheKey] = await _fetchAjax(context, req);
        }
        continue;
      }
      await _saveStore(sourceUrl, store, storeBefore);
      throw JsNotSupported('JS 执行失败: ${decoded['error']}');
    }
    await _saveStore(sourceUrl, store, storeBefore);
    throw const JsNotSupported('JS 执行失败: java.ajax 请求次数过多');
  }

  /// After an in-app browser login: mirror the synced cookies into the
  /// JS store (cookie.getCookie) and the saved login info
  /// (source.getLoginInfo), preserving existing login-info keys.
  Future<void> _syncLoginState(
      JsContext context, Map<String, dynamic> store, String url) async {
    final cookie = http.cookieString(url);
    if (cookie.isEmpty) return;
    final host = Uri.tryParse(url)?.host ?? '';
    final cookies = store['cookie'] is Map
        ? (store['cookie'] as Map).map((k, v) => MapEntry('$k', v))
        : <String, dynamic>{};
    if (host.isNotEmpty) cookies[host] = cookie;
    store['cookie'] = cookies;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = loginInfoKey(context.source.bookSourceUrl);
      final info = <String, String>{};
      final raw = prefs.getString(key);
      if (raw != null) {
        try {
          (jsonDecode(raw) as Map)
              .forEach((k, v) => info['$k'] = '${v ?? ''}');
        } catch (_) {}
      }
      info['cookie'] = cookie;
      await prefs.setString(key, jsonEncode(info));
    } catch (_) {}
  }

  void _applyCookies(Map<String, dynamic> store) {
    final cookies = store['cookie'];
    if (cookies is Map) {
      cookies.forEach((host, value) {
        http.setCookieString('$host', '${value ?? ''}');
      });
    }
  }

  /// Fetch one java.ajax request through SourceHttp (source headers and
  /// cookie jar apply). [req] is {key, url, options} from the JS side;
  /// url may carry a Legado ,{options} suffix, options may override it.
  Future<String> _fetchAjax(JsContext context, Map<dynamic, dynamic> req) async {
    final source = context.source;
    final baseUrl = context.baseUrl ?? source.bookSourceUrl;
    var analyzed = AnalyzeUrl.parse(
      '${req['url'] ?? ''}',
      key: '${context.variables['key'] ?? ''}',
      page: context.variables['page'] is int
          ? context.variables['page'] as int
          : 1,
      baseUrl: baseUrl,
    );
    final options = req['options'];
    if (options is Map && options.isNotEmpty) {
      final headers = {...analyzed.headers};
      final rawHeaders = options['headers'];
      if (rawHeaders is Map) {
        rawHeaders.forEach((k, v) => headers['$k'] = '$v');
      }
      analyzed = AnalyzedUrl(
        url: analyzed.url,
        method:
            (options['method']?.toString() ?? analyzed.method).toUpperCase(),
        headers: headers,
        body: options['body']?.toString() ?? analyzed.body,
        charset: options['charset']?.toString() ?? analyzed.charset,
        webView: analyzed.webView,
      );
    }
    // Cookies set from JS should be sent even when the source's cookie
    // jar toggle is off (SourceHttp only adds them when it is on).
    final cookie = http.cookieString(analyzed.url);
    if (cookie.isNotEmpty &&
        !analyzed.headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
      analyzed = AnalyzedUrl(
        url: analyzed.url,
        method: analyzed.method,
        headers: {...analyzed.headers, 'Cookie': cookie},
        body: analyzed.body,
        charset: analyzed.charset,
        webView: analyzed.webView,
      );
    }
    try {
      final resp = await http.fetch(source, analyzed);
      return resp.bodyText;
    } catch (e) {
      throw JsNotSupported('java.ajax 请求失败(${analyzed.url}): $e');
    }
  }

  String _wrap(
    String script,
    JsContext context, {
    required Map<String, String> loginInfo,
    required Map<String, dynamic> store,
    required Map<String, String> ajaxCache,
    required Set<String> browserDone,
  }) {
    final loginJson = jsonEncode(loginInfo);
    // Cookie snapshot: live jar merged under JS-set cookies.
    final cookieSnapshot = <String, String>{...http.allCookieStrings()};
    final storedCookies = store['cookie'];
    if (storedCookies is Map) {
      storedCookies.forEach((k, v) {
        final s = '${v ?? ''}';
        if (s.isNotEmpty) cookieSnapshot['$k'] = s;
      });
    }
    return '''
(function(){
  var result = ${jsonEncode(context.result ?? '')};
  var baseUrl = ${jsonEncode(context.baseUrl ?? context.source.bookSourceUrl)};
  var src = baseUrl;
  var key = ${jsonEncode(context.variables['key'] ?? '')};
  var page = ${context.variables['page'] ?? 1};
  var __loginInfo = ${jsonEncode(loginJson)};
  var __store = ${jsonEncode(store)};
  var __ajaxCache = ${jsonEncode(ajaxCache)};
  var __browserDone = ${jsonEncode(browserDone.toList())};
  var __cookies = ${jsonEncode(cookieSnapshot)};
  function __ns(name){ if (!__store[name] || typeof __store[name] !== 'object') __store[name] = {}; return __store[name]; }
  function __get(ns, k){ var v = __ns(ns)[String(k)]; return v == null ? '' : v; }
  function __put(ns, k, v){ __ns(ns)[String(k)] = v == null ? '' : (typeof v === 'object' ? JSON.stringify(v) : String(v)); return v; }
  function __host(url){ var m = String(url || '').match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/([^\\/?#]+)/); return m ? m[1] : String(url || ''); }
  function __ajaxKey(url, options){ return JSON.stringify([String(url), options == null ? null : options]); }
  function __ajaxBody(url, options){
    var k = __ajaxKey(url, options);
    if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) return __ajaxCache[k];
    throw {__wanxAjax: [{key: k, url: String(url), options: options == null ? null : options}]};
  }
  function __response(body, url){
    return {
      body: function(){ return body; },
      code: function(){ return 200; },
      headers: function(){ return {}; },
      url: function(){ return String(url || ''); },
      toString: function(){ return body; }
    };
  }
  function __fallback(obj){
    if (typeof Proxy === 'undefined') return obj;
    return new Proxy(obj, {
      get: function(target, prop){
        if (prop in target) return target[prop];
        if (prop === 'then' || typeof prop === 'symbol') return undefined;
        return function(){ return ''; };
      }
    });
  }
  var java = __fallback({
    toast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    longToast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    startBrowserAwait: function(url, title){
      url = String(url);
      if (__browserDone.indexOf(url) >= 0) return '';
      throw {__wanxBrowser: {url: url, title: String(title || '')}};
    },
    startBrowser: function(url, title){
      return java.startBrowserAwait(url, title);
    },
    ajax: function(url, options){
      if (typeof options === 'string') { try { options = JSON.parse(options); } catch (e) {} }
      return __ajaxBody(url, options);
    },
    ajaxAll: function(urls){
      var missing = [], out = [];
      for (var i = 0; i < urls.length; i++) {
        var k = __ajaxKey(urls[i], null);
        if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) {
          out.push(__response(__ajaxCache[k], urls[i]));
        } else {
          missing.push({key: k, url: String(urls[i]), options: null});
          out.push(null);
        }
      }
      if (missing.length) throw {__wanxAjax: missing};
      return out;
    },
    connect: function(url, options){
      if (typeof options === 'string') { try { options = JSON.parse(options); } catch (e) {} }
      return __response(__ajaxBody(url, options), url);
    },
    get: function(k){ return __get('java', k); },
    put: function(k, v){ return __put('java', k, v); },
    getVariable: function(k){ return __get('java', k); },
    putVariable: function(k, v){ return __put('java', k, v); },
    getCookie: function(url, k){
      var s = __cookies[__host(url)] || __get('cookie', __host(url)) || '';
      if (!k) return s;
      var parts = String(s).split(';');
      for (var i = 0; i < parts.length; i++) {
        var p = parts[i].split('=');
        if (p[0].trim() === String(k)) return p.slice(1).join('=').trim();
      }
      return '';
    },
    setCookie: function(url, cookie){ __put('cookie', __host(url), cookie); __cookies[__host(url)] = String(cookie); },
    base64Encode: function(s){ return btoa(unescape(encodeURIComponent(String(s)))); },
    base64Decode: function(s){ return decodeURIComponent(escape(atob(String(s)))); },
    encodeURI: function(s){ return encodeURIComponent(String(s)); },
    randomUUID: function(){ return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c){ var r = Math.random() * 16 | 0; return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16); }); },
    getWebViewUA: function(){ return navigator.userAgent; },
    htmlFormat: function(s){ return String(s).replace(/<br\\s*\\/?>/gi, '\\n').replace(/<[^>]+>/g, ''); },
    timeFormat: function(t){ var d = new Date(Number(t)); return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate() + ' ' + d.getHours() + ':' + d.getMinutes() + ':' + d.getSeconds(); },
    log: function(){}
  });
  var source = __fallback({
    getLoginInfo: function(){ return __loginInfo; },
    getLoginInfoMap: function(){ try { return JSON.parse(__loginInfo); } catch (e) { return {}; } },
    getVariable: function(k){ return k == null ? __get('source', '') : __get('source', k); },
    putVariable: function(k, v){ if (v === undefined) return __put('source', '', k); return __put('source', k, v); },
    get: function(k){ return __get('source', k); },
    put: function(k, v){ return __put('source', k, v); },
    getKey: function(){ return ${jsonEncode(context.source.bookSourceUrl)}; },
    getTag: function(){ return ${jsonEncode(context.source.bookSourceName)}; },
    bookSourceUrl: ${jsonEncode(context.source.bookSourceUrl)},
    bookSourceName: ${jsonEncode(context.source.bookSourceName)}
  });
  var cookie = __fallback({
    getCookie: function(url){ return java.getCookie(url); },
    setCookie: function(url, c){ java.setCookie(url, c); },
    removeCookie: function(url){ __put('cookie', __host(url), ''); delete __cookies[__host(url)]; },
    get: function(url, k){ return java.getCookie(url, k); },
    put: function(url, c){ java.setCookie(url, c); }
  });
  var cache = __fallback({
    get: function(k){ return __get('cache', k); },
    put: function(k, v){ return __put('cache', k, v); },
    delete: function(k){ delete __ns('cache')[String(k)]; }
  });
  var book = __fallback({
    name: '', author: '',
    getVariable: function(k){ return __get('book', k); },
    putVariable: function(k, v){ return __put('book', k, v); },
    get: function(k){ return __get('book', k); },
    put: function(k, v){ return __put('book', k, v); }
  });
  var chapter = __fallback({
    title: '', url: baseUrl,
    getVariable: function(k){ return __get('chapter', k); },
    putVariable: function(k, v){ return __put('chapter', k, v); },
    get: function(k){ return __get('chapter', k); },
    put: function(k, v){ return __put('chapter', k, v); }
  });
  try {
    ${context.source.jsLib}
    var __script = ${jsonEncode(script)};
    var __out;
    try {
      __out = eval(__script);
    } catch (e) {
      // Top-level `return` in the script: retry function-wrapped.
      // (A plain /return/ test would misfire on nested callbacks.)
      if (e instanceof SyntaxError && /\\breturn\\b/.test(__script)) {
        __out = eval('(function(){' + __script + '})()');
      } else {
        throw e;
      }
    }
    var __value = __out == null ? ''
        : (typeof __out === 'object' ? JSON.stringify(__out) : String(__out));
    return JSON.stringify({ok: true, value: __value, store: __store});
  } catch (e) {
    if (e && e.__wanxAjax) {
      return JSON.stringify({ok: false, ajax: e.__wanxAjax, store: __store});
    }
    if (e && e.__wanxBrowser) {
      return JSON.stringify({ok: false, browser: e.__wanxBrowser, store: __store});
    }
    return JSON.stringify({ok: false, error: String(e && e.message ? e.message : e), store: __store});
  }
})()
''';
  }
}

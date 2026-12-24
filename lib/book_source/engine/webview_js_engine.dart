// [book-source] JS engine backed by a headless InAppWebView.
// Runs the source jsLib + script with Legado-style globals:
//   result, baseUrl, key, page, java.toast, java.startBrowserAwait,
//   source.getLoginInfo() (JSON string, from SharedPreferences or context).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import 'js_engine.dart';

class WebViewJsEngine implements JsEngine {
  WebViewJsEngine({this.onToast, this.onStartBrowser});

  final void Function(String message)? onToast;
  final Future<void> Function(String url, String title)? onStartBrowser;

  HeadlessInAppWebView? _webView;
  InAppWebViewController? _controller;
  Future<void>? _starting;
  Future<void> _queue = Future.value();

  static String loginInfoKey(String sourceUrl) =>
      'book_source_login_$sourceUrl';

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
    final loginJson = jsonEncode(loginInfo);
    final wrapped = '''
(function(){
  var result = ${jsonEncode(context.result ?? '')};
  var baseUrl = ${jsonEncode(context.baseUrl ?? context.source.bookSourceUrl)};
  var key = ${jsonEncode(context.variables['key'] ?? '')};
  var page = ${context.variables['page'] ?? 1};
  var __loginInfo = ${jsonEncode(loginJson)};
  var java = {
    toast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    longToast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    startBrowserAwait: function(url, title){
      window.flutter_inappwebview.callHandler('wanxStartBrowser', String(url), String(title || ''));
      return '';
    },
    startBrowser: function(url, title){
      window.flutter_inappwebview.callHandler('wanxStartBrowser', String(url), String(title || ''));
    },
    ajax: function(){ throw new Error('java.ajax 暂不支持'); },
    getCookie: function(){ return ''; },
    log: function(){}
  };
  var source = {
    getLoginInfo: function(){ return __loginInfo; },
    getVariable: function(){ return ''; },
    putVariable: function(){},
    getKey: function(){ return ${jsonEncode(context.source.bookSourceUrl)}; }
  };
  var book = {};
  var chapter = {};
  try {
    ${context.source.jsLib}
    var __script = ${jsonEncode(script)};
    var __out = /\\breturn\\b/.test(__script)
        ? eval('(function(){' + __script + '})()')
        : eval(__script);
    return JSON.stringify({ok: true, value: __out == null ? '' : String(__out)});
  } catch (e) {
    return JSON.stringify({ok: false, error: String(e && e.message ? e.message : e)});
  }
})()
''';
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
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        if (decoded['ok'] == true) return '${decoded['value'] ?? ''}';
        throw JsNotSupported('JS 执行失败: ${decoded['error']}');
      }
    } on JsNotSupported {
      rethrow;
    } catch (_) {}
    return text;
  }
}

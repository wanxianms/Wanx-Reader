// [book-source] Fetch pipeline: search / explore / info / toc / content.
// JS-aware: @js rules, {{js}} URL templates, bodyJs response transform.
import 'dart:convert';

import 'package:dio/dio.dart';
import '../engine/analyze_rule.dart';
import '../engine/analyze_url.dart';
import '../engine/js_engine.dart';
import '../models/book_source.dart';
import '../models/source_book.dart';
import '../network/source_http.dart';

class SourceException implements Exception {
  final String sourceName, stage, message;
  const SourceException(this.sourceName, this.stage, this.message);
  @override
  String toString() => '[$sourceName/$stage] $message';
}

class SourceService {
  final SourceHttp http;
  final JsEngine jsEngine;
  SourceService({SourceHttp? http, this.jsEngine = const StubJsEngine()})
      : http = http ?? SourceHttp();

  JsContext _ctx(BookSource source,
          {String? result, String? baseUrl, String key = '', int page = 1}) =>
      JsContext(
        source: source,
        result: result,
        baseUrl: baseUrl,
        variables: {'key': key, 'page': page},
      );

  /// Evaluate one rule against [node], handling `base@js:script`,
  /// `@js:script` (result = raw content) and `<js>...</js>`.
  Future<String> getValue(
      BookSource source, AnalyzeRule node, String rule) async {
    rule = rule.trim();
    if (rule.isEmpty) return '';
    final jsIdx = rule.indexOf('@js:');
    if (jsIdx >= 0) {
      final base = rule.substring(0, jsIdx).trim();
      final script = rule.substring(jsIdx + 4).trim();
      final result = base.isEmpty ? node.content : node.getString(base);
      return jsEngine.eval(
          script, _ctx(source, result: result, baseUrl: node.baseUrl));
    }
    if (rule.contains('<js>')) {
      final m = RegExp(r'<js>(.*?)</js>', dotAll: true).firstMatch(rule);
      if (m != null) {
        final base = rule.replaceAll(m.group(0)!, '').trim();
        final result = base.isEmpty ? node.content : node.getString(base);
        return jsEngine.eval(
            m.group(1)!, _ctx(source, result: result, baseUrl: node.baseUrl));
      }
    }
    return node.getString(rule);
  }

  /// Fill remaining {{expr}} templates that AnalyzeUrl cannot handle
  /// (JS expressions like {{fqFilter(source.getLoginInfo())}}).
  Future<String> _fillJsTemplates(
      BookSource source, String text, String key, int page) async {
    final matches =
        RegExp(r'\{\{(.*?)\}\}', dotAll: true).allMatches(text).toList();
    var out = text;
    for (final m in matches) {
      final expr = m.group(1)!.trim();
      if (expr == 'key' ||
          expr == 'page' ||
          RegExp(r'^[\d\s+\-*/().page]+$').hasMatch(expr) ||
          expr.startsWith(r'$.')) {
        continue;
      }
      final value = await jsEngine.eval(
          expr, _ctx(source, key: key, page: page));
      out = out.replaceFirst(m.group(0)!, value);
    }
    return out;
  }

  Future<AnalyzeRule> _fetchRule(
      BookSource source, String urlRule, String stage,
      {String key = '', int page = 1, CancelToken? cancelToken}) async {
    try {
      var text = await _fillJsTemplates(source, urlRule, key, page);
      var analyzed = AnalyzeUrl.parse(text,
          key: key, page: page, baseUrl: source.bookSourceUrl);
      if (analyzed.needsJs) {
        final out = await jsEngine.eval(analyzed.jsScript!,
            _ctx(source, result: analyzed.url, key: key, page: page));
        text = await _fillJsTemplates(source, out, key, page);
        analyzed = AnalyzeUrl.parse(text,
            key: key, page: page, baseUrl: source.bookSourceUrl);
      }
      final resp = await http.fetch(source, analyzed, cancelToken: cancelToken);
      var body = resp.bodyText;
      final bodyJs = analyzed.bodyJs;
      if (bodyJs != null && bodyJs.isNotEmpty) {
        body = await jsEngine.eval(
            bodyJs, _ctx(source, result: body, baseUrl: resp.finalUrl));
      }
      return AnalyzeRule(body, baseUrl: resp.finalUrl);
    } on JsNotSupported {
      rethrow;
    } catch (e) {
      throw SourceException(source.bookSourceName, stage, '$e');
    }
  }

  Future<List<SearchBook>> _parseBookList(
      BookSource source, AnalyzeRule rule, SearchRule r) async {
    final books = <SearchBook>[];
    for (final node in rule.getElements(r.bookList)) {
      Future<String> g(String x) =>
          x.isEmpty ? Future.value('') : getValue(source, node, x);
      final name = await g(r.name);
      final bookUrl = await g(r.bookUrl);
      if (name.isEmpty || bookUrl.isEmpty) continue;
      books.add(SearchBook(
        name: name,
        author: await g(r.author),
        intro: await g(r.intro),
        kind: await g(r.kind),
        lastChapter: await g(r.lastChapter),
        coverUrl: AnalyzeUrl.resolve(source.bookSourceUrl, await g(r.coverUrl)),
        bookUrl: AnalyzeUrl.resolve(source.bookSourceUrl, bookUrl),
        wordCount: await g(r.wordCount),
        sourceUrl: source.bookSourceUrl,
        sourceName: source.bookSourceName,
      ));
    }
    return books;
  }

  Future<List<SearchBook>> search(BookSource source, String keyword,
      {int page = 1, CancelToken? cancelToken}) async {
    final rule = await _fetchRule(source, source.searchUrl, 'search',
        key: keyword, page: page, cancelToken: cancelToken);
    return _parseBookList(source, rule, source.ruleSearch);
  }

  /// Explore categories. Supports "name::url" lines and @js returning a
  /// JSON array of {title, url} (Legado explore style, e.g. 番茄源).
  Future<List<({String name, String url})>> exploreCategories(
      BookSource source) async {
    var text = source.exploreUrl.trim();
    if (text.contains('@js:')) {
      text = await jsEngine.eval(
          text.replaceFirst('@js:', '').trim(), _ctx(source));
    }
    text = text.trim();
    if (text.startsWith('[')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((e) => (
                    name: '${e['title'] ?? e['name'] ?? ''}',
                    url: '${e['url'] ?? ''}'
                  ))
              .where((e) => e.name.isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }
    return text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.contains('::'))
        .map((line) {
          final i = line.indexOf('::');
          return (name: line.substring(0, i), url: line.substring(i + 2));
        })
        .toList();
  }

  Future<List<SearchBook>> explore(BookSource source, String categoryUrl,
      {int page = 1, CancelToken? cancelToken}) async {
    final rule = await _fetchRule(source, categoryUrl, 'explore',
        page: page, cancelToken: cancelToken);
    return _parseBookList(source, rule, source.ruleExplore);
  }

  Future<SourceBookInfo> bookInfo(BookSource source, String bookUrl) async {
    final rule = await _fetchRule(source, bookUrl, 'info');
    final r = source.ruleBookInfo;
    Future<String> g(String x) =>
        x.isEmpty ? Future.value('') : getValue(source, rule, x);
    final toc = await g(r.tocUrl);
    return SourceBookInfo(
      name: await g(r.name),
      author: await g(r.author),
      intro: await g(r.intro),
      kind: await g(r.kind),
      lastChapter: await g(r.lastChapter),
      coverUrl: AnalyzeUrl.resolve(bookUrl, await g(r.coverUrl)),
      tocUrl: toc.isEmpty ? bookUrl : AnalyzeUrl.resolve(bookUrl, toc),
      wordCount: await g(r.wordCount),
      bookUrl: bookUrl,
      sourceUrl: source.bookSourceUrl,
    );
  }

  Future<List<SourceChapter>> toc(BookSource source, String tocUrl) async {
    final chapters = <SourceChapter>[];
    final seenUrls = <String>{};
    var next = tocUrl;
    var guard = 0;
    while (next.isNotEmpty && guard++ < 50 && seenUrls.add(next)) {
      final rule = await _fetchRule(source, next, 'toc');
      final r = source.ruleToc;
      for (final node in rule.getElements(r.chapterList)) {
        Future<String> g(String x) =>
            x.isEmpty ? Future.value('') : getValue(source, node, x);
        final title = await g(r.chapterName);
        if (title.isEmpty) continue;
        chapters.add(SourceChapter(
          title: title,
          url: AnalyzeUrl.resolve(next, await g(r.chapterUrl)),
          isVolume: await g(r.isVolume) == 'true',
          isVip: (await g(r.isVip)) == 'true' ||
              (await g(r.isVip)) == '1',
        ));
      }
      next = r.nextTocUrl.isEmpty
          ? ''
          : AnalyzeUrl.resolve(next, await getValue(source, rule, r.nextTocUrl));
    }
    return chapters;
  }

  Future<String> content(BookSource source, String chapterUrl) async {
    final parts = <String>[];
    final seenUrls = <String>{};
    var next = chapterUrl;
    var guard = 0;
    while (next.isNotEmpty && guard++ < 20 && seenUrls.add(next)) {
      final rule = await _fetchRule(source, next, 'content');
      final r = source.ruleContent;
      var text = await getValue(source, rule, r.content);
      if (r.replaceRegex.contains('##')) {
        final segs = r.replaceRegex.split('##');
        for (var i = 0; i + 1 < segs.length; i += 2) {
          try {
            text = text.replaceAll(RegExp(segs[i]), segs[i + 1]);
          } catch (_) {}
        }
      }
      parts.add(_cleanContent(text));
      next = r.nextContentUrl.isEmpty
          ? ''
          : AnalyzeUrl.resolve(
              next, await getValue(source, rule, r.nextContentUrl));
    }
    return parts.join('\n');
  }

  String _cleanContent(String text) {
    var t = text
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"');
    return t
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('\n');
  }
}

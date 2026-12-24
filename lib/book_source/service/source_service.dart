// [book-source] Fetch pipeline: search / explore / info / toc / content.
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

  Future<AnalyzeRule> _fetchRule(
      BookSource source, String urlRule, String stage,
      {String key = '', int page = 1, CancelToken? cancelToken}) async {
    try {
      var analyzed = AnalyzeUrl.parse(urlRule,
          key: key, page: page, baseUrl: source.bookSourceUrl);
      if (analyzed.needsJs) {
        final out = await jsEngine.eval(
            analyzed.jsScript!, JsContext(source: source, result: analyzed.url));
        analyzed = AnalyzeUrl.parse(out,
            key: key, page: page, baseUrl: source.bookSourceUrl);
      }
      final resp = await http.fetch(source, analyzed, cancelToken: cancelToken);
      return AnalyzeRule(resp.bodyText, baseUrl: resp.finalUrl);
    } on JsNotSupported {
      rethrow;
    } catch (e) {
      throw SourceException(source.bookSourceName, stage, '$e');
    }
  }

  List<SearchBook> _parseBookList(
      BookSource source, AnalyzeRule rule, SearchRule r) {
    return rule.getElements(r.bookList).map((node) {
      String g(String x) => x.isEmpty ? '' : node.getString(x);
      return SearchBook(
        name: g(r.name), author: g(r.author), intro: g(r.intro),
        kind: g(r.kind), lastChapter: g(r.lastChapter),
        coverUrl: AnalyzeUrl.resolve(source.bookSourceUrl, g(r.coverUrl)),
        bookUrl: AnalyzeUrl.resolve(source.bookSourceUrl, g(r.bookUrl)),
        wordCount: g(r.wordCount),
        sourceUrl: source.bookSourceUrl, sourceName: source.bookSourceName,
      );
    }).where((b) => b.name.isNotEmpty && b.bookUrl.isNotEmpty).toList();
  }

  Future<List<SearchBook>> search(BookSource source, String keyword,
      {int page = 1, CancelToken? cancelToken}) async {
    final rule = await _fetchRule(source, source.searchUrl, 'search',
        key: keyword, page: page, cancelToken: cancelToken);
    return _parseBookList(source, rule, source.ruleSearch);
  }

  /// Explore categories: "name::url" lines, or @js returning such lines.
  Future<List<({String name, String url})>> exploreCategories(
      BookSource source) async {
    var text = source.exploreUrl.trim();
    if (text.contains('@js:')) {
      text = await jsEngine.eval(text.replaceFirst('@js:', '').trim(),
          JsContext(source: source));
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
    String g(String x) => x.isEmpty ? '' : rule.getString(x);
    final toc = g(r.tocUrl);
    return SourceBookInfo(
      name: g(r.name), author: g(r.author), intro: g(r.intro),
      kind: g(r.kind), lastChapter: g(r.lastChapter),
      coverUrl: AnalyzeUrl.resolve(bookUrl, g(r.coverUrl)),
      tocUrl: toc.isEmpty ? bookUrl : AnalyzeUrl.resolve(bookUrl, toc),
      wordCount: g(r.wordCount), bookUrl: bookUrl,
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
        String g(String x) => x.isEmpty ? '' : node.getString(x);
        final url = AnalyzeUrl.resolve(next, g(r.chapterUrl));
        final title = g(r.chapterName);
        if (title.isEmpty) continue;
        chapters.add(SourceChapter(
          title: title, url: url,
          isVolume: g(r.isVolume) == 'true',
          isVip: g(r.isVip) == 'true',
        ));
      }
      final nextRule = r.nextTocUrl;
      next = nextRule.isEmpty
          ? ''
          : AnalyzeUrl.resolve(next, rule.getString(nextRule));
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
      var text = rule.getString(r.content);
      if (r.replaceRegex.contains('##')) {
        final parts = r.replaceRegex.split('##');
        for (var i = 0; i + 1 < parts.length; i += 2) {
          try {
            text = text.replaceAll(RegExp(parts[i]), parts[i + 1]);
          } catch (_) {}
        }
      }
      parts.add(_cleanContent(text));
      next = r.nextContentUrl.isEmpty
          ? ''
          : AnalyzeUrl.resolve(next, rule.getString(r.nextContentUrl));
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

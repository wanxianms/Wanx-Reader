// [book-source] Global download manager: chapter downloads run
// concurrently (5 workers) and keep going after the detail page is
// popped. Tasks live in a singleton keyed by source+book, so
// re-entering the detail page re-attaches to the running progress.
// JS rule evaluation stays serialized inside WebViewJsEngine's queue;
// HTTP fetches overlap (per-host start throttling in SourceHttp).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/service/book.dart' show getBookMetadata;
import 'package:anx_reader/service/md5_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class BookDownloadTask extends ChangeNotifier {
  BookDownloadTask({required this.key, required this.name, required this.total});

  final String key;
  final String name;
  final int total;
  int done = 0;
  int failed = 0;
  bool running = true;
  bool finished = false;
  String? error;
  final List<String> failedTitles = [];
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  double get progress => total == 0 ? 0 : done / total;

  void _tick({bool force = false}) {
    final now = DateTime.now();
    if (!force && now.difference(_lastNotify).inMilliseconds < 200) return;
    _lastNotify = now;
    notifyListeners();
  }
}

class BookDownloadManager {
  BookDownloadManager._();
  static final BookDownloadManager instance = BookDownloadManager._();

  static const int concurrency = 5;

  final Map<String, BookDownloadTask> _tasks = {};

  static String keyOf(String sourceUrl, String bookUrl) =>
      '$sourceUrl\n$bookUrl';

  BookDownloadTask? taskFor(String sourceUrl, String bookUrl) =>
      _tasks[keyOf(sourceUrl, bookUrl)];

  /// Start (or re-attach to) a whole-book download. Returns immediately;
  /// the task keeps running regardless of page lifecycle and imports
  /// into the bookshelf + toasts when done.
  BookDownloadTask start({
    required BookSource source,
    required SearchBook book,
    required SourceBookInfo info,
    required List<SourceChapter> chapters,
    required ProviderContainer container,
  }) {
    final key = keyOf(source.bookSourceUrl, book.bookUrl);
    final existing = _tasks[key];
    if (existing != null && existing.running) return existing;
    final task = BookDownloadTask(
      key: key,
      name: info.name.isEmpty ? book.name : info.name,
      total: chapters.length,
    );
    _tasks[key] = task;
    unawaited(_run(task, source, book, info, chapters, container));
    return task;
  }

  Future<void> _run(
    BookDownloadTask task,
    BookSource source,
    SearchBook book,
    SourceBookInfo info,
    List<SourceChapter> chapters,
    ProviderContainer container,
  ) async {
    try {
      final results = List<DownloadedChapter?>.filled(chapters.length, null);
      var nextIndex = 0;

      Future<void> worker() async {
        while (true) {
          final i = nextIndex++;
          if (i >= chapters.length) return;
          final chapter = chapters[i];
          if (chapter.isVolume || chapter.url.isEmpty) {
            results[i] =
                DownloadedChapter(title: chapter.title, content: '');
          } else {
            results[i] = await _fetchChapter(task, source, chapter);
          }
          task.done++;
          task._tick(force: task.done >= task.total);
        }
      }

      // Fetch the cover alongside chapters; failure never blocks.
      final coverFuture = _fetchCover(source, book, info);
      await Future.wait(List.generate(
          min(concurrency, max(1, chapters.length)), (_) => worker()));
      final cover = await coverFuture;

      final downloaded = [
        for (var i = 0; i < chapters.length; i++)
          results[i] ??
              DownloadedChapter(title: chapters[i].title, content: '（本章下载失败）'),
      ];
      final bytes = EpubBuilder.build(
        name: task.name,
        author: info.author.isEmpty ? book.author : info.author,
        intro: info.intro.isEmpty ? book.intro : info.intro,
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        chapters: downloaded,
        coverBytes: cover?.$1,
        coverExt: cover?.$2 ?? 'jpg',
      );
      final dir = await getApplicationDocumentsDirectory();
      final safeName =
          task.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final file = File(p.join(dir.path, '$safeName.epub'));
      await file.writeAsBytes(bytes, flush: true);
      await bookSourceDao.upsertSourceBook(
        sourceUrl: source.bookSourceUrl,
        bookUrl: book.bookUrl,
        tocUrl: info.tocUrl,
        name: info.name,
        author: info.author,
        coverUrl: info.coverUrl.isNotEmpty ? info.coverUrl : book.coverUrl,
        downloadedChapters: downloaded.length,
        totalChapters: chapters.length,
        epubPath: file.path,
      );
      // Same import pipeline as importBook(), but via the app-level
      // container so it works after the detail page is gone.
      final md5 = await MD5Service.calculateFileMd5(file.path);
      await getBookMetadata(file, md5: md5);
      container.read(bookListProvider.notifier).refresh();
      task.finished = true;
      sourceToast(task.failed == 0
          ? '《${task.name}》已下载并加入书架'
          : '《${task.name}》已加入书架，${task.failed} 章下载失败');
    } catch (e) {
      task.error = '$e';
      sourceToast('《${task.name}》下载失败：$e');
    } finally {
      task.running = false;
      task._tick(force: true);
    }
  }

  /// Download the cover image to embed in the EPUB. Tries the detail
  /// cover first, then the search/explore cover. Any failure returns
  /// null so the book still downloads without a cover.
  Future<(Uint8List, String)?> _fetchCover(
      BookSource source, SearchBook book, SourceBookInfo info) async {
    final candidates = <String>{
      if (info.coverUrl.trim().isNotEmpty) info.coverUrl.trim(),
      if (book.coverUrl.trim().isNotEmpty) book.coverUrl.trim(),
    };
    for (var url in candidates) {
      try {
        // Legado cover URLs may carry ,{...} request options; drop them.
        final optIndex = url.indexOf(',{');
        if (optIndex > 0) url = url.substring(0, optIndex);
        Uint8List bytes;
        if (url.startsWith('data:')) {
          final comma = url.indexOf(',');
          if (comma < 0) continue;
          bytes = base64Decode(url.substring(comma + 1));
        } else {
          if (!url.startsWith('http://') && !url.startsWith('https://')) {
            continue;
          }
          final resp = await bookSourceHttp.fetch(
            source,
            AnalyzedUrl(url: url, headers: {'Referer': book.bookUrl}),
            retries: 1,
          );
          if (resp.status < 200 || resp.status >= 300) continue;
          bytes = resp.bytes;
        }
        final ext = _imageExt(bytes);
        if (ext != null && bytes.length > 100) return (bytes, ext);
      } catch (_) {
        // Try the next candidate / give up silently.
      }
    }
    return null;
  }

  static String? _imageExt(Uint8List b) {
    if (b.length < 12) return null;
    if (b[0] == 0xFF && b[1] == 0xD8) return 'jpg';
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return 'png';
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'gif';
    if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
      return 'webp';
    }
    return null;
  }

  Future<DownloadedChapter> _fetchChapter(
      BookDownloadTask task, BookSource source, SourceChapter chapter) async {
    var text =
        await bookSourceDao.getChapter(source.bookSourceUrl, chapter.url);
    if (text != null) {
      return DownloadedChapter(title: chapter.title, content: text);
    }
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        text = await bookSourceService.content(source, chapter.url);
        await bookSourceDao.putChapter(
            source.bookSourceUrl, chapter.url, chapter.title, text);
        return DownloadedChapter(title: chapter.title, content: text);
      } catch (e) {
        lastError = e;
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
    }
    task.failed++;
    task.failedTitles.add(chapter.title);
    return DownloadedChapter(
        title: chapter.title, content: '（本章下载失败：$lastError）');
  }
}

final bookDownloadManager = BookDownloadManager.instance;

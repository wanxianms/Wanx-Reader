// [book-source] Global download manager: chapter downloads run
// concurrently (5 workers) and keep going after the detail page is
// popped. Tasks live in a singleton keyed by source+book, so
// re-entering the detail page re-attaches to the running progress.
// JS rule evaluation stays serialized inside WebViewJsEngine's queue;
// HTTP fetches overlap (per-host start throttling in SourceHttp).
import 'dart:async';
import 'dart:io';
import 'dart:math';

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

      await Future.wait(List.generate(
          min(concurrency, max(1, chapters.length)), (_) => worker()));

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

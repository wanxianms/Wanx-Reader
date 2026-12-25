// [book-source] Book detail + toc + download into bookshelf (EPUB import).
import 'dart:io';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/service/book.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class SourceBookDetailPage extends ConsumerStatefulWidget {
  const SourceBookDetailPage(
      {super.key, required this.source, required this.book});
  final BookSource source;
  final SearchBook book;

  @override
  ConsumerState<SourceBookDetailPage> createState() =>
      _SourceBookDetailPageState();
}

class _SourceBookDetailPageState
    extends ConsumerState<SourceBookDetailPage> {
  SourceBookInfo? _info;
  List<SourceChapter> _chapters = [];
  String? _error;
  bool _loading = true;
  bool _downloading = false;
  int _done = 0;
  int _failed = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info =
          await bookSourceService.bookInfo(widget.source, widget.book.bookUrl);
      final chapters =
          await bookSourceService.toc(widget.source, info.tocUrl);
      if (!mounted) return;
      setState(() {
        _info = info;
        _chapters = chapters;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _download() async {
    final info = _info;
    if (info == null || _chapters.isEmpty || _downloading) return;
    setState(() {
      _downloading = true;
      _done = 0;
      _failed = 0;
    });
    final downloaded = <DownloadedChapter>[];
    try {
      for (final chapter in _chapters) {
        if (chapter.isVolume || chapter.url.isEmpty) {
          downloaded.add(DownloadedChapter(title: chapter.title, content: ''));
          continue;
        }
        var text = await bookSourceDao.getChapter(
            widget.source.bookSourceUrl, chapter.url);
        if (text == null) {
          try {
            text = await bookSourceService.content(widget.source, chapter.url);
            await bookSourceDao.putChapter(widget.source.bookSourceUrl,
                chapter.url, chapter.title, text);
          } catch (_) {
            _failed++;
            text = '（本章下载失败）';
          }
        }
        downloaded.add(DownloadedChapter(title: chapter.title, content: text));
        if (!mounted) return;
        setState(() => _done++);
      }
      final bytes = EpubBuilder.build(
        name: info.name.isEmpty ? widget.book.name : info.name,
        author: info.author.isEmpty ? widget.book.author : info.author,
        intro: info.intro.isEmpty ? widget.book.intro : info.intro,
        sourceUrl: widget.source.bookSourceUrl,
        bookUrl: widget.book.bookUrl,
        chapters: downloaded,
      );
      final dir = await getApplicationDocumentsDirectory();
      final safeName = (info.name.isEmpty ? widget.book.name : info.name)
          .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final file = File(p.join(dir.path, '$safeName.epub'));
      await file.writeAsBytes(bytes, flush: true);
      await bookSourceDao.upsertSourceBook(
        sourceUrl: widget.source.bookSourceUrl,
        bookUrl: widget.book.bookUrl,
        tocUrl: info.tocUrl,
        name: info.name,
        author: info.author,
        coverUrl:
            info.coverUrl.isNotEmpty ? info.coverUrl : widget.book.coverUrl,
        downloadedChapters: downloaded.length,
        totalChapters: _chapters.length,
        epubPath: file.path,
      );
      if (!mounted) return;
      // Existing import pipeline (copies into library, deletes the file).
      await importBook(file, ref);
      sourceToast(_failed == 0
          ? '已下载并加入书架'
          : '已加入书架，$_failed 章下载失败');
    } catch (e) {
      sourceToast('下载失败：$e');
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  /// Detail cover first; fall back to the search/explore cover when the
  /// detail rule returns empty or the image fails to load.
  Widget _cover(SourceBookInfo? info, SearchBook book) {
    const placeholder = SizedBox(
      width: 56,
      height: 76,
      child: Icon(Icons.menu_book_outlined, size: 40),
    );
    final primary =
        (info?.coverUrl.isNotEmpty ?? false) ? info!.coverUrl : book.coverUrl;
    if (primary.isEmpty) return placeholder;
    return Image.network(
      primary,
      width: 56,
      height: 76,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) {
        if (book.coverUrl.isNotEmpty && book.coverUrl != primary) {
          return Image.network(book.coverUrl,
              width: 56,
              height: 76,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => placeholder);
        }
        return placeholder;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final info = _info;
    return Scaffold(
      appBar: AppBar(title: Text(book.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(
                            onPressed: () {
                              setState(() {
                                _loading = true;
                                _error = null;
                              });
                              _load();
                            },
                            child: const Text('重试')),
                      ],
                    ),
                  ),
                )
              : Column(
                  children: [
                    ListTile(
                      leading: _cover(info, book),
                      title: Text(info?.name.isEmpty == false
                          ? info!.name
                          : book.name),
                      subtitle: Text([
                        if ((info?.author ?? book.author).isNotEmpty)
                          info?.author ?? book.author,
                        if ((info?.kind ?? book.kind).isNotEmpty)
                          info?.kind ?? book.kind,
                        if ((info?.wordCount ?? book.wordCount).isNotEmpty)
                          info?.wordCount ?? book.wordCount,
                        if ((info?.lastChapter ?? '').isNotEmpty)
                          '最新：${info!.lastChapter}',
                      ].join(' · ')),
                    ),
                    if ((info?.intro ?? book.intro).isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Text(info?.intro ?? book.intro,
                            maxLines: 4, overflow: TextOverflow.ellipsis),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: _downloading
                          ? Column(
                              children: [
                                LinearProgressIndicator(
                                    value: _chapters.isEmpty
                                        ? null
                                        : _done / _chapters.length),
                                const SizedBox(height: 8),
                                Text('下载中 $_done/${_chapters.length}'
                                    '${_failed > 0 ? '，失败 $_failed' : ''}'),
                              ],
                            )
                          : FilledButton.icon(
                              onPressed: _chapters.isEmpty ? null : _download,
                              icon: const Icon(Icons.download),
                              label: Text('下载全本入书架（${_chapters.length} 章）'),
                            ),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: _chapters.length,
                        itemBuilder: (context, i) {
                          final c = _chapters[i];
                          return ListTile(
                            dense: true,
                            title: Text(c.title,
                                style: c.isVolume
                                    ? const TextStyle(
                                        fontWeight: FontWeight.bold)
                                    : null),
                            trailing: c.isVip
                                ? const Chip(
                                    label: Text('VIP'),
                                    visualDensity: VisualDensity.compact)
                                : null,
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}

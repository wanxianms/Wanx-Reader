// [book-source] Shared singletons + small widgets for book source pages.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';

final bookSourceDao = BookSourceDao();

final bookSourceService = SourceService(
  jsEngine: WebViewJsEngine(onToast: (m) => AnxToast.show(m)),
);

void sourceToast(String message) => AnxToast.show(message);

class SearchBookTile extends StatelessWidget {
  const SearchBookTile({super.key, required this.book, required this.onTap});
  final SearchBook book;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if (book.author.isNotEmpty) book.author,
      if (book.kind.isNotEmpty) book.kind,
      if (book.wordCount.isNotEmpty) book.wordCount,
      book.sourceName,
    ].join(' · ');
    return ListTile(
      leading: book.coverUrl.isEmpty
          ? const SizedBox(
              width: 40, height: 56, child: Icon(Icons.menu_book_outlined))
          : Image.network(
              book.coverUrl,
              width: 40,
              height: 56,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox(
                  width: 40,
                  height: 56,
                  child: Icon(Icons.menu_book_outlined)),
            ),
      title: Text(book.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        book.intro.isEmpty ? subtitle : '$subtitle\n${book.intro}',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      isThreeLine: book.intro.isNotEmpty,
      onTap: onTap,
    );
  }
}

class EmptySourcesHint extends StatelessWidget {
  const EmptySourcesHint({super.key, required this.onManage});
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.travel_explore, size: 56),
          const SizedBox(height: 12),
          const Text('还没有书源，先导入 Legado 小说书源 JSON'),
          const SizedBox(height: 12),
          FilledButton(onPressed: onManage, child: const Text('去导入书源')),
        ],
      ),
    );
  }
}

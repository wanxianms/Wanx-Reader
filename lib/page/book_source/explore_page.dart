// [book-source] Explore (发现) page: pick source, category chips, book list.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_detail_page.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class SourceExplorePage extends StatefulWidget {
  const SourceExplorePage({super.key});

  @override
  State<SourceExplorePage> createState() => _SourceExplorePageState();
}

class _SourceExplorePageState extends State<SourceExplorePage> {
  List<BookSource> _sources = [];
  BookSource? _source;
  List<({String name, String url})> _categories = [];
  ({String name, String url})? _category;
  List<SearchBook> _books = [];
  int _page = 1;
  bool _loading = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final sources = await bookSourceDao.listSources(onlyEnabled: true);
    if (!mounted) return;
    setState(() => _sources =
        sources.where((s) => s.exploreUrl.trim().isNotEmpty).toList());
    if (_sources.isNotEmpty) await _selectSource(_sources.first);
  }

  Future<void> _selectSource(BookSource source) async {
    setState(() {
      _source = source;
      _categories = [];
      _category = null;
      _books = [];
      _loading = true;
      _error = null;
    });
    try {
      final categories =
          await bookSourceService.exploreCategories(source);
      if (!mounted) return;
      setState(() {
        _categories = categories;
        _loading = false;
      });
      final withUrl = categories.where((c) => c.url.isNotEmpty).toList();
      final first = withUrl.isEmpty ? null : withUrl.first;
      if (first != null) await _selectCategory(first);
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _selectCategory(({String name, String url}) category) async {
    if (category.url.isEmpty) return;
    setState(() {
      _category = category;
      _books = [];
      _page = 1;
      _loading = true;
      _error = null;
    });
    await _loadPage(1);
  }

  Future<void> _loadPage(int page) async {
    final source = _source;
    final category = _category;
    if (source == null || category == null) return;
    setState(() => _loading = true);
    try {
      final books =
          await bookSourceService.explore(source, category.url, page: page);
      if (!mounted) return;
      setState(() {
        _books = page == 1 ? books : [..._books, ...books];
        _page = page;
        _loading = false;
        if (books.isEmpty && page == 1) _error = '该分类没有书籍';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_sources.isEmpty && !_loading) {
      return EmptySourcesHint(
          onManage: () => Navigator.push(context,
              CupertinoPageRoute(builder: (_) => const SourceListPage())));
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: DropdownButton<BookSource>(
                  isExpanded: true,
                  value: _source,
                  hint: const Text('选择书源'),
                  items: [
                    for (final s in _sources)
                      DropdownMenuItem(
                          value: s, child: Text(s.bookSourceName)),
                  ],
                  onChanged: (s) {
                    if (s != null) _selectSource(s);
                  },
                ),
              ),
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: '刷新分类',
                onPressed:
                    _source == null ? null : () => _selectSource(_source!),
              ),
            ],
          ),
        ),
        if (_categories.isNotEmpty)
          SizedBox(
            height: 96,
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final c in _categories)
                    if (c.url.isEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(c.name,
                            style:
                                const TextStyle(fontWeight: FontWeight.bold)),
                      )
                    else
                      ChoiceChip(
                        label: Text(c.name),
                        selected: _category?.url == c.url &&
                            _category?.name == c.name,
                        onSelected: (_) => _selectCategory(c),
                      ),
                ],
              ),
            ),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_error!, textAlign: TextAlign.center),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: _books.length + (_books.isEmpty ? 0 : 1),
            itemBuilder: (context, i) {
              if (i == _books.length) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: OutlinedButton(
                    onPressed: _loading ? null : () => _loadPage(_page + 1),
                    child: const Text('加载下一页'),
                  ),
                );
              }
              final book = _books[i];
              return SearchBookTile(
                book: book,
                onTap: () => Navigator.push(
                  context,
                  CupertinoPageRoute(
                      builder: (_) => SourceBookDetailPage(
                          source: _source!, book: book)),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

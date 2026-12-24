// [book-source] Home tab: 找书 / 发现 / 书源管理.
import 'package:anx_reader/page/book_source/explore_page.dart';
import 'package:anx_reader/page/book_source/search_page.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:flutter/material.dart';

class BookSourceHomePage extends StatelessWidget {
  const BookSourceHomePage({super.key, this.controller});
  final ScrollController? controller;

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('书源'),
          bottom: const TabBar(
            tabs: [
              Tab(icon: Icon(Icons.search), text: '找书'),
              Tab(icon: Icon(Icons.explore_outlined), text: '发现'),
              Tab(icon: Icon(Icons.rss_feed), text: '书源管理'),
            ],
          ),
        ),
        body: const TabBarView(
          children: [
            SourceSearchPage(),
            SourceExplorePage(),
            SourceListPage(embedded: true),
          ],
        ),
      ),
    );
  }
}

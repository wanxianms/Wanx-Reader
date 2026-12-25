// [book-source] Independent sqflite database (source.db), three tables.
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import '../../utils/get_path/databases_path.dart';
import '../models/book_source.dart';

class BookSourceDao {
  Database? _db;

  Future<Database> get db async {
    if (_db != null) return _db!;
    // Live beside app_database.db so the app backup (which packs the
    // databases directory) includes book sources, and a restored backup
    // generation brings its own source.db with it.
    final dbDir = await getAnxDataBasesPath();
    await Directory(dbDir).create(recursive: true);
    final path = p.join(dbDir, 'source.db');
    if (!await File(path).exists()) {
      // Migrate the pre-backup location (documents root); keep the
      // original file untouched.
      final legacy = p.join(
          (await getApplicationDocumentsDirectory()).path, 'source.db');
      if (legacy != path && await File(legacy).exists()) {
        await File(legacy).copy(path);
        final wal = File('$legacy-wal');
        if (await wal.exists()) await wal.copy('$path-wal');
      }
    }
    _db = await openDatabase(
      path,
      version: 1,
      onCreate: (db, _) async {
        await db.execute('''
CREATE TABLE book_sources(
  url TEXT PRIMARY KEY, name TEXT, group_name TEXT,
  enabled INTEGER DEFAULT 1, sort INTEGER DEFAULT 0,
  json TEXT NOT NULL, updated_at INTEGER)''');
        await db.execute('''
CREATE TABLE source_books(
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  source_url TEXT, book_url TEXT, toc_url TEXT,
  name TEXT, author TEXT, cover_url TEXT,
  downloaded_chapters INTEGER DEFAULT 0,
  total_chapters INTEGER DEFAULT 0,
  epub_path TEXT, anx_book_id TEXT,
  updated_at INTEGER, UNIQUE(source_url, book_url))''');
        await db.execute('''
CREATE TABLE chapter_cache(
  source_url TEXT, chapter_url TEXT, title TEXT,
  content TEXT, fetched_at INTEGER,
  PRIMARY KEY(source_url, chapter_url))''');
      },
    );
    return _db!;
  }

  Future<void> upsertSources(List<BookSource> sources) async {
    final database = await db;
    final batch = database.batch();
    for (final s in sources) {
      batch.insert(
        'book_sources',
        {
          'url': s.bookSourceUrl, 'name': s.bookSourceName,
          'group_name': s.bookSourceGroup, 'enabled': s.enabled ? 1 : 0,
          'sort': s.customOrder, 'json': jsonEncode(s.toJson()),
          'updated_at': DateTime.now().millisecondsSinceEpoch,
        },
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    await batch.commit(noResult: true);
  }

  Future<List<BookSource>> listSources({bool onlyEnabled = false}) async {
    final database = await db;
    final rows = await database.query('book_sources',
        where: onlyEnabled ? 'enabled = 1' : null,
        orderBy: 'sort ASC, name ASC');
    return rows
        .map((r) => BookSource.fromJson(
            jsonDecode(r['json'] as String) as Map<String, dynamic>))
        .toList();
  }

  Future<void> setEnabled(String url, bool enabled) async {
    final database = await db;
    await database.update('book_sources', {'enabled': enabled ? 1 : 0},
        where: 'url = ?', whereArgs: [url]);
  }

  Future<void> deleteSource(String url) async {
    final database = await db;
    await database.delete('book_sources', where: 'url = ?', whereArgs: [url]);
  }

  Future<void> upsertSourceBook({
    required String sourceUrl, required String bookUrl, String tocUrl = '',
    String name = '', String author = '', String coverUrl = '',
    int downloadedChapters = 0, int totalChapters = 0,
    String? epubPath, String? anxBookId,
  }) async {
    final database = await db;
    await database.insert(
      'source_books',
      {
        'source_url': sourceUrl, 'book_url': bookUrl, 'toc_url': tocUrl,
        'name': name, 'author': author, 'cover_url': coverUrl,
        'downloaded_chapters': downloadedChapters,
        'total_chapters': totalChapters, 'epub_path': epubPath,
        'anx_book_id': anxBookId,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Map<String, Object?>?> getSourceBook(
      String sourceUrl, String bookUrl) async {
    final database = await db;
    final rows = await database.query('source_books',
        where: 'source_url = ? AND book_url = ?',
        whereArgs: [sourceUrl, bookUrl], limit: 1);
    return rows.isEmpty ? null : rows.first;
  }

  Future<void> putChapter(String sourceUrl, String chapterUrl, String title,
      String content) async {
    final database = await db;
    await database.insert(
      'chapter_cache',
      {
        'source_url': sourceUrl, 'chapter_url': chapterUrl, 'title': title,
        'content': content,
        'fetched_at': DateTime.now().millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<String?> getChapter(String sourceUrl, String chapterUrl) async {
    final database = await db;
    final rows = await database.query('chapter_cache',
        columns: ['content'],
        where: 'source_url = ? AND chapter_url = ?',
        whereArgs: [sourceUrl, chapterUrl], limit: 1);
    return rows.isEmpty ? null : rows.first['content'] as String?;
  }

  Future<void> clearChapterCache(String sourceUrl) async {
    final database = await db;
    await database.delete('chapter_cache',
        where: 'source_url = ?', whereArgs: [sourceUrl]);
  }
}

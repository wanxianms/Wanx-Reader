import 'dart:io' as io;

import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:webdav_client/webdav_client.dart';

class WebdavClient extends SyncClientBase {
  late Client _client;
  late Map<String, dynamic> _config;

  WebdavClient({
    required String url,
    required String username,
    required String password,
  }) {
    _config = {
      'url': url,
      'username': username,
      'password': password,
    };
    _initClient();
  }

  void _initClient() {
    _client = newClient(
      _config['url'],
      user: _config['username'],
      password: _config['password'],
      debug: false,
    )
      ..setHeaders({
        'accept-charset': 'utf-8',
        'Content-Type': 'application/octet-stream'
      })
      ..setConnectTimeout(8000);

    // Apply opt-in custom CA / self-signed trust to the WebDAV Dio client.
    // HttpOverrides covers most HttpClient usage; set adapter explicitly too.
    if (Prefs().trustUserCertificates) {
      _client.c.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = io.HttpClient();
          client.badCertificateCallback =
              (io.X509Certificate cert, String host, int port) => true;
          return client;
        },
      );
    }
  }

  @override
  Future<void> ping() async {
    int count = 0;
    while (count < 3) {
      try {
        await _client.ping();
        return;
      } catch (e) {
        AnxLog.warning('WebDAV ping failed, retrying... ($count)');
        count++;
        if (count >= 3) {
          AnxLog.severe('WebDAV ping failed after 3 attempts: $e');
          rethrow;
        }
      }
    }
  }

  @override
  Future<void> testFullCapabilities() async {
    // Some servers ignore hidden paths. A random name makes this a separate
    // visible probe even when multiple clients test at the same time.
    final testDir = 'anx/connection-test-${const Uuid().v4()}';
    final testFile = '$testDir/test.txt';
    io.Directory? localProbe;
    var ownsRemoteProbe = false;
    var uploadAttempted = false;

    try {
      AnxLog.info('WebDAV full test: Starting comprehensive test');
      localProbe = await (await getAnxTempDir()).createTemp('webdav-test-');
      final localTestFile = io.File('${localProbe.path}/upload.txt');
      final downloadTestFile = io.File('${localProbe.path}/download.txt');
      final testContent = 'Wanx Reader WebDAV Test\n'
          'Test Time: ${DateTime.now()}\n'
          'Platform: ${AnxPlatform.type.name}\n'
          'Probe: $testDir\n';
      await localTestFile.writeAsString(testContent);

      try {
        await mkdirAll('anx');
        // The library's mkdirAll also treats 405 (already exists) as success.
        // Only a 201 response proves this call created the probe collection.
        final response = await _client.c.wdMkcol(_client, '/$testDir');
        if (response.statusCode != io.HttpStatus.created) {
          throw StateError('MKCOL returned ${response.statusCode}');
        }
        ownsRemoteProbe = true;
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to create directory: $e');
        throw Exception('Failed to create test directory');
      }

      try {
        uploadAttempted = true;
        await uploadFile(localTestFile.path, testFile, replace: false);
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to upload file: $e');
        throw Exception('Failed to upload test file');
      }

      final String downloadedContent;
      try {
        await downloadFile(testFile, downloadTestFile.path);
        downloadedContent = await downloadTestFile.readAsString();
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to download file: $e');
        throw Exception('Failed to download test file');
      }
      if (downloadedContent != testContent) {
        AnxLog.severe(
            'WebDAV full test: Downloaded test content did not match');
        throw Exception('Test file content mismatch, data integrity issue');
      }

      AnxLog.info('WebDAV full test: All tests passed successfully');
    } finally {
      if (ownsRemoteProbe) {
        if (uploadAttempted) {
          try {
            await remove(testFile);
          } catch (e) {
            AnxLog.warning(
                'WebDAV full test: Could not clean up test file: $e');
          }
        }
        try {
          // WebDAV DELETE can be recursive. Never delete an unverified or
          // non-empty collection, even though this probe has a random name.
          if ((await readDir(testDir)).isEmpty) await remove(testDir);
        } catch (e) {
          AnxLog.warning(
              'WebDAV full test: Could not clean up test directory: $e');
        }
      }
      try {
        if (localProbe != null) await localProbe.delete(recursive: true);
      } catch (e) {
        AnxLog.warning('WebDAV full test: Could not clean up local files: $e');
      }
    }
  }

  static bool _isConflict(Object e) =>
      e is DioException && e.response?.statusCode == 409;

  @override
  Future<void> mkdirAll(String path) async {
    try {
      await _client.mkdirAll(path);
    } catch (e) {
      if (!_isConflict(e)) rethrow;
      // 409 here usually means a parent collection is missing or the
      // collection already exists on a strict server. Create segment by
      // segment, accepting already-existing segments.
      AnxLog.warning('WebDAV MKCOL conflict for $path; creating segments');
      final segments =
          path.split('/').where((segment) => segment.isNotEmpty).toList();
      var current = '';
      for (final segment in segments) {
        current = current.isEmpty ? segment : '$current/$segment';
        final response = await _client.c.wdMkcol(_client, current);
        final code = response.statusCode;
        if (code == 201 || code == 405) continue;
        if (code == 409 && await readProps(current) != null) continue;
        throw StateError('WebDAV could not create $current (HTTP $code)');
      }
    }
  }

  @override
  Future<bool> isExist(String path) async {
    return (await readProps(path)) != null;
  }

  @override
  Future<List<RemoteFile>> readDir(String path) async {
    return (await _client.readDir(path))
        .map((file) => file.toRemoteFile())
        .toList();
  }

  @override
  Future<RemoteFile?> readProps(String path) async {
    for (var attempt = 0;; attempt++) {
      try {
        return (await _client.readProps(path)).toRemoteFile();
      } on DioException catch (error) {
        if (error.response?.statusCode == 404) return null;
        // A leftover lock/probe can make PROPFIND briefly conflict.
        if (_isConflict(error) && attempt == 0) {
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        rethrow;
      }
    }
  }

  @override
  Future<void> remove(String path) async {
    try {
      await _client.remove(path);
    } catch (e) {
      if (!_isConflict(e)) rethrow;
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        await _client.remove(path);
      } catch (e2) {
        if (!_isConflict(e2)) rethrow;
        // Stale/locked remote entry: do not fail the whole sync over
        // cleanup; the next sync retries removing it.
        AnxLog.warning('WebDAV DELETE conflict for $path; leaving it');
      }
    }
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    if (replace) {
      try {
        await remove(_safeEncodePath(remotePath));
      } catch (e) {
        AnxLog.severe('Failed to remove file\n$e');
      }
    }

    final encoded = _safeEncodePath(remotePath);
    try {
      await _client.writeFromFile(
        localPath,
        encoded,
        onProgress: onProgress,
        cancelToken: cancelToken,
      );
    } catch (e) {
      if (!_isConflict(e)) rethrow;
      // 409 on PUT: parent collection missing, or a leftover lock/probe
      // from an interrupted sync. Ensure the parent, then retry once.
      AnxLog.warning('WebDAV PUT conflict for $remotePath; retrying');
      final split = remotePath.lastIndexOf('/');
      if (split > 0) await mkdirAll(remotePath.substring(0, split));
      await Future<void>.delayed(const Duration(seconds: 1));
      try {
        await _client.writeFromFile(
          localPath,
          encoded,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
      } catch (e2) {
        if (!_isConflict(e2) || !replace) rethrow;
        // Last resort: direct PUT, skipping OPTIONS/parent creation.
        final file = io.File(localPath);
        final response = await _client.c.req<void>(
          _client,
          'PUT',
          encoded,
          data: file.openRead(),
          onSendProgress: onProgress,
          cancelToken: cancelToken,
          optionsHandler: (options) =>
              options.headers!['content-length'] = file.lengthSync(),
        );
        final code = response.statusCode;
        if (code != 200 && code != 201 && code != 204) {
          throw StateError('WebDAV upload failed (HTTP $code)');
        }
      }
    }
  }

  // Some WebDAV servers only provide a weak ETag (W/"..."), an unquoted
  // tag, or no ETag at all. Those still work as a revision hint when both
  // sides report the same value; otherwise fall back to size + mTime under
  // the parent lock instead of refusing to sync.
  static String? _normalizeETag(String? tag) {
    if (tag == null) return null;
    var value = tag.trim();
    if (value.isEmpty) return null;
    if (value.startsWith('W/') || value.startsWith('w/')) {
      value = value.substring(2).trim();
    }
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    return value.isEmpty ? null : value;
  }

  static bool _sameRevision(RemoteFile current, RemoteFile expected) {
    final currentTag = _normalizeETag(current.eTag);
    final expectedTag = _normalizeETag(expected.eTag);
    if (currentTag != null && expectedTag != null) {
      if (currentTag != expectedTag) return false;
    }
    if (current.size != null &&
        expected.size != null &&
        current.size != expected.size) {
      return false;
    }
    if (current.mTime != null &&
        expected.mTime != null &&
        current.mTime != expected.mTime) {
      return false;
    }
    return true;
  }
  static final _lockToken = RegExp(
    r'^<(?:[A-Za-z][A-Za-z0-9+.-]*:[A-Za-z0-9._~:/+%=-]+|[0-9]+)>$',
  );

  @override
  Future<RemoteFile> uploadDatabase(
    String localPath,
    String remotePath, {
    required RemoteFile? expected,
    void Function(int sent, int total)? onProgress,
  }) async {
    final client = _client;
    final file = io.File(localPath);
    final length = await file.length();
    if (length == 0) throw StateError('Empty database snapshot');

    final path = _safeEncodePath(remotePath);
    if (expected != null && _normalizeETag(expected.eTag) == null) {
      AnxLog.warning(
        'WebDAV provided no database ETag; '
        'falling back to size/mTime revision check under lock',
      );
    }

    final split = path.lastIndexOf('/');
    if (split <= 0) throw ArgumentError('Database path needs a collection');
    final parent = path.substring(0, split);
    final stage = '$parent/database-upload-${const Uuid().v4()}';
    final stagedFile = '$stage/snapshot.db';
    final occupied = '$stage/occupied';
    final probe = '$stage/probe';
    final root = client.uri.replaceFirst(RegExp(r'/+$'), '');
    String destination(String value) =>
        Uri.parse('$root/$value').replace(userInfo: '').toString();

    Future<int?> put(
      String name,
      Stream<List<int>> bytes,
      int size, {
      bool sendProgress = false,
    }) async {
      final response = await client.c.req<void>(
        client,
        'PUT',
        name,
        data: bytes,
        onSendProgress: sendProgress ? onProgress : null,
        optionsHandler: (options) {
          options.headers!['content-length'] = size;
          options.headers!['if-none-match'] = '*';
        },
      );
      return response.statusCode;
    }

    Future<int?> move(
      String source,
      String target, {
      required bool overwrite,
      String? lockToken,
    }) async {
      final url = destination(target);
      return (await client.c.req<void>(
        client,
        'MOVE',
        source,
        optionsHandler: (options) {
          options.headers!['destination'] = url;
          options.headers!['overwrite'] = overwrite ? 'T' : 'F';
          if (lockToken != null) {
            options.headers!['if'] =
                '<${destination(source)}> ($lockToken) <$url> ($lockToken)';
          }
        },
      )).statusCode;
    }

    Future<void> unlock(String name, String token) async {
      try {
        final response = await client.c.req<void>(
          client,
          'UNLOCK',
          name,
          optionsHandler: (options) => options.headers!['lock-token'] = token,
        );
        if (response.statusCode != 204) {
          AnxLog.warning('WebDAV database lock could not be released');
        }
      } catch (_) {
        AnxLog.warning('WebDAV database lock could not be released');
      }
    }

    Future<String> lock(String name) async {
      final response = await client.c.req<String>(
        client,
        'LOCK',
        name,
        data:
            '<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/>'
            '</D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>',
        optionsHandler: (options) {
          options.contentType = 'application/xml; charset=utf-8';
          options.headers!['depth'] = 'infinity';
          options.headers!['timeout'] = 'Second-300';
        },
      );
      final token = response.headers.value('lock-token');
      if (token == null || !_lockToken.hasMatch(token)) {
        throw StateError(
          'WebDAV could not lock the database for safe replacement '
          '(HTTP ${response.statusCode}); kept the remote database',
        );
      }
      final body = response.data ?? '';
      final timeout = response.headers.value('timeout') ??
          RegExp(r'<(?:[\w.-]+:)?timeout>\s*(Second-[0-9]+)\s*</',
                  caseSensitive: false)
              .firstMatch(body)
              ?.group(1);
      final bounded = timeout == null
          ? null
          : int.tryParse(RegExp(r'^Second-([0-9]+)$', caseSensitive: false)
                                      .firstMatch(timeout)
                  ?.group(1) ??
              '');
      if (response.statusCode != 200 ||
          bounded == null ||
          bounded < 1 ||
          bounded > 300) {
        await unlock(name, token);
        throw StateError(
          'WebDAV did not grant a short database lock; kept the remote database',
        );
      }
      // The actual MOVE must require the token even when the lease has
      // expired. That behavior is checked on a disposable collection.
      return token;
    }

    // Fallback for servers that ignore MOVE Overwrite/If conditions (or
    // cannot lock): upload straight to the live path, then verify by
    // reading it back and comparing size + SHA256. Still refuse when the
    // remote database no longer matches the expected revision.
    Future<RemoteFile> publishDirect(String reason) async {
      AnxLog.warning(
        'WebDAV does not enforce conditional MOVE ($reason); '
        'falling back to direct upload with read-back verification',
      );
      final current = await readProps(remotePath);
      if (expected == null) {
        if (current != null) {
          throw StateError('Remote database changed; retry after syncing');
        }
      } else if (current == null || !_sameRevision(current, expected)) {
        throw StateError('Remote database changed; retry after syncing');
      }
      final response = await client.c.req<void>(
        client,
        'PUT',
        path,
        data: file.openRead(),
        onSendProgress: onProgress,
        optionsHandler: (options) {
          options.headers!['content-length'] = length;
        },
      );
      final code = response.statusCode;
      if (code != 200 && code != 201 && code != 204) {
        throw StateError('WebDAV database upload failed (HTTP $code)');
      }
      final result = await client.readProps(path);
      if (result.size != length) {
        throw StateError('WebDAV database upload could not be verified');
      }
      final downloaded = await client.c.req<ResponseBody>(
        client,
        'GET',
        path,
        optionsHandler: (options) => options.responseType = ResponseType.stream,
      );
      final body = downloaded.data;
      if (downloaded.statusCode != 200 || body == null) {
        await body?.stream.drain<void>();
        throw StateError('Could not read back the uploaded WebDAV database');
      }
      final remoteDigest = await sha256.bind(body.stream).first;
      if (remoteDigest != await sha256.bind(file.openRead()).first) {
        throw StateError('Uploaded WebDAV database did not match the snapshot');
      }
      return result.toRemoteFile();
    }

    // Clean up staging collections left by interrupted uploads (older
    // than an hour, so a concurrent upload is not disturbed); leftovers
    // can make later requests conflict on strict servers.
    try {
      final cutoff = DateTime.now().subtract(const Duration(hours: 1));
      for (final entry in await readDir(parent)) {
        final name = entry.name ?? '';
        if (entry.isDir == true &&
            name.startsWith('database-upload-') &&
            entry.mTime != null &&
            entry.mTime!.isBefore(cutoff)) {
          try {
            await client.remove('$parent/$name');
          } catch (_) {}
        }
      }
    } catch (_) {}

    var collection = await client.c.wdMkcol(client, stage);
    if (collection.statusCode == 409) {
      await mkdirAll(parent);
      collection = await client.c.wdMkcol(client, stage);
    }
    if (collection.statusCode != io.HttpStatus.created) {
      return publishDirect(
          'staging collection unavailable (HTTP ${collection.statusCode})');
    }

    try {
      final status = await put(
        stagedFile,
        file.openRead(),
        length,
        sendProgress: true,
      );
      if (status == 409) {
        return publishDirect('staged upload conflict');
      }
      if (status != io.HttpStatus.created) {
        throw StateError('WebDAV snapshot upload failed (HTTP $status)');
      }
      if ((await client.readProps(stagedFile)).size != length) {
        throw StateError('Incomplete WebDAV database snapshot');
      }
      final downloaded = await client.c.req<ResponseBody>(
        client,
        'GET',
        stagedFile,
        optionsHandler: (options) => options.responseType = ResponseType.stream,
      );
      final body = downloaded.data;
      if (downloaded.statusCode != 200 || body == null) {
        await body?.stream.drain<void>();
        throw StateError('Could not read back the staged WebDAV database');
      }
      final remoteDigest = await sha256.bind(body.stream).first;
      if (remoteDigest != await sha256.bind(file.openRead()).first) {
        throw StateError('Staged WebDAV database did not match the snapshot');
      }

      // Check destination preconditions using only this upload's files, before
      // sending any MOVE to the live database. Some WebDAV implementations
      // accept MOVE syntax but ignore destination conditions.
      if (await put(occupied, Stream.value([0]), 1) != 201 ||
          await put(probe, Stream.value([1, 2]), 2) != 201) {
        return publishDirect('probe upload failed');
      }
      if (await move(probe, occupied, overwrite: false) != 412 ||
          (await client.readProps(occupied)).size != 1) {
        return publishDirect('no-overwrite condition not enforced');
      }

      if (expected != null) {
        final String probeToken;
        try {
          probeToken = await lock(stage);
        } on StateError {
          return publishDirect('database lock not granted');
        }
        var lockEnforced = true;
        try {
          if (await move(probe, occupied, overwrite: true) != 423 ||
              (await client.readProps(occupied)).size != 1) {
            lockEnforced = false;
          } else if (await move(
                probe,
                occupied,
                overwrite: true,
                lockToken: probeToken,
              ) !=
              204) {
            lockEnforced = false;
          }
        } finally {
          await unlock(stage, probeToken);
        }
        if (!lockEnforced) {
          return publishDirect('destination lock not enforced');
        }
        if (await put(probe, Stream.value([3, 4, 5]), 3) != 201 ||
            await move(
                  probe,
                  occupied,
                  overwrite: true,
                  lockToken: probeToken,
                ) !=
                412 ||
            (await client.readProps(occupied)).size != 2) {
          return publishDirect('released lock still accepted');
        }

        // Lock the parent, not the live file: some servers turn LOCK on a
        // missing file into a zero-byte resource. Hold this lock only during
        // the final revision check and MOVE, after sending the large file.
        final String token;
        try {
          token = await lock(parent);
        } on StateError {
          return publishDirect('parent lock not granted');
        }
        try {
          final locked = await readProps(remotePath);
          if (locked == null || !_sameRevision(locked, expected)) {
            throw StateError('Remote database changed; retry after syncing');
          }
          final status = await move(
            stagedFile,
            path,
            overwrite: true,
            lockToken: token,
          );
          if (status != 204) {
            throw StateError(
              'WebDAV database replacement failed (HTTP $status)',
            );
          }
          final result = await client.readProps(path);
          if (result.size != length) {
            throw StateError(
              'WebDAV database replacement could not be verified',
            );
          }
          return result.toRemoteFile();
        } finally {
          await unlock(parent, token);
        }
      }

      final published = await move(stagedFile, path, overwrite: false);
      if (published != 201 && published != 204) {
        throw StateError('WebDAV database creation failed (HTTP $published)');
      }
      final result = await client.readProps(path);
      if (result.size != length) {
        throw StateError('WebDAV database creation could not be verified');
      }
      return result.toRemoteFile();
    } finally {
      for (final entry in [stagedFile, occupied, probe]) {
        try {
          await client.remove(entry);
        } catch (_) {
          // An accepted MOVE already removed a staged object.
        }
      }
      try {
        if ((await readDir(stage)).isEmpty) await client.remove(stage);
      } catch (_) {
        AnxLog.warning('Failed to clean up a staged WebDAV snapshot');
      }
    }
  }

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    await _client.read2File(
      _safeEncodePath(remotePath),
      localPath,
      onProgress: onProgress,
    );
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    try {
      return await readDir(path);
    } catch (e) {
      if (e is DioException && e.response?.statusCode == 404) {
        await mkdirAll(path);
        return [];
      }
      rethrow;
    }
  }

  @override
  String get protocolName => 'WebDAV';

  @override
  Map<String, dynamic> get config => Map.from(_config);

  @override
  void updateConfig(Map<String, dynamic> newConfig) {
    _config.addAll(newConfig);
    _initClient();
  }

  @override
  bool get isConfigured {
    return _config.containsKey('url') &&
        _config.containsKey('username') &&
        _config.containsKey('password') &&
        _config['url']?.isNotEmpty == true &&
        _config['username']?.isNotEmpty == true &&
        _config['password']?.isNotEmpty == true;
  }

  String _safeEncodePath(String path) {
    return Uri.encodeComponent(path).replaceAll('%2F', '/');
  }
}

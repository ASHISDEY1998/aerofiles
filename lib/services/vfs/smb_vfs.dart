import 'dart:async';
import 'dart:io';
import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../../models/network_connection.dart';
import '../../models/vfs_node.dart';
import '../log_service.dart';
import 'folder_error.dart';
import 'byte_range.dart';
import 'loopback_secret.dart';
import 'transfer_cursor.dart';
import 'vfs_provider.dart';
import 'remote_files.dart';

class SmbVfs with NetworkTransfers, RandomWrites implements VfsProvider {
  final NetworkConnection connection;
  final Map<String, Smb2Pool> _activePools = {};
  HttpServer? _streamServer;
  int _streamPort = 8999;
  final _streamSecret = LoopbackSecret();
  String _defaultShare = '';

  SmbVfs(this.connection) {
    RemoteFiles.instance.register(this);
    String path = connection.path.trim();
    if (path.startsWith('/')) path = path.substring(1);
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    if (segments.isNotEmpty) {
      _defaultShare = segments.first;
    }
  }

  @override
  String get providerId => connection.id;

  @override
  String get displayName => connection.name;

  @override
  String get rootPath => '';

  Future<void> connect() async {
    await _startStreamingBridge();
  }

  Future<Smb2Pool> _getPoolForShare(String shareName) async {
    if (_activePools.containsKey(shareName)) {
      return _activePools[shareName]!;
    }

    LogService.instance.info('SMB', 'Connecting to SMB host ${connection.host}, share: $shareName');
    final pool = await Smb2Pool.connect(
      host: connection.host,
      share: shareName,
      user: connection.isAnonymous || connection.username.isEmpty ? null : connection.username,
      password: connection.isAnonymous || connection.password.isEmpty ? null : connection.password,
      workers: 4,
    );
    _activePools[shareName] = pool;
    LogService.instance.info('SMB', 'Connected successfully to share: $shareName');
    return pool;
  }

  /// Runs [op] on the share's connection. A connection kept from earlier can be dead
  /// after the phone slept or changed network: then it connects again and tries once more.
  Future<T> _withPool<T>(String share, Future<T> Function(Smb2Pool pool) op) async {
    final reused = _activePools.containsKey(share);
    try {
      return await op(await _getPoolForShare(share));
    } catch (e) {
      if (!reused || !isConnectionFailure(e)) rethrow;
      LogService.instance.warn('SMB_VFS', 'Connection to $share was lost, connecting again: $e');
      resetConnection();
      return await op(await _getPoolForShare(share));
    }
  }

  @visibleForTesting
  static bool isConnectionFailure(Object e) =>
      (e is Smb2Exception && e.isConnectionError) || e is SocketException || e is TimeoutException;

  /// Drops connections that died with the network so the next access connects again.
  void resetConnection() {
    for (final pool in _activePools.values) {
      unawaited(Future.sync(pool.disconnect).catchError((_) {}));
    }
    _activePools.clear();
  }

  Future<void> _startStreamingBridge() async {
    if (_streamServer != null) return;
    try {
      _streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _streamPort = _streamServer!.port;
      _streamServer!.listen(_handleStreamRequest);
    } catch (_) {}
  }

  Future<void> _handleStreamRequest(HttpRequest request) async {
    if (!await _streamSecret.admit(request)) return;
    final rawPath = request.uri.queryParameters['path'];
    if (rawPath == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final clean = rawPath.startsWith('/') ? rawPath.substring(1) : rawPath;
    final parts = clean.split('/');
    if (parts.isEmpty) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    final shareName = _defaultShare.isNotEmpty ? _defaultShare : parts.first;
    final filePath = _defaultShare.isNotEmpty ? clean : parts.skip(1).join('/');

    try {
      final pool = await _getPoolForShare(shareName);
      final totalSize = await pool.fileSize(filePath);
      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      final range = ByteRange.parse(rangeHeader, totalSize);
      if (range != null && range.isUnsatisfiable) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalSize');
        await request.response.close();
        return;
      }
      final isRange = range != null;
      final start = range?.start ?? 0;
      final end = range?.end ?? (totalSize > 0 ? totalSize - 1 : 0);

      final contentLength = totalSize > 0 ? (end - start) + 1 : 0;
      final response = request.response;

      // Determine accurate MIME content type
      final ext = p.extension(filePath).toLowerCase();
      ContentType contentType;
      if (ext == '.jpg' || ext == '.jpeg') {
        contentType = ContentType('image', 'jpeg');
      } else if (ext == '.png') {
        contentType = ContentType('image', 'png');
      } else if (ext == '.webp') {
        contentType = ContentType('image', 'webp');
      } else if (ext == '.gif') {
        contentType = ContentType('image', 'gif');
      } else if (ext == '.bmp') {
        contentType = ContentType('image', 'bmp');
      } else if (ext == '.mp4' || ext == '.m4v') {
        contentType = ContentType('video', 'mp4');
      } else if (ext == '.mkv') {
        contentType = ContentType('video', 'x-matroska');
      } else if (ext == '.webm') {
        contentType = ContentType('video', 'webm');
      } else if (ext == '.avi') {
        contentType = ContentType('video', 'x-msvideo');
      } else if (ext == '.mov') {
        contentType = ContentType('video', 'quicktime');
      } else if (ext == '.wmv') {
        contentType = ContentType('video', 'x-ms-wmv');
      } else if (ext == '.flv') {
        contentType = ContentType('video', 'x-flv');
      } else if (ext == '.ts' || ext == '.m2ts' || ext == '.mts') {
        contentType = ContentType('video', 'mp2t');
      } else if (ext == '.vob') {
        contentType = ContentType('video', 'x-ms-vob');
      } else if (ext == '.3gp') {
        contentType = ContentType('video', '3gpp');
      } else if (ext == '.ogv') {
        contentType = ContentType('video', 'ogg');
      } else if (ext == '.mpg' || ext == '.mpeg') {
        contentType = ContentType('video', 'mpeg');
      } else if (ext == '.mp3') {
        contentType = ContentType('audio', 'mpeg');
      } else if (ext == '.flac') {
        contentType = ContentType('audio', 'flac');
      } else if (ext == '.wav') {
        contentType = ContentType('audio', 'wav');
      } else {
        contentType = ContentType('application', 'octet-stream');
      }

      response.headers.contentType = contentType;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set('Access-Control-Allow-Origin', '*');

      if (isRange && totalSize > 0) {
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalSize');
      } else {
        response.statusCode = HttpStatus.ok;
      }
      if (totalSize > 0) {
        response.headers.contentLength = contentLength;
      }

      if (request.method == 'HEAD' || contentLength == 0) {
        await response.close();
        return;
      }

      bool clientClosed = false;
      response.done.catchError((_) {
        clientClosed = true;
      });

      // Stream in 128KB chunks for instant seeking
      const chunkSize = 128 * 1024;
      final cursor = TransferCursor(contentLength);

      while (!clientClosed) {
        final toRead = cursor.nextLength(chunkSize);
        if (toRead <= 0) break;
        final bytes = await pool.readFileRange(filePath, offset: start + cursor.position, length: toRead);
        if (bytes.isEmpty || clientClosed) break;
        try {
          response.add(bytes);
          await response.flush();
        } catch (_) {
          break; // Client aborted/closed connection
        }
        cursor.advance(bytes.length);
      }

      if (!clientClosed) {
        try {
          await response.close();
        } catch (_) {}
      }
    } catch (_) {
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    }
  }

  /// Connects again and retries once if an existing connection turns out to be dead.
  Future<List<Smb2DirEntry>> _readFolder(String shareName, String subPath) async {
    final reused = _activePools.containsKey(shareName);
    try {
      return await (await _getPoolForShare(shareName)).listDirectory(subPath);
    } on Smb2Exception catch (e) {
      if (!e.isConnectionError) rethrow;
      resetConnection();
      if (!reused) rethrow;
      return _readFolder(shareName, subPath);
    }
  }

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    await connect();

    String cleanPath = path.trim();
    if (cleanPath.startsWith('/')) cleanPath = cleanPath.substring(1);

    // If no default share configured AND at root level:
    // Try share enumeration with 4s timeout
    if (_defaultShare.isEmpty && cleanPath.isEmpty) {
      try {
        final shares = await Smb2Pool.listSharesOn(
          host: connection.host,
          user: connection.isAnonymous || connection.username.isEmpty ? null : connection.username,
          password: connection.isAnonymous || connection.password.isEmpty ? null : connection.password,
          timeoutSeconds: 4,
        );

        final List<VfsNode> shareNodes = [];
        for (final s in shares) {
          // Skip IPC$ and administrative hidden shares
          if (s.name == 'IPC\$' || s.name.endsWith(r'$')) continue;
          shareNodes.add(
            VfsNode(
              path: s.name,
              name: s.name,
              size: 0,
              isDirectory: true,
              modified: DateTime.now(),
              remoteStorageId: connection.id,
            ),
          );
        }
        if (shareNodes.isNotEmpty) {
          return shareNodes;
        } else {
          throw Exception('No accessible shares found on ${connection.host}. Please verify permissions or specify a share name.');
        }
      } catch (e) {
        throw Exception('Cannot connect to SMB server at ${connection.host}:${connection.port}. Check host IP, network, and credentials.');
      }
    }

    // Determine target share and subpath
    final (shareName, subPath) = _resolveShareAndSub(cleanPath);

    final List<VfsNode> nodes = [];
    try {
      final list = await _readFolder(shareName, subPath);

      for (final item in list) {
        if (item.name == '.' || item.name == '..') continue;

        final itemFullPath = _defaultShare.isNotEmpty
            ? (subPath.isEmpty ? item.name : '$subPath/${item.name}')
            : (subPath.isEmpty ? '$shareName/${item.name}' : '$shareName/$subPath/${item.name}');

        nodes.add(
          VfsNode(
            path: itemFullPath,
            name: item.name,
            size: item.size,
            isDirectory: item.isDirectory,
            modified: item.stat.modified,
            remoteStorageId: connection.id,
          ),
        );
      }

      nodes.sort((a, b) {
        if (a.isDirectory && !b.isDirectory) return -1;
        if (!a.isDirectory && b.isDirectory) return 1;
        return a.name.toLowerCase().compareTo(b.name.toLowerCase());
      });
    } catch (e) {
      LogService.instance.warn('SMB_VFS', 'Failed to list $path: $e');
      throw FolderException.from(e, connection.name);
    }

    return nodes;
  }

  @override
  Future<VfsNode?> getMetadata(String path) async {
    return null;
  }

  @visibleForTesting
  (String, String) resolveShareAndSub(String remotePath) => _resolveShareAndSub(remotePath);

  (String, String) _resolveShareAndSub(String remotePath) {
    var clean = remotePath.trim();
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    while (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }

    if (clean.isEmpty) {
      final share = _defaultShare.isNotEmpty ? _defaultShare : 'DATA';
      return (share, '');
    }

    final segments = clean.split('/').where((s) => s.isNotEmpty).toList();
    if (_defaultShare.isNotEmpty) {
      if (segments.isNotEmpty && segments.first.toLowerCase() == _defaultShare.toLowerCase()) {
        final sub = segments.skip(1).join('/');
        return (_defaultShare, sub);
      } else {
        return (_defaultShare, clean);
      }
    } else {
      final share = segments.first;
      final sub = segments.skip(1).join('/');
      return (share, sub);
    }
  }

  Future<void> _ensureDirectoryExists(Smb2Pool pool, String path) async {
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    String current = '';
    for (final seg in segments) {
      current = current.isEmpty ? seg : '$current/$seg';
      try {
        await pool.mkdir(current);
      } catch (e) {
        // Fine when it already exists; anything else (a lost connection) is an error
        if (isConnectionFailure(e)) rethrow;
        final stat = await pool.stat(current).catchError((_) => throw e);
        if (!stat.isDirectory) rethrow;
      }
    }
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    try {
      final full = parentPath.isEmpty ? dirName : p.join(parentPath, dirName);
      final (share, sub) = _resolveShareAndSub(full);
      await _withPool(share, (pool) => _ensureDirectoryExists(pool, sub));
      return true;
    } catch (e, st) {
      LogService.instance.error('SMB_VFS', 'Failed to create directory $dirName in $parentPath: $e', e, st);
      return false;
    }
  }

  @override
  Future<bool> rename(String path, String newName) async {
    try {
      final (share, sub) = _resolveShareAndSub(path);
      final targetSub = p.join(p.dirname(sub), newName);
      await _withPool(share, (pool) => pool.rename(sub, targetSub));
      return true;
    } catch (e, st) {
      LogService.instance.error('SMB_VFS', 'Failed to rename $path to $newName: $e', e, st);
      return false;
    }
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    try {
      final (share, sub) = _resolveShareAndSub(path);
      if (sub.isEmpty) return false;

      await _withPool(share, (pool) => _deleteRecursive(pool, sub));
      return true;
    } catch (e, st) {
      LogService.instance.error('SMB_VFS', 'Failed to delete $path: $e', e, st);
      return false;
    }
  }

  Future<void> _deleteRecursive(Smb2Pool pool, String subPath) async {
    final stat = await pool.stat(subPath);
    if (stat.isDirectory) {
      final children = await pool.listDirectory(subPath);
      for (final child in children) {
        if (child.name == '.' || child.name == '..') continue;
        final childSub = subPath.isEmpty ? child.name : '$subPath/${child.name}';
        await _deleteRecursive(pool, childSub);
      }
      await pool.rmdir(subPath);
    } else {
      await pool.deleteFile(subPath);
    }
  }

  @override
  Future<int?> remoteFileSize(String path) async {
    try {
      final (share, sub) = _resolveShareAndSub(path);
      return await (await _getPoolForShare(share)).fileSize(sub);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<WritableFile> openForWrite(String path, {required bool truncate}) async {
    final (share, sub) = _resolveShareAndSub(path);
    final pool = await _getPoolForShare(share);
    final handle = await pool.openFileWrite(sub);
    if (truncate) await pool.ftruncateHandle(handle, 0);
    return _SmbWritable(pool, handle);
  }

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    lastTransferError = null;
    Smb2PoolHandle? handle;
    Smb2Pool? pool;
    try {
      final (share, sub) = _resolveShareAndSub(remotePath);
      pool = await _getPoolForShare(share);
      final totalBytes = await localFile.length();

      LogService.instance.info('SMB_VFS', 'Starting streaming upload to "$share/$sub" ($totalBytes bytes)');

      final parent = p.dirname(sub);
      if (parent.isNotEmpty && parent != '.' && parent != '/') {
        await _ensureDirectoryExists(pool, parent);
      }

      handle = await pool.openFileWrite(sub);
      try {
        await pool.ftruncateHandle(handle, 0);
      } catch (_) {}

      final cursor = TransferCursor(totalBytes);
      final stream = localFile.openRead();
      await for (final chunk in stream) {
        if (isCanceled?.call() == true) {
          LogService.instance.warn('SMB_VFS', 'Transfer canceled by user for $sub');
          throw Exception('Transfer canceled by user');
        }

        final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        await pool.writeToHandle(handle, bytes, offset: cursor.position);
        cursor.advance(bytes.length);
        onProgress?.call(cursor.position, totalBytes);
      }

      await pool.closeHandle(handle);
      handle = null;
      LogService.instance.info('SMB_VFS', 'Streaming upload completed for "$share/$sub" (${cursor.position} / $totalBytes bytes)');
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('SMB_VFS', 'writeLocalFile error for $remotePath: $e', e, st);
      if (handle != null && pool != null) {
        try {
          await pool.closeHandle(handle);
        } catch (_) {}
      }
      return false;
    }
  }

  @override
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    lastTransferError = null;
    RandomAccessFile? sink;
    try {
      final (share, sub) = _resolveShareAndSub(remotePath);
      final pool = await _getPoolForShare(share);

      await localFile.parent.create(recursive: true);
      sink = await localFile.open(mode: FileMode.write);

      // Not pool.streamFile(): it fails for files over 1 GB, see TransferCursor
      final (handle, size) = await pool.openFileWithSize(sub);
      try {
        final cursor = TransferCursor(size);
        int length;
        while ((length = cursor.nextLength(1024 * 1024)) > 0) {
          if (isCanceled?.call() == true) throw Exception('Transfer canceled by user');
          final chunk = await pool.readFromHandle(handle, offset: cursor.position, length: length);
          if (chunk.isEmpty) throw Exception('The file became shorter while it was copied');
          await sink.writeFrom(chunk);
          cursor.advance(chunk.length);
          onProgress?.call(cursor.position, size);
        }
      } finally {
        await pool.closeHandle(handle);
      }

      await sink.close();
      sink = null;
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('SMB_VFS', 'readToLocalFile error for $remotePath: $e', e, st);
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      return false;
    }
  }

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async => false;

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    // On the server itself: only within one share, where it is a rename
    try {
      final (share, sub) = _resolveShareAndSub(sourcePath);
      final (destShare, destSub) = _resolveShareAndSub(destPath);
      if (share != destShare || sub.isEmpty || destSub.isEmpty) return false;
      await _withPool(share, (pool) => pool.rename(sub, destSub));
      onProgress?.call(1.0);
      return true;
    } catch (e) {
      LogService.instance.warn('SMB_VFS', 'Server move failed for $sourcePath: $e');
      return false;
    }
  }

  @override
  Future<String> getPlaybackUri(String path) async {
    await _startStreamingBridge();
    return 'http://127.0.0.1:$_streamPort/${_streamSecret.value}/stream?path=${Uri.encodeComponent(path)}';
  }

  void dispose() {
    _streamServer?.close(force: true);
    _streamServer = null;
    for (final pool in _activePools.values) {
      pool.disconnect();
    }
    _activePools.clear();
  }
}

class _SmbWritable implements WritableFile {
  _SmbWritable(this._pool, this._handle);
  final Smb2Pool _pool;
  final Smb2PoolHandle _handle;

  @override
  Future<void> write(List<int> bytes, int offset) =>
      _pool.writeToHandle(_handle, bytes is Uint8List ? bytes : Uint8List.fromList(bytes), offset: offset);

  @override
  Future<void> close() => _pool.closeHandle(_handle);
}

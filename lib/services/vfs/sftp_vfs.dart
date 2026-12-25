import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';
import 'package:path/path.dart' as p;
import '../../models/network_connection.dart';
import '../../models/vfs_node.dart';
import '../log_service.dart';
import '../settings_service.dart';
import 'transfer_cursor.dart';
import 'folder_error.dart';
import 'byte_range.dart';
import 'loopback_secret.dart';
import 'vfs_provider.dart';
import 'remote_files.dart';

class SftpVfs with NetworkTransfers, RandomWrites implements VfsProvider {
  final NetworkConnection connection;
  SSHClient? _client;
  SftpClient? _sftp;
  HttpServer? _streamServer;
  int _streamPort = 0;
  final _streamSecret = LoopbackSecret();

  SftpVfs(this.connection) {
    RemoteFiles.instance.register(this);
  }

  @override
  String get providerId => connection.id;

  @override
  String get displayName => connection.name;

  @override
  String get rootPath => connection.path.isNotEmpty ? connection.path : '/';

  Future<SftpClient> _getSftp() async {
    if (_sftp != null) return _sftp!;

    final socket = await SSHSocket.connect(
      connection.host,
      connection.port,
      timeout: const Duration(seconds: 10),
    );

    _hostKeyRefused = false;
    _client = SSHClient(
      socket,
      username: connection.username,
      onPasswordRequest: () => connection.password,
      onVerifyHostKey: (_, fingerprint) => _acceptHostKey(hostKeyId(fingerprint)),
    );

    try {
      _sftp = await _client!.sftp();
    } catch (e) {
      _client?.close();
      _client = null;
      if (_hostKeyRefused) throw FolderException(hostKeyChangedMessage(connection.name));
      rethrow;
    }
    return _sftp!;
  }

  bool _hostKeyRefused = false;

  /// The server must show the key it showed the first time. A connection saved before keys were
  /// stored keeps the first key it sees.
  Future<bool> _acceptHostKey(String id) async {
    final saved = SettingsService.instance.savedConnections.where((c) => c.id == connection.id).firstOrNull;
    final known = saved?.trustedCertificates ?? connection.trustedCertificates;
    if (known.contains(id)) return true;
    if (known.isEmpty) {
      if (saved != null) await SettingsService.instance.saveConnection(saved.trusting([id]));
      LogService.instance.info('SFTP_VFS', 'Remembered the host key of ${connection.host}');
      return true;
    }
    _hostKeyRefused = true;
    LogService.instance.warn('SFTP_VFS', 'Refused ${connection.host}: its host key has changed');
    return false;
  }

  static String hostKeyChangedMessage(String server) =>
      'The identity of $server has changed, so it may not be your server. Open it from the Network tab '
      'to check it.';

  /// The SHA-256 fingerprint as OpenSSH shows it, e.g. by `ssh-keygen -lf`.
  static String hostKeyId(List<int> fingerprint) => 'SHA256:${base64Encode(fingerprint).replaceAll('=', '')}';

  /// The fingerprint of the key [host] identifies itself with. Nothing is logged in.
  static Future<String> hostKeyOf(String host, int port) async {
    final socket = await SSHSocket.connect(host, port, timeout: const Duration(seconds: 6));
    final found = Completer<String>();
    final client = SSHClient(
      socket,
      username: 'aerofiles',
      onVerifyHostKey: (_, fingerprint) {
        if (!found.isCompleted) found.complete(hostKeyId(fingerprint));
        return false; // Stops here: only the key is needed
      },
    );
    client.authenticated.ignore();
    client.done.ignore();
    try {
      return await found.future.timeout(const Duration(seconds: 10));
    } finally {
      client.close();
    }
  }

  /// Connects again and retries once if an existing connection turns out to be dead.
  Future<List<SftpName>> _readFolder(String path) async {
    final reused = _sftp != null;
    try {
      final sftp = await _getSftp();
      return await sftp.listdir(path).timeout(const Duration(seconds: 30));
    } on SftpStatusError {
      rethrow; // The server answered, so the connection is fine
    } catch (_) {
      resetConnection();
      if (!reused) rethrow;
      return _readFolder(path);
    }
  }

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    final List<VfsNode> nodes = [];
    try {
      final items = await _readFolder(path);

      for (final item in items) {
        final name = item.filename;
        if (name == '.' || name == '..') continue;

        final isDir = item.attr.isDirectory;
        nodes.add(
          VfsNode(
            path: p.join(path, name),
            name: name,
            size: item.attr.size ?? 0,
            isDirectory: isDir,
            modified: DateTime.fromMillisecondsSinceEpoch((item.attr.modifyTime ?? 0) * 1000),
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
      LogService.instance.warn('SFTP_VFS', 'Failed to list $path: $e');
      throw FolderException.from(e, connection.name);
    }

    return nodes;
  }

  @override
  Future<VfsNode?> getMetadata(String path) async => null;

  /// Runs [op] on the SFTP session. A session kept from earlier can be dead after the
  /// phone slept or changed network: then it connects again and tries once more.
  /// Errors the server itself reports (no such file, no permission) are not retried.
  Future<T> _withSftp<T>(Future<T> Function(SftpClient sftp) op) async {
    final reused = _sftp != null;
    try {
      return await op(await _getSftp());
    } on SftpStatusError {
      rethrow;
    } catch (e) {
      if (!reused) rethrow;
      LogService.instance.warn('SFTP_VFS', 'Connection was lost, connecting again: $e');
      resetConnection();
      return await op(await _getSftp());
    }
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    try {
      await _withSftp((sftp) => sftp.mkdir(p.join(parentPath, dirName)));
      return true;
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Failed to create $dirName in $parentPath: $e');
      return false;
    }
  }

  @override
  Future<bool> rename(String path, String newName) async {
    try {
      await _withSftp((sftp) => sftp.rename(path, p.join(p.dirname(path), newName)));
      return true;
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Failed to rename $path: $e');
      return false;
    }
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    final clean = path.replaceAll(RegExp(r'/+$'), '');
    if (clean.isEmpty) return false;
    try {
      await _withSftp((sftp) => _deleteRecursive(sftp, clean));
      return true;
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Failed to delete $path: $e');
      return false;
    }
  }

  /// Deletes a file, or a folder with everything inside it. A link inside is removed
  /// as a link: what it points to is never followed or deleted.
  Future<void> _deleteRecursive(SftpClient sftp, String path) async {
    final attrs = await sftp.stat(path, followLink: false);
    if (!attrs.isDirectory || attrs.isSymbolicLink) {
      await sftp.remove(path);
      return;
    }
    for (final child in await sftp.listdir(path)) {
      if (child.filename == '.' || child.filename == '..') continue;
      await _deleteRecursive(sftp, '$path/${child.filename}');
    }
    await sftp.rmdir(path);
  }

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async => false;

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    try {
      await _withSftp((sftp) => sftp.rename(sourcePath, destPath));
      onProgress?.call(1.0);
      return true;
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Server move failed for $sourcePath: $e');
      return false;
    }
  }

  Future<void> _ensureDirectoryExists(SftpClient sftp, String path) async {
    final segments = path.split('/').where((s) => s.isNotEmpty).toList();
    String current = path.startsWith('/') ? '/' : '';
    for (final seg in segments) {
      current = current == '/' ? '/$seg' : (current.isEmpty ? seg : '$current/$seg');
      try {
        await sftp.mkdir(current);
      } catch (_) {}
    }
  }

  @override
  Future<int?> remoteFileSize(String path) async {
    try {
      return (await (await _getSftp()).stat(path)).size;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<WritableFile> openForWrite(String path, {required bool truncate}) async {
    final sftp = await _getSftp();
    var mode = SftpFileOpenMode.create | SftpFileOpenMode.write;
    if (truncate) mode = mode | SftpFileOpenMode.truncate;
    return _SftpWritable(await sftp.open(path, mode: mode));
  }

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    lastTransferError = null;
    SftpFile? sftpFile;
    try {
      final sftp = await _getSftp();
      final totalBytes = await localFile.length();

      final parent = p.dirname(remotePath);
      if (parent.isNotEmpty && parent != '/' && parent != '.') {
        await _ensureDirectoryExists(sftp, parent);
      }

      sftpFile = await sftp.open(
        remotePath,
        mode: SftpFileOpenMode.create | SftpFileOpenMode.truncate | SftpFileOpenMode.write,
      );

      final cursor = TransferCursor(totalBytes);
      final stream = localFile.openRead();
      await for (final chunk in stream) {
        if (isCanceled?.call() == true) {
          throw Exception('Transfer canceled by user');
        }
        final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
        await sftpFile.write(Stream.value(bytes), offset: cursor.position).done;
        cursor.advance(bytes.length);
        onProgress?.call(cursor.position, totalBytes);
      }

      await sftpFile.close();
      sftpFile = null;
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('SFTP_VFS', 'writeLocalFile failed for $remotePath: $e', e, st);
      if (sftpFile != null) {
        try {
          await sftpFile.close();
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
    SftpFile? sftpFile;
    RandomAccessFile? sink;
    try {
      final sftp = await _getSftp();
      final stat = await sftp.stat(remotePath);
      final totalBytes = stat.size ?? 0;

      await localFile.parent.create(recursive: true);
      sink = await localFile.open(mode: FileMode.write);
      sftpFile = await sftp.open(remotePath, mode: SftpFileOpenMode.read);

      final output = sink;
      final cursor = TransferCursor(totalBytes);
      await _readBlocks(sftpFile, 0, totalBytes, (block) async {
        if (isCanceled?.call() == true) {
          throw Exception('Transfer canceled by user');
        }
        await output.writeFrom(block);
        cursor.advance(block.length);
        onProgress?.call(cursor.position, totalBytes);
        return true;
      });

      await sink.close();
      sink = null;
      await sftpFile.close();
      sftpFile = null;
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('SFTP_VFS', 'readToLocalFile failed for $remotePath: $e', e, st);
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (sftpFile != null) {
        try {
          await sftpFile.close();
        } catch (_) {}
      }
      return false;
    }
  }

  /// Reads [length] bytes from [start] in order, until [onBlock] returns false.
  ///
  /// Reading everything with one SftpFile.read() silently stops after 1 GB in release builds, see
  /// [TransferCursor]; small blocks are safe. Several are requested at once to keep it fast.
  Future<void> _readBlocks(
    SftpFile file,
    int start,
    int length,
    Future<bool> Function(Uint8List block) onBlock,
  ) async {
    const blockSize = 64 * 1024;
    const maxPending = 32;
    final requested = TransferCursor(length);
    final pending = Queue<(int, Future<Uint8List>)>();
    try {
      while (true) {
        int size;
        while (pending.length < maxPending && (size = requested.nextLength(blockSize)) > 0) {
          pending.add((size, file.readBytes(length: size, offset: start + requested.position)));
          requested.advance(size);
        }
        if (pending.isEmpty) return;
        final (expected, next) = pending.first;
        final block = await next;
        pending.removeFirst();
        if (block.length != expected) throw Exception('The file became shorter while it was read');
        if (!await onBlock(block)) return;
      }
    } finally {
      for (final (_, read) in pending) {
        read.ignore();
      }
    }
  }

  Future<void> _startStreamingBridge() async {
    if (_streamServer != null) return;
    try {
      _streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _streamPort = _streamServer!.port;
      _streamServer!.listen(_handleStreamRequest);
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Failed to bind SFTP HTTP streaming bridge: $e');
    }
  }

  Future<void> _handleStreamRequest(HttpRequest request) async {
    if (!await _streamSecret.admit(request)) return;
    final remotePath = request.uri.queryParameters['path'];
    if (remotePath == null || remotePath.isEmpty) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    SftpFile? sftpFile;
    try {
      final sftp = await _getSftp();
      final stat = await sftp.stat(remotePath);
      final totalSize = stat.size ?? 0;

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
      response.headers.contentType = _contentTypeForPath(remotePath);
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

      sftpFile = await sftp.open(remotePath, mode: SftpFileOpenMode.read);
      await _readBlocks(sftpFile, start, contentLength, (block) async {
        if (clientClosed) return false;
        try {
          response.add(block);
          await response.flush();
          return true;
        } catch (_) {
          return false;
        }
      });

      if (!clientClosed) {
        try {
          await response.close();
        } catch (_) {}
      }
    } catch (e) {
      LogService.instance.warn('SFTP_VFS', 'Stream error for $remotePath: $e');
      try {
        request.response.statusCode = HttpStatus.internalServerError;
        await request.response.close();
      } catch (_) {}
    } finally {
      if (sftpFile != null) {
        try {
          await sftpFile.close();
        } catch (_) {}
      }
    }
  }

  ContentType _contentTypeForPath(String filePath) {
    final ext = p.extension(filePath).toLowerCase();
    switch (ext) {
      case '.mp4':
      case '.m4v':
        return ContentType('video', 'mp4');
      case '.mkv':
        return ContentType('video', 'x-matroska');
      case '.webm':
        return ContentType('video', 'webm');
      case '.avi':
        return ContentType('video', 'x-msvideo');
      case '.mov':
        return ContentType('video', 'quicktime');
      case '.wmv':
        return ContentType('video', 'x-ms-wmv');
      case '.flv':
        return ContentType('video', 'x-flv');
      case '.ts':
      case '.m2ts':
      case '.mts':
        return ContentType('video', 'mp2t');
      case '.mp3':
        return ContentType('audio', 'mpeg');
      case '.flac':
        return ContentType('audio', 'flac');
      case '.wav':
        return ContentType('audio', 'wav');
      case '.jpg':
      case '.jpeg':
        return ContentType('image', 'jpeg');
      case '.png':
        return ContentType('image', 'png');
      default:
        return ContentType('application', 'octet-stream');
    }
  }

  /// Drops a connection that died with the network so the next access connects again.
  void resetConnection() {
    _sftp?.close();
    _sftp = null;
    _client?.close();
    _client = null;
  }

  void dispose() {
    _streamServer?.close(force: true);
    _streamServer = null;
    resetConnection();
  }

  @override
  Future<String> getPlaybackUri(String path) async {
    // Route SFTP media through a local HTTP byte-range proxy because bundled libmpv lacks libssh
    await _startStreamingBridge();
    if (_streamPort > 0) {
      return 'http://127.0.0.1:$_streamPort/${_streamSecret.value}/stream?path=${Uri.encodeComponent(path)}';
    }
    if (connection.username.isNotEmpty) {
      return 'sftp://${Uri.encodeComponent(connection.username)}:${Uri.encodeComponent(connection.password)}@${connection.host}:${connection.port}$path';
    }
    return 'sftp://${connection.host}:${connection.port}$path';
  }
}

class _SftpWritable implements WritableFile {
  _SftpWritable(this._file);
  final SftpFile _file;

  @override
  Future<void> write(List<int> bytes, int offset) =>
      _file.write(Stream.value(bytes is Uint8List ? bytes : Uint8List.fromList(bytes)), offset: offset).done;

  @override
  Future<void> close() => _file.close();
}

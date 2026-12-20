import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:webdav_client/webdav_client.dart' as webdav;
import '../../models/network_connection.dart';
import '../../models/vfs_node.dart';
import '../log_service.dart';
import 'folder_error.dart';
import 'vfs_provider.dart';
import 'remote_files.dart';

class WebDavVfs with NetworkTransfers implements VfsProvider {
  final NetworkConnection connection;
  late final webdav.Client _client;

  WebDavVfs(this.connection) {
    RemoteFiles.instance.register(this);
    _client = webdav.newClient(
      _url(),
      user: connection.username,
      password: connection.password,
      debug: false,
    )..setConnectTimeout(10000);
  }

  /// Address of the folder all paths are relative to.
  String _url([String login = '']) {
    final folder = connection.cleanSharePath;
    return '${connection.usesHttps ? 'https' : 'http'}://$login${connection.host}:${connection.port}'
        '${folder.isEmpty ? '' : '/$folder'}';
  }

  @override
  String get providerId => connection.id;

  @override
  String get displayName => connection.name;

  @override
  String get rootPath => '/';

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    final List<VfsNode> nodes = [];
    try {
      final list = await _client.readDir(path);
      for (final item in list) {
        final name = item.name ?? '';
        if (name.isEmpty || name == '.' || name == '..') continue;

        final isDir = item.isDir ?? false;
        nodes.add(
          VfsNode(
            path: item.path ?? p.join(path, name),
            name: name,
            size: item.size ?? 0,
            isDirectory: isDir,
            modified: item.mTime ?? DateTime.now(),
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
      LogService.instance.warn('WEBDAV_VFS', 'Failed to list $path: $e');
      throw FolderException.from(e, connection.name);
    }

    return nodes;
  }

  @override
  Future<VfsNode?> getMetadata(String path) async {
    return null;
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    try {
      await _client.mkdir(p.join(parentPath, dirName));
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> rename(String path, String newName) async {
    try {
      final target = p.posix.join(p.posix.dirname(path), newName);
      // Folder paths end with "/", and some servers need it on both sides
      await _client.rename(path, path.endsWith('/') ? '$target/' : target, false);
      return true;
    } catch (e, st) {
      LogService.instance.error('WEBDAV_VFS', 'Failed to rename $path to $newName: $e', e, st);
      return false;
    }
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    try {
      await _client.removeAll(path);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    // On the server itself (WebDAV COPY), never over another file
    try {
      await _client.copy(sourcePath, sourcePath.endsWith('/') && !destPath.endsWith('/') ? '$destPath/' : destPath, false);
      onProgress?.call(1.0);
      return true;
    } catch (e) {
      LogService.instance.warn('WEBDAV_VFS', 'Server copy failed for $sourcePath: $e');
      return false;
    }
  }

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    // On the server itself (WebDAV MOVE), never over another file
    try {
      await _client.rename(sourcePath, sourcePath.endsWith('/') && !destPath.endsWith('/') ? '$destPath/' : destPath, false);
      onProgress?.call(1.0);
      return true;
    } catch (e) {
      LogService.instance.warn('WEBDAV_VFS', 'Server move failed for $sourcePath: $e');
      return false;
    }
  }


  @override
  Future<int?> remoteFileSize(String path) async {
    try {
      // readProps() appends "/" to the file name, which many servers reject
      final name = p.basename(path);
      for (final item in await _client.readDir(p.dirname(path))) {
        if (item.name == name && item.isDir != true) {
          final size = item.size ?? 0;
          return size > 0 ? size : null; // 0 also means the server did not say
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    lastTransferError = null;
    try {
      final parent = p.dirname(remotePath);
      if (parent.isNotEmpty && parent != '/' && parent != '.') {
        try {
          await _client.mkdir(parent);
        } catch (_) {}
      }

      await _client.writeFromFile(
        localFile.path,
        remotePath,
        onProgress: (sent, total) {
          if (isCanceled?.call() == true) {
            throw Exception('Transfer canceled by user');
          }
          onProgress?.call(sent, total);
        },
      );
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('WEBDAV_VFS', 'writeLocalFile failed for $remotePath: $e', e, st);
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
    try {
      await localFile.parent.create(recursive: true);
      await _client.read2File(
        remotePath,
        localFile.path,
        onProgress: (sent, total) {
          if (isCanceled?.call() == true) {
            throw Exception('Transfer canceled by user');
          }
          onProgress?.call(sent, total);
        },
      );
      return true;
    } catch (e, st) {
      lastTransferError = e;
      LogService.instance.error('WEBDAV_VFS', 'readToLocalFile failed for $remotePath: $e', e, st);
      return false;
    }
  }

  void dispose() {}

  @override
  Future<String> getPlaybackUri(String path) async {
    // Return streaming authenticated HTTP/HTTPS URL for direct playback in libmpv
    final login = connection.username.isEmpty
        ? ''
        : '${Uri.encodeComponent(connection.username)}:${Uri.encodeComponent(connection.password)}@';
    // Parsed to encode spaces and the like, the same way the client does for its requests
    return Uri.parse('${_url(login)}${path.startsWith('/') ? '' : '/'}$path').toString();
  }
}

import 'dart:io';
import 'dart:isolate';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import '../../models/vfs_node.dart';
import '../recycle_bin_service.dart';
import '../safe_files.dart';
import 'folder_error.dart';
import 'transfer_cursor.dart';
import 'vfs_provider.dart';

class LocalVfs implements VfsProvider {
  final RecycleBinService? recycleBinService;

  LocalVfs({RecycleBinService? recycleBinService})
      : recycleBinService = recycleBinService ?? RecycleBinService.instance;

  @override
  String get providerId => 'local';

  @override
  String get displayName => 'Local Storage';

  @override
  String get rootPath {
    if (Platform.isAndroid) {
      return '/storage/emulated/0';
    } else if (Platform.isMacOS || Platform.isLinux) {
      return Platform.environment['HOME'] ?? '/';
    } else if (Platform.isWindows) {
      return Platform.environment['USERPROFILE'] ?? 'C:\\';
    }
    return '/';
  }

  Future<String> getDownloadsPath() async {
    if (Platform.isAndroid) {
      final dir = Directory('/storage/emulated/0/Download');
      if (await dir.exists()) return dir.path;
    }
    final dir = await getDownloadsDirectory();
    return dir?.path ?? rootPath;
  }

  @override
  /// Includes hidden files: the screens decide whether to show them.
  Future<List<VfsNode>> listDirectory(String path) async {
    try {
      final entities = Directory(path).listSync(followLinks: false);
      // Reading the details takes most of the time. Starting an isolate only pays off for many files
      return entities.length > 300 ? await _readInBackground(entities) : _readNodes(entities);
    } catch (e) {
      throw FolderException.from(e, displayName);
    }
  }

  static Future<List<VfsNode>> _readInBackground(List<FileSystemEntity> entities) =>
      Isolate.run(() => _readNodes(entities));

  /// Folders first, then by name. Items that cannot be read are left out.
  static List<VfsNode> _readNodes(List<FileSystemEntity> entities) {
    final nodes = <VfsNode>[];
    for (final entity in entities) {
      final name = p.basename(entity.path);
      // Never expose system vault or trash internal directories to standard file browsing
      if (name == '.aerofiles_vault' || name == '.aerofiles_trash') continue;
      try {
        final stat = entity.statSync();
        final isDir = stat.type == FileSystemEntityType.directory;
        nodes.add(
          VfsNode(
            path: entity.path,
            name: name,
            size: isDir ? 0 : stat.size,
            isDirectory: isDir,
            modified: stat.modified,
          ),
        );
      } catch (_) {}
    }
    nodes.sort((a, b) {
      if (a.isDirectory && !b.isDirectory) return -1;
      if (!a.isDirectory && b.isDirectory) return 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return nodes;
  }

  @override
  Future<VfsNode?> getMetadata(String path) async {
    final file = File(path);
    if (await file.exists()) {
      final stat = await file.stat();
      return VfsNode(
        path: path,
        name: p.basename(path),
        size: stat.size,
        isDirectory: false,
        modified: stat.modified,
      );
    }
    final dir = Directory(path);
    if (await dir.exists()) {
      final stat = await dir.stat();
      return VfsNode(
        path: path,
        name: p.basename(path),
        size: 0,
        isDirectory: true,
        modified: stat.modified,
      );
    }
    return null;
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    try {
      final newDir = Directory(p.join(parentPath, dirName));
      if (!await newDir.exists()) {
        await newDir.create(recursive: true);
        await RecycleBinService.notifyMediaScanner(newDir.path);
        return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> rename(String path, String newName) async {
    try {
      final parent = p.dirname(path);
      final target = p.join(parent, newName);
      // Renaming onto another file would silently destroy it
      if (await FileSystemEntity.type(target, followLinks: false) != FileSystemEntityType.notFound &&
          !await isSameEntity(path, target, followLinks: false)) {
        return false;
      }
      if (await FileSystemEntity.isDirectory(path)) {
        await Directory(path).rename(target);
      } else {
        await File(path).rename(target);
      }
      await RecycleBinService.notifyMediaScanner(path);
      await RecycleBinService.notifyMediaScanner(target);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    try {
      if (moveToTrash && recycleBinService != null) {
        return await recycleBinService!.moveToTrash(path);
      }

      if (await FileSystemEntity.isDirectory(path)) {
        await Directory(path).delete(recursive: true);
      } else {
        await File(path).delete();
      }
      await RecycleBinService.notifyMediaScanner(path);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    // Writing a file onto itself would empty it
    if (await isSameEntity(sourcePath, destPath)) return false;
    try {
      final isDir = await FileSystemEntity.isDirectory(sourcePath);
      if (isDir) {
        await _copyDirectory(Directory(sourcePath), Directory(destPath));
        onProgress?.call(1.0);
      } else if (onProgress == null) {
        await File(sourcePath).copy(destPath);
      } else {
        await _copyFileWithProgress(File(sourcePath), File(destPath), onProgress);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _copyFileWithProgress(
    File source,
    File dest,
    void Function(double) onProgress,
  ) async {
    final totalBytes = await source.length();
    if (totalBytes <= 0) {
      await source.copy(dest.path);
      onProgress(1.0);
      return;
    }

    await dest.parent.create(recursive: true);
    RandomAccessFile? input, output;
    try {
      input = await source.open();
      output = await dest.open(mode: FileMode.write);
      final cursor = TransferCursor(totalBytes);
      while (true) {
        final chunk = await input.read(1024 * 1024);
        if (chunk.isEmpty) break;
        // Waits for the storage, so a slow card never makes the file pile up in memory
        await output.writeFrom(chunk);
        cursor.advance(chunk.length);
        onProgress((cursor.position / totalBytes).clamp(0.0, 0.99));
      }
      await output.close();
      output = null;
    } catch (_) {
      await output?.close().catchError((_) {});
      if (await dest.exists()) {
        await dest.delete().catchError((_) => dest);
      }
      rethrow;
    } finally {
      await input?.close();
    }
    onProgress(1.0);
  }

  Future<void> _copyDirectory(Directory source, Directory destination) async {
    await destination.create(recursive: true);
    await for (final entity in source.list(recursive: false)) {
      if (entity is Directory) {
        final newDirectory = Directory(p.join(destination.path, p.basename(entity.path)));
        await _copyDirectory(entity, newDirectory);
      } else if (entity is File) {
        await entity.copy(p.join(destination.path, p.basename(entity.path)));
      }
    }
  }

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    try {
      if (await FileSystemEntity.isDirectory(sourcePath)) {
        await Directory(sourcePath).rename(destPath);
      } else {
        await File(sourcePath).rename(destPath);
      }
      return true;
    } catch (_) {
      // Fallback: Copy and Delete
      final copied = await copy(sourcePath, destPath);
      if (copied) {
        await delete(sourcePath, moveToTrash: false);
        return true;
      }
      return false;
    }
  }

  @override
  Future<String> getPlaybackUri(String path) async {
    return path;
  }
}

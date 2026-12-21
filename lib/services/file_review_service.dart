import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../models/vfs_node.dart';
import 'log_service.dart';
import 'offline_service.dart';
import 'recycle_bin_service.dart';

/// Kinds of the user's own files that often can go. Unlike cache and temp files, only the user
/// knows, so nothing here is ever selected or deleted without them choosing it.
enum ReviewCategory { largeFiles, oldDownloads, apkFiles, whatsAppReceived, emptyFolders }

typedef ReviewScan = Map<ReviewCategory, List<VfsNode>>;

class FileReviewService {
  static const largeFileBytes = 100 * 1024 * 1024;
  static const oldDownloadAge = Duration(days: 90);

  static const _apkExtensions = {'.apk', '.apks', '.apkm', '.xapk'};

  /// Folders Android and its apps expect at the top of the storage, even if empty.
  static const _standardFolders = {
    'alarms', 'android', 'audiobooks', 'dcim', 'documents', 'download', 'movies', 'music',
    'notifications', 'pictures', 'podcasts', 'recordings', 'ringtones',
  };

  static const _whatsAppHomes = [
    ['Android', 'media', 'com.whatsapp', 'WhatsApp'],
    ['Android', 'media', 'com.whatsapp.w4b', 'WhatsApp Business'],
    // Locations used before Android 11
    ['WhatsApp'],
    ['WhatsApp Business'],
  ];

  Future<ReviewScan> scan(String rootPath) {
    final now = DateTime.now();
    return Isolate.run(() => scanSync(rootPath, now: now));
  }

  /// Leaves out hidden folders (Safe Vault, Recycle Bin), other apps' folders in Android/,
  /// or offline copies, which the next sync would download again. Links are not followed.
  static ReviewScan scanSync(String rootPath, {required DateTime now}) {
    final ReviewScan result = {for (final c in ReviewCategory.values) c: <VfsNode>[]};
    final downloads = p.join(rootPath, 'Download');
    final whatsAppHomes = [for (final home in _whatsAppHomes) p.joinAll([rootPath, ...home])];
    final skipped = {
      p.join(rootPath, 'Android'),
      p.join(rootPath, OfflineService.folderName),
      // Also holds the chat backups, which must not be offered as large files
      ...whatsAppHomes,
    };

    /// True if [dir] holds no file at any depth. Anything unreadable, skipped or unknown counts as a
    /// file, so a folder is only called empty when that is certain.
    bool walk(Directory dir, {required bool inDownloads}) {
      final List<FileSystemEntity> entries;
      try {
        entries = dir.listSync(followLinks: false);
      } catch (_) {
        return false;
      }
      var empty = true;
      final emptyChildren = <VfsNode>[];
      for (final entry in entries) {
        final name = p.basename(entry.path);
        if (name.startsWith('.') || entry is Link || skipped.contains(entry.path)) {
          empty = false;
        } else if (entry is Directory) {
          if (walk(entry, inDownloads: inDownloads || entry.path == downloads)) {
            final node = _node(entry);
            if (node != null) emptyChildren.add(node);
          } else {
            empty = false;
          }
        } else if (entry is File) {
          empty = false;
          final node = _node(entry);
          if (node == null) continue;
          if (node.size >= largeFileBytes) result[ReviewCategory.largeFiles]!.add(node);
          if (_apkExtensions.contains(node.extension)) result[ReviewCategory.apkFiles]!.add(node);
          if (inDownloads && now.difference(node.modified) >= oldDownloadAge) {
            result[ReviewCategory.oldDownloads]!.add(node);
          }
        } else {
          empty = false;
        }
      }
      // An empty folder inside an empty folder is listed once, as the outer one
      final isRoot = dir.path == rootPath;
      final isStandard =
          p.dirname(dir.path) == rootPath && _standardFolders.contains(p.basename(dir.path).toLowerCase());
      // The camera and other apps save into the folders directly in DCIM
      final isCamera = p.basename(p.dirname(dir.path)) == 'DCIM';
      if (!empty || isRoot || isStandard || isCamera) {
        result[ReviewCategory.emptyFolders]!.addAll(emptyChildren);
        return false;
      }
      return true;
    }

    walk(Directory(rootPath), inDownloads: false);
    for (final home in whatsAppHomes) {
      for (final account in [Directory(home), ..._folders(p.join(home, 'accounts'))]) {
        for (final folder in _folders(p.join(account.path, 'Media'))) {
          final name = p.basename(folder.path).toLowerCase();
          if (!_isReceivedMedia(name)) continue;
          _collectReceived(folder, result[ReviewCategory.whatsAppReceived]!);
        }
      }
    }

    for (final entry in result.entries) {
      entry.key == ReviewCategory.emptyFolders
          ? entry.value.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()))
          : entry.value.sort((a, b) => b.size.compareTo(a.size));
    }
    return result;
  }

  static bool _isReceivedMedia(String folder) =>
      folder.endsWith('images') ||
      folder.endsWith('video') ||
      folder.endsWith('video notes') ||
      folder.endsWith('animated gifs') ||
      folder.endsWith('documents') ||
      folder.endsWith('audio');

  static List<Directory> _folders(String path) {
    try {
      return Directory(path).listSync(followLinks: false).whereType<Directory>().toList();
    } catch (_) {
      return const [];
    }
  }

  static void _collectReceived(Directory dir, List<VfsNode> into) {
    final List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      // Sent items have their own screen
      if (name.startsWith('.') || name == 'Sent') continue;
      if (entry is Directory) {
        _collectReceived(entry, into);
      } else if (entry is File) {
        final node = _node(entry);
        if (node != null) into.add(node);
      }
    }
  }

  static VfsNode? _node(FileSystemEntity entity) {
    try {
      final stat = entity.statSync();
      return VfsNode(
        path: entity.path,
        name: p.basename(entity.path),
        size: entity is Directory ? 0 : stat.size,
        isDirectory: entity is Directory,
        modified: stat.modified,
      );
    } catch (_) {
      return null;
    }
  }

  /// Deletes [items] and returns the paths that are gone.
  Future<Set<String>> deleteFiles(
    List<VfsNode> items, {
    required bool permanently,
    void Function(int done)? onProgress,
  }) async {
    final removed = <String>{};
    if (permanently) {
      for (final (index, item) in items.indexed) {
        try {
          await File(item.path).delete();
          removed.add(item.path);
          await RecycleBinService.notifyMediaScanner(item.path);
        } catch (_) {}
        onProgress?.call(index + 1);
      }
    } else {
      RecycleBinService.instance.clearRecentlyTrashed();
      removed.addAll(await RecycleBinService.instance
          .moveAllToTrash([for (final item in items) item.path], onProgress: onProgress));
    }
    LogService.instance.info(
      'CLEANUP',
      'Reviewed files: ${removed.length} of ${items.length} '
          '${permanently ? 'deleted' : 'moved to Recycle Bin'}',
    );
    return removed;
  }

  /// Removes empty folders. A folder that got a file since the scan stays, with that file.
  Future<Set<String>> deleteFolders(List<VfsNode> folders) async {
    final removed = await Isolate.run(() => deleteEmptyFolders(folders));
    RecycleBinService.announceRemoved(removed);
    return removed;
  }

  static Set<String> deleteEmptyFolders(List<VfsNode> folders) {
    bool remove(Directory dir) {
      try {
        for (final child in dir.listSync(followLinks: false)) {
          if (child is! Directory || !remove(child)) return false;
        }
        dir.deleteSync(); // Not recursive: fails if anything is left inside
        return true;
      } catch (_) {
        return false;
      }
    }

    return {for (final f in folders) if (remove(Directory(f.path))) f.path};
  }
}

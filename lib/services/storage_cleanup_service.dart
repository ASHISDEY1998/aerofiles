import 'dart:collection';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'log_service.dart';
import 'media/thumbnail_service.dart';

enum CleanupCategory { appCache, thumbnails, tempFiles, logFiles }

class CleanupFile {
  final String path;
  final int size;
  const CleanupFile(this.path, this.size);
}

typedef CleanupScan = Map<CleanupCategory, List<CleanupFile>>;

class CleanupResult {
  final int freedBytes;
  final int deletedCount;
  final int failedCount;
  const CleanupResult(this.freedBytes, this.deletedCount, this.failedCount);
}

enum AppCacheClearResult {
  cleared,

  /// Android ran the cleanup but reported that some folders could not be cleared.
  partial,
  cancelled,
  noPermission,

  /// Android (or the phone maker's version of it) closed its dialog without showing it.
  blocked,
  unsupported,
}

extension CleanupScanTotals on CleanupScan {
  int bytesOf(CleanupCategory category) =>
      (this[category] ?? const []).fold(0, (sum, file) => sum + file.size);

  int bytesIn(Iterable<CleanupCategory> categories) =>
      categories.fold(0, (sum, category) => sum + bytesOf(category));
}

/// Finds and deletes cache and temporary files.
///
/// Deletion is permanent (moving junk to the Recycle Bin would free nothing), so the rules are
/// deliberately narrow: only known junk extensions and cache folders, never anything recent, and
/// never hidden folders such as the Safe Vault or Recycle Bin.
class StorageCleanupService {
  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/storage');

  /// Logs may be something the user exported on purpose, so they are opt-in.
  static const Set<CleanupCategory> defaultSelection = {
    CleanupCategory.appCache,
    CleanupCategory.thumbnails,
    CleanupCategory.tempFiles,
  };

  Future<CleanupScan> scan(String rootPath) async {
    String? cachePath;
    try {
      cachePath = (await getTemporaryDirectory()).path;
    } catch (_) {}
    final now = DateTime.now();
    return Isolate.run(() => scanSync(rootPath: rootPath, appCachePath: cachePath, now: now));
  }

  Future<CleanupResult> clean(CleanupScan scan, Set<CleanupCategory> categories) async {
    final files = [for (final category in categories) ...?scan[category]];
    final result = await Isolate.run(() => deleteSync(files));
    if (categories.contains(CleanupCategory.appCache)) ThumbnailService.instance.clear();
    LogService.instance.info(
      'CLEANUP',
      'Cleaned ${categories.map((c) => c.name).join(', ')}: ${result.deletedCount} files, '
          '${result.freedBytes} bytes, ${result.failedCount} failed',
    );
    return result;
  }

  /// Opens Android's own "clear cache" dialog, the only way an app may clear other apps' cache.
  /// It covers their cache on shared storage, not their private internal cache.
  Future<AppCacheClearResult> clearOtherAppsCache() async {
    try {
      return switch (await _channel.invokeMethod<String>('clearOtherAppsCache')) {
        'cleared' => AppCacheClearResult.cleared,
        'partial' => AppCacheClearResult.partial,
        'cancelled' => AppCacheClearResult.cancelled,
        'blocked' => AppCacheClearResult.blocked,
        'no_permission' => AppCacheClearResult.noPermission,
        _ => AppCacheClearResult.unsupported,
      };
    } catch (_) {
      return AppCacheClearResult.unsupported;
    }
  }

  Future<bool> openStorageSettings() async {
    try {
      return await _channel.invokeMethod<bool>('openStorageSettings') ?? false;
    } catch (_) {
      return false;
    }
  }

  static const _tempExtensions = {'.tmp', '.temp'};
  static const _partialDownloadExtensions = {'.crdownload', '.part', '.partial'};
  static const _thumbnailParents = ['DCIM', 'Pictures', 'Movies', 'Music'];
  static const _maxEntries = 100000;

  static CleanupScan scanSync({
    required String rootPath,
    required String? appCachePath,
    required DateTime now,
  }) {
    final CleanupScan result = {for (final c in CleanupCategory.values) c: <CleanupFile>[]};

    void addIfOlder(CleanupCategory category, File file, Duration minAge) {
      try {
        final stat = file.statSync();
        if (stat.type != FileSystemEntityType.file) return;
        if (now.difference(stat.modified) < minAge) return;
        result[category]!.add(CleanupFile(file.path, stat.size));
      } catch (_) {}
    }

    if (appCachePath != null) {
      _walk(Directory(appCachePath), (file) {
        // Work in progress (archive staging, update download, opened file) must survive
        final top = p.split(p.relative(file.path, from: appCachePath)).first;
        final minAge = top == 'thumbnails'
            ? Duration.zero
            : top.startsWith('aerofiles_')
                ? const Duration(days: 1)
                : const Duration(minutes: 10);
        addIfOlder(CleanupCategory.appCache, file, minAge);
      });
    }

    for (final parent in _thumbnailParents) {
      _walk(Directory(p.join(rootPath, parent, '.thumbnails')), (file) {
        // Leave Android's bookkeeping files (.nomedia, .database_uuid)
        if (p.basename(file.path).startsWith('.')) return;
        addIfOlder(CleanupCategory.thumbnails, file, Duration.zero);
      });
    }

    _walk(
      Directory(rootPath),
      (file) {
        final ext = p.extension(file.path).toLowerCase();
        if (_tempExtensions.contains(ext)) {
          addIfOlder(CleanupCategory.tempFiles, file, const Duration(days: 1));
        } else if (_partialDownloadExtensions.contains(ext)) {
          // A paused download can still be resumed for a while
          addIfOlder(CleanupCategory.tempFiles, file, const Duration(days: 7));
        } else if (ext == '.log') {
          addIfOlder(CleanupCategory.logFiles, file, const Duration(days: 1));
        }
      },
      skipDirectory: (dir) =>
          p.basename(dir.path).startsWith('.') || p.equals(dir.path, p.join(rootPath, 'Android')),
    );

    for (final files in result.values) {
      files.sort((a, b) => b.size.compareTo(a.size));
    }
    return result;
  }

  static CleanupResult deleteSync(List<CleanupFile> files) {
    var freed = 0, deleted = 0, failed = 0;
    for (final item in files) {
      final file = File(item.path);
      try {
        // Already gone (another cleaner, or the app itself): nothing freed by us
        if (!file.existsSync()) continue;
        file.deleteSync();
        freed += item.size;
        deleted++;
      } catch (_) {
        failed++;
      }
    }
    return CleanupResult(freed, deleted, failed);
  }

  /// Breadth-first so one unreadable folder never aborts the scan. Links are not followed.
  static void _walk(
    Directory root,
    void Function(File file) onFile, {
    bool Function(Directory dir)? skipDirectory,
  }) {
    if (!root.existsSync()) return;
    final queue = Queue<Directory>()..add(root);
    var seen = 0;
    while (queue.isNotEmpty && seen < _maxEntries) {
      try {
        for (final entity in queue.removeFirst().listSync(followLinks: false)) {
          seen++;
          if (entity is Directory) {
            if (!(skipDirectory?.call(entity) ?? false)) queue.add(entity);
          } else if (entity is File) {
            onFile(entity);
          }
        }
      } catch (_) {}
    }
  }
}

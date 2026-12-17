import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../models/storage_info.dart';
import '../models/vfs_node.dart';

class StorageAnalyzerService {
  static const MethodChannel _storageChannel = MethodChannel('com.aerofiles.app/storage');

  Future<Map<String, int>> getHardwareStorage({String? path}) async {
    if (Platform.isAndroid) {
      try {
        final res = await _storageChannel.invokeMethod<Map>('getStorageStats', {
          'path': ?path,
        });
        if (res != null) {
          final total = (res['totalBytes'] as num?)?.toInt() ?? 0;
          final used = (res['usedBytes'] as num?)?.toInt() ?? 0;
          final free = (res['freeBytes'] as num?)?.toInt() ?? 0;
          if (total > 0) {
            return {'total': total, 'used': used, 'free': free};
          }
        }
      } catch (_) {}
    }
    return {
      'total': 128 * 1024 * 1024 * 1024,
      'used': 64 * 1024 * 1024 * 1024,
      'free': 64 * 1024 * 1024 * 1024,
    };
  }

  Future<StorageInfo> analyze(String rootPath) async {
    final hw = await getHardwareStorage(path: rootPath);
    return _scanInBackground(rootPath, hw);
  }

  // Static, so that nothing but the arguments is sent to the isolate
  static Future<StorageInfo> _scanInBackground(String rootPath, Map<String, int> hw) =>
      Isolate.run(() => scanSync(rootPath, hw));

  /// Looks at every file, so it can take a while and must not run on the UI isolate.
  @visibleForTesting
  static StorageInfo scanSync(String rootPath, Map<String, int> hw) {
    final totalCapacity = hw['total']!;
    final realUsed = hw['used']!;
    final realFree = hw['free']!;

    int videoBytes = 0;
    int imageBytes = 0;
    int audioBytes = 0;
    int docBytes = 0;
    int appBytes = 0;
    int otherBytes = 0;
    int junkBytes = 0;

    final List<VfsNode> largeFiles = [];
    final Map<int, List<VfsNode>> filesBySize = {};

    final rootDir = Directory(rootPath);
    if (!rootDir.existsSync()) {
      return StorageInfo(
        totalBytes: totalCapacity,
        usedBytes: realUsed,
        freeBytes: realFree,
      );
    }

    // Use robust BFS queue instead of list(recursive: true) to avoid Android/data crash
    final queue = Queue<Directory>();
    queue.add(rootDir);

    while (queue.isNotEmpty) {
      final currentDir = queue.removeFirst();
      final currentPath = currentDir.path;

      // Skip Android system protected folders that crash directory listing
      if (currentPath.contains('/Android/data') ||
          currentPath.contains('/Android/obb') ||
          currentPath.contains('/.aerofiles_trash') ||
          currentPath.contains('/.aerofiles_vault')) {
        continue;
      }

      try {
        final entities = currentDir.listSync(followLinks: false);
        for (final entity in entities) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (!name.startsWith('.') && name != 'Android') {
              queue.add(entity);
            }
          } else if (entity is File) {
            try {
              final stat = entity.statSync();
              final size = stat.size;
              final name = p.basename(entity.path);

              final node = VfsNode(
                path: entity.path,
                name: name,
                size: size,
                isDirectory: false,
                modified: stat.modified,
              );

              // Categorize
              switch (node.category) {
                case FileCategory.video:
                  videoBytes += size;
                  break;
                case FileCategory.image:
                  imageBytes += size;
                  break;
                case FileCategory.audio:
                  audioBytes += size;
                  break;
                case FileCategory.document:
                  docBytes += size;
                  break;
                case FileCategory.app:
                  appBytes += size;
                  break;
                default:
                  otherBytes += size;
                  break;
              }

              // Detect Junk / Temporary files
              final ext = node.extension;
              if (ext == '.tmp' || ext == '.log' || ext == '.bak' || name.startsWith('cache_')) {
                junkBytes += size;
              }

              // Track large files (> 25 MB)
              if (size > 25 * 1024 * 1024) {
                largeFiles.add(node);
              }

              // Track potential duplicates (non-zero files with same size)
              if (size > 1024 * 1024) {
                filesBySize.putIfAbsent(size, () => []).add(node);
              }
            } catch (_) {}
          }
        }
      } catch (_) {
        // Continue if single directory permission is denied
      }
    }

    // Sort large files descending
    largeFiles.sort((a, b) => b.size.compareTo(a.size));

    // Filter duplicate groups using fast binary sample hash verification
    final List<DuplicateGroup> duplicates = [];
    filesBySize.forEach((size, list) {
      if (list.length > 1) {
        final Map<String, List<VfsNode>> hashGroups = {};
        for (final node in list) {
          final hash = _computeQuickHash(File(node.path));
          if (hash.isNotEmpty) {
            hashGroups.putIfAbsent(hash, () => []).add(node);
          }
        }
        for (final entry in hashGroups.entries) {
          if (entry.value.length > 1) {
            duplicates.add(DuplicateGroup(fileSize: size, files: entry.value));
          }
        }
      }
    });
    duplicates.sort((a, b) => b.totalWastedBytes.compareTo(a.totalWastedBytes));

    final accountedMedia = videoBytes + imageBytes + audioBytes + docBytes + appBytes;
    final int systemAndOtherBytes = (realUsed > accountedMedia)
        ? (realUsed - accountedMedia)
        : otherBytes;

    return StorageInfo(
      totalBytes: totalCapacity,
      usedBytes: realUsed,
      freeBytes: realFree,
      videoBytes: videoBytes,
      imageBytes: imageBytes,
      audioBytes: audioBytes,
      docBytes: docBytes,
      appBytes: appBytes,
      otherBytes: systemAndOtherBytes,
      largeFiles: largeFiles.take(50).toList(),
      duplicateGroups: duplicates.take(50).toList(),
      junkCacheBytes: junkBytes,
    );
  }

  /// Compares samples from the whole file. Equal samples are a strong hint, not proof:
  /// [identicalCopies] must confirm it before anything is deleted.
  static String _computeQuickHash(File file) {
    const sampleSize = 4096;
    const samples = 16;
    try {
      final len = file.lengthSync();
      final raf = file.openSync(mode: FileMode.read);
      try {
        final data = BytesBuilder(copy: false);
        if (len <= sampleSize * samples) {
          data.add(raf.readSync(len));
        } else {
          for (var i = 0; i < samples; i++) {
            raf.setPositionSync((len - sampleSize) * i ~/ (samples - 1));
            data.add(raf.readSync(sampleSize));
          }
        }
        return '${len}_${sha256.convert(data.takeBytes())}';
      } finally {
        raf.closeSync();
      }
    } catch (_) {
      return '';
    }
  }

  /// The [copies] that match [original] byte for byte right now.
  static Future<Set<String>> identicalCopies(String original, List<String> copies) =>
      Isolate.run(() => {
            for (final copy in copies)
              if (_sameContent(original, copy)) copy,
          });

  static bool _sameContent(String a, String b) {
    const chunk = 1024 * 1024;
    RandomAccessFile? fileA, fileB;
    try {
      // Two paths to one and the same file are no copies
      if (FileSystemEntity.identicalSync(
        File(a).resolveSymbolicLinksSync(),
        File(b).resolveSymbolicLinksSync(),
      )) {
        return false;
      }
      fileA = File(a).openSync();
      fileB = File(b).openSync();
      var left = fileA.lengthSync();
      if (left != fileB.lengthSync()) return false;
      final bufferA = Uint8List(chunk), bufferB = Uint8List(chunk);
      while (left > 0) {
        final want = left < chunk ? left : chunk;
        if (_fill(fileA, bufferA, want) != want || _fill(fileB, bufferB, want) != want) return false;
        for (var i = 0; i < want; i++) {
          if (bufferA[i] != bufferB[i]) return false;
        }
        left -= want;
      }
      return true;
    } catch (_) {
      return false;
    } finally {
      fileA?.closeSync();
      fileB?.closeSync();
    }
  }

  static int _fill(RandomAccessFile file, Uint8List buffer, int want) {
    var got = 0;
    while (got < want) {
      final read = file.readIntoSync(buffer, got, want);
      if (read <= 0) break;
      got += read;
    }
    return got;
  }
}

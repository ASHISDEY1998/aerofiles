import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'log_service.dart';
import 'recycle_bin_service.dart';
import 'vfs/local_vfs.dart';
import 'vfs/vfs_provider.dart';

class ArchiveEntrySummary {
  final String name;
  final int size;
  final bool isDirectory;

  const ArchiveEntrySummary({
    required this.name,
    required this.size,
    required this.isDirectory,
  });
}

class ArchiveInspectResult {
  final bool isSupported;
  final bool requiresPassword;
  final String formatLabel;
  final int fileCount;
  final int folderCount;
  final int totalUncompressedBytes;
  final List<ArchiveEntrySummary> sampleEntries;
  final String? errorMessage;

  const ArchiveInspectResult({
    required this.isSupported,
    this.requiresPassword = false,
    required this.formatLabel,
    this.fileCount = 0,
    this.folderCount = 0,
    this.totalUncompressedBytes = 0,
    this.sampleEntries = const [],
    this.errorMessage,
  });
}

class ArchiveExtractResult {
  final bool success;
  final bool cancelled;
  final bool requiresPassword;
  final String outputPath;
  final int extractedFiles;
  final String? errorMessage;

  const ArchiveExtractResult({
    required this.success,
    this.cancelled = false,
    this.requiresPassword = false,
    required this.outputPath,
    this.extractedFiles = 0,
    this.errorMessage,
  });
}

class ArchiveService {
  static final ArchiveService instance = ArchiveService._();
  ArchiveService._();

  static const Set<String> _supportedMultiExts = {
    '.tar.gz',
    '.tar.bz2',
    '.tar.xz',
    '.tar.zst',
  };

  static const Set<String> _supportedSingleExts = {
    '.zip',
    '.tar',
    '.tgz',
    '.tbz',
    '.tbz2',
    '.txz',
    '.tzst',
    '.gz',
    '.bz2',
    '.xz',
    '.zst',
    '.cbz',
    '.jar',
  };

  static const _keepFree = 200 * 1024 * 1024;

  static String _mb(int bytes) =>
      bytes >= 1 << 30 ? '${(bytes / (1 << 30)).toStringAsFixed(1)} GB' : '${(bytes / (1 << 20)).toStringAsFixed(0)} MB';

  /// What the files of a ZIP or TAR archive add up to unpacked. Null if that is not known before.
  @visibleForTesting
  static Future<int?> unpackedSize(String archivePath) {
    final ext = getArchiveExtension(archivePath);
    if (ext != '.zip' && ext != '.tar') return Future.value(null);
    return Isolate.run(() {
      final input = InputFileStream(archivePath);
      try {
        final archive = ext == '.zip' ? ZipDecoder().decodeStream(input) : TarDecoder().decodeStream(input);
        return archive.files.fold<int>(0, (sum, f) => sum + (f.isFile ? f.size : 0));
      } catch (_) {
        return null; // Unpacking will say what is wrong
      } finally {
        input.closeSync();
      }
    });
  }

  static Future<int?> _freeBytes(String path) async {
    try {
      final stats = await const MethodChannel('com.aerofiles.app/storage')
          .invokeMapMethod<String, Object?>('getStorageStats', {'path': path});
      return (stats?['freeBytes'] as num?)?.toInt();
    } catch (_) {
      return null;
    }
  }

  static String getArchiveExtension(String filePath) {
    final lower = filePath.toLowerCase();
    for (final multi in _supportedMultiExts) {
      if (lower.endsWith(multi)) return multi;
    }
    return p.extension(lower);
  }

  static bool isSupportedArchive(String filePath) {
    final ext = getArchiveExtension(filePath);
    return _supportedMultiExts.contains(ext) || _supportedSingleExts.contains(ext);
  }

  static String detectFormatLabel(String filePath) {
    final ext = getArchiveExtension(filePath);
    switch (ext) {
      case '.zip':
      case '.cbz':
      case '.jar':
        return 'ZIP Archive';
      case '.tar':
        return 'TAR Archive';
      case '.tar.gz':
      case '.tgz':
        return 'TAR.GZ Archive';
      case '.tar.bz2':
      case '.tbz':
      case '.tbz2':
        return 'TAR.BZ2 Archive';
      case '.tar.xz':
      case '.txz':
        return 'TAR.XZ Archive';
      case '.tar.zst':
      case '.tzst':
        return 'TAR.ZST Archive';
      case '.gz':
        return 'GZIP File';
      case '.bz2':
        return 'BZIP2 File';
      case '.xz':
        return 'XZ File';
      case '.zst':
        return 'ZSTD File';
      case '.rar':
        return 'RAR Archive';
      case '.7z':
        return '7-Zip Archive';
      case '.iso':
        return 'ISO Image';
      default:
        return 'Archive';
    }
  }

  static String suggestFolderName(String archiveName) {
    final lower = archiveName.toLowerCase();
    for (final ext in _supportedMultiExts) {
      if (lower.endsWith(ext) && archiveName.length > ext.length) {
        return archiveName.substring(0, archiveName.length - ext.length);
      }
    }
    final singleExt = p.extension(archiveName);
    if (singleExt.isNotEmpty && archiveName.length > singleExt.length) {
      return archiveName.substring(0, archiveName.length - singleExt.length);
    }
    return '${archiveName}_extracted';
  }

  /// Resolves final target folder path cleanly, avoiding collisions only when requested.
  static String buildTargetPath({
    required String destinationDir,
    required String archiveName,
    required bool createSubfolder,
  }) {
    if (!createSubfolder) return destinationDir;
    return p.join(destinationDir, suggestFolderName(archiveName));
  }

  Future<ArchiveInspectResult> inspectArchive(String archivePath, {String? password}) async {
    final formatLabel = detectFormatLabel(archivePath);
    if (!isSupportedArchive(archivePath)) {
      return ArchiveInspectResult(
        isSupported: false,
        formatLabel: formatLabel,
        errorMessage: 'Direct in-app unpacking is not available for ${p.extension(archivePath).toUpperCase()} files yet. Use "Open with..." for external archive apps.',
      );
    }

    try {
      return await Isolate.run(() => _inspectInIsolate(archivePath, formatLabel, password));
    } catch (e) {
      LogService.instance.error('ARCHIVE', 'Inspection error for $archivePath: $e');
      return ArchiveInspectResult(
        isSupported: true,
        formatLabel: formatLabel,
        errorMessage: e.toString(),
      );
    }
  }

  static ArchiveInspectResult _inspectInIsolate(
    String archivePath,
    String formatLabel,
    String? password,
  ) {
    final ext = getArchiveExtension(archivePath);
    if (ext == '.zip' || ext == '.cbz' || ext == '.jar') {
      InputFileStream? input;
      try {
        input = InputFileStream(archivePath);
        final archive = ZipDecoder().decodeStream(
          input,
          password: (password != null && password.isNotEmpty) ? password : null,
          verify: false,
        );
        int files = 0;
        int folders = 0;
        int totalBytes = 0;
        final List<ArchiveEntrySummary> samples = [];

        for (final entry in archive) {
          if (entry.isFile) {
            files++;
            totalBytes += entry.size;
          } else {
            folders++;
          }
          if (samples.length < 40) {
            samples.add(
              ArchiveEntrySummary(
                name: entry.name,
                size: entry.size,
                isDirectory: !entry.isFile,
              ),
            );
          }
        }
        archive.clearSync();
        return ArchiveInspectResult(
          isSupported: true,
          formatLabel: formatLabel,
          fileCount: files,
          folderCount: folders,
          totalUncompressedBytes: totalBytes,
          sampleEntries: samples,
        );
      } catch (e) {
        final msg = e.toString().toLowerCase();
        final needsPass = msg.contains('password') || msg.contains('encrypted') || msg.contains('aes');
        return ArchiveInspectResult(
          isSupported: true,
          requiresPassword: needsPass,
          formatLabel: formatLabel,
          errorMessage: needsPass ? 'This ZIP archive is encrypted and requires a password.' : e.toString(),
        );
      } finally {
        input?.closeSync();
      }
    }

    // Compressed tar or single compressed file: show file metadata summary safely
    final file = File(archivePath);
    final compressedSize = file.existsSync() ? file.statSync().size : 0;
    return ArchiveInspectResult(
      isSupported: true,
      formatLabel: formatLabel,
      fileCount: 1,
      totalUncompressedBytes: compressedSize,
      sampleEntries: [
        ArchiveEntrySummary(
          name: suggestFolderName(p.basename(archivePath)),
          size: compressedSize,
          isDirectory: false,
        ),
      ],
    );
  }

  /// Extracts [archivePath] into [destinationDir] (optionally inside a subfolder or remote VFS).
  Future<ArchiveExtractResult> extractArchive({
    required String archivePath,
    required String destinationDir,
    VfsProvider? destinationVfs,
    String? password,
    bool createSubfolder = true,
    void Function(double progress, String currentEntry, int processedCount)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final ext = getArchiveExtension(archivePath);
    if (!isSupportedArchive(archivePath)) {
      return ArchiveExtractResult(
        success: false,
        outputPath: destinationDir,
        errorMessage: 'Unsupported archive format (${p.extension(archivePath)}).',
      );
    }

    final targetIsLocal = destinationVfs == null || destinationVfs is LocalVfs;
    final archiveName = p.basename(archivePath);
    final finalTargetPath = buildTargetPath(
      destinationDir: destinationDir,
      archiveName: archiveName,
      createSubfolder: createSubfolder,
    );

    Directory? tempStagingDir;
    final String localExtractRoot;
    if (targetIsLocal) {
      localExtractRoot = finalTargetPath;
    } else {
      final sysTemp = Directory.systemTemp;
      tempStagingDir = Directory(p.join(sysTemp.path, 'aerofiles_unpack_${DateTime.now().millisecondsSinceEpoch}'));
      await tempStagingDir.create(recursive: true);
      localExtractRoot = tempStagingDir.path;
    }

    try {
      await Directory(localExtractRoot).create(recursive: true);
    } catch (e) {
      return ArchiveExtractResult(
        success: false,
        outputPath: finalTargetPath,
        errorMessage: 'Cannot create destination folder "$localExtractRoot": $e',
      );
    }

    // A small archive can unpack to far more than fits: refuse before the phone is full
    final needed = await unpackedSize(archivePath);
    final free = await _freeBytes(localExtractRoot);
    if (needed != null && free != null && needed > free - _keepFree) {
      await tempStagingDir?.delete(recursive: true).catchError((_) => tempStagingDir!);
      if (targetIsLocal) await Directory(localExtractRoot).delete().catchError((_) => Directory(localExtractRoot));
      return ArchiveExtractResult(
        success: false,
        outputPath: finalTargetPath,
        errorMessage: 'Not enough space: "$archiveName" unpacks to ${_mb(needed)}, but only ${_mb(free)} is free.',
      );
    }

    final receivePort = ReceivePort();
    Isolate? worker;
    final completer = Completer<ArchiveExtractResult>();
    Timer? cancelPollTimer;

    try {
      worker = await Isolate.spawn<_IsolateExtractArgs>(
        _extractWorker,
        _IsolateExtractArgs(
          sendPort: receivePort.sendPort,
          archivePath: archivePath,
          outputDir: localExtractRoot,
          ext: ext,
          password: password,
        ),
      );

      if (isCancelled != null) {
        cancelPollTimer = Timer.periodic(const Duration(milliseconds: 200), (timer) {
          if (isCancelled()) {
            timer.cancel();
            worker?.kill(priority: Isolate.immediate);
            if (!completer.isCompleted) {
              completer.complete(
                ArchiveExtractResult(
                  success: false,
                  cancelled: true,
                  outputPath: finalTargetPath,
                  errorMessage: 'Extraction cancelled',
                ),
              );
            }
          }
        });
      }

      receivePort.listen((message) {
        if (message is Map<String, dynamic>) {
          final type = message['type'] as String?;
          if (type == 'progress') {
            final progress = (message['progress'] as num?)?.toDouble() ?? 0.0;
            final entry = (message['entry'] as String?) ?? '';
            final count = (message['count'] as int?) ?? 0;
            onProgress?.call(progress.clamp(0.0, 1.0), entry, count);
          } else if (type == 'done') {
            if (!completer.isCompleted) {
              completer.complete(
                ArchiveExtractResult(
                  success: message['success'] == true,
                  requiresPassword: message['requiresPassword'] == true,
                  outputPath: finalTargetPath,
                  extractedFiles: (message['count'] as int?) ?? 0,
                  errorMessage: message['error'] as String?,
                ),
              );
            }
          }
        }
      });

      final localResult = await completer.future;

      if (!localResult.success) {
        return localResult;
      }

      // If destination is a remote VFS (SMB/SFTP/WebDAV), upload staged extracted files
      if (!targetIsLocal) {
        onProgress?.call(0.92, 'Uploading to ${destinationVfs.displayName}...', localResult.extractedFiles);
        if (createSubfolder) {
          await destinationVfs.createDirectory(destinationDir, suggestFolderName(archiveName));
        }
        await _uploadExtractedDirectory(
          localDir: Directory(localExtractRoot),
          remoteDir: finalTargetPath,
          remoteVfs: destinationVfs,
          isCancelled: isCancelled,
        );
        if (isCancelled?.call() == true) {
          return ArchiveExtractResult(
            success: false,
            cancelled: true,
            outputPath: finalTargetPath,
            errorMessage: 'Extraction cancelled',
          );
        }
      } else {
        await RecycleBinService.notifyMediaScanner(finalTargetPath);
      }

      LogService.instance.info(
        'ARCHIVE',
        'Extracted ${localResult.extractedFiles} file(s) from "$archiveName" into "$finalTargetPath"',
      );
      onProgress?.call(1.0, 'Done', localResult.extractedFiles);
      return localResult;
    } catch (e, st) {
      LogService.instance.error('ARCHIVE', 'Extraction error for $archivePath: $e', e, st);
      return ArchiveExtractResult(
        success: false,
        outputPath: finalTargetPath,
        errorMessage: e.toString().replaceFirst('Exception: ', ''),
      );
    } finally {
      cancelPollTimer?.cancel();
      receivePort.close();
      worker?.kill(priority: Isolate.immediate);
      if (tempStagingDir != null) {
        try {
          if (await tempStagingDir.exists()) {
            await tempStagingDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    }
  }

  Future<void> _uploadExtractedDirectory({
    required Directory localDir,
    required String remoteDir,
    required VfsProvider remoteVfs,
    bool Function()? isCancelled,
  }) async {
    await for (final entity in localDir.list(recursive: false, followLinks: false)) {
      if (isCancelled?.call() == true) break;
      final name = p.basename(entity.path);
      final targetPath = p.join(remoteDir, name);
      if (entity is Directory) {
        await remoteVfs.createDirectory(remoteDir, name);
        await _uploadExtractedDirectory(
          localDir: entity,
          remoteDir: targetPath,
          remoteVfs: remoteVfs,
          isCancelled: isCancelled,
        );
      } else if (entity is File) {
        final uploaded = remoteVfs is NetworkTransfers &&
            await (remoteVfs as NetworkTransfers).writeLocalFile(targetPath, entity, isCanceled: isCancelled);
        if (!uploaded && isCancelled?.call() != true) {
          throw Exception('Could not upload "$name" to ${remoteVfs.displayName}');
        }
      }
    }
  }

  static Future<void> _extractWorker(_IsolateExtractArgs args) async {
    final sendPort = args.sendPort;
    final archivePath = args.archivePath;
    final outputDir = args.outputDir;
    final ext = args.ext;
    final password = (args.password != null && args.password!.isNotEmpty) ? args.password : null;

    int count = 0;
    try {
      // Single non-tar compressed stream handling (.gz, .bz2, .xz, .zst)
      if (ext == '.gz' || ext == '.bz2' || ext == '.xz' || ext == '.zst') {
        try {
          int estimatedTotal = 0;
          if (ext == '.zip') estimatedTotal = 1;
          // First attempt tar inside gzip/bz2/xz/zst if valid tar header; extractFileToDisk handles tar.* and zip cleanly
          await extractFileToDisk(
            archivePath,
            outputDir,
            password: password,
            verify: true,
            throwOnError: true,
            allowAbsoluteSymlinks: false,
            callback: (file) {
              if (file.isFile) count++;
              sendPort.send({
                'type': 'progress',
                'progress': estimatedTotal > 0 ? (count / estimatedTotal) : 0.5,
                'entry': file.name,
                'count': count,
              });
            },
          );
          sendPort.send({'type': 'done', 'success': true, 'count': count});
          return;
        } catch (e) {
          // If it's a single compressed file (e.g., notes.txt.gz) rather than a tar archive, decode directly!
          if (e is ArgumentError && e.message.toString().contains('Is not a tar archive')) {
            final input = InputFileStream(archivePath);
            try {
              final targetName = suggestFolderName(p.basename(archivePath));
              final safeName = p.basename(targetName).isEmpty ? 'extracted_file' : p.basename(targetName);
              final outPath = p.join(outputDir, safeName);
              final output = OutputFileStream(outPath);
              try {
                if (ext == '.gz') {
                  GZipDecoder().decodeStream(input, output);
                } else if (ext == '.bz2') {
                  BZip2Decoder().decodeStream(input, output);
                } else if (ext == '.xz') {
                  XZDecoder().decodeStream(input, output);
                } else if (ext == '.zst') {
                  ZstdDecoder().decodeStream(input, output);
                }
              } finally {
                await output.close();
              }
              count = 1;
              sendPort.send({'type': 'progress', 'progress': 1.0, 'entry': safeName, 'count': 1});
              sendPort.send({'type': 'done', 'success': true, 'count': 1});
              return;
            } finally {
              await input.close();
            }
          }
          rethrow;
        }
      }

      // Count entries up-front for ZIP so progress bar is smooth & accurate
      int totalFiles = 0;
      if (ext == '.zip' || ext == '.cbz' || ext == '.jar') {
        InputFileStream? countStream;
        try {
          countStream = InputFileStream(archivePath);
          final preview = ZipDecoder().decodeStream(countStream, password: password, verify: false);
          for (final entry in preview) {
            if (entry.isFile) totalFiles++;
          }
          preview.clearSync();
        } catch (_) {
          // Will surface cleanly in main extraction step below
        } finally {
          await countStream?.close();
        }
      }

      await extractFileToDisk(
        archivePath,
        outputDir,
        password: password,
        verify: false,
        throwOnError: true,
        allowAbsoluteSymlinks: false,
        callback: (file) {
          if (file.isFile) count++;
          final progress = totalFiles > 0 ? (count / totalFiles).clamp(0.0, 0.99) : 0.5;
          sendPort.send({
            'type': 'progress',
            'progress': progress,
            'entry': file.name,
            'count': count,
          });
        },
      );

      sendPort.send({'type': 'done', 'success': true, 'count': count});
    } catch (e) {
      final lower = e.toString().toLowerCase();
      final needsPassword = lower.contains('password') ||
          lower.contains('encrypted') ||
          lower.contains('invalid password') ||
          lower.contains('aes');
      sendPort.send({
        'type': 'done',
        'success': false,
        'requiresPassword': needsPassword,
        'count': count,
        'error': needsPassword
            ? (password == null ? 'Password required to unpack this encrypted ZIP.' : 'Incorrect archive password.')
            : e.toString(),
      });
    }
  }
}

class _IsolateExtractArgs {
  final SendPort sendPort;
  final String archivePath;
  final String outputDir;
  final String ext;
  final String? password;

  const _IsolateExtractArgs({
    required this.sendPort,
    required this.archivePath,
    required this.outputDir,
    required this.ext,
    this.password,
  });
}

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'archive_service.dart';
import 'log_service.dart';
import 'recycle_bin_service.dart';

/// Why a ZIP could not be made.
class ZipCreateException implements Exception {
  final String message;
  const ZipCreateException(this.message);
  @override
  String toString() => message;
}

/// Packs files and folders on this phone into a ZIP, optionally locked with a password (AES-256).
class ZipCreatorService {
  ZipCreatorService._();

  /// With a password every file is encrypted in memory, so larger ones are refused.
  static const maxEncryptedFileBytes = 300 * 1024 * 1024;
  static const _keepFree = 200 * 1024 * 1024;

  /// A free name for [name].zip in [folder]: "Photos.zip", "Photos (2).zip" …
  static String freeZipPath(String folder, String name) {
    var base = name.trim().replaceAll(RegExp(r'\.zip$', caseSensitive: false), '').replaceAll(RegExp(r'[/\\]'), '_');
    if (base.isEmpty) base = 'Archive';
    var candidate = p.join(folder, '$base.zip');
    for (var i = 2; File(candidate).existsSync() || Directory(candidate).existsSync(); i++) {
      candidate = p.join(folder, '$base ($i).zip');
    }
    return candidate;
  }

  /// The files under [paths] with their names inside the ZIP.
  static List<(String path, String entry, int size)> collect(List<String> paths) {
    final out = <(String, String, int)>[];
    for (final path in paths) {
      final type = FileSystemEntity.typeSync(path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        out.add((path, p.basename(path), File(path).lengthSync()));
      } else if (type == FileSystemEntityType.directory) {
        final root = p.dirname(path);
        for (final e in Directory(path).listSync(recursive: true, followLinks: false)) {
          if (e is File) out.add((e.path, p.relative(e.path, from: root), e.lengthSync()));
        }
      }
    }
    return out;
  }

  /// Packs [paths] into [zipPath]. [onProgress] gets 0..1. Removes a half-written ZIP if it fails.
  static Future<void> create({
    required List<String> paths,
    required String zipPath,
    String? password,
    void Function(double progress)? onProgress,
  }) async {
    final files = await Isolate.run(() => collect(paths));
    if (files.isEmpty) throw const ZipCreateException('There is nothing to put in the ZIP.');
    final total = files.fold<int>(0, (sum, f) => sum + f.$3);

    final locked = password != null && password.isNotEmpty;
    if (locked) {
      final big = files.where((f) => f.$3 > maxEncryptedFileBytes).firstOrNull;
      if (big != null) {
        throw ZipCreateException(
          '"${p.basename(big.$1)}" is too large for a ZIP with a password (over 300 MB). '
          'Make the ZIP without a password, or use the Safe Vault.',
        );
      }
    }
    final free = await ArchiveService.freeBytes(p.dirname(zipPath));
    if (free != null && total + _keepFree > free) {
      throw const ZipCreateException('Not enough free space for the ZIP.');
    }

    final progress = ReceivePort();
    final sub = progress.listen((m) {
      if (m is double) onProgress?.call(m);
    });
    try {
      await _run(files, zipPath, locked ? password : null, total, progress.sendPort);
      await RecycleBinService.notifyMediaScanner(zipPath);
    } catch (e) {
      try {
        await File(zipPath).delete();
      } catch (_) {}
      LogService.instance.warn('ZIP', 'Creating $zipPath failed: $e');
      throw ZipCreateException('Could not create the ZIP: $e');
    } finally {
      await sub.cancel();
      progress.close();
    }
  }

  // Its own function, so the isolate gets only what it needs and not the ReceivePort
  static Future<void> _run(List<(String, String, int)> files, String zipPath, String? password, int total, SendPort port) =>
      Isolate.run(() => _write(files, zipPath, password, total, port));

  static void _write(List<(String, String, int)> files, String zipPath, String? password, int total, SendPort port) {
    final encoder = ZipFileEncoder(password: password);
    // Photos and videos are compressed already: storing them is as small and much faster
    encoder.create(zipPath, level: ZipFileEncoder.gzip);
    var done = 0;
    try {
      for (final (path, entry, size) in files) {
        final level = _alreadyCompressed(path) ? ZipFileEncoder.store : null;
        encoder.addFileSync(File(path), entry, level);
        done += size;
        port.send(total == 0 ? 1.0 : done / total);
      }
    } finally {
      encoder.closeSync();
    }
  }

  static bool _alreadyCompressed(String path) => const {
        '.jpg', '.jpeg', '.png', '.gif', '.webp', '.heic', '.heif', '.mp4', '.mkv', '.mov', '.avi', '.webm',
        '.mp3', '.m4a', '.aac', '.ogg', '.opus', '.flac', '.zip', '.rar', '.7z', '.gz', '.xz', '.bz2', '.apk',
      }.contains(p.extension(path).toLowerCase());

  @visibleForTesting
  static bool alreadyCompressed(String path) => _alreadyCompressed(path);
}

import 'dart:io';
import 'dart:isolate';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'log_service.dart';

/// The size of one entry of a folder, with everything inside it.
class FolderEntrySize {
  final String path;
  final String name;
  final bool isDirectory;
  final int bytes;
  final int files;

  const FolderEntrySize({
    required this.path,
    required this.name,
    required this.isDirectory,
    required this.bytes,
    required this.files,
  });
}

/// Folder sizes, and keeping folders out of the gallery.
class FolderToolsService {
  FolderToolsService._();

  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/storage');

  /// Sizes of the folders and files directly in [folder], largest first. Hidden ones too: they
  /// take space as well. Runs in the background; links are not followed.
  static Future<List<FolderEntrySize>> sizesIn(String folder) => Isolate.run(() => measure(folder));

  static List<FolderEntrySize> measure(String folder) {
    final out = <FolderEntrySize>[];
    List<FileSystemEntity> children;
    try {
      children = Directory(folder).listSync(followLinks: false);
    } catch (_) {
      return out;
    }
    for (final child in children) {
      final name = p.basename(child.path);
      if (child is File) {
        int size = 0;
        try {
          size = child.lengthSync();
        } catch (_) {}
        out.add(FolderEntrySize(path: child.path, name: name, isDirectory: false, bytes: size, files: 1));
      } else if (child is Directory) {
        var bytes = 0;
        var files = 0;
        final pending = <Directory>[child];
        while (pending.isNotEmpty) {
          final dir = pending.removeLast();
          List<FileSystemEntity> inner;
          try {
            inner = dir.listSync(followLinks: false);
          } catch (_) {
            continue; // Not readable, as Android/data
          }
          for (final e in inner) {
            if (e is File) {
              try {
                bytes += e.lengthSync();
                files++;
              } catch (_) {}
            } else if (e is Directory) {
              pending.add(e);
            }
          }
        }
        out.add(FolderEntrySize(path: child.path, name: name, isDirectory: true, bytes: bytes, files: files));
      }
    }
    out.sort((a, b) => b.bytes.compareTo(a.bytes));
    return out;
  }

  // --- Hide from gallery ---

  static File _marker(String folder) => File(p.join(folder, '.nomedia'));

  /// True if a `.nomedia` file keeps this folder out of gallery apps.
  static bool isHiddenFromGallery(String folder) => _marker(folder).existsSync();

  /// Adds or removes the `.nomedia` file, then has Android look at the folder's photos, videos and
  /// music again, so gallery apps drop or show them. Returns false if the folder cannot be changed.
  static Future<bool> setHiddenFromGallery(String folder, bool hide) async {
    final marker = _marker(folder);
    try {
      if (hide) {
        if (!marker.existsSync()) await marker.writeAsString('');
      } else if (marker.existsSync()) {
        await marker.delete();
      }
    } catch (e) {
      LogService.instance.warn('GALLERY', 'Could not ${hide ? 'hide' : 'show'} a folder: $e');
      return false;
    }
    final media = await Isolate.run(() => mediaFilesIn(folder));
    try {
      await _channel.invokeMethod('scanFiles', {'paths': [marker.path, folder, ...media]});
    } catch (_) {} // Not on Android
    return true;
  }

  static const _mediaExtensions = {
    '.jpg', '.jpeg', '.png', '.gif', '.webp', '.bmp', '.heic', '.heif', '.dng',
    '.mp4', '.mkv', '.mov', '.avi', '.webm', '.3gp', '.m4v', '.ts',
    '.mp3', '.m4a', '.aac', '.flac', '.wav', '.ogg', '.opus',
  };

  /// Photos, videos and music in [folder] and below, at most [limit].
  static List<String> mediaFilesIn(String folder, {int limit = 5000}) {
    final out = <String>[];
    final pending = <Directory>[Directory(folder)];
    while (pending.isNotEmpty && out.length < limit) {
      final dir = pending.removeLast();
      List<FileSystemEntity> inner;
      try {
        inner = dir.listSync(followLinks: false);
      } catch (_) {
        continue;
      }
      for (final e in inner) {
        if (e is Directory) {
          pending.add(e);
        } else if (e is File && _mediaExtensions.contains(p.extension(e.path).toLowerCase())) {
          out.add(e.path);
          if (out.length >= limit) break;
        }
      }
    }
    return out;
  }
}

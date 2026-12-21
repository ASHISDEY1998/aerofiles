import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/vfs_node.dart';
import 'recycle_bin_service.dart';

/// Which files the Library lists, and how its lists follow the Recycle Bin.
class LibraryFiles {
  static const recentTitle = 'Recent Files';
  static const titles = {
    'Videos': FileCategory.video,
    'Images': FileCategory.image,
    'Audio': FileCategory.audio,
    'Documents': FileCategory.document,
    'ZIP & Archives': FileCategory.archive,
    'APK Files': FileCategory.app,
  };

  /// True if the Library list called [title] shows [node].
  static bool belongs(String title, VfsNode node, {DateTime? now}) {
    if (title == recentTitle) return (now ?? DateTime.now()).difference(node.modified).inDays <= 7;
    final category = titles[title];
    return node.category == category && (category != FileCategory.app || node.extension == '.apk');
  }

  /// [items] after [change]: without what was removed, and with what was put back and belongs to
  /// the list called [title]. Newest first.
  static List<VfsNode> apply(BinChange change, String title, List<VfsNode> items) {
    if (!change.restored) {
      return [
        for (final e in items)
          if (!_isUnder(e.path, change.paths)) e,
      ];
    }
    final fresh = {
      for (final node in change.paths.expand(_filesAt))
        if (belongs(title, node)) node.path: node,
    };
    if (fresh.isEmpty) return items;
    return [
      for (final e in items)
        if (!fresh.containsKey(e.path)) e,
      ...fresh.values,
    ]..sort((a, b) => b.modified.compareTo(a.modified));
  }

  /// True if [path] or a folder it is in is one of [paths]. Fast enough for many of both.
  static bool _isUnder(String path, Set<String> paths) {
    for (var end = path.length; end > 0; end = path.lastIndexOf(p.separator, end - 1)) {
      if (paths.contains(path.substring(0, end))) return true;
    }
    return false;
  }

  /// The file at [path], or the files in the folder at [path]. Hidden folders are left out.
  static Iterable<VfsNode> _filesAt(String path) sync* {
    // The Library does not look into hidden folders
    if (p.dirname(path).contains('${p.separator}.')) return;
    try {
      final stat = FileStat.statSync(path);
      if (stat.type == FileSystemEntityType.directory) {
        if (p.basename(path).startsWith('.')) return;
        for (final entity in Directory(path).listSync(followLinks: false)) {
          if (entity is! Link) yield* _filesAt(entity.path);
        }
      } else if (stat.type == FileSystemEntityType.file) {
        yield VfsNode(
          path: path,
          name: p.basename(path),
          size: stat.size,
          isDirectory: false,
          modified: stat.modified,
        );
      }
    } on FileSystemException catch (_) {}
  }
}

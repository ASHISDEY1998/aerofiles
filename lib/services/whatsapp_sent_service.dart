import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../models/vfs_node.dart';
import 'log_service.dart';
import 'recycle_bin_service.dart';

enum WhatsAppSentType { images, videos, documents, audio }

typedef WhatsAppSentItems = Map<WhatsAppSentType, List<VfsNode>>;

/// Finds the copies WhatsApp and WhatsApp Business keep of everything you send.
///
/// Received media lives next to the `Sent` folders and is never listed. Voice notes are not
/// covered: WhatsApp stores sent and received ones together, so they cannot be told apart.
class WhatsAppSentService {
  Future<WhatsAppSentItems> scan(String rootPath) => Isolate.run(() => scanSync(rootPath));

  static WhatsAppSentItems scanSync(String rootPath) {
    final WhatsAppSentItems result = {for (final t in WhatsAppSentType.values) t: <VfsNode>[]};
    final homes = [
      p.join(rootPath, 'Android', 'media', 'com.whatsapp', 'WhatsApp'),
      p.join(rootPath, 'Android', 'media', 'com.whatsapp.w4b', 'WhatsApp Business'),
      // Locations used before Android 11
      p.join(rootPath, 'WhatsApp'),
      p.join(rootPath, 'WhatsApp Business'),
    ];
    for (final home in homes) {
      // A second account on the same phone has its own folder under accounts/
      for (final account in [Directory(home), ..._folders(p.join(home, 'accounts'))]) {
        for (final folder in _folders(p.join(account.path, 'Media'))) {
          final type = _typeOf(p.basename(folder.path));
          if (type != null) _collect(Directory(p.join(folder.path, 'Sent')), result[type]!);
        }
      }
    }
    for (final items in result.values) {
      items.sort((a, b) => b.modified.compareTo(a.modified));
    }
    return result;
  }

  static WhatsAppSentType? _typeOf(String folderName) {
    final name = folderName.toLowerCase();
    if (name.endsWith('images')) return WhatsAppSentType.images;
    if (name.endsWith('video') || name.endsWith('video notes') || name.endsWith('animated gifs')) {
      return WhatsAppSentType.videos;
    }
    if (name.endsWith('documents')) return WhatsAppSentType.documents;
    if (name.endsWith('audio')) return WhatsAppSentType.audio;
    return null;
  }

  static List<Directory> _folders(String path) {
    try {
      return Directory(path).listSync(followLinks: false).whereType<Directory>().toList();
    } catch (_) {
      return const [];
    }
  }

  static void _collect(Directory dir, List<VfsNode> into) {
    List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final entry in entries) {
      final name = p.basename(entry.path);
      if (entry is Directory) {
        _collect(entry, into);
      } else if (entry is File && !name.startsWith('.')) {
        try {
          final stat = entry.statSync();
          into.add(VfsNode(
            path: entry.path,
            name: name,
            size: stat.size,
            isDirectory: false,
            modified: stat.modified,
          ));
        } catch (_) {}
      }
    }
  }

  /// Deletes [items] and returns the paths that are gone.
  Future<Set<String>> delete(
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
      'WhatsApp sent: ${removed.length} of ${items.length} '
          '${permanently ? 'deleted' : 'moved to Recycle Bin'}',
    );
    return removed;
  }
}

import 'dart:io';
import 'package:path/path.dart' as p;
import '../models/vfs_node.dart';
import 'transfer_manager_service.dart';
import 'vfs/local_vfs.dart';
import 'vfs/vfs_provider.dart';

/// Copies of server files kept on the phone, for when the server cannot be reached. They live in
/// `AeroFiles Offline/<server>/<folder on the server>`, so files with the same name in different
/// folders never replace each other.
class OfflineService {
  OfflineService._();

  static const folderName = 'AeroFiles Offline';

  /// [root] replaces the phone's storage, in tests.
  static String rootPath({String? root}) => p.join(root ?? LocalVfs().rootPath, folderName);

  static String _safe(String part) {
    final cleaned = part.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
    return cleaned.isEmpty || cleaned == '.' || cleaned == '..' ? '_' : cleaned;
  }

  /// The folder a copy of a file from [remoteFolder] on [server] goes to.
  static String folderFor(String server, String remoteFolder, {String? root}) {
    var path = remoteFolder;
    // Only the path of URLs (WebDAV, AeroLink)
    final uri = Uri.tryParse(remoteFolder);
    if (uri != null && uri.hasScheme && uri.host.isNotEmpty) path = uri.path;
    final parts = path.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).map((s) {
      try {
        return _safe(Uri.decodeComponent(s));
      } catch (_) {
        return _safe(s);
      }
    });
    return p.joinAll([rootPath(root: root), _safe(server), ...parts]);
  }

  /// Where the copy of [node] is, whether it exists or not.
  static String copyPathOf(VfsNode node, String server, {String? root}) =>
      p.join(folderFor(server, _parentOf(node.path), root: root), _safe(node.name));

  static String _parentOf(String path) {
    final uri = Uri.tryParse(path);
    if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
      final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      return segments.length <= 1 ? '/' : '/${segments.sublist(0, segments.length - 1).join('/')}';
    }
    return p.posix.dirname(path.replaceAll('\\', '/'));
  }

  /// True if [node] has a complete copy on the phone. Folders count if their copy exists.
  static bool isOffline(VfsNode node, String server, {String? root}) {
    final path = copyPathOf(node, server, root: root);
    if (node.isDirectory) return Directory(path).existsSync();
    final file = File(path);
    return file.existsSync() && (node.size <= 0 || file.lengthSync() == node.size);
  }

  /// Starts downloading [nodes] in the background. Files already copied are skipped. Returns how
  /// many items are downloading.
  static Future<int> makeOffline(List<VfsNode> nodes, VfsProvider source) async {
    final server = source.displayName;
    final pending = nodes.where((n) => n.isDirectory || !isOffline(n, server)).toList();
    // One transfer per server folder, so each lands in its own copy folder
    final byFolder = <String, List<VfsNode>>{};
    for (final node in pending) {
      byFolder.putIfAbsent(folderFor(server, _parentOf(node.path)), () => []).add(node);
    }
    final local = LocalVfs();
    for (final entry in byFolder.entries) {
      await Directory(entry.key).create(recursive: true);
      // A partial copy from before is replaced
      for (final node in entry.value.where((n) => !n.isDirectory)) {
        final old = File(p.join(entry.key, _safe(node.name)));
        if (old.existsSync()) await old.delete();
      }
      await TransferManagerService.instance.startTransfer(
        items: entry.value,
        targetDirPath: entry.key,
        targetVfs: local,
        sourceVfs: source,
        isMove: false,
      );
    }
    return pending.length;
  }

  /// Deletes the phone copies of [nodes]. The files on the server stay.
  static Future<void> removeOffline(List<VfsNode> nodes, String server) async {
    for (final node in nodes) {
      final path = copyPathOf(node, server);
      try {
        if (node.isDirectory) {
          final dir = Directory(path);
          if (dir.existsSync()) await dir.delete(recursive: true);
        } else {
          final file = File(path);
          if (file.existsSync()) await file.delete();
        }
      } catch (_) {}
    }
  }
}

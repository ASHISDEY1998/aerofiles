import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/vfs_node.dart';
import 'log_service.dart';
import 'settings_service.dart';
import 'transfer_manager_service.dart';
import 'vfs/local_vfs.dart';
import 'vfs/remote_files.dart';
import 'vfs/vfs_provider.dart';

/// A server file or folder that was made available offline.
class OfflineItem {
  /// The server's id (`remoteStorageId` of its files).
  final String storage;

  /// The server's name when it was added: the copies are in a folder with this name.
  final String server;
  final String path;
  final String name;
  final bool isDirectory;

  const OfflineItem({
    required this.storage,
    required this.server,
    required this.path,
    required this.name,
    required this.isDirectory,
  });

  Map<String, dynamic> toJson() =>
      {'storage': storage, 'server': server, 'path': path, 'name': name, 'dir': isDirectory};

  static OfflineItem? fromJson(Map<String, dynamic> j) {
    final storage = j['storage'] as String? ?? '';
    final path = j['path'] as String? ?? '';
    if (storage.isEmpty || path.isEmpty) return null;
    return OfflineItem(
      storage: storage,
      server: j['server'] as String? ?? storage,
      path: path,
      name: j['name'] as String? ?? p.posix.basename(path),
      isDirectory: j['dir'] == true,
    );
  }

  VfsNode get node => VfsNode(
        path: path,
        name: name,
        size: 0,
        isDirectory: isDirectory,
        modified: DateTime.fromMillisecondsSinceEpoch(0),
        remoteStorageId: storage,
      );
}

/// What a sync did.
class OfflineSyncResult {
  int downloads = 0;
  int removed = 0;

  /// Servers that could not be reached, by name.
  final Set<String> unreachable = {};

  /// Folders that could not be read: nothing in them was removed.
  int unreadable = 0;

  bool get changedAnything => downloads > 0 || removed > 0;
}

/// Copies of server files kept on the phone, for when the server cannot be reached. They live in
/// `AeroFiles Offline/<server>/<folder on the server>`, so files with the same name in different
/// folders never replace each other.
class OfflineService {
  OfflineService._();

  static const folderName = 'AeroFiles Offline';
  static const _itemsKey = 'offline_items';
  static const _lastSyncKey = 'offline_last_sync';

  /// How long automatic syncs wait after the last one.
  static const autoSyncEvery = Duration(minutes: 30);

  /// True while a sync is running.
  static final ValueNotifier<bool> syncing = ValueNotifier<bool>(false);

  /// When the last sync finished, or null.
  static final ValueNotifier<DateTime?> lastSync = ValueNotifier<DateTime?>(null);

  static List<OfflineItem>? _items;

  /// What was made available offline.
  static Future<List<OfflineItem>> items() async {
    if (_items != null) return List.of(_items!);
    final prefs = await SharedPreferences.getInstance();
    final at = prefs.getInt(_lastSyncKey);
    if (at != null) lastSync.value = DateTime.fromMillisecondsSinceEpoch(at);
    try {
      final raw = prefs.getString(_itemsKey);
      _items = raw == null
          ? []
          : (jsonDecode(raw) as List)
              .whereType<Map<String, dynamic>>()
              .map(OfflineItem.fromJson)
              .whereType<OfflineItem>()
              .toList();
    } catch (_) {
      _items = [];
    }
    return List.of(_items!);
  }

  static Future<void> _saveItems(List<OfflineItem> list) async {
    _items = list;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_itemsKey, jsonEncode(list.map((i) => i.toJson()).toList()));
  }

  @visibleForTesting
  static void resetForTest() {
    _items = null;
    lastSync.value = null;
    syncing.value = false;
  }

  static bool _isInside(String path, String folder) {
    final f = folder.endsWith('/') ? folder : '$folder/';
    return path.startsWith(f);
  }

  /// Remembers [nodes] from [source] for syncing. A folder takes the place of what is inside it.
  static Future<List<OfflineItem>> _remember(List<VfsNode> nodes, VfsProvider source) async {
    final list = await items();
    final added = <OfflineItem>[];
    for (final n in nodes) {
      final item = OfflineItem(
        storage: source.providerId,
        server: source.displayName,
        path: n.path,
        name: n.name,
        isDirectory: n.isDirectory,
      );
      // Already inside a folder that is kept offline: that folder covers it
      if (list.any((i) => i.storage == item.storage && i.isDirectory && _isInside(item.path, i.path))) {
        added.add(item);
        continue;
      }
      list.removeWhere((i) =>
          i.storage == item.storage && (i.path == item.path || (item.isDirectory && _isInside(i.path, item.path))));
      list.add(item);
      added.add(item);
    }
    await _saveItems(list);
    return added;
  }

  /// Replaces the phone's storage, in tests.
  @visibleForTesting
  static String? rootOverride;

  /// [root] replaces the phone's storage, in tests.
  static String rootPath({String? root}) => p.join(root ?? rootOverride ?? LocalVfs().rootPath, folderName);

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

  /// Remembers [nodes] for syncing and brings their copies up to date: starts downloading
  /// what is new or changed, in the background, and removes what was deleted on the server.
  static Future<OfflineSyncResult> makeOffline(List<VfsNode> nodes, VfsProvider source) async {
    final added = await _remember(nodes, source);
    final result = OfflineSyncResult();
    await _syncWith(source, added, result);
    return result;
  }

  /// Brings the copies up to date with the servers: downloads new and changed files and removes
  /// copies of files that were deleted there. A server that cannot be reached is skipped, and a
  /// folder that cannot be read keeps its copies. [turnOnTailscale] lets it connect from away;
  /// automatic syncs only use servers that answer already.
  static Future<OfflineSyncResult> syncAll({bool turnOnTailscale = true, void Function(String)? onStatus}) async {
    final result = OfflineSyncResult();
    if (syncing.value) return result;
    syncing.value = true;
    try {
      final byServer = <String, List<OfflineItem>>{};
      for (final item in await items()) {
        byServer.putIfAbsent(item.storage, () => []).add(item);
      }
      for (final entry in byServer.entries) {
        final name = entry.value.first.server;
        onStatus?.call('Checking $name…');
        VfsProvider? vfs;
        try {
          vfs = await RemoteFiles.instance.vfsFor(entry.key, turnOnTailscale: turnOnTailscale);
        } catch (_) {}
        if (vfs == null) {
          result.unreachable.add(name);
          continue;
        }
        await _syncWith(vfs, entry.value, result);
      }
      final now = DateTime.now();
      lastSync.value = now;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_lastSyncKey, now.millisecondsSinceEpoch);
      LogService.instance.info(
        'OFFLINE',
        'Sync: ${result.downloads} to download, ${result.removed} removed, '
            '${result.unreachable.length} servers away, ${result.unreadable} folders unreadable',
      );
    } finally {
      syncing.value = false;
    }
    return result;
  }

  static Future<void> _syncWith(VfsProvider vfs, List<OfflineItem> list, OfflineSyncResult result) async {
    // Downloads by the phone folder they go to
    final downloads = <String, List<VfsNode>>{};
    final keep = <OfflineItem>[];
    for (final item in list) {
      if (item.isDirectory) {
        await _planFolder(vfs, item.path, copyPathOf(item.node, item.server), downloads, result, top: true);
        keep.add(item);
        continue;
      }
      // A single file: look for it in its folder on the server
      final parent = _parentOf(item.path);
      List<VfsNode> there;
      try {
        there = await vfs.listDirectory(parent);
      } catch (_) {
        result.unreadable++;
        keep.add(item);
        continue;
      }
      final copy = File(copyPathOf(item.node, item.server));
      final now = there.where((n) => !n.isDirectory && n.path == item.path).firstOrNull ??
          there.where((n) => !n.isDirectory && n.name == item.name).firstOrNull;
      if (now == null) {
        // Deleted on the server
        if (await copy.exists()) {
          await copy.delete().catchError((_) => copy);
          result.removed++;
        }
        await _forget(item);
        continue;
      }
      keep.add(item);
      if (!await copy.exists() || (now.size > 0 && await copy.length() != now.size)) {
        downloads.putIfAbsent(copy.parent.path, () => []).add(now);
      }
    }
    for (final entry in downloads.entries) {
      await Directory(entry.key).create(recursive: true);
      for (final node in entry.value) {
        final old = File(p.join(entry.key, _safe(node.name)));
        if (await old.exists()) await old.delete().catchError((_) => old);
      }
      result.downloads += entry.value.length;
      await TransferManagerService.instance.startTransfer(
        items: entry.value,
        targetDirPath: entry.key,
        targetVfs: LocalVfs(),
        sourceVfs: vfs,
        isMove: false,
      );
    }
  }

  /// Compares the server folder [remote] with its copy [local], file by file.
  static Future<void> _planFolder(
    VfsProvider vfs,
    String remote,
    String local,
    Map<String, List<VfsNode>> downloads,
    OfflineSyncResult result, {
    bool top = false,
  }) async {
    List<VfsNode> there;
    try {
      there = await vfs.listDirectory(remote);
    } catch (e) {
      // Never remove copies when the server could not say what it has
      LogService.instance.warn('OFFLINE', 'Could not read $remote: $e');
      result.unreadable++;
      return;
    }
    final dir = Directory(local);
    // A whole kept folder that the server suddenly shows empty is more likely a hiccup (a share
    // not mounted yet) than everything deleted: keep the copies
    if (top && there.isEmpty && await dir.exists() && !await dir.list().isEmpty) {
      LogService.instance.warn('OFFLINE', '$remote came back empty: keeping its copies');
      result.unreadable++;
      return;
    }
    await dir.create(recursive: true);
    final names = <String>{};
    for (final node in there) {
      if (node.name == '.' || node.name == '..') continue;
      final name = _safe(node.name);
      names.add(name);
      final target = p.join(local, name);
      if (node.isDirectory) {
        await _planFolder(vfs, node.path, target, downloads, result);
      } else {
        final copy = File(target);
        if (!await copy.exists() || (node.size > 0 && await copy.length() != node.size)) {
          downloads.putIfAbsent(local, () => []).add(node);
        }
      }
    }
    // Copies of what is gone from the server
    await for (final entity in dir.list(followLinks: false)) {
      final name = p.basename(entity.path);
      if (names.contains(name) || _beingDownloaded(entity.path)) continue;
      try {
        await entity.delete(recursive: true);
        result.removed++;
      } catch (_) {}
    }
  }

  /// A transfer is writing to [path] right now.
  static bool _beingDownloaded(String path) {
    for (final t in TransferManagerService.instance.tasks.value) {
      if (t.isActive && (t.destPath == path || t.destPath.startsWith('$path/') || path.startsWith(t.destPath))) {
        return true;
      }
    }
    return false;
  }

  static Future<void> _forget(OfflineItem item) async {
    final list = await items();
    list.removeWhere((i) => i.storage == item.storage && i.path == item.path);
    await _saveItems(list);
  }

  /// One line about [result], for the user.
  static String describe(OfflineSyncResult result) {
    final parts = <String>[
      if (result.downloads > 0) 'downloading ${result.downloads} ${result.downloads == 1 ? 'file' : 'files'}',
      if (result.removed > 0) 'removed ${result.removed} deleted on the server',
    ];
    final away = result.unreachable.isEmpty ? '' : ' Could not reach ${result.unreachable.join(', ')}.';
    if (parts.isEmpty) {
      if (result.unreachable.isNotEmpty) return 'Could not reach ${result.unreachable.join(', ')}. Copies were kept.';
      return result.unreadable > 0
          ? 'Some folders could not be read. Their copies were kept.'
          : 'Offline copies are up to date.';
    }
    final text = parts.join(', ');
    return 'Synced: ${text[0].toUpperCase()}${text.substring(1)}.$away';
  }

  static AppLifecycleListener? _lifecycle;

  /// Syncs on its own when the app starts and comes back, at most every [autoSyncEvery], with
  /// servers that answer without turning Tailscale on.
  static void startAutoSync() {
    _lifecycle ??= AppLifecycleListener(onResume: () => unawaited(_autoSync()));
    // Also loads when the last sync was, for Settings
    unawaited(items().then((_) => _autoSync()));
  }

  static Future<void> _autoSync() async {
    try {
      final settings = SettingsService.instance;
      if (!settings.offlineCopies || !settings.offlineAutoSync || syncing.value) return;
      if ((await items()).isEmpty) return;
      final last = lastSync.value;
      if (last != null && DateTime.now().difference(last) < autoSyncEvery) return;
      await syncAll(turnOnTailscale: false);
    } catch (e) {
      LogService.instance.warn('OFFLINE', 'Automatic sync failed: $e');
    }
  }

  /// Deletes the phone copies of [nodes] and stops syncing them. The files on the server stay.
  static Future<void> removeOffline(List<VfsNode> nodes, String server) async {
    final list = await items();
    for (final node in nodes) {
      list.removeWhere((i) =>
          i.server == server &&
          (i.path == node.path || (node.isDirectory && _isInside(i.path, node.path))));
    }
    await _saveItems(list);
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

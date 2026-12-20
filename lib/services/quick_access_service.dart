import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/vfs_node.dart';
import 'log_service.dart';
import 'settings_service.dart';

enum FavoriteKind { folder, file, server }

/// A folder or file on this phone or on a server, or a saved server, to open with one tap.
class Favorite {
  final FavoriteKind kind;

  /// The folder's or file's path, or the server's connection id.
  final String target;
  final String name;

  /// For a file or folder on a server or AeroLink device: its `remoteStorageId`. Null on this phone.
  final String? storage;

  /// What the server said about a file when it was added, to show without asking it again.
  final int size;
  final DateTime? modified;

  const Favorite({
    required this.kind,
    required this.target,
    required this.name,
    this.storage,
    this.size = 0,
    this.modified,
  });

  bool get isRemote => storage != null;

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        'target': target,
        'name': name,
        if (storage != null) 'storage': storage,
        if (storage != null) 'size': size,
        if (storage != null && modified != null) 'modified': modified!.millisecondsSinceEpoch,
      };

  static Favorite? fromJson(Map<String, dynamic> json) {
    final kind = FavoriteKind.values.where((k) => k.name == json['kind']).firstOrNull;
    final target = json['target'] as String? ?? '';
    if (kind == null || target.isEmpty) return null;
    final storage = json['storage'] as String?;
    final modified = json['modified'] as int?;
    return Favorite(
      kind: kind,
      target: target,
      name: json['name'] as String? ?? target,
      storage: (storage?.isEmpty ?? true) ? null : storage,
      size: (json['size'] as num?)?.toInt() ?? 0,
      modified: modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified),
    );
  }
}

/// A file that was opened lately, on this phone or on a server.
class RecentFile {
  final String path;
  final DateTime openedAt;

  /// For a file on a server or AeroLink device: its `remoteStorageId`, name, size and date.
  final String? storage;
  final String? name;
  final int size;
  final DateTime? modified;

  const RecentFile(this.path, this.openedAt, {this.storage, this.name, this.size = 0, this.modified});

  bool get isRemote => storage != null;

  RecentFile withPath(String path) =>
      RecentFile(path, openedAt, storage: storage, name: storage == null ? null : p.posix.basename(path), size: size, modified: modified);

  Map<String, dynamic> toJson() => {
        'path': path,
        'at': openedAt.millisecondsSinceEpoch,
        if (storage != null) 'storage': storage,
        if (storage != null) 'name': name,
        if (storage != null) 'size': size,
        if (storage != null && modified != null) 'modified': modified!.millisecondsSinceEpoch,
      };

  static RecentFile? fromJson(Map<String, dynamic> j) {
    final path = j['path'] as String? ?? '';
    if (path.isEmpty) return null;
    final storage = j['storage'] as String?;
    final modified = j['modified'] as int?;
    return RecentFile(
      path,
      DateTime.fromMillisecondsSinceEpoch(j['at'] as int? ?? 0),
      storage: (storage?.isEmpty ?? true) ? null : storage,
      name: j['name'] as String?,
      size: (j['size'] as num?)?.toInt() ?? 0,
      modified: modified == null ? null : DateTime.fromMillisecondsSinceEpoch(modified),
    );
  }
}

/// Favorites and recently opened files. Both stay on this phone.
class QuickAccessService extends ChangeNotifier {
  QuickAccessService._();
  static final QuickAccessService instance = QuickAccessService._();

  static const _favoritesKey = 'quick_favorites';
  static const _recentsKey = 'quick_recents';
  static const maxRecents = 50;
  static const _channel = MethodChannel('com.aerofiles.app/storage');

  SharedPreferences? _prefs;
  final List<Favorite> _favorites = [];
  final List<RecentFile> _recents = [];

  List<Favorite> get favorites => List.unmodifiable(_favorites);

  /// Newest first. Files on this phone that were deleted or moved since are left out, and so
  /// are files on servers that were removed from the app.
  List<RecentFile> get recents =>
      _recents.where((r) => r.isRemote ? _serverKnown(r.storage!) : File(r.path).existsSync()).toList();

  /// The server or AeroLink device [storage] still is in the app. AeroLink devices count while
  /// they are paired, even when they are not nearby now.
  bool _serverKnown(String storage) {
    if (storage.startsWith('aerolink_')) return true;
    try {
      return SettingsService.instance.savedConnections.any((c) => c.id == storage);
    } catch (_) {
      return true; // Settings not loaded yet
    }
  }

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    _favorites
      ..clear()
      ..addAll(_readList(_favoritesKey).map(Favorite.fromJson).whereType<Favorite>());
    _recents
      ..clear()
      ..addAll(_readList(_recentsKey).map(RecentFile.fromJson).whereType<RecentFile>());
    notifyListeners();
    // Saved servers come and go in Settings: the Servers widget follows them
    SettingsService.instance.removeListener(updateHomeScreenWidgets);
    SettingsService.instance.addListener(updateHomeScreenWidgets);
    _lastSent = null;
    updateHomeScreenWidgets();
  }

  String? _lastSent;

  List<Map<String, dynamic>> _readList(String key) {
    try {
      final raw = _prefs?.getString(key);
      if (raw == null || raw.isEmpty) return const [];
      return (jsonDecode(raw) as List).whereType<Map<String, dynamic>>().toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _save(String key, List<Map<String, dynamic>> list) async {
    try {
      await _prefs?.setString(key, jsonEncode(list));
    } catch (e) {
      LogService.instance.warn('QUICK', 'Could not save $key: $e');
    }
  }

  /// Recent files as they are now, newest first. Server files as they were when opened.
  List<VfsNode> recentNodes() => [
        for (final r in recents)
          if (r.isRemote)
            VfsNode(
              path: r.path,
              name: r.name ?? p.posix.basename(r.path),
              size: r.size,
              isDirectory: false,
              modified: r.modified ?? r.openedAt,
              remoteStorageId: r.storage,
            )
          else
            ...nodesAt([r.path]),
      ];

  /// Favorite files and folders that still exist, the last added first. Server ones as they
  /// were when added.
  List<VfsNode> favoriteNodes() => [
        for (final f in _favorites.reversed.where((f) => f.kind != FavoriteKind.server))
          if (f.isRemote)
            if (_serverKnown(f.storage!))
              VfsNode(
                path: f.target,
                name: f.name,
                size: f.size,
                isDirectory: f.kind == FavoriteKind.folder,
                modified: f.modified ?? DateTime.fromMillisecondsSinceEpoch(0),
                remoteStorageId: f.storage,
              )
            else
              ...const <VfsNode>[]
          else
            ...nodesAt([f.target]),
      ];

  List<Favorite> get favoriteServers => _favorites.where((f) => f.kind == FavoriteKind.server).toList();

  /// The files and folders at [paths], skipping any that are gone.
  static List<VfsNode> nodesAt(Iterable<String> paths) {
    final nodes = <VfsNode>[];
    for (final path in paths) {
      try {
        final stat = FileStat.statSync(path);
        if (stat.type == FileSystemEntityType.notFound) continue;
        nodes.add(VfsNode(
          path: path,
          name: p.basename(path),
          size: stat.size,
          isDirectory: stat.type == FileSystemEntityType.directory,
          modified: stat.modified,
        ));
      } catch (_) {}
    }
    return nodes;
  }

  bool isFavorite(FavoriteKind kind, String target) =>
      _favorites.any((f) => f.kind == kind && f.target == target);

  bool isFavoriteFolder(String path) => isFavorite(FavoriteKind.folder, path);

  static String? _storageOf(VfsNode n) => n.isRemote && (n.remoteStorageId?.isNotEmpty ?? false) ? n.remoteStorageId : null;

  bool _same(Favorite f, String path, String? storage) =>
      f.kind != FavoriteKind.server && f.target == path && f.storage == storage;

  /// True if the folder or file at [path] on this phone is a favorite.
  bool isFavoritePath(String path) => _favorites.any((f) => _same(f, path, null));

  /// True if [node], on this phone or a server, is a favorite.
  bool isFavoriteNode(VfsNode node) => _favorites.any((f) => _same(f, node.path, _storageOf(node)));

  /// True if every one of [nodes] is a favorite.
  bool allFavorite(Iterable<VfsNode> nodes) => nodes.isNotEmpty && nodes.every(isFavoriteNode);

  /// Makes all of [nodes] favorites, or removes them all if they all are already.
  /// Returns true if they are favorites now.
  Future<bool> toggleFavorites(List<VfsNode> nodes) async {
    final add = !allFavorite(nodes);
    for (final n in nodes) {
      final storage = _storageOf(n);
      _favorites.removeWhere((f) => _same(f, n.path, storage));
      if (add) {
        _favorites.add(Favorite(
          kind: n.isDirectory ? FavoriteKind.folder : FavoriteKind.file,
          target: n.path,
          name: n.name,
          storage: storage,
          size: storage == null ? 0 : n.size,
          modified: storage == null ? null : n.modified,
        ));
      }
    }
    notifyListeners();
    await _save(_favoritesKey, _favorites.map((f) => f.toJson()).toList());
    await updateHomeScreenWidgets();
    return add;
  }

  /// A favorite or recent file was renamed or moved: it keeps its place. [storage] is the
  /// server's `remoteStorageId` for files there, null on this phone.
  Future<void> pathChanged(String from, String to, {String? storage}) async {
    var changed = false;
    for (var i = 0; i < _favorites.length; i++) {
      final f = _favorites[i];
      if (f.kind == FavoriteKind.server || f.storage != storage) continue;
      if (f.target == from || f.target.startsWith('$from/')) {
        final target = to + f.target.substring(from.length);
        _favorites[i] = Favorite(
          kind: f.kind,
          target: target,
          name: f.target == from ? p.basename(to) : f.name,
          storage: f.storage,
          size: f.size,
          modified: f.modified,
        );
        changed = true;
      }
    }
    for (var i = 0; i < _recents.length; i++) {
      final r = _recents[i];
      if (r.storage != storage) continue;
      if (r.path == from || r.path.startsWith('$from/')) {
        _recents[i] = r.withPath(to + r.path.substring(from.length));
        changed = true;
      }
    }
    if (!changed) return;
    notifyListeners();
    await _save(_favoritesKey, _favorites.map((f) => f.toJson()).toList());
    await _save(_recentsKey, _recents.map((r) => r.toJson()).toList());
    await updateHomeScreenWidgets();
  }

  Future<void> toggleFavorite(Favorite favorite) async {
    final index = _favorites.indexWhere((f) => f.kind == favorite.kind && f.target == favorite.target);
    if (index == -1) {
      _favorites.add(favorite);
    } else {
      _favorites.removeAt(index);
    }
    notifyListeners();
    await _save(_favoritesKey, _favorites.map((f) => f.toJson()).toList());
    await updateHomeScreenWidgets();
  }

  Future<void> removeFavorite(Favorite favorite) async {
    if (isFavorite(favorite.kind, favorite.target)) await toggleFavorite(favorite);
  }

  /// Keeps a saved server's favorite named like the server, or removes it with the server.
  Future<void> syncServer(String id, {String? name}) async {
    final index = _favorites.indexWhere((f) => f.kind == FavoriteKind.server && f.target == id);
    if (index == -1) return;
    if (name == null) {
      _favorites.removeAt(index);
    } else if (_favorites[index].name != name) {
      _favorites[index] = Favorite(kind: FavoriteKind.server, target: id, name: name);
    } else {
      return;
    }
    notifyListeners();
    await _save(_favoritesKey, _favorites.map((f) => f.toJson()).toList());
    await updateHomeScreenWidgets();
  }

  /// Remembers that [node] was opened. A file on a server is remembered with the server it is
  /// on, so it opens from there again. Web addresses are not remembered.
  Future<void> addRecent(VfsNode node) async {
    if (node.isDirectory || node.path.isEmpty) return;
    final storage = _storageOf(node);
    if (node.isRemote && storage == null) return;
    _recents.removeWhere((r) => r.path == node.path && r.storage == storage);
    _recents.insert(
      0,
      storage == null
          ? RecentFile(node.path, DateTime.now())
          : RecentFile(node.path, DateTime.now(), storage: storage, name: node.name, size: node.size, modified: node.modified),
    );
    if (_recents.length > maxRecents) _recents.removeRange(maxRecents, _recents.length);
    notifyListeners();
    await _save(_recentsKey, _recents.map((r) => r.toJson()).toList());
  }

  Future<void> clearRecents() async {
    _recents.clear();
    notifyListeners();
    await _save(_recentsKey, const []);
  }

  /// Gives the home screen widgets the current favorites and redraws them.
  Future<void> updateHomeScreenWidgets() async {
    List<Map<String, String>> servers;
    try {
      servers = [for (final c in SettingsService.instance.savedConnections) {'id': c.id, 'name': c.name}];
    } catch (_) {
      servers = const []; // Settings not loaded yet
    }
    // The Shortcuts widget opens folders and servers
    // and only folders on this phone: it cannot reach into a server
    final favorites = jsonEncode(
        _favorites.where((f) => f.kind != FavoriteKind.file && !f.isRemote).map((f) => f.toJson()).toList());
    final serverJson = jsonEncode(servers);
    // Settings tells about every change, also the theme: only redraw when these changed
    if (_lastSent == '$favorites|$serverJson') return;
    _lastSent = '$favorites|$serverJson';
    try {
      await _channel.invokeMethod('updateWidgets', {'favorites': favorites, 'servers': serverJson});
    } catch (_) {
      // No widgets on this platform, or none placed
    }
  }

  @visibleForTesting
  void resetForTest() {
    _favorites.clear();
    _recents.clear();
  }
}

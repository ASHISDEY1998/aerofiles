import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/vfs_node.dart';
import 'log_service.dart';
import 'settings_service.dart';

enum FavoriteKind { folder, server }

/// A folder on this phone, or a saved server, to open with one tap.
class Favorite {
  final FavoriteKind kind;

  /// The folder's path, or the server's connection id.
  final String target;
  final String name;

  const Favorite({required this.kind, required this.target, required this.name});

  Map<String, dynamic> toJson() => {'kind': kind.name, 'target': target, 'name': name};

  static Favorite? fromJson(Map<String, dynamic> json) {
    final kind = FavoriteKind.values.where((k) => k.name == json['kind']).firstOrNull;
    final target = json['target'] as String? ?? '';
    if (kind == null || target.isEmpty) return null;
    return Favorite(kind: kind, target: target, name: json['name'] as String? ?? target);
  }
}

/// A file on this phone that was opened lately.
class RecentFile {
  final String path;
  final DateTime openedAt;

  const RecentFile(this.path, this.openedAt);

  Map<String, dynamic> toJson() => {'path': path, 'at': openedAt.millisecondsSinceEpoch};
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

  /// Newest first. Files that were deleted or moved since are left out.
  List<RecentFile> get recents => _recents.where((r) => File(r.path).existsSync()).toList();

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    _favorites
      ..clear()
      ..addAll(_readList(_favoritesKey).map(Favorite.fromJson).whereType<Favorite>());
    _recents
      ..clear()
      ..addAll(_readList(_recentsKey).map((j) {
        final path = j['path'] as String? ?? '';
        final at = j['at'] as int? ?? 0;
        return path.isEmpty ? null : RecentFile(path, DateTime.fromMillisecondsSinceEpoch(at));
      }).whereType<RecentFile>());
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

  bool isFavorite(FavoriteKind kind, String target) =>
      _favorites.any((f) => f.kind == kind && f.target == target);

  bool isFavoriteFolder(String path) => isFavorite(FavoriteKind.folder, path);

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

  /// Remembers that [node] was opened. Only files on this phone: a network path means nothing later.
  Future<void> addRecent(VfsNode node) async {
    if (node.isDirectory || node.isRemote || node.path.isEmpty) return;
    _recents.removeWhere((r) => r.path == node.path);
    _recents.insert(0, RecentFile(node.path, DateTime.now()));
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
    final favorites = jsonEncode(_favorites.map((f) => f.toJson()).toList());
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

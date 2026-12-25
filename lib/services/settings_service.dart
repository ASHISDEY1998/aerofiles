import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/network_connection.dart';
import 'security/secret_store.dart';

enum DeleteBehavior {
  ask,
  recycleBin,
  permanent,
}

class SettingsService extends ChangeNotifier {
  static final SettingsService instance = SettingsService._();
  SettingsService._();

  late SharedPreferences _prefs;
  bool _initialized = false;

  ThemeMode _themeMode = ThemeMode.dark;
  DeleteBehavior _deleteBehavior = DeleteBehavior.ask;
  bool _showHiddenFiles = false;
  bool _autoEmptyTrash = true;
  bool _isGridView = false;
  bool _betaEnrolled = false;
  int _tailscaleOffMinutes = 15;
  bool _autoPip = true;
  bool _autoPlayNext = true;
  bool _miniPlayer = true;
  bool _backgroundPlay = false;
  bool _offlineCopies = false;
  bool _verifyCopies = true;
  bool _lockEncryptedOnExit = true;
  bool _hapticsEnabled = true;
  bool _soundEnabled = false;
  bool _browserEnabled = false;
  final List<NetworkConnection> _savedConnections = [];

  ThemeMode get themeMode => _themeMode;
  DeleteBehavior get deleteBehavior => _deleteBehavior;
  bool get showHiddenFiles => _showHiddenFiles;
  bool get autoEmptyTrash => _autoEmptyTrash;
  bool get isGridView => _isGridView;
  bool get betaEnrolled => _betaEnrolled;

  /// Minutes after leaving AeroFiles to switch off a Tailscale it switched on. 0: right away,
  /// -1: never.
  int get tailscaleOffMinutes => _tailscaleOffMinutes;

  /// Leaving the app while a video plays shrinks it into Picture-in-Picture.
  bool get autoPip => _autoPip;

  Future<void> setAutoPip(bool on) async {
    _autoPip = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('auto_pip', on);
  }

  /// "Make Available Offline" for server files, and the Offline Files tile. Off until turned on:
  /// most people have no server.
  bool get offlineCopies => _offlineCopies;

  /// Offline copies follow the server by themselves when the app opens, at home.
  bool _offlineAutoSync = true;
  bool get offlineAutoSync => _offlineAutoSync;

  Future<void> setOfflineAutoSync(bool on) async {
    _offlineAutoSync = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('offline_auto_sync', on);
  }

  /// How folders are sorted: name, date, size or type, kept between visits.
  String _folderSort = 'name';
  bool _folderSortAscending = true;
  String get folderSort => _folderSort;
  bool get folderSortAscending => _folderSortAscending;

  Future<void> setFolderSort(String by, bool ascending) async {
    _folderSort = by;
    _folderSortAscending = ascending;
    if (_initialized) {
      await _prefs.setString('folder_sort', by);
      await _prefs.setBool('folder_sort_ascending', ascending);
    }
  }

  Future<void> setOfflineCopies(bool on) async {
    _offlineCopies = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('offline_copies', on);
  }

  /// After copying a file to or from a server, check the copy is the expected size before counting it
  /// done. Catches transfers cut short by a dropped connection. On by default.
  bool get verifyCopies => _verifyCopies;

  Future<void> setVerifyCopies(bool on) async {
    _verifyCopies = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('verify_copies', on);
  }

  bool get lockEncryptedOnExit => _lockEncryptedOnExit;

  /// When true, an encrypted folder re-locks the moment you leave it, so it asks again next time.
  /// When false, it stays unlocked until AeroFiles is closed.
  Future<void> setLockEncryptedOnExit(bool on) async {
    _lockEncryptedOnExit = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('enc_lock_on_exit', on);
  }

  /// Vibration (haptic) feedback on taps, selection and confirmations. Uses the OS haptic engine.
  bool get hapticsEnabled => _hapticsEnabled;

  Future<void> setHapticsEnabled(bool on) async {
    _hapticsEnabled = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('haptics_enabled', on);
  }

  /// System click/alert sounds on taps and confirmations. Uses the OS sounds (no bundled audio).
  bool get soundEnabled => _soundEnabled;

  Future<void> setSoundEnabled(bool on) async {
    _soundEnabled = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('sound_enabled', on);
  }

  /// The Browser tab, with its downloads. Off until the user turns it on.
  bool get browserEnabled => _browserEnabled;

  Future<void> setBrowserEnabled(bool on) async {
    _browserEnabled = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('browser_enabled', on);
  }

  /// A video's sound keeps playing with the screen off or the app in the background.
  bool get backgroundPlay => _backgroundPlay;

  Future<void> setBackgroundPlay(bool on) async {
    _backgroundPlay = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('background_play', on);
  }

  /// Back while a video plays keeps it going in a small player above the app.
  bool get miniPlayer => _miniPlayer;

  Future<void> setMiniPlayer(bool on) async {
    _miniPlayer = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('mini_player', on);
  }

  /// At the end of a video the next one in the folder plays, after a short countdown.
  bool get autoPlayNext => _autoPlayNext;

  Future<void> setAutoPlayNext(bool on) async {
    _autoPlayNext = on;
    notifyListeners();
    if (_initialized) await _prefs.setBool('auto_play_next', on);
  }

  Future<void> setTailscaleOffMinutes(int minutes) async {
    _tailscaleOffMinutes = minutes;
    notifyListeners();
    if (_initialized) await _prefs.setInt('tailscale_off_minutes', minutes);
  }
  List<NetworkConnection> get savedConnections => List.unmodifiable(_savedConnections);

  Future<void> setGridView(bool value) async {
    _isGridView = value;
    try {
      await _prefs.setBool('is_grid_view', value);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> init() async {
    if (_initialized) return;
    _prefs = await SharedPreferences.getInstance();

    final themeStr = _prefs.getString('theme_mode') ?? 'dark';
    if (themeStr == 'light') {
      _themeMode = ThemeMode.light;
    } else if (themeStr == 'system') {
      _themeMode = ThemeMode.system;
    } else {
      _themeMode = ThemeMode.dark;
    }

    final deleteStr = _prefs.getString('delete_behavior') ?? 'ask';
    if (deleteStr == 'recycleBin') {
      _deleteBehavior = DeleteBehavior.recycleBin;
    } else if (deleteStr == 'permanent') {
      _deleteBehavior = DeleteBehavior.permanent;
    } else {
      _deleteBehavior = DeleteBehavior.ask;
    }

    _showHiddenFiles = _prefs.getBool('show_hidden_files') ?? false;
    _autoEmptyTrash = _prefs.getBool('auto_empty_trash') ?? true;
    _isGridView = _prefs.getBool('is_grid_view') ?? false;
    _betaEnrolled = _prefs.getBool('beta_enrolled') ?? false;
    _tailscaleOffMinutes = _prefs.getInt('tailscale_off_minutes') ?? 15;
    _autoPip = _prefs.getBool('auto_pip') ?? true;
    _autoPlayNext = _prefs.getBool('auto_play_next') ?? true;
    _miniPlayer = _prefs.getBool('mini_player') ?? true;
    _backgroundPlay = _prefs.getBool('background_play') ?? false;
    _offlineCopies = _prefs.getBool('offline_copies') ?? false;
    _verifyCopies = _prefs.getBool('verify_copies') ?? true;
    _lockEncryptedOnExit = _prefs.getBool('enc_lock_on_exit') ?? true;
    _hapticsEnabled = _prefs.getBool('haptics_enabled') ?? true;
    _soundEnabled = _prefs.getBool('sound_enabled') ?? false;
    _browserEnabled = _prefs.getBool('browser_enabled') ?? false;
    _offlineAutoSync = _prefs.getBool('offline_auto_sync') ?? true;
    _folderSort = _prefs.getString('folder_sort') ?? 'name';
    _folderSortAscending = _prefs.getBool('folder_sort_ascending') ?? true;

    // Load saved network connections (Dual persistence: SharedPreferences + Persistent File Backup)
    _savedConnections.clear();
    final connJsonStr = _prefs.getString('saved_network_connections');
    if (connJsonStr != null && connJsonStr.isNotEmpty) {
      try {
        final List<dynamic> list = jsonDecode(connJsonStr);
        for (final item in list) {
          _savedConnections.add(await _readConnection(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }

    // Fallback: If SharedPreferences was reset during app update, restore from on-device file backup
    if (_savedConnections.isEmpty) {
      try {
        final docsDir = await getApplicationDocumentsDirectory();
        final backupFile = File('${docsDir.path}/network_connections_backup.json');
        if (await backupFile.exists()) {
          final content = await backupFile.readAsString();
          if (content.isNotEmpty) {
            final List<dynamic> list = jsonDecode(content);
            if (list.isNotEmpty) {
              _savedConnections.clear();
              for (final item in list) {
                _savedConnections.add(await _readConnection(item as Map<String, dynamic>));
              }
              // Resync to SharedPreferences
              await _persistConnections();
            }
          }
        }
      } catch (_) {}
    }

    if (_hasPlainPasswords) await _persistConnections();

    _initialized = true;
    notifyListeners();
  }

  Future<void> saveConnection(NetworkConnection conn) async {
    final idx = _savedConnections.indexWhere((c) => c.id == conn.id);
    if (idx != -1) {
      _savedConnections[idx] = conn;
    } else {
      _savedConnections.add(conn);
    }
    await _persistConnections();
    notifyListeners();
  }

  Future<void> removeConnection(String id) async {
    _savedConnections.removeWhere((c) => c.id == id);
    await _persistConnections();
    notifyListeners();
  }

  // Encrypted passwords that could not be read. Kept as they are until a new one is entered
  final Map<String, String> _unreadablePasswords = {};

  /// Saved by a version that did not encrypt them
  bool _hasPlainPasswords = false;

  Future<NetworkConnection> _readConnection(Map<String, dynamic> json) async {
    final secret = json['passwordSecret'] as String? ?? '';
    if (secret.isEmpty) {
      if ((json['password'] as String? ?? '').isNotEmpty) _hasPlainPasswords = true;
      return NetworkConnection.fromJson(json);
    }
    final password = await SecretStore.reveal(secret);
    if (password == null) _unreadablePasswords[json['id'] as String] = secret;
    return NetworkConnection.fromJson({...json, 'password': password ?? ''});
  }

  Future<Map<String, dynamic>> _writeConnection(NetworkConnection conn) async {
    final json = conn.toJson();
    final secret = conn.password.isEmpty ? _unreadablePasswords[conn.id] : await SecretStore.protect(conn.password);
    return secret == null ? json : {...json, 'password': '', 'passwordSecret': secret};
  }

  Future<void> _persistConnections() async {
    final list = [for (final c in _savedConnections.toList()) await _writeConnection(c)];
    final jsonStr = jsonEncode(list);
    await _prefs.setString('saved_network_connections', jsonStr);

    // Write to persistent file backup so credentials and connections survive updates
    try {
      final docsDir = await getApplicationDocumentsDirectory();
      final backupFile = File('${docsDir.path}/network_connections_backup.json');
      await backupFile.writeAsString(jsonStr, flush: true);
    } catch (_) {}
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    notifyListeners();
    String val = 'dark';
    if (mode == ThemeMode.light) val = 'light';
    if (mode == ThemeMode.system) val = 'system';
    await _prefs.setString('theme_mode', val);
  }

  Future<void> setDeleteBehavior(DeleteBehavior behavior) async {
    _deleteBehavior = behavior;
    notifyListeners();
    String val = 'ask';
    if (behavior == DeleteBehavior.recycleBin) val = 'recycleBin';
    if (behavior == DeleteBehavior.permanent) val = 'permanent';
    await _prefs.setString('delete_behavior', val);
  }

  Future<void> setShowHiddenFiles(bool show) async {
    _showHiddenFiles = show;
    notifyListeners();
    await _prefs.setBool('show_hidden_files', show);
  }

  Future<void> setAutoEmptyTrash(bool autoEmpty) async {
    _autoEmptyTrash = autoEmpty;
    notifyListeners();
    if (_initialized) {
      await _prefs.setBool('auto_empty_trash', autoEmpty);
      await _prefs.remove(_autoEmptySinceKey);
      if (autoEmpty) await autoEmptySince();
    }
  }

  static const _autoEmptySinceKey = 'auto_empty_since';

  /// When auto-empty started counting. Files that were in the bin before that get the full time
  /// from then on, so switching it on (or the first version that really does it) never deletes
  /// anything right away.
  Future<DateTime> autoEmptySince() async {
    final saved = _prefs.getInt(_autoEmptySinceKey);
    if (saved != null) return DateTime.fromMillisecondsSinceEpoch(saved);
    final now = DateTime.now();
    await _prefs.setInt(_autoEmptySinceKey, now.millisecondsSinceEpoch);
    return now;
  }

  /// Controls whether the device receives pre-release Beta builds from the `dev` branch.
  Future<void> setBetaEnrolled(bool enrolled) async {
    _betaEnrolled = enrolled;
    notifyListeners();
    if (_initialized) {
      await _prefs.setBool('beta_enrolled', enrolled);
    }
  }
}

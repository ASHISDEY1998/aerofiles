import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../vfs/local_vfs.dart';
import 'ad_block.dart';
import 'download_service.dart';

/// Bookmarks and history of the browser, and its cookies for the downloader.
class BrowserStore {
  static const _bookmarksKey = 'web_bookmarks';
  static const _historyKey = 'web_history';
  static const _historyLimit = 200;
  static const _visitsKey = 'web_visits';

  /// Moves on each time browsing data is cleared.
  static final ValueNotifier<int> cleared = ValueNotifier(0);

  static String searchEngine = 'Brave';
  static bool blockAds = true;
  static String? _downloadFolder;

  /// A folder on a saved server that downloads go to, instead of this phone.
  static ({String id, String path, String name})? downloadServer;

  static String get downloadPlace =>
      downloadServer == null ? downloadFolder : '${downloadServer!.name}: ${downloadServer!.path}';

  static String get downloadFolder => _downloadFolder ?? '${LocalVfs().rootPath}/Download';

  static Future<void> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    searchEngine = prefs.getString('web_search_engine') ?? 'Brave';
    blockAds = prefs.getBool('web_block_ads') ?? true;
    _downloadFolder = prefs.getString('web_download_folder');
    final server = prefs.getStringList('web_download_server');
    downloadServer = server == null || server.length != 3 ? null : (id: server[0], path: server[1], name: server[2]);
    DownloadService.instance.wifiOnly = prefs.getBool('web_wifi_only') ?? false;
    DownloadService.instance.connections = prefs.getInt('web_connections') ?? 4;
    await _blockHosts();
  }

  static Future<void> _blockHosts() async {
    try {
      await _native.invokeMethod('setBlockedHosts', {'hosts': blockAds ? adHosts : const <String>[]});
    } catch (_) {} // The page is then filtered by the app alone
  }

  static Future<void> setWifiOnly(bool only) async {
    DownloadService.instance.wifiOnly = only;
    await (await SharedPreferences.getInstance()).setBool('web_wifi_only', only);
  }

  /// The open tabs as (address, title); an empty address is the start page. Private ones
  /// are never given to this.
  static Future<void> saveTabs(List<(String, String)> tabs, int current) async {
    await _write('web_tabs', tabs);
    await (await SharedPreferences.getInstance()).setInt('web_tab_current', current);
  }

  static Future<(List<(String, String)>, int)> openTabs() async =>
      (await _read('web_tabs'), (await SharedPreferences.getInstance()).getInt('web_tab_current') ?? 0);

  /// For each saved tab, the pages before the one it shows.
  static Future<void> saveTabPasts(List<List<String>> pasts) async =>
      (await SharedPreferences.getInstance()).setString('web_tab_past', jsonEncode(pasts));

  static Future<List<List<String>>> tabPasts() async {
    try {
      final saved = (await SharedPreferences.getInstance()).getString('web_tab_past') ?? '[]';
      return [for (final past in jsonDecode(saved) as List) List<String>.from(past as List)];
    } catch (_) {
      return [];
    }
  }

  /// The page being loaded right now. If it is still there at the next start, loading it took
  /// the app down, and it must not be loaded again by itself.
  static Future<void> setOpening(String? url) async {
    final prefs = await SharedPreferences.getInstance();
    url == null ? await prefs.remove('web_opening') : await prefs.setString('web_opening', url);
  }

  static Future<String?> opening() async => (await SharedPreferences.getInstance()).getString('web_opening');

  static Future<void> setSearchEngine(String name) async {
    searchEngine = name;
    await (await SharedPreferences.getInstance()).setString('web_search_engine', name);
  }

  static Future<void> setBlockAds(bool block) async {
    blockAds = block;
    await (await SharedPreferences.getInstance()).setBool('web_block_ads', block);
    await _blockHosts();
  }

  static Future<void> setDownloadFolder(String path) async {
    _downloadFolder = path;
    downloadServer = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('web_download_folder', path);
    await prefs.remove('web_download_server');
  }

  static Future<void> setDownloadServer(String id, String path, String name) async {
    downloadServer = (id: id, path: path, name: name);
    await (await SharedPreferences.getInstance()).setStringList('web_download_server', [id, path, name]);
  }

  static Future<void> setConnections(int count) async {
    DownloadService.instance.connections = count;
    await (await SharedPreferences.getInstance()).setInt('web_connections', count);
  }

  /// One more visit to the site of [url].
  static Future<void> countVisit(String url) async {
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return;
    final visits = await _visits()
      ..update(host, (n) => n + 1, ifAbsent: () => 1);
    await (await SharedPreferences.getInstance()).setString(_visitsKey, jsonEncode(visits));
  }

  static Future<Map<String, int>> _visits() async {
    try {
      return Map<String, int>.from(
        jsonDecode((await SharedPreferences.getInstance()).getString(_visitsKey) ?? '{}') as Map,
      );
    } catch (_) {
      return {};
    }
  }

  /// The sites opened most, most first.
  static Future<List<String>> mostVisited([int count = 8]) async {
    final entries = (await _visits()).entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return [for (final e in entries.take(count)) e.key];
  }

  static const _native = MethodChannel('com.aerofiles.app/storage');

  static void connectDownloads() {
    DownloadService.instance.toMp4 = (inputs, output) async {
      try {
        return await _native.invokeMethod<bool>('toMp4', {'inputs': inputs, 'output': output}) ?? false;
      } catch (_) {
        return false;
      }
    };
    DownloadService.instance.isMetered = () async {
      try {
        return await _native.invokeMethod<bool>('isMetered') ?? false;
      } catch (_) {
        return false;
      }
    };
    DownloadService.instance.cookiesFor = (url) async {
      final cookies = await CookieManager.instance().getCookies(url: WebUri(url));
      return cookies.map((c) => '${c.name}=${c.value}').join('; ');
    };
  }

  static Future<List<(String, String)>> _read(String key) async {
    final saved = (await SharedPreferences.getInstance()).getString(key);
    if (saved == null) return [];
    try {
      return [for (final e in jsonDecode(saved) as List) (e[0] as String, e[1] as String)];
    } catch (_) {
      return [];
    }
  }

  static Future<void> _write(String key, List<(String, String)> entries) async =>
      (await SharedPreferences.getInstance()).setString(
        key,
        jsonEncode([
          for (final e in entries) [e.$1, e.$2],
        ]),
      );

  /// (address, title), newest first.
  static Future<List<(String, String)>> bookmarks() => _read(_bookmarksKey);
  static Future<List<(String, String)>> history() => _read(_historyKey);

  /// True if [url] is bookmarked afterwards.
  static Future<bool> toggleBookmark(String url, String title) async {
    final all = await bookmarks();
    final had = all.any((e) => e.$1 == url);
    all.removeWhere((e) => e.$1 == url);
    if (!had) all.insert(0, (url, title));
    await _write(_bookmarksKey, all);
    return !had;
  }

  static Future<void> addHistory(String url, String title) async {
    final all = await history()
      ..removeWhere((e) => e.$1 == url)
      ..insert(0, (url, title));
    await _write(_historyKey, all.take(_historyLimit).toList());
  }

  static Future<void> clearBrowsingData() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_historyKey);
    await prefs.remove(_visitsKey);
    await prefs.remove('web_tabs');
    await prefs.remove('web_tab_past');
    await prefs.remove('web_opening');
    await CookieManager.instance().deleteAllCookies();
    await WebStorageManager.instance().deleteAllData();
    await InAppWebViewController.clearAllCache();
    cleared.value++;
  }
}

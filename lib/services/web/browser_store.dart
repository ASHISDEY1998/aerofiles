import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'download_service.dart';

/// Bookmarks and history of the browser, and its cookies for the downloader.
class BrowserStore {
  static const _bookmarksKey = 'web_bookmarks';
  static const _historyKey = 'web_history';
  static const _historyLimit = 200;

  static void connectDownloads() {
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
      (await SharedPreferences.getInstance()).setString(key, jsonEncode([for (final e in entries) [e.$1, e.$2]]));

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
    await (await SharedPreferences.getInstance()).remove(_historyKey);
    await CookieManager.instance().deleteAllCookies();
    await WebStorageManager.instance().deleteAllData();
    await InAppWebViewController.clearAllCache();
  }
}

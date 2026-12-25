import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../services/web/browser_store.dart';
import '../../services/web/download_service.dart';
import '../../services/web/hls.dart';
import '../../services/web/web_links.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import 'downloads_screen.dart';
import 'save_download_sheet.dart';

class _Tab {
  _Tab([this.url]);
  final key = UniqueKey();
  String? url; // null: the start page
  String title = '';
  String? userAgent;
  double progress = 1;
  bool canGoBack = false;
  bool canGoForward = false;
  InAppWebViewController? web;

  /// Videos the page asked for, in the order seen.
  final LinkedHashSet<String> videos = LinkedHashSet();
}

/// A web browser that can save files and plain (unprotected) videos.
class BrowserTab extends StatefulWidget {
  const BrowserTab({super.key, this.isActive = true});
  final bool isActive;

  /// An address another app shared with AeroFiles.
  static final ValueNotifier<String?> openRequest = ValueNotifier(null);

  @override
  State<BrowserTab> createState() => _BrowserTabState();
}

class _BrowserTabState extends State<BrowserTab> {
  static const _maxTabs = 8;

  final List<_Tab> _tabs = [_Tab()];
  int _index = 0;
  final _address = TextEditingController();
  final _addressFocus = FocusNode();
  List<(String, String)> _bookmarks = [];

  _Tab get _tab => _tabs[_index];

  @override
  void initState() {
    super.initState();
    DownloadService.instance.load();
    _loadBookmarks();
    BrowserTab.openRequest.addListener(_openShared);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openShared());
  }

  @override
  void didUpdateWidget(BrowserTab old) {
    super.didUpdateWidget(old);
    // No sound from a tab that is not on screen
    if (old.isActive && !widget.isActive) _quiet();
  }

  void _quiet() {
    for (final tab in _tabs) {
      tab.web?.evaluateJavascript(source: 'document.querySelectorAll("video,audio").forEach(e => e.pause())');
    }
  }

  @override
  void dispose() {
    BrowserTab.openRequest.removeListener(_openShared);
    _address.dispose();
    _addressFocus.dispose();
    super.dispose();
  }

  Future<void> _loadBookmarks() async {
    final all = await BrowserStore.bookmarks();
    if (mounted) setState(() => _bookmarks = all);
  }

  void _openShared() {
    final url = BrowserTab.openRequest.value;
    if (url == null || !mounted) return;
    BrowserTab.openRequest.value = null;
    _newTab(url);
  }

  /// The app's bottom menu; returns the value of the tapped row.
  Future<T?> _pick<T>(String title, List<(String, String?, IconData?, T)> rows) => showCupertinoModalPopup<T>(
        context: context,
        builder: (sheet) => AeroActionSheet(
          title: Text(title),
          actions: [
            for (final (label, subtitle, icon, value) in rows)
              AeroSheetAction(
                  label: label, subtitle: subtitle, icon: icon, onPressed: () => Navigator.pop(sheet, value)),
          ],
        ),
      );

  void _newTab([String? url]) {
    if (_tab.url == null && url != null) return _go(url);
    if (_tabs.length >= _maxTabs) {
      AeroToast.show(context, message: 'Close a tab first ($_maxTabs are open)', tone: AeroToastTone.warning);
      return;
    }
    _quiet();
    setState(() {
      _tabs.add(_Tab(url));
      _index = _tabs.length - 1;
      _address.text = url ?? '';
    });
  }

  void _select(int i) {
    _quiet();
    setState(() {
      _index = i;
      _address.text = _tab.url ?? '';
    });
  }

  void _close(int i) {
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isEmpty) _tabs.add(_Tab());
      if (_index >= i && _index > 0) _index--;
      _address.text = _tab.url ?? '';
    });
  }

  void _go(String input) {
    if (input.trim().isEmpty) return;
    final url = addressFor(input);
    _addressFocus.unfocus();
    final tab = _tab;
    setState(() {
      tab.url = url;
      _address.text = url;
    });
    tab.web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  void _home() {
    setState(() {
      _tabs[_index] = _Tab();
      _address.text = '';
    });
    _loadBookmarks();
  }

  Future<void> _navigated(_Tab tab, String url) async {
    final back = await tab.web?.canGoBack() ?? false;
    final forward = await tab.web?.canGoForward() ?? false;
    if (!mounted) return;
    setState(() {
      tab.url = url;
      tab.canGoBack = back;
      tab.canGoForward = forward;
      if (tab == _tab && !_addressFocus.hasFocus) _address.text = url;
    });
  }

  void _sawVideo(_Tab tab, String url) {
    if (!isVideoUrl(url) || tab.videos.length >= 30 || !tab.videos.add(url)) return;
    if (mounted) setState(() {});
  }

  /// The name offered for a video: the page's title, which says more than the address.
  String _videoName(_Tab tab, String url) {
    final fromUrl = fileNameFor(url);
    final title = safeFileName(tab.title);
    if (tab.title.trim().isEmpty) return isHlsUrl(url) ? '${fromUrl.split('.').first}.ts' : fromUrl;
    final ending = isHlsUrl(url) ? '.ts' : fromUrl.substring(fromUrl.lastIndexOf('.'));
    return '$title$ending';
  }

  Future<void> _showVideos() async {
    final tab = _tab;
    if (tab.url == null) return;
    if (isBlockedForDownload(tab.url!)) {
      AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
      return;
    }
    // Also the videos the page holds but has not started to load
    final found = await tab.web?.evaluateJavascript(
        source: 'JSON.stringify([...document.querySelectorAll("video,video source")]'
            '.map(e => e.currentSrc || e.src).filter(Boolean))');
    if (found is String) {
      for (final url in jsonDecode(found) as List) {
        _sawVideo(tab, url as String);
      }
    }
    if (!mounted) return;
    final videos = tab.videos.toList().reversed.toList();
    if (videos.isEmpty) {
      AeroToast.show(context,
          message: 'No video found. Start it playing, then tap again', tone: AeroToastTone.info);
      return;
    }
    final url = await _pick('Videos on this page', [
      for (final url in videos)
        (fileNameFor(url), '${isHlsUrl(url) ? 'Stream' : 'File'} · ${Uri.parse(url).host}', CupertinoIcons.film, url),
    ]);
    if (url == null || !mounted) return;
    if (isHlsUrl(url)) return _downloadStream(tab, url);
    await askAndDownload(context,
        url: url, name: _videoName(tab, url), referer: tab.url, userAgent: tab.userAgent);
  }

  /// Offers the qualities of a stream before saving it.
  Future<void> _downloadStream(_Tab tab, String url) async {
    var target = url;
    try {
      final client = HttpClient();
      final request = await client.getUrl(Uri.parse(url));
      if (tab.userAgent != null) request.headers.set(HttpHeaders.userAgentHeader, tab.userAgent!);
      if (tab.url != null) request.headers.set(HttpHeaders.refererHeader, tab.url!);
      final cookies = await DownloadService.instance.cookiesFor?.call(url);
      if (cookies != null && cookies.isNotEmpty) request.headers.set(HttpHeaders.cookieHeader, cookies);
      final response = await request.close().timeout(const Duration(seconds: 20));
      final text = await response.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
      client.close();
      if (!mounted) return;
      final all = hlsVariants(text, url);
      if (all.isEmpty) {
        hlsMedia(text, url); // Says now if it cannot be saved
      } else {
        final usable = all.where((v) => !v.separateAudio).toList();
        if (usable.isEmpty) throw HlsError('This stream keeps sound and picture apart, which is not supported yet');
        final picked = await _pick('Quality', [for (final v in usable) (v.label, null, null, v)]);
        if (picked == null || !mounted) return;
        target = picked.url;
      }
    } on HlsError catch (e) {
      if (mounted) AeroToast.show(context, message: e.message, tone: AeroToastTone.warning);
      return;
    } catch (_) {
      if (mounted) AeroToast.show(context, message: 'Could not read this stream', tone: AeroToastTone.error);
      return;
    }
    if (!mounted) return;
    await askAndDownload(context,
        url: target, name: _videoName(tab, url), referer: tab.url, userAgent: tab.userAgent, hls: true);
  }

  Widget _webView(_Tab tab) {
    if (tab.url == null) return _startPage();
    return InAppWebView(
      key: tab.key,
      initialUrlRequest: URLRequest(url: WebUri(tab.url!)),
      initialSettings: InAppWebViewSettings(
        useShouldOverrideUrlLoading: true,
        useShouldInterceptRequest: true,
        useOnDownloadStart: true,
        supportMultipleWindows: true,
        javaScriptCanOpenWindowsAutomatically: false,
        // Web pages must never read files of this phone
        allowFileAccess: false,
        allowContentAccess: false,
        mediaPlaybackRequiresUserGesture: true,
        transparentBackground: false,
      ),
      onWebViewCreated: (web) async {
        tab.web = web;
        tab.userAgent = await web.evaluateJavascript(source: 'navigator.userAgent') as String?;
      },
      shouldOverrideUrlLoading: (web, action) async {
        final scheme = action.request.url?.scheme ?? '';
        // No jumping into other apps
        return const ['http', 'https', 'about', 'blob', 'data'].contains(scheme)
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      onCreateWindow: (web, request) async {
        final url = request.request.url?.toString() ?? '';
        // Only windows the user asked for with a tap; other pop-ups are dropped
        if ((request.hasGesture ?? false) && isWebAddress(url)) _newTab(url);
        return false;
      },
      onLoadStart: (web, url) {
        setState(() {
          tab.videos.clear();
          tab.title = '';
        });
      },
      onProgressChanged: (web, progress) => setState(() => tab.progress = progress / 100),
      onTitleChanged: (web, title) {
        tab.title = title ?? '';
        if (tab.url != null && tab.title.isNotEmpty) BrowserStore.addHistory(tab.url!, tab.title);
      },
      onUpdateVisitedHistory: (web, url, isReload) {
        if (url != null) _navigated(tab, url.toString());
      },
      shouldInterceptRequest: (web, request) async {
        _sawVideo(tab, request.url.toString());
        return null;
      },
      onDownloadStarting: (web, request) async {
        final url = request.url.toString();
        if (!isWebAddress(url)) {
          AeroToast.show(context, message: 'This file cannot be saved', tone: AeroToastTone.warning);
          return null;
        }
        // Not awaited: the WebView does not wait while the user chooses
        unawaited(askAndDownload(
          context,
          url: url,
          name: fileNameFor(url, disposition: request.contentDisposition, mimeType: request.mimeType),
          referer: tab.url,
          userAgent: request.userAgent ?? tab.userAgent,
        ));
        return null;
      },
    );
  }

  Widget _startPage() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text('Type an address or a search above.'),
        const SizedBox(height: 6),
        const Text(
          'To save a video, play it and tap the film button. Protected video (Netflix, Prime, Hotstar) '
          'and YouTube cannot be saved.',
          style: TextStyle(color: Colors.grey),
        ),
        if (_bookmarks.isNotEmpty) ...[
          const SizedBox(height: 16),
          const Text('Bookmarks', style: TextStyle(fontWeight: FontWeight.w600)),
          for (final b in _bookmarks)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(CupertinoIcons.bookmark),
              title: Text(b.$2.isEmpty ? b.$1 : b.$2, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(b.$1, maxLines: 1, overflow: TextOverflow.ellipsis),
              onTap: () => _go(b.$1),
            ),
        ],
      ],
    );
  }

  Future<void> _showList(String title, Future<List<(String, String)>> load) async {
    final entries = await load;
    if (!mounted) return;
    if (entries.isEmpty) {
      AeroToast.show(context, message: 'No $title yet', tone: AeroToastTone.info);
      return;
    }
    final url = await _pick('${title[0].toUpperCase()}${title.substring(1)}',
        [for (final e in entries) (e.$2.isEmpty ? e.$1 : e.$2, e.$1, null, e.$1)]);
    if (url != null && mounted) _go(url);
  }

  Future<void> _showTabs() async {
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      builder: (sheet) => StatefulBuilder(
        builder: (sheet, setSheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                leading: const Icon(CupertinoIcons.plus),
                title: const Text('New tab'),
                onTap: () {
                  Navigator.pop(sheet);
                  _newTab();
                },
              ),
              for (var i = 0; i < _tabs.length; i++)
                ListTile(
                  selected: i == _index,
                  title: Text(_tabs[i].title.isEmpty ? (_tabs[i].url ?? 'New tab') : _tabs[i].title,
                      maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () {
                    Navigator.pop(sheet);
                    _select(i);
                  },
                  trailing: IconButton(
                    tooltip: 'Close tab',
                    icon: const Icon(CupertinoIcons.xmark),
                    onPressed: () {
                      _close(i);
                      setSheet(() {});
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _menu() async {
    final url = _tab.url;
    final choice = await _pick('Browser', [
      ('Start page', null, CupertinoIcons.house, 'home'),
      ('Bookmark this page', null, CupertinoIcons.bookmark, 'bookmark'),
      ('Bookmarks', null, CupertinoIcons.book, 'bookmarks'),
      ('History', null, CupertinoIcons.clock, 'history'),
      ('Download this address', null, CupertinoIcons.arrow_down_doc, 'link'),
      ('Download copied link', null, CupertinoIcons.doc_on_clipboard, 'paste'),
      ('Clear browsing data', null, CupertinoIcons.trash, 'clear'),
    ]);
    if (!mounted) return;
    switch (choice) {
      case 'home':
        _home();
      case 'bookmark':
        if (url == null) return;
        final added = await BrowserStore.toggleBookmark(url, _tab.title);
        await _loadBookmarks();
        if (mounted) AeroToast.show(context, message: added ? 'Bookmarked' : 'Bookmark removed');
      case 'bookmarks':
        await _showList('bookmarks', BrowserStore.bookmarks());
      case 'history':
        await _showList('history', BrowserStore.history());
      case 'link':
        if (url == null) return;
        await askAndDownload(context, url: url, name: fileNameFor(url), referer: url, userAgent: _tab.userAgent);
      case 'paste':
        final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
        final link = linkIn(text);
        if (!mounted) return;
        if (link == null) {
          AeroToast.show(context, message: 'Copy a link first', tone: AeroToastTone.info);
          return;
        }
        await askAndDownload(context, url: link, name: fileNameFor(link), userAgent: _tab.userAgent);
      case 'clear':
        await BrowserStore.clearBrowsingData();
        if (mounted) AeroToast.show(context, message: 'History, cookies and cache cleared');
    }
  }

  @override
  Widget build(BuildContext context) {
    final tab = _tab;
    final theme = Theme.of(context);
    return PopScope(
      // Back walks the page history before it leaves the app
      canPop: !widget.isActive || !tab.canGoBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) tab.web?.goBack();
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 4, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: CupertinoTextField(
                        controller: _address,
                        focusNode: _addressFocus,
                        placeholder: 'Search or type an address',
                        keyboardType: TextInputType.url,
                        textInputAction: TextInputAction.go,
                        autocorrect: false,
                        style: theme.textTheme.bodyLarge,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        onTap: () => _address.selection =
                            TextSelection(baseOffset: 0, extentOffset: _address.text.length),
                        onSubmitted: _go,
                      ),
                    ),
                    IconButton(
                      tooltip: 'Reload',
                      icon: const Icon(CupertinoIcons.refresh),
                      onPressed: tab.url == null ? null : () => tab.web?.reload(),
                    ),
                    IconButton(tooltip: 'Menu', icon: const Icon(CupertinoIcons.ellipsis_circle), onPressed: _menu),
                  ],
                ),
              ),
              SizedBox(
                height: 2,
                child: tab.url != null && tab.progress < 1
                    ? LinearProgressIndicator(value: tab.progress, minHeight: 2)
                    : null,
              ),
              Expanded(
                // Keyed by tab, so closing one does not reload the others
                child: Stack(
                  children: [
                    for (final t in _tabs) Offstage(key: t.key, offstage: t != tab, child: _webView(t)),
                  ],
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: [
                  IconButton(
                    tooltip: 'Back',
                    icon: const Icon(CupertinoIcons.chevron_back),
                    onPressed: tab.canGoBack ? () => tab.web?.goBack() : null,
                  ),
                  IconButton(
                    tooltip: 'Forward',
                    icon: const Icon(CupertinoIcons.chevron_forward),
                    onPressed: tab.canGoForward ? () => tab.web?.goForward() : null,
                  ),
                  IconButton(
                    tooltip: 'Videos on this page',
                    icon: Badge(
                      isLabelVisible: tab.videos.isNotEmpty,
                      label: Text('${tab.videos.length}'),
                      child: const Icon(CupertinoIcons.film),
                    ),
                    onPressed: tab.url == null ? null : _showVideos,
                  ),
                  ListenableBuilder(
                    listenable: DownloadService.instance,
                    builder: (context, _) {
                      final running = DownloadService.instance.items.where((d) => d.isActive).length;
                      return IconButton(
                        tooltip: 'Downloads',
                        icon: Badge(
                          isLabelVisible: running > 0,
                          label: Text('$running'),
                          child: const Icon(CupertinoIcons.arrow_down_circle),
                        ),
                        onPressed: () => Navigator.of(context)
                            .push(CupertinoPageRoute(builder: (_) => const DownloadsScreen())),
                      );
                    },
                  ),
                  IconButton(
                    tooltip: 'Tabs',
                    icon: Badge(label: Text('${_tabs.length}'), child: const Icon(CupertinoIcons.square_on_square)),
                    onPressed: _showTabs,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../services/web/ad_block.dart';
import '../../services/web/browser_store.dart';
import '../../services/web/download_service.dart';
import '../../services/web/hls.dart';
import '../../services/web/web_links.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import 'browser_settings_screen.dart';
import 'browser_start_page.dart';
import 'downloads_panel.dart';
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
  bool _panelOpen = false;

  /// Where the round download button sits, from the bottom right corner.
  Offset _button = const Offset(16, 24);

  _Tab get _tab => _tabs[_index];

  @override
  void initState() {
    super.initState();
    DownloadService.instance.load();
    BrowserStore.loadSettings().then((_) {
      if (mounted) setState(() {});
    });
    _addressFocus.addListener(_focusChanged);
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

  /// The address as the bar shows it: short, until it is tapped to be changed.
  static String _shown(String url) =>
      url.replaceFirst(RegExp(r'^https://(www\.)?'), '').replaceFirst(RegExp(r'/$'), '');

  void _showAddress() =>
      _address.text = _tab.url == null ? '' : (_addressFocus.hasFocus ? _tab.url! : _shown(_tab.url!));

  void _focusChanged() {
    setState(_showAddress);
    if (_addressFocus.hasFocus) {
      _address.selection = TextSelection(baseOffset: 0, extentOffset: _address.text.length);
    }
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
          AeroSheetAction(label: label, subtitle: subtitle, icon: icon, onPressed: () => Navigator.pop(sheet, value)),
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
      _showAddress();
    });
  }

  void _select(int i) {
    _quiet();
    setState(() {
      _index = i;
      _showAddress();
    });
  }

  void _close(int i) {
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isEmpty) _tabs.add(_Tab());
      if (_index >= i && _index > 0) _index--;
      _showAddress();
    });
  }

  void _go(String input) {
    if (input.trim().isEmpty) return;
    // The shortened address put back unchanged means the page it stands for
    final url = _tab.url != null && input == _shown(_tab.url!)
        ? _tab.url!
        : addressFor(input, engine: BrowserStore.searchEngine);
    _addressFocus.unfocus();
    final tab = _tab;
    setState(() {
      tab.url = url;
      _showAddress();
    });
    tab.web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  void _home() {
    setState(() {
      _tabs[_index] = _Tab();
      _showAddress();
    });
  }

  Future<void> _navigated(_Tab tab, String url) async {
    final back = await tab.web?.canGoBack() ?? false;
    final forward = await tab.web?.canGoForward() ?? false;
    if (!mounted) return;
    setState(() {
      tab.url = url;
      tab.canGoBack = back;
      tab.canGoForward = forward;
      if (tab == _tab && !_addressFocus.hasFocus) _showAddress();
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

  /// Looks for videos the page holds but has not started to load.
  Future<void> _scan(_Tab tab) async {
    final found = await tab.web?.evaluateJavascript(
      source:
          'JSON.stringify([...document.querySelectorAll("video,video source")]'
          '.map(e => e.currentSrc || e.src).filter(Boolean))',
    );
    if (found is! String) return;
    for (final url in jsonDecode(found) as List) {
      _sawVideo(tab, url as String);
    }
  }

  /// The round button was tapped.
  Future<void> _saveVideo() async {
    final tab = _tab;
    if (tab.url == null) return;
    if (isBlockedForDownload(tab.url!)) {
      AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
      return;
    }
    await _scan(tab);
    if (!mounted) return;
    final videos = tab.videos.toList().reversed.toList();
    if (videos.isEmpty) {
      AeroToast.show(
        context,
        message: 'No video found yet. Start it playing, then tap again',
        tone: AeroToastTone.info,
      );
      return;
    }
    final url = videos.length == 1
        ? videos.first
        : await _pick('Videos on this page', [
            for (final url in videos)
              (
                fileNameFor(url),
                '${isHlsUrl(url) ? 'Stream' : 'File'} · ${Uri.parse(url).host}',
                CupertinoIcons.film,
                url,
              ),
          ]);
    if (url == null || !mounted) return;
    if (isHlsUrl(url)) return _downloadStream(tab, url);
    await _save(tab, url, _videoName(tab, url));
  }

  /// Saves straight to the download folder, or asks first if the user wants that.
  Future<void> _save(_Tab tab, String url, String name, {bool hls = false}) async {
    if (isBlockedForDownload(url)) {
      AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
      return;
    }
    var started = false;
    if (BrowserStore.askBeforeSaving || name.toLowerCase().endsWith('.apk')) {
      started = await askAndDownload(
        context,
        url: url,
        name: name,
        referer: tab.url,
        userAgent: tab.userAgent,
        hls: hls,
      );
    } else {
      try {
        await DownloadService.instance.add(
          url: url,
          name: safeFileName(name),
          folder: BrowserStore.downloadFolder,
          referer: tab.url,
          userAgent: tab.userAgent,
          hls: hls,
        );
        started = true;
      } catch (_) {
        if (mounted) {
          AeroToast.show(
            context,
            message: 'Could not write to the download folder. Change it in Browser settings',
            tone: AeroToastTone.error,
          );
        }
      }
    }
    if (started && mounted) setState(() => _panelOpen = true);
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
    await _save(tab, target, _videoName(tab, url), hls: true);
  }

  Widget _webView(_Tab tab) {
    if (tab.url == null) {
      return BrowserStartPage(onOpen: _go, onSearch: _addressFocus.requestFocus);
    }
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
        final target = action.request.url?.toString() ?? '';
        if (BrowserStore.blockAds && isAdUrl(target)) return NavigationActionPolicy.CANCEL;
        // No jumping into other apps
        return const ['http', 'https', 'about', 'blob', 'data'].contains(scheme)
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      onCreateWindow: (web, request) async {
        final url = request.request.url?.toString() ?? '';
        // Only windows the user asked for with a tap; other pop-ups are dropped
        if ((request.hasGesture ?? false) && isWebAddress(url) && !(BrowserStore.blockAds && isAdUrl(url))) {
          _newTab(url);
        }
        return false;
      },
      onLoadStart: (web, url) {
        setState(() {
          tab.videos.clear();
          tab.title = '';
        });
      },
      onLoadStop: (web, url) {
        setState(() => tab.progress = 1);
        if (url != null) BrowserStore.countVisit(url.toString());
        _scan(tab);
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
        final url = request.url.toString();
        // An empty answer in place of the ad. Never the page itself: that is handled above
        if (BrowserStore.blockAds && request.isForMainFrame != true && isAdUrl(url)) {
          return WebResourceResponse(contentType: 'text/plain', data: Uint8List(0));
        }
        _sawVideo(tab, url);
        return null;
      },
      onDownloadStarting: (web, request) async {
        final url = request.url.toString();
        if (!isWebAddress(url)) {
          AeroToast.show(context, message: 'This file cannot be saved', tone: AeroToastTone.warning);
          return null;
        }
        // A page can start this by itself, so it always asks. Not awaited: the WebView does not wait
        unawaited(
          askAndDownload(
            context,
            url: url,
            name: fileNameFor(url, disposition: request.contentDisposition, mimeType: request.mimeType),
            referer: tab.url,
            userAgent: request.userAgent ?? tab.userAgent,
          ).then((started) {
            if (started && mounted) setState(() => _panelOpen = true);
          }),
        );
        return null;
      },
    );
  }

  Future<void> _showList(String title, Future<List<(String, String)>> load) async {
    final entries = await load;
    if (!mounted) return;
    if (entries.isEmpty) {
      AeroToast.show(context, message: 'No $title yet', tone: AeroToastTone.info);
      return;
    }
    final url = await _pick('${title[0].toUpperCase()}${title.substring(1)}', [
      for (final e in entries) (e.$2.isEmpty ? e.$1 : e.$2, e.$1, null, e.$1),
    ]);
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
                  title: Text(
                    _tabs[i].title.isEmpty ? (_tabs[i].url ?? 'New tab') : _tabs[i].title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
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

  void _openDownloads() {
    setState(() => _panelOpen = false);
    Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const DownloadsScreen()));
  }

  Future<void> _menu() async {
    _addressFocus.unfocus();
    final tab = _tab;
    final url = tab.url;
    final choice = await showAeroMenu<String>(
      context,
      buttons: [
        ('Forward', CupertinoIcons.arrow_right, tab.canGoForward ? 'forward' : null),
        ('Bookmark', CupertinoIcons.star, url == null ? null : 'bookmark'),
        ('Start page', CupertinoIcons.house, 'home'),
        ('Reload', CupertinoIcons.refresh, url == null ? null : 'reload'),
      ],
      rows: [
        ('New tab', CupertinoIcons.plus_app, 'new'),
        ('Bookmarks', CupertinoIcons.book, 'bookmarks'),
        ('History', CupertinoIcons.clock, 'history'),
        ('Downloads', CupertinoIcons.arrow_down_circle, 'downloads'),
        ('Download copied link', CupertinoIcons.doc_on_clipboard, 'paste'),
        if (url != null) ('Download this address', CupertinoIcons.arrow_down_doc, 'link'),
        ('Settings', CupertinoIcons.gear, 'settings'),
      ],
    );
    if (!mounted) return;
    switch (choice) {
      case 'forward':
        tab.web?.goForward();
      case 'reload':
        tab.web?.reload();
      case 'home':
        _home();
      case 'new':
        _newTab();
      case 'bookmark':
        if (url == null) return;
        final added = await BrowserStore.toggleBookmark(url, tab.title);
        if (mounted) AeroToast.show(context, message: added ? 'Bookmarked' : 'Bookmark removed');
      case 'bookmarks':
        await _showList('bookmarks', BrowserStore.bookmarks());
      case 'history':
        await _showList('history', BrowserStore.history());
      case 'downloads':
        _openDownloads();
      case 'link':
        if (url == null) return;
        await askAndDownload(context, url: url, name: fileNameFor(url), referer: url, userAgent: tab.userAgent);
      case 'paste':
        final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
        final link = linkIn(text);
        if (!mounted) return;
        if (link == null) {
          AeroToast.show(context, message: 'Copy a link first', tone: AeroToastTone.info);
          return;
        }
        await askAndDownload(context, url: link, name: fileNameFor(link), userAgent: tab.userAgent);
      case 'settings':
        await Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const BrowserSettingsScreen()));
        if (mounted) setState(() {});
    }
  }

  Widget _addressBar(_Tab tab, bool dark) {
    final loading = tab.url != null && tab.progress < 1;
    return Container(
      height: 42,
      decoration: BoxDecoration(
        color: dark ? AppleColors.darkElevated : AppleColors.lightElevated,
        borderRadius: BorderRadius.circular(21),
      ),
      padding: const EdgeInsets.only(left: 12),
      child: Row(
        children: [
          Icon(
            tab.url == null
                ? CupertinoIcons.search
                : (tab.url!.startsWith('https://') ? CupertinoIcons.lock_fill : CupertinoIcons.info_circle),
            size: 15,
            color: dark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
          ),
          Expanded(
            child: CupertinoTextField.borderless(
              controller: _address,
              focusNode: _addressFocus,
              placeholder: 'Search or type URL',
              placeholderStyle: TextStyle(
                fontSize: 15,
                color: dark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
              ),
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.go,
              autocorrect: false,
              maxLines: 1,
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(fontSize: 15),
              padding: const EdgeInsets.symmetric(horizontal: 8),
              onSubmitted: _go,
            ),
          ),
          if (_addressFocus.hasFocus)
            IconButton(
              tooltip: 'Clear',
              icon: const Icon(CupertinoIcons.xmark_circle_fill, size: 18),
              onPressed: _address.clear,
            )
          else if (tab.url != null)
            IconButton(
              tooltip: loading ? 'Stop' : 'Reload',
              icon: Icon(loading ? CupertinoIcons.xmark : CupertinoIcons.refresh, size: 18),
              onPressed: () => loading ? tab.web?.stopLoading() : tab.web?.reload(),
            ),
        ],
      ),
    );
  }

  /// The downloads button of the top bar, with a ring while something is coming in.
  Widget _downloadsButton() {
    return ListenableBuilder(
      listenable: DownloadService.instance,
      builder: (context, _) {
        final active = DownloadService.instance.items.where((d) => d.isActive).toList();
        return IconButton(
          tooltip: 'Downloads',
          onPressed: () => setState(() => _panelOpen = !_panelOpen),
          icon: Stack(
            alignment: Alignment.center,
            children: [
              if (active.isNotEmpty)
                SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(value: active.first.progress, strokeWidth: 2.5),
                ),
              Icon(CupertinoIcons.arrow_down_to_line, size: active.isNotEmpty ? 15 : 22),
            ],
          ),
        );
      },
    );
  }

  /// Grey until the page has a video, then blue. It can be dragged out of the way.
  Widget _videoButton(_Tab tab, Size space, bool dark) {
    const size = 56.0;
    final found = tab.videos.isNotEmpty;
    final at = Offset(
      _button.dx.clamp(8.0, (space.width - size - 8).clamp(8.0, double.infinity)),
      _button.dy.clamp(8.0, (space.height - size - 8).clamp(8.0, double.infinity)),
    );
    return Positioned(
      right: at.dx,
      bottom: at.dy,
      child: GestureDetector(
        onPanUpdate: (d) => setState(() => _button = at - d.delta),
        child: Semantics(
          button: true,
          label: found ? 'Download video' : 'No video found yet',
          child: Material(
            color: found ? AppleColors.systemBlue : (dark ? AppleColors.darkElevated : AppleColors.lightElevated),
            elevation: found ? 6 : 2,
            shape: const CircleBorder(),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: _saveVideo,
              child: SizedBox(
                width: size,
                height: size,
                child: Icon(
                  CupertinoIcons.arrow_down,
                  size: 26,
                  color: found ? Colors.white : (dark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tab = _tab;
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final typing = _addressFocus.hasFocus;
    return PopScope(
      // Back closes the panel, then walks the page history, then returns to the start page
      canPop: !widget.isActive || (tab.url == null && !_panelOpen),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_panelOpen) {
          setState(() => _panelOpen = false);
        } else if (tab.canGoBack) {
          tab.web?.goBack();
        } else {
          _home();
        }
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
                child: Row(
                  children: [
                    // Nothing to go back to on the start page: the address gets the room
                    if (!typing && tab.url != null)
                      IconButton(
                        tooltip: 'Back',
                        icon: const Icon(CupertinoIcons.arrow_left, size: 22),
                        onPressed: () => tab.canGoBack ? tab.web?.goBack() : _home(),
                      )
                    else
                      const SizedBox(width: 8),
                    Expanded(child: _addressBar(tab, dark)),
                    if (typing)
                      TextButton(onPressed: _addressFocus.unfocus, child: const Text('Cancel'))
                    else ...[
                      _downloadsButton(),
                      IconButton(
                        tooltip: 'Tabs',
                        onPressed: _showTabs,
                        icon: Container(
                          width: 22,
                          height: 22,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            border: Border.all(color: theme.colorScheme.onSurface, width: 1.8),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            '${_tabs.length}',
                            style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      IconButton(tooltip: 'Menu', icon: const Icon(CupertinoIcons.ellipsis_vertical), onPressed: _menu),
                    ],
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
                child: LayoutBuilder(
                  builder: (context, box) => Stack(
                    children: [
                      // Keyed by tab, so closing one does not reload the others
                      for (final t in _tabs)
                        Positioned.fill(
                          key: t.key,
                          child: Offstage(offstage: t != tab, child: _webView(t)),
                        ),
                      if (tab.url != null) _videoButton(tab, box.biggest, dark),
                      if (_panelOpen)
                        Positioned(
                          top: 8,
                          right: 8,
                          width: (box.maxWidth - 16).clamp(0.0, 340.0),
                          child: DownloadsPanel(
                            onClose: () => setState(() => _panelOpen = false),
                            onSeeAll: _openDownloads,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

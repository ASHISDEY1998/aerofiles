import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../services/web/ad_block.dart';
import '../../services/web/browser_store.dart';
import '../../services/web/download_service.dart';
import '../../services/web/hls.dart';
import '../../services/web/page_files.dart';
import '../../services/web/web_links.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import 'browser_settings_screen.dart';
import 'browser_start_page.dart';
import 'downloads_screen.dart';
import 'quality_sheet.dart';
import 'save_download_sheet.dart';

class _Tab {
  _Tab([this.url, this.private = false, this.opener]);

  /// Changes when the page's view has to be built anew.
  Key key = UniqueKey();

  /// The tab a link opened this one from; back returns to it.
  final _Tab? opener;

  /// Pages before the ones the view knows of: from the last run, or from a view since dropped.
  List<String> older = [];

  /// Pages behind the current one in the view's own history.
  List<String> recent = [];

  List<String> get past {
    final all = [...older, ...recent];
    return all.length > 10 ? all.sublist(all.length - 10) : all;
  }

  /// The page's process died, or the app did while loading it. It waits to be asked for.
  bool stopped = false;
  bool interrupted = false;
  int used = 0;
  bool loading = false;

  /// The address on its way; [url] still names the page before until it arrives.
  String? heading;

  /// Set for a window the page itself opened, which stays linked to that page.
  int? windowId;

  /// The page that opened this window and the link tapped on it, until its address is judged.
  (String, String?)? popupFrom;

  /// When each address in [videos] and [candidates] was seen.
  final Map<String, DateTime> seen = {};

  /// Drops what was found more than a few seconds ago: it belongs to the page before.
  void forgetOldVideos() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 3));
    bool old(String url) => (seen[url] ?? cutoff).isBefore(cutoff);
    videos.removeWhere(old);
    candidates.removeWhere(old);
  }

  /// Gives up the live page to free memory, keeping what is needed to open it again.
  void release() {
    older = past;
    recent = [];
    web = null;
    windowId = null;
    popupFrom = null;
    loading = false;
    shown = false;
    progress = 1;
    canGoBack = false;
    canGoForward = false;
    videos.clear();
    candidates.clear();
    key = UniqueKey();
  }

  /// No history, no visit count, no cache, and not brought back after the app closes.
  final bool private;

  /// The page is only loaded once the tab has been looked at.
  bool shown = false;
  bool desktop = false;
  late final find = FindInteractionController(
    onFindResultReceived: (_, active, total, _) => matches.value = total == 0 ? '0/0' : '${active + 1}/$total',
  );
  final ValueNotifier<String> matches = ValueNotifier('');
  String? url; // null: the start page
  String title = '';
  String? userAgent;
  double progress = 1;
  bool canGoBack = false;
  bool canGoForward = false;
  InAppWebViewController? web;

  /// The Referer and Origin of the page's latest video request.
  Map<String, String> sent = const {};

  /// Videos the page asked for, in the order seen.
  final LinkedHashSet<String> videos = LinkedHashSet();

  /// Addresses without a video ending that may still be one; asked about on tapping download.
  final LinkedHashSet<String> candidates = LinkedHashSet();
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

class _BrowserTabState extends State<BrowserTab> with WidgetsBindingObserver {
  static const _maxTabs = 8;

  /// Pages kept loaded; each one costs a lot of memory.
  static const _maxLive = 3;
  int _clock = 0;

  /// A video in the page fills the screen.
  bool _fullscreen = false;
  Timer? _settled;
  Timer? _trimLater;

  /// Counts searches for videos, so a stopped one is ignored when it answers.
  int _searchRun = 0;

  /// Sites with a certificate the user chose to open anyway, until the app closes.
  final Set<String> _trusted = {};

  /// Sites whose pop-ups the user allowed, until the app closes.
  final Set<String> _popupSites = {};

  static const _native = MethodChannel('com.aerofiles.app/storage');

  final List<_Tab> _tabs = [_Tab()];
  int _index = 0;
  final _address = TextEditingController();
  final _addressFocus = FocusNode();

  /// The find-in-page bar is open.
  bool _searching = false;
  bool _finding = false;

  /// Where the round download button sits, from the bottom right corner.
  Offset _button = const Offset(16, 24);

  _Tab get _tab => _tabs[_index];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    BrowserStore.cleared.addListener(_cleared);
    DownloadService.instance.load();
    BrowserStore.loadSettings().then((_) {
      if (mounted) setState(() {});
    });
    _addressFocus.addListener(_focusChanged);
    _restore().then((_) {
      if (!mounted) return;
      BrowserTab.openRequest.addListener(_openShared);
      _openShared();
    });
  }

  /// Brings back the tabs that were open.
  Future<void> _restore() async {
    final (saved, current) = await BrowserStore.openTabs();
    final pasts = await BrowserStore.tabPasts();
    final crashedOn = await BrowserStore.opening();
    await BrowserStore.setOpening(null);
    if (!mounted || saved.isEmpty || _tabs.length > 1 || _tab.url != null) return;
    setState(() {
      _tabs
        ..clear()
        ..addAll([
          for (final (i, (url, title)) in saved.take(_maxTabs).indexed)
            _Tab(url.isEmpty ? null : url)
              ..title = title
              ..older = i < pasts.length ? pasts[i] : [],
        ]);
      _index = current.clamp(0, _tabs.length - 1);
      // The app went down while a page was loading: that page waits to be asked for
      _tab.stopped = _tab.interrupted = crashedOn != null && _tab.url != null;
      _showAddress();
    });
  }

  void _remember() {
    final kept = _tabs.where((t) => !t.private).toList();
    final current = kept.indexOf(_tab);
    BrowserStore.saveTabs(
      [for (final t in kept) (t.url == null || t.url == 'about:blank' ? '' : t.url!, t.title)],
      current < 0 ? 0 : current,
    );
    BrowserStore.saveTabPasts([for (final t in kept) t.past]);
  }

  /// Keeps only the [keep] most recently used pages loaded.
  void _trim([int keep = _maxLive]) {
    // A sign-in window and the page that opened it talk to each other: while one of the two is
    // on screen the other is kept. Any other window can be loaded again like a normal page
    bool linked(_Tab t) => (t.windowId != null && t.opener == _tab) || (_tab.windowId != null && t == _tab.opener);
    final others = _tabs.where((t) => t.shown && t != _tab && !linked(t)).toList()
      ..sort((a, b) => b.used - a.used);
    for (final tab in others.skip(keep - 1)) {
      tab.release();
    }
  }

  @override
  void didHaveMemoryPressure() {
    // Android also says this every time the app is left, which must not cost the pages
    _trimLater?.cancel();
    _trimLater = Timer(const Duration(seconds: 2), () {
      final state = WidgetsBinding.instance.lifecycleState;
      if (mounted && (state == null || state == AppLifecycleState.resumed)) setState(() => _trim(2));
    });
  }

  /// Browsing data was cleared: the open pages go with it.
  void _cleared() {
    if (!mounted) return;
    setState(() {
      _tabs
        ..clear()
        ..add(_Tab());
      _index = 0;
      _searching = false;
      _fullscreen = false;
      _trusted.clear();
      _popupSites.clear();
      _showAddress();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.paused) return;
    _quiet();
    // Leaving the app is not a crash
    BrowserStore.setOpening(null);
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
    WidgetsBinding.instance.removeObserver(this);
    _settled?.cancel();
    _trimLater?.cancel();
    BrowserStore.cleared.removeListener(_cleared);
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

  void _newTab([String? url, bool private = false, _Tab? opener]) {
    if (_tab.url == null && url != null && _tab.private == private) return _go(url);
    if (_tabs.length >= _maxTabs) {
      AeroToast.show(context, message: 'Close a tab first ($_maxTabs are open)', tone: AeroToastTone.warning);
      return;
    }
    _quiet();
    _stopSearching();
    setState(() {
      _tabs.add(_Tab(url, private, opener));
      _index = _tabs.length - 1;
      _tab.used = ++_clock;
      _trim();
      _showAddress();
    });
    _remember();
  }

  void _select(int i) {
    _quiet();
    _stopSearching();
    setState(() {
      _index = i;
      _fullscreen = false;
      _tab.used = ++_clock;
      _trim();
      _showAddress();
    });
    _remember();
  }

  void _close(int i) {
    setState(() {
      _tabs.removeAt(i);
      if (_tabs.isEmpty) _tabs.add(_Tab());
      if (_index >= i && _index > 0) _index--;
      _showAddress();
    });
    _remember();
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
      tab.stopped = false;
      // An address the user typed is never a pop-up
      tab.popupFrom = null;
      _showAddress();
    });
    tab.web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
    _remember();
  }

  /// [keep] the pages before, so that back returns to them.
  void _home({bool keep = false}) {
    _stopSearching();
    setState(() {
      final old = _tab;
      _tabs[_index] = _Tab(null, old.private)
        ..older = keep ? [...old.past, ?old.url] : [];
      _showAddress();
    });
    _remember();
  }

  /// Back, from the gesture or the arrow: one step, the way a browser takes it.
  Future<void> _back() async {
    final tab = _tab;
    if (_fullscreen) {
      await tab.web?.evaluateJavascript(source: 'document.exitFullscreen()');
      return;
    }
    if (_addressFocus.hasFocus) return _addressFocus.unfocus();
    if (_searching) return _stopSearching();
    // Asked now, not remembered: a remembered answer can be a page old
    final web = tab.web;
    if (web != null && await web.canGoBack()) {
      await web.goBack();
      return;
    }
    if (!mounted || tab != _tab) return;
    if (tab.older.isNotEmpty) {
      setState(() {
        final older = tab.older;
        tab.release();
        tab.url = older.removeLast();
        tab.older = older;
        tab.stopped = false;
        _showAddress();
      });
      _remember();
      return;
    }
    final opener = tab.opener;
    if (opener != null && _tabs.contains(opener)) {
      _close(_index);
      _select(_tabs.indexOf(opener));
      return;
    }
    _home();
  }

  void _stopSearching() {
    if (!_searching) return;
    _tab.find.clearMatches();
    _tab.matches.value = '';
    setState(() => _searching = false);
  }

  InAppWebViewSettings _settings(_Tab tab) => InAppWebViewSettings(
    useShouldOverrideUrlLoading: true,
    useShouldInterceptRequest: true,
    useOnDownloadStart: true,
    supportMultipleWindows: true,
    javaScriptCanOpenWindowsAutomatically: false,
    // Web pages must never read files of this phone
    allowFileAccess: false,
    allowContentAccess: false,
    mediaPlaybackRequiresUserGesture: true,
    // Unhandled, a page's process dying closes the whole app
    useOnRenderProcessGone: true,
    transparentBackground: false,
    // Not "incognito": on Android that throws away every cookie, signing the user out everywhere
    cacheEnabled: !tab.private,
    preferredContentMode: tab.desktop ? UserPreferredContentMode.DESKTOP : UserPreferredContentMode.MOBILE,
  );

  Future<void> _toggleDesktop(_Tab tab) async {
    setState(() => tab.desktop = !tab.desktop);
    await tab.web?.setSettings(settings: _settings(tab));
    tab.userAgent = await tab.web?.evaluateJavascript(source: 'navigator.userAgent') as String?;
    await tab.web?.reload();
  }

  /// What a long press on a link or a picture offers.
  Future<void> _held(_Tab tab, InAppWebViewController web, InAppWebViewHitTestResult hit) async {
    final type = hit.type;
    final picture =
        type == InAppWebViewHitTestResultType.IMAGE_TYPE ||
        type == InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE;
    String? link;
    if (type == InAppWebViewHitTestResultType.SRC_ANCHOR_TYPE) {
      link = hit.extra;
    } else if (type == InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE) {
      link = (await web.requestFocusNodeHref())?.url?.toString();
    }
    final image = picture ? hit.extra : null;
    final main = link != null && isWebAddress(link) ? link : null;
    final shot = image != null && isWebAddress(image) ? image : null;
    if ((main == null && shot == null) || !mounted) return;
    final choice = await _pick<String>(main ?? shot!, [
      if (main != null) ...[
        ('Open in new tab', null, CupertinoIcons.plus_app, 'open'),
        ('Open in private tab', null, CupertinoIcons.eye_slash, 'private'),
        ('Copy link', null, CupertinoIcons.doc_on_doc, 'copy'),
        ('Download link', null, CupertinoIcons.arrow_down_doc, 'link'),
      ],
      if (shot != null) ('Download image', null, CupertinoIcons.photo, 'image'),
    ]);
    if (choice == null || !mounted) return;
    switch (choice) {
      case 'open':
        _newTab(main, tab.private, tab);
      case 'private':
        _newTab(main, true, tab);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: main!));
        if (mounted) AeroToast.show(context, message: 'Link copied');
      case 'link' || 'image':
        final url = choice == 'link' ? main! : shot!;
        await askAndDownload(context, url: url, name: fileNameFor(url), referer: tab.url, userAgent: tab.userAgent);
    }
  }

  Future<void> _navigated(_Tab tab, String url) async {
    final back = await tab.web?.canGoBack() ?? false;
    final forward = await tab.web?.canGoForward() ?? false;
    final history = await tab.web?.getCopyBackForwardList();
    if (!mounted) return;
    // A page that swaps its content without loading anew: its videos are no longer this one's
    if (!tab.loading && !sameVideoPage(tab.url ?? '', url)) tab.forgetOldVideos();
    final at = history?.currentIndex;
    if (at != null) {
      tab.recent = [
        for (final item in history!.list?.take(at) ?? const <WebHistoryItem>[])
          if (item.url != null && isWebAddress(item.url.toString())) item.url.toString(),
      ];
    }
    setState(() {
      tab.url = url;
      tab.canGoBack = back;
      tab.canGoForward = forward;
      if (tab == _tab && !_addressFocus.hasFocus) _showAddress();
    });
    _remember();
  }

  /// [element] is true for the address of a video tag, which needs no other hint.
  void _sawVideo(_Tab tab, String url, {bool element = false, Map<String, String>? headers}) {
    if (isBlockedForDownload(url)) return;
    // Who the player said it was: many video servers answer only to that
    if (headers != null && (isVideoUrl(url) || isVideoCandidateUrl(url))) {
      tab.sent = {
        for (final name in const ['Referer', 'Origin'])
          if (headers[name] != null) name: headers[name]!,
      };
    }
    if (!isVideoUrl(url)) {
      // blob: addresses are not web addresses, so they are never kept
      if (!isWebAddress(url) || !(element || isVideoCandidateUrl(url)) || isAdUrl(url)) return;
      tab.seen[url] = DateTime.now();
      if (tab.candidates.add(url) && tab.candidates.length > 20) tab.candidates.remove(tab.candidates.first);
      return;
    }
    tab.seen[url] = DateTime.now();
    if (tab.videos.length >= 30 || !tab.videos.add(url)) return;
    if (mounted) setState(() {});
  }

  /// Looks for videos the page holds, also ones it has not started to load, and returns the
  /// qualities the page names for them.
  Future<Map<String, String>> _scan(_Tab tab) async {
    final found = await tab.web?.evaluateJavascript(
      source:
          'JSON.stringify([...document.querySelectorAll("video,video source")].flatMap(e => {'
          'const v = e.tagName === "VIDEO";'
          'const q = e.getAttribute("res") || e.getAttribute("size") || e.getAttribute("label") || '
          'e.getAttribute("data-quality") || (v && e.videoHeight ? String(e.videoHeight) : "");'
          'const u = (v ? (e.currentSrc || e.src) : e.src) || e.dataset.src;'
          'return u ? [[new URL(u, location.href).href, q, true]] : [];})'
          // Links to video files, the address a page names for sharing, and what it has loaded
          '.concat([...document.querySelectorAll("a[href]")].map(a => [a.href, "", false]))'
          '.concat([...document.querySelectorAll("meta[property^=\'og:video\']")].map(m => [m.content, "", false]))'
          '.concat(performance.getEntriesByType("resource").map(r => [r.name, "", false])))',
    );
    final labels = <String, String>{};
    if (found is! String) return labels;
    for (final entry in jsonDecode(found) as List) {
      final url = entry[0] as String;
      // A link or a loaded file counts only when it is plainly a video
      if (entry[2] == true) {
        _sawVideo(tab, url, element: true);
      } else if (isVideoUrl(url) && !isAdUrl(url)) {
        _sawVideo(tab, url);
      }
      final height = RegExp(r'^\s*(\d{3,4})\s*p?\s*$').firstMatch(entry[1] as String);
      if (height != null) labels[url] = '${height.group(1)}p';
    }
    return labels;
  }

  /// The round button was tapped: shows the qualities of the page's video.
  Future<void> _saveVideo() async {
    final tab = _tab;
    if (_finding) {
      _searchRun++;
      setState(() => _finding = false);
      AeroToast.show(context, message: 'Search stopped');
      return;
    }
    final page = tab.url;
    if (page == null) return;
    final title = tab.title;
    if (isBlockedForDownload(page)) {
      AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
      return;
    }
    setState(() => _finding = true);
    final run = ++_searchRun;
    final List<VideoChoice> videos;
    try {
      final labels = await _scan(tab);
      if (tab.videos.isEmpty && tab.candidates.isEmpty) {
        if (mounted) {
          AeroToast.show(
            context,
            message: 'No video found yet. Start it playing, then tap again',
            tone: AeroToastTone.info,
          );
        }
        return;
      }
      videos = await DownloadService.instance.findVideos(
        [...tab.videos, ...tab.candidates],
        referer: page,
        userAgent: tab.userAgent,
        sent: tab.sent,
        labels: labels,
      );
    } on HlsError catch (e) {
      if (mounted && run == _searchRun) AeroToast.show(context, message: e.message, tone: AeroToastTone.warning);
      return;
    } finally {
      if (mounted && run == _searchRun) setState(() => _finding = false);
    }
    if (!mounted || run != _searchRun) return;
    if (tab != _tab || tab.url != page) {
      AeroToast.show(context, message: 'The page changed. Tap download again');
      return;
    }
    if (videos.isEmpty) {
      AeroToast.show(context, message: tab.videos.isEmpty ? 'No video found on this page' : 'Could not reach the video', tone: AeroToastTone.error);
      return;
    }
    final pick = await showModalBottomSheet<QualityPick>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => QualitySheet(
        videos: videos,
        name: videoName(title, videos.first.url, stream: videos.first.hls, ending: videos.first.ending),
      ),
    );
    if (pick != null && mounted) await _save(tab, pick, page);
  }

  Future<void> _save(_Tab tab, QualityPick pick, String page) async {
    final video = pick.video;
    if (isBlockedForDownload(video.url)) {
      AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
      return;
    }
    // The same video from the same page, after its old link stopped working
    for (final old in DownloadService.instance.items) {
      if (!old.expired || old.referer != page || old.hls != video.hls || old.dash != video.dash) continue;
      final same = video.hls
          ? old.estimate > 0 && (old.estimate - video.size).abs() <= old.estimate * 0.02
          : old.total == video.size;
      if (!same) continue;
      old.sent = tab.sent;
      DownloadService.instance.relink(old, video.url, audioUrl: video.audio);
      AeroToast.show(context, message: 'Carrying on ${old.name} with the new link');
      return;
    }
    if (DownloadService.instance.items.any((d) => d.url == video.url && d.status != DownloadStatus.done && d.status != DownloadStatus.sent)) {
      AeroToast.show(context, message: 'Already in Downloads', tone: AeroToastTone.info);
      return;
    }
    if (pick.elsewhere) {
      await askAndDownload(
        context,
        url: video.url,
        name: pick.name,
        referer: page,
        userAgent: tab.userAgent,
        hls: video.hls,
        dash: video.dash,
        estimate: video.hls ? video.size : -1,
        audioUrl: video.audio,
        sent: tab.sent,
      );
      return;
    }
    try {
      await DownloadService.instance.add(
        url: video.url,
        sent: tab.sent,
        name: safeFileName(pick.name),
        folder: BrowserStore.downloadFolder,
        serverId: BrowserStore.downloadServer?.id,
        serverFolder: BrowserStore.downloadServer?.path,
        referer: page,
        userAgent: tab.userAgent,
        hls: video.hls,
        dash: video.dash,
        estimate: video.hls ? video.size : -1,
        // With sound apart it is put together on the phone first, then moved to a server
        audioUrl: video.audio,
      );
      if (mounted) AeroToast.show(context, message: 'Downloading ${safeFileName(pick.name)}');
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

  /// What stands in for a page whose process died.
  Widget _stoppedPage(_Tab tab) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(CupertinoIcons.exclamationmark_triangle, size: 40),
          const SizedBox(height: 16),
          Text(
            tab.interrupted ? 'This page was not reloaded' : 'This page stopped working',
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          Text(
            tab.interrupted ? 'It was still loading when AeroFiles closed.' : 'It may have used too much memory.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          FilledButton(onPressed: () => setState(() => tab.stopped = tab.interrupted = false),
            child: const Text('Reload'),),
        ],
      ),
    ),
  );

  /// A window the page opens becomes a tab that stays linked to it, as sign-in and payment
  /// windows need.
  void _openWindow(_Tab opener, int windowId, String? url, String? link) {
    _quiet();
    _stopSearching();
    setState(() {
      _tabs.add(
        _Tab(url ?? 'about:blank', opener.private, opener)
          ..windowId = windowId
          ..popupFrom = (opener.url ?? url ?? '', link),
      );
      _index = _tabs.length - 1;
      _tab.used = ++_clock;
      _showAddress();
    });
  }

  /// Closes [tab] and goes back to the tab that opened it.
  void _closeWindow(_Tab tab) {
    final at = _tabs.indexOf(tab);
    if (at < 0) return;
    final opener = tab.opener;
    final onScreen = tab == _tab;
    _close(at);
    if (onScreen && opener != null && _tabs.contains(opener)) _select(_tabs.indexOf(opener));
  }

  /// Judges where a new window is heading; false when it was closed as a pop-up.
  bool _judgeWindow(_Tab tab, String target) {
    final from = tab.popupFrom;
    if (from == null || !isWebAddress(target)) return true;
    tab.popupFrom = null;
    final site = Uri.tryParse(from.$1)?.host ?? '';
    final to = Uri.tryParse(target)?.host ?? '';
    final ad = isAdUrl(target);
    // A picture that is a link: it opens in the tab it was tapped in, like any other link
    final opener = tab.opener;
    if (!ad && opener != null && target == from.$2 && !isSignInOrPayment(target)) {
      _closeWindow(tab);
      unawaited(opener.web?.loadUrl(urlRequest: URLRequest(url: WebUri(target))));
      return false;
    }
    // Allowing is for this one destination, never for everything the page opens
    final pair = '$site>$to';
    if (!BrowserStore.blockAds || (!ad && (_popupSites.contains(pair) || popupAllowed(from.$1, target, from.$2)))) {
      return true;
    }
    _closeWindow(tab);
    // Allowed and tapped again, rather than reopened from here: a payment page is often sent the
    // order along with the address, which opening the address alone would lose
    AeroToast.show(
      context,
      message: ad || to.isEmpty ? 'Ad pop-up blocked' : 'Blocked pop-up to $to. Allow, then tap again',
      actionLabel: ad || to.isEmpty ? null : 'Allow',
      onAction: () => _popupSites.add(pair),
    );
    return false;
  }

  /// Email, phone, message and map links go to the app for them.
  Future<void> _openElsewhere(String url) async {
    var opened = false;
    try {
      opened = await _native.invokeMethod<bool>('openLink', {'url': url}) ?? false;
    } catch (_) {}
    if (!opened && mounted) {
      AeroToast.show(context, message: 'No app on this device opens that link', tone: AeroToastTone.warning);
    }
  }

  /// A file the page built itself, such as an export or a receipt. Videos are not taken this way.
  Future<void> _savePageFile(_Tab tab, InAppWebViewController web, DownloadStartRequest request) async {
    final url = request.url.toString();
    final type = request.mimeType?.split(';').first.trim().toLowerCase() ?? '';
    if (type.startsWith('video/') || isBlockedForDownload(tab.url ?? '')) {
      AeroToast.show(context, message: 'This file cannot be saved', tone: AeroToastTone.warning);
      return;
    }
    var name = request.suggestedFilename ?? '';
    if (name.isEmpty) name = fileNameFor('', disposition: request.contentDisposition, mimeType: type);
    void failed() {
      if (mounted) {
        AeroToast.show(context, message: 'Could not save this file (50 MB at most)', tone: AeroToastTone.error);
      }
    }

    // Read at once: a page may throw the file away a moment after offering it
    Uint8List? bytes;
    try {
      var data = url;
      if (url.startsWith('blob:')) {
        final result = await web.callAsyncJavaScript(
          functionBody: readPageFile,
          arguments: {'url': url, 'max': maxPageFile},
        );
        data = (result?.value as Map?)?['data'] as String? ?? '';
      }
      bytes = dataUrlBytes(data);
    } catch (_) {}
    if (bytes == null) return failed();
    if (!mounted) return;
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => AeroDialog(
        title: const Text('Save this file?'),
        content: Text(
          name.toLowerCase().endsWith('.apk')
              ? '$name is an app installer. Only save it if you trust this site.'
              : name,
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, true), child: const Text('Save')),
        ],
      ),
    );
    if (yes != true) return;
    try {
      final saved = await savePageFile(bytes, BrowserStore.downloadFolder, name);
      if (mounted) AeroToast.show(context, message: 'Saved $saved to your download folder');
    } catch (_) {
      failed();
    }
  }

  /// The browser-style name and password prompt of routers and home servers.
  Future<HttpAuthResponse> _askPassword(_Tab tab, URLAuthenticationChallenge challenge) async {
    final cancel = HttpAuthResponse(action: HttpAuthResponseAction.CANCEL);
    final host = challenge.protectionSpace.host;
    // Only for the page itself, not for something it pulls in from elsewhere
    if (!mounted || host != Uri.tryParse(tab.heading ?? tab.url ?? '')?.host) return cancel;
    final user = TextEditingController();
    final password = TextEditingController();
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => AeroDialog(
        title: Text('Sign in to $host'),
        content: Column(
          children: [
            const SizedBox(height: 8),
            CupertinoTextField(controller: user, placeholder: 'User name', autocorrect: false),
            const SizedBox(height: 8),
            CupertinoTextField(controller: password, placeholder: 'Password', obscureText: true),
          ],
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, true), child: const Text('Sign in')),
        ],
      ),
    );
    if (yes != true) return cancel;
    return HttpAuthResponse(action: HttpAuthResponseAction.PROCEED, username: user.text, password: password.text);
  }

  /// A certificate Android does not trust: refused unless the user chooses to go on.
  Future<ServerTrustAuthResponse> _askCertificate(_Tab tab, URLAuthenticationChallenge challenge) async {
    final host = challenge.protectionSpace.host;
    final proceed = ServerTrustAuthResponse(action: ServerTrustAuthResponseAction.PROCEED);
    final cancel = ServerTrustAuthResponse(action: ServerTrustAuthResponseAction.CANCEL);
    // The very certificate that was accepted: a different one is asked about again
    final shown = challenge.protectionSpace.sslCertificate;
    final certificate = '$host|${shown?.issuedTo?.DName}|${shown?.issuedBy?.DName}|'
        '${shown?.validNotBeforeDate}|${shown?.validNotAfterDate}|${shown?.x509Certificate?.encoded}';
    if (_trusted.contains(certificate)) return proceed;
    if (!mounted || host != Uri.tryParse(tab.heading ?? tab.url ?? '')?.host) return cancel;
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => AeroDialog(
        title: const Text('This connection is not private'),
        content: Text(
          '$host has a certificate that cannot be checked. Others on the network could read what you '
          'send. Go on only if this is your own router or server.',
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          AeroDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('Go on'),
          ),
        ],
      ),
    );
    if (yes != true) return cancel;
    _trusted.add(certificate);
    return proceed;
  }

  /// The address of the link under the last tap, or null if it was not on a link.
  Future<String?> _tappedLink(InAppWebViewController web) async {
    final hit = await web.getHitTestResult();
    if (hit?.type == InAppWebViewHitTestResultType.SRC_ANCHOR_TYPE) return hit?.extra;
    if (hit?.type == InAppWebViewHitTestResultType.SRC_IMAGE_ANCHOR_TYPE) {
      return (await web.requestFocusNodeHref())?.url?.toString();
    }
    return null;
  }

  Widget _webView(_Tab tab) {
    if (tab == _tab) {
      tab.shown = true;
      if (tab.used == 0) tab.used = ++_clock;
    }
    if (!tab.shown) return const SizedBox.shrink();
    if (tab.url == null) {
      return BrowserStartPage(onOpen: _go, onSearch: _addressFocus.requestFocus);
    }
    if (tab.stopped) return _stoppedPage(tab);
    return InAppWebView(
      key: tab.key,
      windowId: tab.windowId,
      initialUrlRequest: tab.windowId == null ? URLRequest(url: WebUri(tab.url!)) : null,
      onCloseWindow: (web) => _closeWindow(tab),
      onReceivedHttpAuthRequest: (web, challenge) => _askPassword(tab, challenge),
      onReceivedServerTrustAuthRequest: (web, challenge) => _askCertificate(tab, challenge),
      initialSettings: _settings(tab),
      initialUserScripts: BrowserStore.blockAds
          ? UnmodifiableListView([
              UserScript(
                source: hideAdsScript,
                injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
                forMainFrameOnly: false,
              ),
            ])
          : null,
      onRenderProcessGone: (web, detail) {
        if (!mounted) return;
        setState(() {
          tab.release();
          tab.stopped = true;
          _fullscreen = false;
          _searching = false;
        });
        BrowserStore.setOpening(null);
      },
      onEnterFullscreen: (web) => setState(() => _fullscreen = true),
      onExitFullscreen: (web) => setState(() => _fullscreen = false),
      findInteractionController: tab.find,
      onLongPressHitTestResult: (web, hit) => _held(tab, web, hit),
      onWebViewCreated: (web) async {
        tab.web = web;
        tab.userAgent = await web.evaluateJavascript(source: 'navigator.userAgent') as String?;
      },
      shouldOverrideUrlLoading: (web, action) async {
        final scheme = action.request.url?.scheme ?? '';
        final target = action.request.url?.toString() ?? '';
        if (!_judgeWindow(tab, target)) return NavigationActionPolicy.CANCEL;
        if (BrowserStore.blockAds && isAdUrl(target)) return NavigationActionPolicy.CANCEL;
        if (const ['mailto', 'tel', 'sms', 'geo'].contains(scheme)) {
          // Only when tapped: a page may not start these by itself
          if (action.hasGesture ?? false) unawaited(_openElsewhere(target));
          return NavigationActionPolicy.CANCEL;
        }
        if (const ['intent', 'market'].contains(scheme) && (action.hasGesture ?? false)) {
          AeroToast.show(context, message: 'The browser does not open other apps', tone: AeroToastTone.info);
        }
        // No jumping into other apps
        return const ['http', 'https', 'about', 'blob', 'data'].contains(scheme)
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      onCreateWindow: (web, request) async {
        // Only windows the user asked for with a tap
        if (!(request.hasGesture ?? false)) return false;
        final link = await _tappedLink(web);
        if (!mounted) return false;
        final url = request.request.url?.toString() ?? '';
        if (BrowserStore.blockAds && isAdUrl(url)) return false;
        // A link that asks for a new window opens here, so Back returns. Holding the link
        // still offers a new tab
        if (link != null && url == link && isWebAddress(url)) {
          unawaited(web.loadUrl(urlRequest: URLRequest(url: WebUri(url))));
          return false;
        }
        if (_tabs.length >= _maxTabs) {
          AeroToast.show(context, message: 'Close a tab first ($_maxTabs are open)', tone: AeroToastTone.warning);
          return false;
        }
        _openWindow(tab, request.windowId, isWebAddress(url) ? url : null, link);
        return true;
      },
      onLoadStart: (web, url) {
        if (url != null && !_judgeWindow(tab, url.toString())) return;
        tab.loading = true;
        tab.heading = url?.toString();
        _settled?.cancel();
        if (url != null && !tab.private) BrowserStore.setOpening(url.toString());
        setState(() {
          tab.videos.clear();
          tab.candidates.clear();
          tab.sent = const {};
          tab.title = '';
        });
      },
      onLoadStop: (web, url) {
        tab.loading = false;
        setState(() => tab.progress = 1);
        // A heavy page can still take the app down just after it has loaded
        _settled?.cancel();
        _settled = Timer(const Duration(seconds: 10), () => BrowserStore.setOpening(null));
        if (url != null && !tab.private) BrowserStore.countVisit(url.toString());
        _scan(tab);
      },
      onProgressChanged: (web, progress) => setState(() => tab.progress = progress / 100),
      onTitleChanged: (web, title) async {
        tab.title = title ?? '';
        if (tab.title.isEmpty || tab.private) return;
        // Asked of the page: the remembered address can still be the one before
        final url = (await web.getUrl())?.toString();
        if (url == null || !isWebAddress(url) || !mounted) return;
        BrowserStore.addHistory(url, title ?? '');
        _remember();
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
        _sawVideo(tab, url, headers: request.headers);
        return null;
      },
      onDownloadStarting: (web, request) async {
        final url = request.url.toString();
        if (url.startsWith('blob:') || url.startsWith('data:')) {
          unawaited(_savePageFile(tab, web, request));
          return null;
        }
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
          ),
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
                  leading: Icon(_tabs[i].private ? CupertinoIcons.eye_slash : CupertinoIcons.globe),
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
        ('New private tab', CupertinoIcons.eye_slash, 'private'),
        if (url != null) ('Find in page', CupertinoIcons.search, 'find'),
        if (url != null)
          (
            tab.desktop ? 'Mobile site' : 'Desktop site',
            tab.desktop ? CupertinoIcons.device_phone_portrait : CupertinoIcons.desktopcomputer,
            'desktop',
          ),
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
        _home(keep: true);
      case 'new':
        _newTab();
      case 'private':
        _newTab(null, true);
      case 'find':
        setState(() => _searching = true);
      case 'desktop':
        await _toggleDesktop(tab);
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
        final blocking = BrowserStore.blockAds;
        await Navigator.of(context).push(CupertinoPageRoute(builder: (_) => const BrowserSettingsScreen()));
        if (!mounted) return;
        // Open pages are built anew, so that the change holds for them too
        setState(() {
          if (blocking != BrowserStore.blockAds) {
            for (final t in _tabs.where((t) => t.shown)) {
              t.release();
            }
          }
        });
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
          if (tab.private) ...[
            const Icon(CupertinoIcons.eye_slash, size: 15, color: AppleColors.systemIndigo),
            const SizedBox(width: 6),
          ],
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
              placeholder: tab.private ? 'Private: search or type URL' : 'Search or type URL',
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
          onPressed: _openDownloads,
          icon: Stack(
            alignment: Alignment.center,
            children: [
              if (active.isNotEmpty)
                SizedBox(
                  width: 28,
                  height: 28,
                  child: CircularProgressIndicator(
                    value: active.first.progress,
                    strokeWidth: 2.5,
                    color: AppleColors.systemBlue,
                    backgroundColor: Colors.transparent,
                  ),
                ),
              Icon(CupertinoIcons.arrow_down_to_line, size: active.isNotEmpty ? 15 : 22),
            ],
          ),
        );
      },
    );
  }

  Widget _findBar(_Tab tab) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 6, 4, 4),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            autofocus: true,
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(hintText: 'Find in page', isDense: true, border: InputBorder.none),
            onChanged: (text) {
              if (text.isEmpty) {
                tab.find.clearMatches();
                tab.matches.value = '';
              } else {
                tab.find.findAll(find: text);
              }
            },
            onSubmitted: (_) => tab.find.findNext(),
          ),
        ),
        ValueListenableBuilder(valueListenable: tab.matches, builder: (_, count, _) => Text(count)),
        IconButton(
          tooltip: 'Previous',
          icon: const Icon(CupertinoIcons.chevron_up, size: 20),
          onPressed: () => tab.find.findNext(forward: false),
        ),
        IconButton(
          tooltip: 'Next',
          icon: const Icon(CupertinoIcons.chevron_down, size: 20),
          onPressed: () => tab.find.findNext(),
        ),
        IconButton(tooltip: 'Close', icon: const Icon(CupertinoIcons.xmark, size: 20), onPressed: _stopSearching),
      ],
    ),
  );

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
                child: _finding
                    ? const Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator(strokeWidth: 2.5, color: Colors.white),
                      )
                    : Icon(
                        CupertinoIcons.arrow_down,
                        size: 26,
                        color: found
                            ? Colors.white
                            : (dark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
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
      // Back walks the page history, then the tab the page came from, then the start page
      canPop: !widget.isActive || (tab.url == null && tab.older.isEmpty && !_searching && !typing),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop || !widget.isActive) return;
        _back();
      },
      child: Scaffold(
        backgroundColor: theme.scaffoldBackgroundColor,
        body: SafeArea(
          bottom: false,
          child: Column(
            children: [
              if (_searching)
                _findBar(tab)
              else
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
                child: Row(
                  children: [
                    // Nothing to go back to on the start page: the address gets the room
                    if (!typing && (tab.url != null || tab.older.isNotEmpty))
                      IconButton(
                        tooltip: 'Back',
                        icon: const Icon(CupertinoIcons.arrow_left, size: 22),
                        onPressed: _back,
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
                    ? LinearProgressIndicator(
                        value: tab.progress,
                        minHeight: 2,
                        color: AppleColors.systemBlue,
                        backgroundColor: Colors.transparent,
                      )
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

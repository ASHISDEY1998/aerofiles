import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/vfs_node.dart';
import 'browser/browser_tab.dart';
import '../services/app_update_service.dart';
import '../services/network/aerolink_service.dart';
import '../services/quick_access_service.dart';
import '../services/recycle_bin_service.dart';
import '../services/security/safe_vault_service.dart';
import '../services/settings_service.dart';
import '../services/security/biometric_service.dart';
import '../services/usb_service.dart';
import '../services/web/download_service.dart';
import '../services/web/web_links.dart';
import '../services/vfs/local_vfs.dart';
import '../theme/apple_theme.dart';
import '../widgets/active_page.dart';
import '../widgets/aero_toast.dart';
import 'library/library_tab.dart';
import 'local/directory_browser_screen.dart';
import 'local/local_tab.dart';
import 'library/category_browser_screen.dart';
import 'local/recycle_bin_screen.dart';
import 'local/storage_analysis_screen.dart';
import 'network/network_tab.dart';
import 'player/image_viewer_screen.dart';
import 'player/universal_audio_player_screen.dart';
import 'player/universal_video_player_screen.dart';
import 'settings/settings_screen.dart';
import '../services/offline_service.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _currentIndex = 0;
  int _tabletNavIndex = 0;
  late final RecycleBinService _recycleBinService;
  late final LocalVfs _localVfs;
  bool _ready = false;
  /// The browser is built when it is first opened, so it costs nothing until then.
  bool _browserOpened = false;

  /// Keeps the open web pages when turning the tablet swaps the layout.
  final _browserKey = GlobalKey();

  static const _sidebarKey = 'sidebar_collapsed';
  bool _sidebarCollapsed = false;

  Future<void> _toggleSidebar() async {
    setState(() => _sidebarCollapsed = !_sidebarCollapsed);
    await (await SharedPreferences.getInstance()).setBool(_sidebarKey, _sidebarCollapsed);
  }

  @override
  void initState() {
    super.initState();
    _browser = SettingsService.instance.browserEnabled;
    SettingsService.instance.addListener(_settingsChanged);
    _initApp();
    SharedPreferences.getInstance().then((prefs) {
      if (mounted) setState(() => _sidebarCollapsed = prefs.getBool(_sidebarKey) ?? false);
    });
  }

  @override
  void dispose() {
    SettingsService.instance.removeListener(_settingsChanged);
    super.dispose();
  }

  /// Whether the Browser tab is shown.
  bool _browser = false;

  void _settingsChanged() {
    final on = SettingsService.instance.browserEnabled;
    if (on == _browser || !mounted) return;
    setState(() {
      _browser = on;
      if (on) return;
      // Its downloads stop too: there would be no page left to see or stop them on
      DownloadService.instance.load().then((_) => DownloadService.instance.pauseAll());
      // Turned off: the pages are dropped, and nobody is left on a tab that is gone
      _browserOpened = false;
      if (_currentIndex == 3) _currentIndex = 0;
      if (_tabletNavIndex == 7) _tabletNavIndex = 0;
    });
  }

  /// A link shared from another app opens in the browser.
  Future<void> _openSharedLink(String text) async {
    final link = linkIn(text);
    if (link == null || !mounted) return;
    if (!_browser) {
      AeroToast.show(context, message: 'Turn on Web Browser in Settings to open links', tone: AeroToastTone.info);
      return;
    }
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (BiometricService.instance.isAppLockEnabled) {
      BiometricService.instance.lock();
      if (!await BiometricService.instance.authenticate(reason: 'Authenticate to open this link')) return;
    }
    if (!mounted) return;
    setState(() {
      _currentIndex = 3;
      _tabletNavIndex = 7;
      _browserOpened = true;
    });
    BrowserTab.openRequest.value = link;
  }

  /// Shows the Network tab and opens the saved server [id] there.
  void _openServer(String id) {
    setState(() {
      _currentIndex = 2;
      _tabletNavIndex = 4;
    });
    NetworkTab.openRequest.value = id;
  }

  /// A tap on a home screen widget: only favorites and saved servers open, nothing else.
  Future<void> _openShortcut(HomeShortcut shortcut) async {
    if (!mounted) return;
    Navigator.of(context).popUntil((route) => route.isFirst);
    if (BiometricService.instance.isAppLockEnabled) {
      BiometricService.instance.lock();
      if (!await BiometricService.instance.authenticate(reason: 'Authenticate to open AeroFiles')) return;
    }
    if (!mounted) return;
    final quick = QuickAccessService.instance;
    // Only saved servers and favorites open: anyone could send this
    if (shortcut.kind == 'server' &&
        SettingsService.instance.savedConnections.any((c) => c.id == shortcut.target)) {
      _openServer(shortcut.target);
    } else if (shortcut.kind == 'folder' && quick.isFavoriteFolder(shortcut.target)) {
      if (!Directory(shortcut.target).existsSync()) return;
      final favorite = quick.favorites.firstWhere((f) => f.target == shortcut.target);
      Navigator.of(context).push(
        CupertinoPageRoute(
          builder: (_) => DirectoryBrowserScreen(vfs: _localVfs, initialPath: shortcut.target, title: favorite.name),
        ),
      );
    } else if (shortcut.kind == 'recent') {
      Navigator.of(context).push(CupertinoPageRoute(
        builder: (_) => CategoryBrowserScreen.quick(localVfs: _localVfs, onOpenServer: _openServer),
      ));
    }
  }

  Future<void> _initApp() async {
    // The whole app must use the same bin, or the copies overwrite each other's list
    _recycleBinService = RecycleBinService.instance;
    _localVfs = LocalVfs(recycleBinService: _recycleBinService);

    UsbService.instance.onUsbDriveOpenRequested = (drive) async {
      if (BiometricService.instance.isAppLockEnabled) {
        BiometricService.instance.lock();
        final unlocked = await BiometricService.instance.authenticate(
          reason: 'Authenticate to access USB Drive',
        );
        if (!unlocked) return;
      }

      if (mounted) {
        Navigator.of(context).push(
          CupertinoPageRoute(
            builder: (_) => DirectoryBrowserScreen(
              vfs: _localVfs,
              initialPath: drive.path,
              title: drive.name,
            ),
          ),
        );
      }
    };

    UsbService.instance.onExternalViewRequested = (req) async {
      if (BiometricService.instance.isAppLockEnabled) {
        BiometricService.instance.lock();
        final unlocked = await BiometricService.instance.authenticate(
          reason: 'Authenticate to view file in AeroFiles',
        );
        if (!unlocked) return;
      }

      final file = File(req.path);
      final stat = await file.stat();
      final node = VfsNode(
        path: req.path,
        name: p.basename(req.path),
        size: stat.size,
        isDirectory: false,
        modified: stat.modified,
        customMimeType: req.mimeType.isNotEmpty ? req.mimeType : null,
      );

      if (!mounted) return;
      if (node.isVideo) {
        Navigator.of(context).push(
          CupertinoPageRoute(
            builder: (_) => UniversalVideoPlayerScreen(
              title: node.name,
              playbackUri: node.path,
              playlist: [node],
              initialIndex: 0,
              vfs: _localVfs,
            ),
          ),
        );
      } else if (node.isImage) {
        Navigator.of(context).push(
          CupertinoPageRoute(
            builder: (_) => ImageViewerScreen(
              images: [node],
              initialIndex: 0,
              vfs: _localVfs,
            ),
          ),
        );
      } else if (node.isAudio) {
        Navigator.of(context).push(
          CupertinoPageRoute(
            builder: (_) => UniversalAudioPlayerScreen(
              playlist: [node],
              initialIndex: 0,
            ),
          ),
        );
      } else {
        await OpenFilex.open(req.path);
      }
    };

    // Request storage & notification permissions on Android (for USB alerts & transfers)
    try {
      if (await Permission.manageExternalStorage.isRestricted) {
        await Permission.manageExternalStorage.request();
      } else {
        await [
          Permission.storage,
          Permission.manageExternalStorage,
          Permission.notification,
        ].request();
      }
    } catch (_) {}

    // Only now, because the bin and the vault list on shared storage need the permission
    await _recycleBinService.init();
    await SafeVaultService.instance.init();
    if (SettingsService.instance.autoEmptyTrash) {
      unawaited(
        SettingsService.instance.autoEmptySince().then((since) => _recycleBinService.deleteExpired(since: since)),
      );
    }

    // Nearby devices find this phone again without opening AeroLink first
    unawaited(AeroLinkService.instance.resumeSharingIfOn());
    // Offline copies follow the server when it is in reach
    OfflineService.startAutoSync();

    if (mounted) {
      setState(() => _ready = true);

      // A widget tap that started the app opens once the tabs are there
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) UsbService.instance.onShortcutRequested = _openShortcut;
        if (mounted) UsbService.instance.onSharedText = _openSharedLink;
      });

      // Silent background update check after 3 seconds on app launch
      Future.delayed(const Duration(seconds: 3), () async {
        if (!mounted) return;
        final info = await AppUpdateService.instance.checkForUpdate();
        if (mounted && info != null && info.hasUpdate) {
          AppUpdateService.instance.promptUpdate(context, info);
        }
      });
    }
  }

  Widget _buildTabletSidebar(bool isDark) {
    return Container(
      // Collapsed, a camera cutout on this side is added so the icons keep their room
      width: _sidebarCollapsed ? 72 + MediaQuery.paddingOf(context).left : 270,
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF101010) : AppleColors.lightCard,
        border: Border(
          right: BorderSide(
            color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
            width: 0.5,
          ),
        ),
      ),
      child: SafeArea(
        right: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_sidebarCollapsed)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 14, 12, 10),
                child: IconButton(
                  tooltip: _sidebarCollapsed ? 'Show sidebar' : 'Hide sidebar',
                  icon: const Icon(CupertinoIcons.sidebar_left),
                  onPressed: _toggleSidebar,
                ),
              )
            else
            // App Branding Header
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 8, 16),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [AppleColors.systemBlue, AppleColors.systemIndigo],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(10),
                      boxShadow: [
                        BoxShadow(
                          color: AppleColors.systemBlue.withValues(alpha: 0.3),
                          blurRadius: 8,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    alignment: Alignment.center,
                    child: const Icon(CupertinoIcons.folder_fill, color: Colors.white, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'AeroFiles',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          letterSpacing: -0.5,
                          color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                        ),
                      ),
                      FutureBuilder<PackageInfo>(
                        future: PackageInfo.fromPlatform(),
                        builder: (context, snapshot) {
                          final version = snapshot.data?.version;
                          return Text(
                            version == null ? '' : 'v$version Pro',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w500,
                              color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                            ),
                          );
                        },
                      ),
                    ],
                  ),
                  const Spacer(),
                  IconButton(
                    tooltip: _sidebarCollapsed ? 'Show sidebar' : 'Hide sidebar',
                    icon: const Icon(CupertinoIcons.sidebar_left),
                    onPressed: _toggleSidebar,
                  ),
                ],
              ),
            ),
            Divider(
              height: 1,
              thickness: 0.5,
              color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
            ),
            const SizedBox(height: 8),

            // Navigation Sections
            Expanded(
              child: ListView(
                padding: EdgeInsets.symmetric(horizontal: _sidebarCollapsed ? 8 : 10, vertical: 4),
                children: [
                  _buildSidebarSectionHeader('LOCATIONS', isDark),
                  _buildSidebarItem(
                    index: 0,
                    icon: CupertinoIcons.gauge,
                    iconColor: AppleColors.systemIndigo,
                    label: 'Dashboard',
                    isDark: isDark,
                  ),
                  _buildSidebarItem(
                    index: 1,
                    icon: CupertinoIcons.folder_fill,
                    iconColor: AppleColors.systemBlue,
                    label: 'Internal Storage',
                    isDark: isDark,
                  ),
                  _buildSidebarItem(
                    index: 2,
                    icon: CupertinoIcons.trash_fill,
                    iconColor: AppleColors.systemRed,
                    label: 'Recycle Bin',
                    isDark: isDark,
                  ),
                  const SizedBox(height: 12),
                  _buildSidebarSectionHeader('MEDIA', isDark),
                  _buildSidebarItem(
                    index: 3,
                    icon: CupertinoIcons.rectangle_grid_2x2_fill,
                    iconColor: AppleColors.systemPurple,
                    label: 'Media Library',
                    isDark: isDark,
                  ),
                  const SizedBox(height: 12),
                  _buildSidebarSectionHeader('CONNECTIVITY', isDark),
                  _buildSidebarItem(
                    index: 4,
                    icon: CupertinoIcons.globe,
                    iconColor: AppleColors.systemTeal,
                    label: 'Network Drives & SMB',
                    isDark: isDark,
                  ),
                  if (_browser) _buildSidebarItem(
                    index: 7,
                    icon: CupertinoIcons.compass_fill,
                    iconColor: AppleColors.systemBlue,
                    label: 'Browser',
                    isDark: isDark,
                  ),
                  const SizedBox(height: 12),
                  _buildSidebarSectionHeader('SYSTEM & TOOLS', isDark),
                  _buildSidebarItem(
                    index: 5,
                    icon: CupertinoIcons.chart_pie_fill,
                    iconColor: AppleColors.systemOrange,
                    label: 'Storage Analyzer',
                    isDark: isDark,
                  ),
                  _buildSidebarItem(
                    index: 6,
                    icon: CupertinoIcons.gear_alt_fill,
                    iconColor: CupertinoColors.systemGrey,
                    label: 'Settings',
                    isDark: isDark,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebarSectionHeader(String title, bool isDark) {
    if (_sidebarCollapsed) return const SizedBox(height: 4);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Text(
        title,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
          color: isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight,
        ),
      ),
    );
  }

  Widget _buildSidebarItem({
    required int index,
    required IconData icon,
    required Color iconColor,
    required String label,
    required bool isDark,
  }) {
    final isSelected = _tabletNavIndex == index;
    final glyph = Icon(
      icon,
      size: _sidebarCollapsed ? 22 : 19,
      color: isSelected ? (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight) : iconColor,
    );
    final item = Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: () {
            setState(() {
              _tabletNavIndex = index;
              _currentIndex = const {3: 1, 4: 2, 7: 3}[index] ?? 0;
              if (index == 7) _browserOpened = true;
            });
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: isSelected
                  ? (isDark ? AppleColors.systemBlue.withValues(alpha: 0.22) : AppleColors.systemBlueLight.withValues(alpha: 0.15))
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(10),
            ),
            child: _sidebarCollapsed ? Center(child: glyph) : Row(
              children: [
                glyph,
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                      color: isSelected
                          ? (isDark ? Colors.white : AppleColors.textPrimaryLight)
                          : (isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight),
                    ),
                  ),
                ),
                if (isSelected)
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    return _sidebarCollapsed ? Tooltip(message: label, child: item) : item;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    if (!_ready) {
      return Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        body: const Center(child: CupertinoActivityIndicator(radius: 16)),
      );
    }

    final size = MediaQuery.of(context).size;
    final orientation = MediaQuery.of(context).orientation;
    final isTabletLandscape = size.width >= 800 || (size.width >= 720 && orientation == Orientation.landscape);

    if (isTabletLandscape) {
      final tabletPages = [
        LocalTab(localVfs: _localVfs, recycleBinService: _recycleBinService, onOpenServer: _openServer),
        DirectoryBrowserScreen(
          vfs: _localVfs,
          initialPath: _localVfs.rootPath,
          title: 'Internal Storage',
        ),
        RecycleBinScreen(recycleBinService: _recycleBinService),
        LibraryTab(localVfs: _localVfs),
        NetworkTab(localVfs: _localVfs, isActive: _tabletNavIndex == 4),
        StorageAnalysisScreen(rootPath: _localVfs.rootPath),
        const SettingsScreen(),
        _browserOpened ? BrowserTab(key: _browserKey, isActive: _tabletNavIndex == 7) : const SizedBox.shrink(),
      ];

      return Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        body: Row(
          children: [
            _buildTabletSidebar(isDark),
            Expanded(
              child: FadeIndexedStack(
                index: _tabletNavIndex,
                children: tabletPages,
              ),
            ),
          ],
        ),
      );
    }

    final pages = [
      LocalTab(localVfs: _localVfs, recycleBinService: _recycleBinService, onOpenServer: _openServer),
      LibraryTab(localVfs: _localVfs),
      NetworkTab(localVfs: _localVfs, isActive: _currentIndex == 2),
      _browserOpened ? BrowserTab(key: _browserKey, isActive: _currentIndex == 3) : const SizedBox.shrink(),
    ];

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      body: IndexedStack(
        index: _currentIndex,
        children: [
          for (var i = 0; i < pages.length; i++) ActivePage(active: i == _currentIndex, child: pages[i]),
        ],
      ),
      bottomNavigationBar: Container(
        decoration: BoxDecoration(
          color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
          border: Border(
            top: BorderSide(
              color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
              width: 0.5,
            ),
          ),
        ),
        child: BottomNavigationBar(
          currentIndex: _currentIndex,
          backgroundColor: Colors.transparent,
          selectedItemColor: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
          unselectedItemColor: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
          selectedFontSize: 11,
          unselectedFontSize: 11,
          type: BottomNavigationBarType.fixed,
          onTap: (index) => setState(() {
            _currentIndex = index;
            _tabletNavIndex = const [0, 3, 4, 7][index];
            if (index == 3) _browserOpened = true;
          }),
          items: [
            const BottomNavigationBarItem(
              icon: Icon(CupertinoIcons.folder),
              activeIcon: Icon(CupertinoIcons.folder_fill),
              label: 'Local',
            ),
            const BottomNavigationBarItem(
              icon: Icon(CupertinoIcons.rectangle_grid_2x2),
              activeIcon: Icon(CupertinoIcons.rectangle_grid_2x2_fill),
              label: 'Library',
            ),
            const BottomNavigationBarItem(
              icon: Icon(CupertinoIcons.globe),
              activeIcon: Icon(CupertinoIcons.globe),
              label: 'Network',
            ),
            if (_browser) const BottomNavigationBarItem(
              icon: Icon(CupertinoIcons.compass),
              activeIcon: Icon(CupertinoIcons.compass_fill),
              label: 'Browser',
            ),
          ],
        ),
      ),
    );
  }
}

class FadeIndexedStack extends StatefulWidget {
  final int index;
  final List<Widget> children;
  final Duration duration;

  const FadeIndexedStack({
    super.key,
    required this.index,
    required this.children,
    this.duration = const Duration(milliseconds: 220),
  });

  @override
  State<FadeIndexedStack> createState() => _FadeIndexedStackState();
}

class _FadeIndexedStackState extends State<FadeIndexedStack> with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: widget.duration);
    _controller.forward();
  }

  @override
  void didUpdateWidget(FadeIndexedStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.index != oldWidget.index) {
      _controller.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
      child: IndexedStack(
        index: widget.index,
        children: [
          for (var i = 0; i < widget.children.length; i++)
            ActivePage(active: i == widget.index, child: widget.children[i]),
        ],
      ),
    );
  }
}

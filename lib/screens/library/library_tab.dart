import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../models/vfs_node.dart';
import '../../services/library_files.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/settings_service.dart';
import '../../services/transfer_manager_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/apple_card.dart';
import '../../widgets/settings_nav_button.dart';
import 'category_browser_screen.dart';

class LibraryScanResult {
  final Map<FileCategory, List<VfsNode>> categorized;
  final List<VfsNode> recentFiles;

  const LibraryScanResult({
    required this.categorized,
    required this.recentFiles,
  });
}

class _LibraryCategorySpec {
  final IconData icon;
  final Color color;
  final String title;
  final List<VfsNode> items;

  const _LibraryCategorySpec({
    required this.icon,
    required this.color,
    required this.title,
    required this.items,
  });
}

class LibraryTab extends StatefulWidget {
  final LocalVfs localVfs;

  const LibraryTab({super.key, required this.localVfs});

  static Future<LibraryScanResult> scanInBackground(String rootPath) =>
      Isolate.run(() => scanDirectoryTree(rootPath));

  /// Scans [rootPath] prioritizing user download/document/media folders and returns categorized
  /// files (Videos, Images, Audio, Documents, ZIP & Archives, APK Files) plus recent files.
  @visibleForTesting
  static LibraryScanResult scanDirectoryTree(String rootPath, {DateTime? now}) {
    final referenceNow = now ?? DateTime.now();

    final Map<FileCategory, List<VfsNode>> freshCategorized = {
      FileCategory.video: [],
      FileCategory.image: [],
      FileCategory.audio: [],
      FileCategory.document: [],
      FileCategory.archive: [],
      FileCategory.app: [],
    };
    final List<VfsNode> freshRecent = [];

    final queue = Queue<Directory>();
    final visited = <String>{};

    // Prioritize Download & Documents before DCIM so archives and APKs are always indexed first.
    final targetDirs = [
      'Download',
      'Documents',
      'DCIM',
      'Pictures',
      'Movies',
      'Music',
      'Recordings',
      'Podcasts',
      'WhatsApp/Media',
      'Android/media/com.whatsapp/WhatsApp/Media',
    ];

    for (final dirName in targetDirs) {
      final d = Directory(p.join(rootPath, dirName));
      if (d.existsSync()) queue.add(d);
    }
    final rootDir = Directory(rootPath);
    if (rootDir.existsSync()) {
      queue.add(rootDir);
    }

    while (queue.isNotEmpty) {
      final dir = queue.removeFirst();
      final path = dir.path;

      if (visited.contains(path)) continue;
      visited.add(path);

      if (path.contains('/Android/data') ||
          path.contains('/Android/obb') ||
          path.contains('/.aerofiles_trash') ||
          path.contains('/.aerofiles_vault')) {
        continue;
      }

      try {
        final list = dir.listSync(followLinks: false);
        for (final entity in list) {
          if (entity is Directory) {
            final name = p.basename(entity.path);
            if (!name.startsWith('.') && name != 'Android') {
              queue.add(entity);
            }
          } else if (entity is File) {
            try {
              final stat = entity.statSync();
              if (stat.type == FileSystemEntityType.notFound) continue;
              final node = VfsNode(
                path: entity.path,
                name: p.basename(entity.path),
                size: stat.size,
                isDirectory: false,
                modified: stat.modified,
              );

              final category = node.category;
              if (category == FileCategory.app) {
                if (node.extension == '.apk') {
                  freshCategorized[FileCategory.app]!.add(node);
                }
              } else if (freshCategorized.containsKey(category)) {
                freshCategorized[category]!.add(node);
              }

              if (referenceNow.difference(stat.modified).inDays <= 7) {
                freshRecent.add(node);
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    freshRecent.sort((a, b) => b.modified.compareTo(a.modified));
    for (final key in freshCategorized.keys) {
      freshCategorized[key]!.sort((a, b) => b.modified.compareTo(a.modified));
    }

    return LibraryScanResult(
      categorized: freshCategorized,
      recentFiles: freshRecent,
    );
  }

  @override
  State<LibraryTab> createState() => _LibraryTabState();
}

class _LibraryTabState extends State<LibraryTab> {
  final Map<FileCategory, List<VfsNode>> _categorizedFiles = {
    FileCategory.video: [],
    FileCategory.image: [],
    FileCategory.audio: [],
    FileCategory.document: [],
    FileCategory.archive: [],
    FileCategory.app: [],
  };
  final List<VfsNode> _recentFiles = [];
  bool _isLoading = true;
  int _lastScan = 0;
  bool _isScanning = false;
  bool _changedDuringScan = false;
  late final StreamSubscription<BinChange> _binSub;
  late final StreamSubscription<void> _transferSub;
  late final AppLifecycleListener _lifecycle;
  bool _isGrid = true;

  @override
  void initState() {
    super.initState();
    _isGrid = SettingsService.instance.isGridView;
    _binSub = RecycleBinService.instance.onChanged.listen(_applyBinChange);
    _transferSub = TransferManagerService.instance.onTransferFinished.listen((_) => _rescan());
    // Other apps save files too: the browser, the camera, WhatsApp
    _lifecycle = AppLifecycleListener(onResume: _rescan);
    _scanLibrary();
  }

  void _rescan() {
    if (_isScanning) {
      _changedDuringScan = true;
    } else {
      _scanLibrary();
    }
  }

  @override
  void dispose() {
    _binSub.cancel();
    _transferSub.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  /// Shows deleted and restored files at once: a full scan can take seconds.
  void _applyBinChange(BinChange change) {
    // The running scan may have passed that folder already
    if (_isScanning) _changedDuringScan = true;
    setState(() {
      for (final MapEntry(key: title, value: category) in LibraryFiles.titles.entries) {
        _categorizedFiles[category] = LibraryFiles.apply(change, title, _categorizedFiles[category]!);
      }
      final recent = LibraryFiles.apply(change, LibraryFiles.recentTitle, _recentFiles);
      _recentFiles
        ..clear()
        ..addAll(recent);
    });
  }

  Future<void> _scanLibrary() async {
    final scan = ++_lastScan;
    _isScanning = true;
    _changedDuringScan = false;
    final result = await LibraryTab.scanInBackground(widget.localVfs.rootPath);

    // What is on screen stays until then. Only the latest scan counts
    if (mounted && scan == _lastScan) {
      _isScanning = false;
      if (_changedDuringScan) return _scanLibrary();
      setState(() {
        _recentFiles.clear();
        _recentFiles.addAll(result.recentFiles);
        for (final entry in result.categorized.entries) {
          _categorizedFiles[entry.key] = entry.value;
        }
        _isLoading = false;
      });
    }
  }

  void _openCategory(String title, List<VfsNode> items) {
    Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => CategoryBrowserScreen(
          title: title,
          items: items,
          localVfs: widget.localVfs,
        ),
      ),
    ).then((_) => _scanLibrary());
  }

  String _formatSize(List<VfsNode> items) {
    int totalBytes = 0;
    for (final i in items) {
      totalBytes += i.size;
    }
    if (totalBytes < 1024 * 1024) {
      return '${(totalBytes / 1024).toStringAsFixed(1)} KB';
    } else if (totalBytes < 1024 * 1024 * 1024) {
      return '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(totalBytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  List<_LibraryCategorySpec> _categorySpecs() {
    return [
      _LibraryCategorySpec(
        icon: CupertinoIcons.play_rectangle_fill,
        color: AppleColors.catVideos,
        title: 'Videos',
        items: _categorizedFiles[FileCategory.video]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.photo_fill,
        color: AppleColors.catImages,
        title: 'Images',
        items: _categorizedFiles[FileCategory.image]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.music_note_2,
        color: AppleColors.catAudio,
        title: 'Audio',
        items: _categorizedFiles[FileCategory.audio]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.doc_text_fill,
        color: AppleColors.catDocs,
        title: 'Documents',
        items: _categorizedFiles[FileCategory.document]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.archivebox_fill,
        color: AppleColors.systemIndigo,
        title: 'ZIP & Archives',
        items: _categorizedFiles[FileCategory.archive]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.app_badge_fill,
        color: AppleColors.catApps,
        title: 'APK Files',
        items: _categorizedFiles[FileCategory.app]!,
      ),
      _LibraryCategorySpec(
        icon: CupertinoIcons.clock_fill,
        color: AppleColors.systemPurple,
        title: 'Recent Files',
        items: _recentFiles,
      ),
    ];
  }

  Widget _buildLibraryCard(_LibraryCategorySpec spec, bool isDark) {
    final sizeStr = _formatSize(spec.items);
    final folderCount = spec.items.map((e) => p.dirname(e.path)).toSet().length;
    final countLabel = folderCount > 1
        ? '${spec.items.length} files in $folderCount folders • $sizeStr'
        : '${spec.items.length} files • $sizeStr';

    return AppleCard(
      onTap: () => _openCategory(spec.title, spec.items),
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: spec.color.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(12),
            ),
            alignment: Alignment.center,
            child: Icon(spec.icon, color: spec.color, size: 24),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  spec.title,
                  style: TextStyle(
                    color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  countLabel,
                  style: TextStyle(
                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          Icon(
            CupertinoIcons.chevron_right,
            size: 16,
            color: isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight,
          ),
        ],
      ),
    );
  }

  Widget _buildGridCategoryItem(_LibraryCategorySpec spec, bool isDark) {
    final countStr = '${spec.items.length} files • ${_formatSize(spec.items)}';

    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () => _openCategory(spec.title, spec.items),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Borderless Logo / Icon Squircle
              Container(
                width: 76,
                height: 76,
                decoration: BoxDecoration(
                  color: spec.color.withValues(alpha: isDark ? 0.18 : 0.12),
                  borderRadius: BorderRadius.circular(22),
                ),
                alignment: Alignment.center,
                child: Icon(spec.icon, color: spec.color, size: 36),
              ),
              const SizedBox(height: 10),
              Text(
                spec.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                countStr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                  fontSize: 12,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final specs = _categorySpecs();

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      body: CustomScrollView(
        slivers: [
          TabSliverAppBar(
            title: 'Media Library',
            actions: [
              CupertinoButton(
                key: const ValueKey('library_view_toggle_button'),
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                onPressed: () {
                  setState(() {
                    _isGrid = !_isGrid;
                  });
                  SettingsService.instance.setGridView(_isGrid);
                },
                child: Icon(
                  _isGrid ? CupertinoIcons.list_bullet : CupertinoIcons.square_grid_2x2,
                  size: 20,
                  color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                ),
              ),
              CupertinoButton(
                key: const ValueKey('library_refresh_button'),
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                onPressed: _scanLibrary,
                child: Icon(
                  CupertinoIcons.arrow_clockwise,
                  size: 20,
                  color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                ),
              ),
            ],
            onSettingsReturned: () {
              if (mounted) setState(() {});
            },
          ),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            sliver: _isLoading
                ? const SliverFillRemaining(
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CupertinoActivityIndicator(radius: 14),
                          SizedBox(height: 12),
                          Text('Scanning media library...', style: TextStyle(color: AppleColors.textSecondary)),
                        ],
                      ),
                    ),
                  )
                : _isGrid
                    ? SliverGrid(
                        gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 200,
                          mainAxisSpacing: 16,
                          crossAxisSpacing: 12,
                          childAspectRatio: 0.96,
                        ),
                        delegate: SliverChildBuilderDelegate(
                          (context, index) => _buildGridCategoryItem(specs[index], isDark),
                          childCount: specs.length,
                        ),
                      )
                    : SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (context, index) {
                            final spec = specs[index];
                            return Padding(
                              padding: EdgeInsets.only(bottom: index == specs.length - 1 ? 24 : 10),
                              child: _buildLibraryCard(spec, isDark),
                            );
                          },
                          childCount: specs.length,
                        ),
                      ),
          ),
        ],
      ),
    );
  }
}

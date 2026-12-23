import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../models/vfs_node.dart';
import '../../services/feedback_service.dart';
import '../../services/file_operation_service.dart';
import '../../services/library_files.dart';
import '../../services/media/thumbnail_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/security/safe_vault_service.dart';
import '../../services/settings_service.dart';
import '../../services/transfer_manager_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/remote_files.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/apple_card.dart';
import '../../widgets/file_tile.dart';
import '../../widgets/media_quick_preview_modal.dart';
import '../common/archive_unpack_dialog.dart';
import 'library_tab.dart';
import '../common/destination_picker_screen.dart';
import '../player/image_viewer_screen.dart';
import '../player/universal_audio_player_screen.dart';
import '../player/universal_video_player_screen.dart';
import '../player/video_merge_dialog.dart';
import '../player/video_trim_screen.dart';
import '../security/vault_pin_dialog.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/file_prompts.dart';
import '../../widgets/aero_selection_bar.dart';
import '../../widgets/compress_dialog.dart';
import '../../services/quick_access_service.dart';
import '../common/batch_rename_screen.dart';
import '../local/directory_browser_screen.dart';
import '../viewer/file_opener.dart';

enum CategorySort { newToOld, oldToNew, nameAsc, nameDesc, sizeDesc, sizeAsc }
enum CategoryViewMode { folders, allFiles, recent, favorites }

class MediaFolderGroup {
  final String folderPath;
  final String folderName;
  final String displayPath;
  final List<VfsNode> items;
  final int totalBytes;
  final DateTime latestModified;
  final VfsNode previewNode;

  MediaFolderGroup({
    required this.folderPath,
    required this.folderName,
    required this.displayPath,
    required this.items,
    required this.totalBytes,
    required this.latestModified,
    required this.previewNode,
  });
}

class CategoryBrowserScreen extends StatefulWidget {
  final String title;
  final List<VfsNode> items;
  final LocalVfs localVfs;

  /// Recent | Favorites instead of a category: the lists come from [QuickAccessService].
  final bool quickAccess;

  /// Opens the saved server with this id, for favorite servers.
  final void Function(String serverId)? onOpenServer;

  const CategoryBrowserScreen({
    super.key,
    required this.title,
    required this.items,
    required this.localVfs,
    this.quickAccess = false,
    this.onOpenServer,
    this.startOnFavorites = false,
  });

  /// Recent & Favorites with every list read now.
  factory CategoryBrowserScreen.quick({
    Key? key,
    required LocalVfs localVfs,
    void Function(String serverId)? onOpenServer,
    bool favorites = false,
  }) =>
      CategoryBrowserScreen(
        key: key,
        title: 'Recent & Favorites',
        items: const [],
        localVfs: localVfs,
        quickAccess: true,
        onOpenServer: onOpenServer,
        startOnFavorites: favorites,
      );

  final bool startOnFavorites;

  @override
  State<CategoryBrowserScreen> createState() => _CategoryBrowserScreenState();
}

class _CategoryBrowserScreenState extends State<CategoryBrowserScreen> {
  late List<VfsNode> _currentItems;
  late bool _isGrid;
  bool _showSearch = false;
  String _searchQuery = '';
  CategorySort _sort = CategorySort.newToOld;
  CategoryViewMode _viewMode = CategoryViewMode.folders;
  MediaFolderGroup? _selectedFolderGroup;
  String? _filterFolderChip;

  // Multi-select state
  bool _isSelectionMode = false;
  final Set<String> _selectedPaths = {};
  dynamic _transferSub;
  late final StreamSubscription<BinChange> _binSub;
  late final AppLifecycleListener _lifecycle;
  int _changeCount = 0;
  bool _isRescanning = false;

  @override
  void initState() {
    super.initState();
    _isGrid = SettingsService.instance.isGridView;
    if (widget.quickAccess) {
      _viewMode = widget.startOnFavorites ? CategoryViewMode.favorites : CategoryViewMode.recent;
      _isGrid = false;
      _currentItems = _quickItems();
      QuickAccessService.instance.addListener(_quickChanged);
    } else {
      _currentItems = List.from(widget.items);
    }
    _binSub = RecycleBinService.instance.onChanged.listen(_applyBinChange);
    _transferSub = TransferManagerService.instance.onTransferFinished.listen((_) {
      _changeCount++;
      _rescan();
    });
    _lifecycle = AppLifecycleListener(onResume: _rescan);
  }

  @override
  void dispose() {
    QuickAccessService.instance.removeListener(_quickChanged);
    _transferSub?.cancel();
    _binSub.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  /// Reads the storage again: a transfer or another app may have added files anywhere.
  Future<void> _rescan() async {
    if (widget.quickAccess) {
      _quickChanged();
      return;
    }
    if (_isRescanning) return;
    _isRescanning = true;
    try {
      int before;
      LibraryScanResult result;
      do {
        before = _changeCount;
        result = await LibraryTab.scanInBackground(widget.localVfs.rootPath);
      } while (mounted && before != _changeCount);
      if (!mounted) return;
      final category = LibraryFiles.titles[widget.title];
      setState(() {
        _currentItems = List.of(category == null ? result.recentFiles : result.categorized[category]!);
        final paths = {for (final e in _currentItems) e.path};
        _selectedPaths.retainWhere(paths.contains);
        if (_selectedPaths.isEmpty) _isSelectionMode = false;
      });
    } finally {
      _isRescanning = false;
    }
  }

  void _applyBinChange(BinChange change) {
    _changeCount++;
    if (widget.quickAccess) {
      _quickChanged();
      return;
    }
    setState(() => _currentItems = List.of(LibraryFiles.apply(change, widget.title, _currentItems)));
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  List<MediaFolderGroup> get _folderGroups {
    final Map<String, List<VfsNode>> map = {};
    for (final node in _currentItems) {
      final parentDir = p.dirname(node.path);
      map.putIfAbsent(parentDir, () => []).add(node);
    }

    final root = widget.localVfs.rootPath;
    final List<MediaFolderGroup> groups = [];

    for (final entry in map.entries) {
      final dirPath = entry.key;
      final items = entry.value;

      final folderName = p.basename(dirPath).isEmpty ? 'Root' : p.basename(dirPath);

      String relPath = dirPath;
      if (dirPath.startsWith(root)) {
        relPath = dirPath.substring(root.length);
        if (relPath.startsWith('/')) relPath = relPath.substring(1);
      }
      if (relPath.isEmpty) relPath = folderName;

      items.sort((a, b) => b.modified.compareTo(a.modified));

      int totalBytes = 0;
      for (final it in items) {
        totalBytes += it.size;
      }

      groups.add(MediaFolderGroup(
        folderPath: dirPath,
        folderName: folderName,
        displayPath: relPath,
        items: items,
        totalBytes: totalBytes,
        latestModified: items.isNotEmpty ? items.first.modified : DateTime.now(),
        previewNode: items.first,
      ));
    }

    var result = groups;
    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      result = result.where((g) =>
          g.folderName.toLowerCase().contains(q) ||
          g.displayPath.toLowerCase().contains(q) ||
          g.items.any((it) => it.name.toLowerCase().contains(q))).toList();
    }

    result.sort((a, b) {
      switch (_sort) {
        case CategorySort.newToOld:
          return b.latestModified.compareTo(a.latestModified);
        case CategorySort.oldToNew:
          return a.latestModified.compareTo(b.latestModified);
        case CategorySort.nameAsc:
          return a.folderName.toLowerCase().compareTo(b.folderName.toLowerCase());
        case CategorySort.nameDesc:
          return b.folderName.toLowerCase().compareTo(a.folderName.toLowerCase());
        case CategorySort.sizeDesc:
          return b.totalBytes.compareTo(a.totalBytes);
        case CategorySort.sizeAsc:
          return a.totalBytes.compareTo(b.totalBytes);
      }
    });

    return result;
  }

  bool get _isQuickMode =>
      _viewMode == CategoryViewMode.recent || _viewMode == CategoryViewMode.favorites;

  /// Recently opened, or favorites, as they are on the phone now.
  List<VfsNode> _quickItems() => _viewMode == CategoryViewMode.favorites
      ? QuickAccessService.instance.favoriteNodes()
      : QuickAccessService.instance.recentNodes();

  /// A favorite added or removed, or a file opened: the lists follow.
  void _quickChanged() {
    if (!mounted) return;
    setState(() {
      final fresh = _quickItems();
      final paths = {for (final n in fresh) n.path};
      _currentItems = fresh;
      _selectedPaths.retainWhere(paths.contains);
      if (_selectedPaths.isEmpty) _isSelectionMode = false;
    });
  }

  void _switchQuickTab(CategoryViewMode mode) {
    setState(() {
      _viewMode = mode;
      _currentItems = _quickItems();
      _selectedPaths.clear();
      _isSelectionMode = false;
      _filterFolderChip = null;
    });
  }

  /// Recents keep the order they were opened in, favorites the order they were added in,
  /// until another order is picked.
  bool _sortPicked = false;

  List<VfsNode> get _displayItems {
    var list = List.of(_currentItems);

    if (_selectedFolderGroup != null) {
      list = list.where((e) => p.dirname(e.path) == _selectedFolderGroup!.folderPath).toList();
    } else if (_filterFolderChip != null && _filterFolderChip!.isNotEmpty) {
      list = list.where((e) => p.dirname(e.path) == _filterFolderChip).toList();
    }

    if (_searchQuery.isNotEmpty) {
      list = list.where((e) => e.name.toLowerCase().contains(_searchQuery.toLowerCase())).toList();
    }

    if (_isQuickMode && !_sortPicked) return list;
    list.sort((a, b) {
      switch (_sort) {
        case CategorySort.newToOld:
          return b.modified.compareTo(a.modified);
        case CategorySort.oldToNew:
          return a.modified.compareTo(b.modified);
        case CategorySort.nameAsc:
          return a.name.toLowerCase().compareTo(b.name.toLowerCase());
        case CategorySort.nameDesc:
          return b.name.toLowerCase().compareTo(a.name.toLowerCase());
        case CategorySort.sizeDesc:
          return b.size.compareTo(a.size);
        case CategorySort.sizeAsc:
          return a.size.compareTo(b.size);
      }
    });

    return list;
  }

  void _toggleSelection(VfsNode node) {
    setState(() {
      if (_selectedPaths.contains(node.path)) {
        _selectedPaths.remove(node.path);
        if (_selectedPaths.isEmpty) _isSelectionMode = false;
      } else {
        _selectedPaths.add(node.path);
      }
    });
  }

  void _selectAll() {
    setState(() {
      if (_selectedPaths.length == _displayItems.length) {
        _selectedPaths.clear();
        _isSelectionMode = false;
      } else {
        _selectedPaths.addAll(_displayItems.map((e) => e.path));
      }
    });
  }

  void _handleNodeTap(VfsNode node) async {
    if (_isSelectionMode) {
      _toggleSelection(node);
      return;
    }
    await _openNode(node);
  }

  /// The server a file from Recent or Favorites is on, connected again if needed (through
  /// Tailscale when away from home). Null if it cannot be reached; the user is told.
  Future<VfsProvider?> _serverFor(VfsNode node) async {
    final vfs = await RemoteFiles.instance.vfsFor(node.remoteStorageId);
    if (vfs == null && mounted) {
      AeroToast.show(
        context,
        message: node.remoteStorageId?.startsWith('aerolink_') == true
            ? 'The AeroLink device with "${node.name}" is not nearby'
            : 'Can\'t reach the server with "${node.name}". Check that it is on.',
        tone: AeroToastTone.warning,
      );
    }
    return vfs;
  }

  Future<void> _openRemote(VfsNode node) async {
    final vfs = await _serverFor(node);
    if (vfs == null || !mounted) return;
    if (node.isDirectory) {
      await Navigator.push(
        context,
        CupertinoPageRoute(builder: (_) => DirectoryBrowserScreen(vfs: vfs, initialPath: node.path, title: node.name)),
      );
    } else {
      // Opening from Recent keeps the list still while it is looked at
      await openSingleFile(context, node, vfs, remember: _viewMode != CategoryViewMode.recent);
    }
  }

  Future<void> _showRemoteInFolder(VfsNode node) async {
    final vfs = await _serverFor(node);
    if (vfs == null || !mounted) return;
    final folder = p.posix.dirname(node.path);
    Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(vfs: vfs, initialPath: folder, title: p.posix.basename(folder)),
      ),
    );
  }

  Future<void> _openNode(VfsNode node) async {
    if (node.isRemote) {
      await _openRemote(node);
      return;
    }
    if (node.isDirectory) {
      await Navigator.push(
        context,
        CupertinoPageRoute(
          builder: (_) => DirectoryBrowserScreen(vfs: widget.localVfs, initialPath: node.path, title: node.name),
        ),
      );
      if (mounted) _refreshCategory();
      return;
    }
    // Opening from Recent keeps the list still while it is looked at
    if (_viewMode != CategoryViewMode.recent) QuickAccessService.instance.addRecent(node);
    if (node.isVideo) {
      final videoItems = _displayItems.where((e) => e.isVideo).toList();
      final index = videoItems.indexWhere((e) => e.path == node.path);
      final playbackUri = await widget.localVfs.getPlaybackUri(node.path);
      if (!mounted) return;
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => UniversalVideoPlayerScreen(
            title: node.name,
            playbackUri: playbackUri,
            playlist: videoItems.isNotEmpty ? videoItems : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.localVfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _refreshCategory(folderHint: p.dirname(node.path));
      }
    } else if (node.isImage) {
      final allImages = _displayItems.where((e) => e.isImage).toList();
      final index = allImages.indexWhere((e) => e.path == node.path);
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => ImageViewerScreen(
            images: allImages.isNotEmpty ? allImages : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.localVfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _refreshCategory(folderHint: p.dirname(node.path));
      }
    } else if (node.isAudio) {
      final audioItems = _displayItems.where((e) => e.isAudio).toList();
      final index = audioItems.indexWhere((e) => e.path == node.path);
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => UniversalAudioPlayerScreen(
            playlist: audioItems.isNotEmpty ? audioItems : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.localVfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _refreshCategory(folderHint: p.dirname(node.path));
      }
    } else if (node.isArchive) {
      await _openArchiveUnpack(node);
    } else if (!await openInBuiltInViewer(context, node) && mounted) {
      await FileOperationService.instance.openFile(context, node);
    }
  }

  Future<void> _openArchiveUnpack(VfsNode node) async {
    final outcome = await ArchiveUnpackSheet.show(
      context,
      archiveNode: node,
      sourceVfs: widget.localVfs,
      localVfs: widget.localVfs,
    );
    if (outcome != null && outcome.success && mounted) {
      setState(() {
        _isSelectionMode = false;
        _selectedPaths.clear();
      });
      _refreshCategory(folderHint: p.dirname(node.path));
    }
  }

  Future<void> _handleNodeLongPress(VfsNode node) async {
    AppFeedback.vibrateMedium();
    if ((node.isImage || node.isVideo) && !node.isRemote) {
      final isSelected = _selectedPaths.contains(node.path);
      final action = await MediaQuickPreviewModal.show(
        context,
        node: node,
        vfs: widget.localVfs,
        isSelected: isSelected,
      );
      if (!mounted || action == null) return;
      switch (action) {
        case MediaQuickPreviewAction.toggleSelect:
          setState(() {
            if (!_isSelectionMode) {
              _isSelectionMode = true;
              _selectedPaths.add(node.path);
            } else {
              _toggleSelection(node);
            }
          });
          break;
        case MediaQuickPreviewAction.openFullscreen:
          await _openNode(node);
          break;
        case MediaQuickPreviewAction.delete:
          setState(() {
            _selectedPaths.clear();
            _selectedPaths.add(node.path);
          });
          await _handleBatchDelete();
          break;
      }
      return;
    }

    setState(() {
      if (!_isSelectionMode) {
        _isSelectionMode = true;
        _selectedPaths.add(node.path);
      } else {
        _toggleSelection(node);
      }
    });
  }

  void _showSortMenu() {
    AeroSheetAction option(CategorySort sort, String label, IconData icon) => AeroSheetAction(
          icon: icon,
          label: label,
          selected: _sort == sort,
          onPressed: () {
            setState(() {
              _sort = sort;
              _sortPicked = true;
            });
            Navigator.pop(context);
          },
        );
    showCupertinoModalPopup<void>(
      context: context,
      builder: (_) => AeroActionSheet(
        title: const Text('Sort Items By'),
        closeLabel: 'Done',
        actions: [
          option(CategorySort.newToOld, 'Date: Newest First', CupertinoIcons.calendar),
          option(CategorySort.oldToNew, 'Date: Oldest First', CupertinoIcons.calendar),
          option(CategorySort.nameAsc, 'Name (A to Z)', CupertinoIcons.textformat),
          option(CategorySort.nameDesc, 'Name (Z to A)', CupertinoIcons.textformat),
          option(CategorySort.sizeDesc, 'Size: Largest First', CupertinoIcons.chart_bar),
          option(CategorySort.sizeAsc, 'Size: Smallest First', CupertinoIcons.chart_bar),
        ],
      ),
    );
  }

  List<VfsNode> get _selectedNodes {
    final Map<String, VfsNode> itemMap = {for (final e in _currentItems) e.path: e};
    final List<VfsNode> ordered = [];
    for (final p in _selectedPaths) {
      final node = itemMap[p];
      if (node != null) ordered.add(node);
    }
    return ordered;
  }

  Future<void> _openTrimScreen(VfsNode node) async {
    final changed = await Navigator.push<bool>(
      context,
      CupertinoPageRoute(
        builder: (ctx) => VideoTrimScreen(node: node, vfs: widget.localVfs),
      ),
    );
    if (changed == true && mounted) {
      setState(() {
        _selectedPaths.clear();
        _isSelectionMode = false;
      });
      _refreshCategory(folderHint: p.dirname(node.path));
      AeroToast.show(
        context,
        message: 'Video trimmed successfully',
        tone: AeroToastTone.success,
        duration: const Duration(seconds: 3),
      );
    }
  }

  Future<void> _openMergeDialog(List<VfsNode> nodes) async {
    final changed = await VideoMergeDialog.show(
      context,
      orderedVideos: nodes,
    );
    if (changed && mounted) {
      setState(() {
        _selectedPaths.clear();
        _isSelectionMode = false;
      });
      final hint = nodes.isNotEmpty ? p.dirname(nodes.first.path) : null;
      _refreshCategory(folderHint: hint);
    }
  }

  Future<void> _refreshCategory({String? folderHint}) async {
    if (widget.quickAccess) {
      _quickChanged();
      return;
    }
    final before = {for (final e in _currentItems) e.path};
    final fresh = await _readAgain(List.of(_currentItems), folderHint, widget.title);
    if (!mounted) return;

    setState(() {
      // Items removed from the list in the meantime must not come back
      final removed = before.difference({for (final e in _currentItems) e.path});
      _currentItems
        ..clear()
        ..addAll(fresh.where((e) => !removed.contains(e.path)));
      if (_selectedFolderGroup != null &&
          !_currentItems.any((e) => p.dirname(e.path) == _selectedFolderGroup!.folderPath)) {
        _selectedFolderGroup = null;
      }
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
  }

  /// [items] as they are on the storage now, plus new files of this category in [folderHint].
  static Future<List<VfsNode>> _readAgain(List<VfsNode> items, String? folderHint, String title) =>
      Isolate.run(() {
        VfsNode? read(String path, String name) {
          final stat = FileStat.statSync(path);
          if (stat.type == FileSystemEntityType.notFound) return null;
          return VfsNode(
            path: path,
            name: name,
            size: stat.size,
            isDirectory: stat.type == FileSystemEntityType.directory,
            modified: stat.modified,
          );
        }

        final known = {for (final e in items) e.path};
        final result = [for (final e in items) ?read(e.path, e.name)];
        if (folderHint != null) {
          try {
            for (final entity in Directory(folderHint).listSync(followLinks: false)) {
              if (entity is! File || known.contains(entity.path)) continue;
              final node = read(entity.path, p.basename(entity.path));
              if (node != null && LibraryFiles.belongs(title, node)) result.add(node);
            }
          } on FileSystemException catch (_) {}
        }
        return result..sort((a, b) => b.modified.compareTo(a.modified));
      });

  Future<void> _handleBatchDelete() async {
    final selected = _selectedNodes;
    if (selected.isEmpty) return;
    final moveToTrash = await askHowToDelete(context, selected, isNetwork: false);
    if (moveToTrash != null && mounted) await _executeBatchDelete(selected, moveToTrash: moveToTrash);
  }

  Future<void> _executeBatchDelete(List<VfsNode> selected, {required bool moveToTrash}) async {
    // Undo must only bring back what is deleted now
    if (moveToTrash) RecycleBinService.instance.clearRecentlyTrashed();
    final deleted = <String>{};
    for (final node in selected) {
      if (await widget.localVfs.delete(node.path, moveToTrash: moveToTrash)) deleted.add(node.path);
    }
    if (!mounted) return;
    final failed = selected.length - deleted.length;
    setState(() {
      _currentItems.removeWhere((e) => deleted.contains(e.path));
      _selectedPaths.clear();
      _isSelectionMode = false;
      if (_selectedFolderGroup != null &&
          !_currentItems.any((e) => p.dirname(e.path) == _selectedFolderGroup!.folderPath)) {
        _selectedFolderGroup = null;
      }
    });

    final failedText = failed > 0 ? ', $failed could not be deleted' : '';
    if (deleted.isEmpty) {
      AeroToast.show(
        context,
        message: failed == 1 ? 'Could not delete "${selected.first.name}"' : 'Could not delete the $failed items',
        tone: AeroToastTone.warning,
      );
    } else {
      if (moveToTrash) {
        AeroToast.show(
          context,
          message: '${deleted.length} item${deleted.length == 1 ? '' : 's'} moved to Recycle Bin$failedText',
          tone: AeroToastTone.trash,
          actionLabel: 'Undo',
          onAction: () async {
            final restored = await RecycleBinService.instance.restoreRecentlyTrashed();
            if (mounted && restored > 0) {
              AeroToast.show(
                context,
                message: 'Restored $restored item${restored == 1 ? '' : 's'}',
                tone: AeroToastTone.success,
                duration: const Duration(seconds: 2),
              );
            }
          },
        );
      } else {
        AeroToast.show(
          context,
          message: '${deleted.length} item${deleted.length == 1 ? '' : 's'} permanently deleted$failedText',
          tone: AeroToastTone.error,
        );
      }
    }
  }

  Future<void> _handleMoveToVault(List<VfsNode> nodes) async {
    if (nodes.isEmpty) return;

    if (!SafeVaultService.instance.isUnlocked) {
      final unlocked = await VaultPinDialog.show(
        context,
        mode: SafeVaultService.instance.hasPin ? VaultPinMode.unlock : VaultPinMode.setup,
      );
      if (!unlocked || !SafeVaultService.instance.isUnlocked) return;
    }

    if (!mounted) return;
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: const Text('Move to Safe Vault?'),
        content: Text(
          'Move ${nodes.length} ${nodes.length == 1 ? "file" : "files"} to Safe Vault? Files will be AES-256 encrypted and hidden from gallery and storage.',
        ),
        actions: [
          AeroDialogAction(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          AeroDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Move to Vault'),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    final success = await SafeVaultService.instance.moveToVault(nodes);
    if (mounted) {
      // Files that could not be moved are still there
      final movedPaths = {for (final n in nodes) if (!File(n.path).existsSync()) n.path};
      setState(() {
        _currentItems.removeWhere((e) => movedPaths.contains(e.path));
        _selectedPaths.clear();
        _isSelectionMode = false;
        if (_selectedFolderGroup != null &&
            !_currentItems.any((e) => p.dirname(e.path) == _selectedFolderGroup!.folderPath)) {
          _selectedFolderGroup = null;
        }
      });
      AeroToast.show(
        context,
        message: success
            ? 'Moved ${nodes.length} ${nodes.length == 1 ? "file" : "files"} to Safe Vault'
            : 'Some files could not be moved to Safe Vault',
        tone: success ? AeroToastTone.success : AeroToastTone.warning,
      );
    }
  }

  Future<void> _handleBatchTransfer({required bool isMove}) async {
    final selected = _selectedNodes;
    if (selected.isEmpty) return;

    final result = await Navigator.push<Map<String, dynamic>>(
      context,
      CupertinoPageRoute(
        builder: (_) => DestinationPickerScreen(
          actionTitle: isMove ? 'Move to' : 'Copy to',
          itemsToTransfer: selected,
          localVfs: widget.localVfs,
        ),
      ),
    );

    if (result == null || !mounted) return;

    final targetPath = (result['targetPath'] ?? result['path']) as String;
    final targetVfs = (result['targetVfs'] ?? result['vfs']) as VfsProvider;

    final resolvedItems = await FileOperationService.instance.resolveConflicts(
      context: context,
      items: selected,
      targetDirPath: targetPath,
      targetVfs: targetVfs,
      isMove: isMove,
    );

    if (resolvedItems == null || !mounted) {
      return; // Canceled by user
    }

    if (resolvedItems.isEmpty) {
      if (mounted) {
        AeroToast.show(
          context,
          message: 'Existing files skipped. Nothing to transfer.',
          tone: AeroToastTone.info,
          duration: const Duration(seconds: 2),
        );
      }
      return;
    }

    final resolvedPaths = resolvedItems.map((e) => e.path).toSet();
    setState(() {
      if (isMove) {
        _currentItems.removeWhere((e) => resolvedPaths.contains(e.path));
      }
      _selectedPaths.clear();
      _isSelectionMode = false;
    });

    AeroToast.show(
      context,
      message: '${isMove ? "Moving" : "Copying"} ${resolvedItems.length} items to ${targetVfs.displayName}...',
      tone: AeroToastTone.info,
      duration: const Duration(seconds: 3),
    );

    await TransferManagerService.instance.startTransfer(
      items: resolvedItems,
      targetDirPath: targetPath,
      targetVfs: targetVfs,
      sourceVfs: widget.localVfs,
      isMove: isMove,
    );
  }

  List<AeroAction> _actionsFor(List<VfsNode> nodes) {
    // Batch actions work on the selection, so a file's own menu selects it first
    VoidCallback onSelection(VoidCallback action) => () {
          setState(() {
            _selectedPaths
              ..clear()
              ..addAll(nodes.map((n) => n.path));
          });
          action();
        };
    final files = FileOperationService.instance;
    if (nodes.any((n) => n.isRemote)) {
      // On a server: what works from here. Everything else is in its folder.
      final single = nodes.length == 1 ? nodes.first : null;
      final favorite = QuickAccessService.instance.allFavorite(nodes);
      return [
        AeroAction(
          icon: CupertinoIcons.info_circle,
          label: 'Info',
          menuLabel: single == null ? 'Details' : (single.isVideo ? 'Video Info' : 'File Details'),
          onTap: () => files.showInfo(context, nodes),
        ),
        if (nodes.every((n) => !n.isDirectory))
          AeroAction(icon: CupertinoIcons.share, label: 'Share', onTap: () => files.shareItems(context, nodes)),
        if (single != null && !single.isDirectory)
          AeroAction(
            icon: CupertinoIcons.arrow_up_right_square,
            label: 'Open with',
            menuLabel: 'Open with...',
            onTap: () => files.openWith(context, single),
          ),
        if (single != null)
          AeroAction(
            icon: CupertinoIcons.folder,
            label: 'Folder',
            menuLabel: 'Show in Folder',
            onTap: () => _showRemoteInFolder(single),
          ),
        AeroAction(
          icon: favorite ? CupertinoIcons.heart_slash : CupertinoIcons.heart,
          label: favorite ? 'Unfavorite' : 'Favorite',
          menuLabel: favorite ? 'Remove from Favorites' : 'Add to Favorites',
          onTap: () => _toggleFavorites(nodes),
        ),
      ];
    }
    return fileActions(
      nodes: nodes,
      vaultEnabled: SafeVaultService.instance.isVaultEnabled,
      onInfo: () => files.showInfo(context, nodes),
      onShare: () => files.shareItems(context, nodes),
      onOpenWith: () => files.openWith(context, nodes.first),
      onUnpack: () => _openArchiveUnpack(nodes.first),
      onTrim: () => _openTrimScreen(nodes.first),
      onMerge: () => _openMergeDialog(nodes),
      onCopy: onSelection(() => _handleBatchTransfer(isMove: false)),
      onMove: onSelection(() => _handleBatchTransfer(isMove: true)),
      onRename: () => _promptRename(nodes.first),
      onVault: () => _handleMoveToVault(nodes.where((n) => !n.isDirectory).toList()),
      onDelete: onSelection(_handleBatchDelete),
      // The library mixes folders: these work on items from one folder
      onBatchRename: _oneFolder(nodes) == null ? null : () => _batchRename(nodes),
      onCompress: _oneFolder(nodes) == null ? null : () => _compress(nodes),
      onFavorite: () => _toggleFavorites(nodes),
      isFavorite: QuickAccessService.instance.allFavorite(nodes),
      onShowInFolder: nodes.length == 1 ? () => _showInFolder(nodes.first) : null,
    );
  }

  Future<void> _toggleFavorites(List<VfsNode> nodes) async {
    final added = await QuickAccessService.instance.toggleFavorites(nodes);
    if (!mounted) return;
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
    final what = nodes.length == 1 ? '"${nodes.first.name}"' : '${nodes.length} items';
    AeroToast.show(
      context,
      message: added ? 'Added $what to Favorites' : 'Removed $what from Favorites',
      tone: AeroToastTone.success,
    );
  }

  void _showInFolder(VfsNode node) {
    final folder = p.dirname(node.path);
    Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(vfs: widget.localVfs, initialPath: folder, title: p.basename(folder)),
      ),
    );
  }

  /// The folder all of [nodes] are in, or null if they are in several.
  String? _oneFolder(List<VfsNode> nodes) {
    if (nodes.isEmpty) return null;
    final folder = p.dirname(nodes.first.path);
    return nodes.every((n) => p.dirname(n.path) == folder) ? folder : null;
  }

  void _leaveSelection() {
    if (!mounted) return;
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
  }

  Future<void> _batchRename(List<VfsNode> nodes) async {
    final folder = _oneFolder(nodes)!;
    final chosen = nodes.map((n) => n.path).toSet();
    final ordered = _displayItems.where((n) => chosen.contains(n.path)).toList();
    List<String> others;
    try {
      others = Directory(folder).listSync().map((e) => p.basename(e.path)).toList();
    } catch (_) {
      others = const [];
    }
    if (!mounted) return;
    final renamed = await BatchRenameScreen.open(
      context,
      nodes: ordered.length == nodes.length ? ordered : nodes,
      otherNames: others,
      rename: widget.localVfs.rename,
    );
    if (!renamed) return;
    _leaveSelection();
    _refreshCategory(folderHint: folder);
  }

  Future<void> _compress(List<VfsNode> nodes) async {
    final folder = _oneFolder(nodes)!;
    final zip = await compressToZip(context, nodes, folder);
    if (zip == null) return;
    _leaveSelection();
    _refreshCategory(folderHint: folder);
  }

  void _showSingleNodeOptions(VfsNode node) {
    showActionMenu(
      context,
      title: node.name,
      message: '${_formatBytes(node.size)} • ${p.dirname(node.path)}',
      actions: _actionsFor([node]),
    );
  }

  Future<void> _promptRename(VfsNode node) async {
    final newName = await askRename(context, node);
    if (newName == null) return;
    final newPath = p.join(p.dirname(node.path), newName);
    final ok = await widget.localVfs.rename(node.path, newPath);
    if (!mounted) return;
    if (!ok) {
      AeroToast.show(
        context,
        message: 'Could not rename "${node.name}". "$newName" may already exist.',
        tone: AeroToastTone.warning,
      );
      return;
    }
    await QuickAccessService.instance.pathChanged(node.path, newPath);
    if (!mounted) return;
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
      final idx = _currentItems.indexWhere((e) => e.path == node.path);
      if (idx != -1) {
        _currentItems[idx] = VfsNode(
          path: newPath,
          name: newName,
          size: node.size,
          isDirectory: node.isDirectory,
          modified: node.modified,
        );
      }
    });
  }

  Widget _buildFallbackFolderIcon(VfsNode node) {
    Color iconColor = AppleColors.systemBlue;
    IconData iconData = CupertinoIcons.folder_fill;
    if (node.isVideo) {
      iconColor = AppleColors.catVideos;
      iconData = CupertinoIcons.play_rectangle_fill;
    } else if (node.isImage) {
      iconColor = AppleColors.catImages;
      iconData = CupertinoIcons.photo_fill;
    } else if (node.isAudio) {
      iconColor = AppleColors.catAudio;
      iconData = CupertinoIcons.music_note_2;
    } else if (node.isDocument) {
      iconColor = AppleColors.catDocs;
      iconData = CupertinoIcons.doc_text_fill;
    }
    return Container(
      color: iconColor.withValues(alpha: 0.12),
      alignment: Alignment.center,
      child: Icon(iconData, size: 36, color: iconColor),
    );
  }

  Widget _buildFolderThumbnail(MediaFolderGroup group) {
    final node = group.previewNode;
    if (node.isVideo) {
      return FutureBuilder<Uint8List?>(
        future: ThumbnailService.instance.getVideoThumbnail(node.path),
        builder: (context, snapshot) {
          if (snapshot.hasData && snapshot.data != null) {
            return Image.memory(
              snapshot.data!,
              fit: BoxFit.cover,
              width: double.infinity,
              height: double.infinity,
            );
          }
          return _buildFallbackFolderIcon(node);
        },
      );
    } else if (node.isImage) {
      return Image.file(
        File(node.path),
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (ctx, err, stack) => _buildFallbackFolderIcon(node),
      );
    }
    return _buildFallbackFolderIcon(node);
  }

  Widget _buildFolderGridCard(MediaFolderGroup folder, bool isDark) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: () => setState(() => _selectedFolderGroup = folder),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Thumbnail Preview with overlay badge
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _buildFolderThumbnail(folder),
                    // Dark bottom gradient for readability
                    Positioned(
                      bottom: 0,
                      left: 0,
                      right: 0,
                      height: 36,
                      child: Container(
                        decoration: const BoxDecoration(
                          gradient: LinearGradient(
                            colors: [Colors.transparent, Color(0x99000000)],
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                          ),
                        ),
                      ),
                    ),
                    // Top-left Folder Pill Badge
                    Positioned(
                      top: 8,
                      left: 8,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.75),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(CupertinoIcons.folder_fill, size: 11, color: AppleColors.systemBlue),
                            const SizedBox(width: 4),
                            Text(
                              '${folder.items.length}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    // Top-right video badge if applicable
                    if (folder.previewNode.isVideo)
                      Positioned(
                        top: 8,
                        right: 8,
                        child: Container(
                          padding: const EdgeInsets.all(4),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.75),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(CupertinoIcons.play_fill, size: 10, color: Colors.white),
                        ),
                      ),
                  ],
                ),
              ),
            ),

            // Folder Details
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 4, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    folder.folderName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${folder.items.length} items • ${_formatBytes(folder.totalBytes)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFolderListTile(MediaFolderGroup folder, bool isDark) {
    return AppleCard(
      onTap: () => setState(() => _selectedFolderGroup = folder),
      padding: const EdgeInsets.all(12),
      borderRadius: 14,
      child: Row(
        children: [
          // Preview Thumbnail
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: SizedBox(
              width: 58,
              height: 58,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  _buildFolderThumbnail(folder),
                  if (folder.previewNode.isVideo)
                    Center(
                      child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.65),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(CupertinoIcons.play_fill, size: 12, color: Colors.white),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 14),

          // Folder info
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  folder.folderName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${folder.items.length} items • ${_formatBytes(folder.totalBytes)}',
                  style: TextStyle(
                    fontSize: 12,
                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  folder.displayPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight,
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

  Widget _buildQuickTabs(bool isDark) {
    final quick = QuickAccessService.instance;
    Widget tab(IconData icon, String label) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 14, color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight),
              const SizedBox(width: 6),
              Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
            ],
          ),
        );
    final recentCount = _viewMode == CategoryViewMode.recent ? _currentItems.length : quick.recents.length;
    final favoriteCount = _viewMode == CategoryViewMode.favorites
        ? _currentItems.length + quick.favoriteServers.length
        : quick.favorites.length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: SizedBox(
        width: double.infinity,
        child: CupertinoSlidingSegmentedControl<CategoryViewMode>(
          key: const ValueKey('quick_tabs'),
          groupValue: _viewMode,
          backgroundColor: isDark ? const Color(0xFF1E1E20) : const Color(0xFFE5E5EA),
          thumbColor: isDark ? const Color(0xFF323236) : Colors.white,
          children: {
            CategoryViewMode.recent: tab(CupertinoIcons.clock_fill, 'Recent ($recentCount)'),
            CategoryViewMode.favorites: tab(CupertinoIcons.heart_fill, 'Favorites ($favoriteCount)'),
          },
          onValueChanged: (val) {
            if (val != null && val != _viewMode) _switchQuickTab(val);
          },
        ),
      ),
    );
  }

  /// Favorite servers, above the favorite files and folders.
  Widget _buildFavoriteServers(bool isDark) {
    final servers = QuickAccessService.instance.favoriteServers;
    if (servers.isEmpty || widget.onOpenServer == null) return const SizedBox.shrink();
    return Container(
      height: 44,
      margin: const EdgeInsets.only(bottom: 6),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: servers.length,
        separatorBuilder: (context, i) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final server = servers[i];
          return Center(
            child: Material(
              color: isDark ? AppleColors.darkElevated : AppleColors.lightElevated,
              borderRadius: BorderRadius.circular(16),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () {
                  Navigator.pop(context);
                  widget.onOpenServer!(server.target);
                },
                onLongPress: () => _serverFavoriteOptions(server),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(CupertinoIcons.archivebox_fill, size: 14, color: AppleColors.systemTeal),
                      const SizedBox(width: 6),
                      Text(
                        server.name,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _serverFavoriteOptions(Favorite server) {
    showActionMenu(
      context,
      title: server.name,
      message: 'Server',
      actions: [
        AeroAction(
          icon: CupertinoIcons.heart_slash,
          label: 'Unfavorite',
          menuLabel: 'Remove from Favorites',
          isDestructive: true,
          onTap: () => QuickAccessService.instance.removeFavorite(server),
        ),
      ],
    );
  }

  Widget _buildFolderChipsBar(bool isDark) {
    final groups = _folderGroups;
    if (groups.length <= 1) return const SizedBox.shrink();

    return Container(
      height: 44,
      margin: const EdgeInsets.only(bottom: 6),
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: groups.length + 1,
        separatorBuilder: (context, i) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final isAll = index == 0;
          final isSelected = isAll ? (_filterFolderChip == null) : (_filterFolderChip == groups[index - 1].folderPath);
          final label = isAll ? 'All (${_currentItems.length})' : '${groups[index - 1].folderName} (${groups[index - 1].items.length})';

          return Center(
            child: Material(
              color: Colors.transparent,
              borderRadius: BorderRadius.circular(16),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () {
                  setState(() {
                    _filterFolderChip = isAll ? null : groups[index - 1].folderPath;
                  });
                },
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  decoration: BoxDecoration(
                    color: isSelected
                        ? (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight)
                        : (isDark ? AppleColors.darkElevated : AppleColors.lightElevated),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: isSelected
                          ? Colors.transparent
                          : (isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke),
                      width: 0.5,
                    ),
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: isSelected ? FontWeight.w600 : FontWeight.w400,
                      color: isSelected ? Colors.white : (isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final displayedItems = _displayItems;
    final folderGroups = _folderGroups;

    final isViewingFolderDetail = _selectedFolderGroup != null;
    final isFolderMode = _viewMode == CategoryViewMode.folders && !isViewingFolderDetail;

    return PopScope(
      canPop: !_isSelectionMode && !isViewingFolderDetail,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_isSelectionMode) {
          setState(() {
            _isSelectionMode = false;
            _selectedPaths.clear();
          });
          return;
        }
        if (isViewingFolderDetail) {
          setState(() => _selectedFolderGroup = null);
          return;
        }
      },
      child: Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        appBar: AppBar(
          title: Text(
            _isSelectionMode
                ? '${_selectedPaths.length} Selected'
                : isViewingFolderDetail
                    ? '${_selectedFolderGroup!.folderName} (${displayedItems.length})'
                    : isFolderMode
                        ? '${widget.title} (${folderGroups.length} folders)'
                        : '${widget.title} (${displayedItems.length})',
          ),
          leading: _isSelectionMode
              ? IconButton(
                  icon: const Icon(CupertinoIcons.xmark),
                  onPressed: () => setState(() {
                    _isSelectionMode = false;
                    _selectedPaths.clear();
                  }),
                )
              : isViewingFolderDetail
                  ? IconButton(
                      icon: const Icon(CupertinoIcons.back),
                      tooltip: 'Back to Folders',
                      onPressed: () => setState(() => _selectedFolderGroup = null),
                    )
                  : null,
          actions: [
            if (_isSelectionMode) ...[
              TextButton(
                onPressed: _selectAll,
                child: Text(
                  _selectedPaths.length == displayedItems.length ? 'Deselect All' : 'Select All',
                  style: TextStyle(
                    color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ] else ...[
              IconButton(
                icon: Icon(_showSearch ? CupertinoIcons.search_circle_fill : CupertinoIcons.search),
                onPressed: () => setState(() => _showSearch = !_showSearch),
              ),
              IconButton(
                icon: Icon(_isGrid ? CupertinoIcons.list_bullet : CupertinoIcons.square_grid_2x2),
                onPressed: () {
                  final next = !_isGrid;
                  setState(() => _isGrid = next);
                  SettingsService.instance.setGridView(next);
                },
              ),
              IconButton(
                icon: const Icon(CupertinoIcons.sort_down),
                onPressed: _showSortMenu,
              ),
              if (!isFolderMode)
                IconButton(
                  icon: const Icon(CupertinoIcons.checkmark_circle),
                  tooltip: 'Select items',
                  onPressed: () => setState(() => _isSelectionMode = true),
                ),
            ],
          ],
        ),
        body: Column(
          children: [
            // Search field
            if (_showSearch && !_isSelectionMode)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: CupertinoSearchTextField(
                  style: TextStyle(color: isDark ? Colors.white : Colors.black),
                  onChanged: (val) => setState(() => _searchQuery = val),
                ),
              ),

            if (widget.quickAccess && !_isSelectionMode) _buildQuickTabs(isDark),

            if (widget.quickAccess && _viewMode == CategoryViewMode.favorites && !_isSelectionMode)
              _buildFavoriteServers(isDark),

            // Top Mode Switcher (Folders vs All Files) when not inside a folder detail
            if (!widget.quickAccess && !isViewingFolderDetail && !_isSelectionMode)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
                child: SizedBox(
                  width: double.infinity,
                  child: CupertinoSlidingSegmentedControl<CategoryViewMode>(
                    groupValue: _viewMode,
                    backgroundColor: isDark ? const Color(0xFF1E1E20) : const Color(0xFFE5E5EA),
                    thumbColor: isDark ? const Color(0xFF323236) : Colors.white,
                    children: {
                      CategoryViewMode.folders: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              CupertinoIcons.folder_fill,
                              size: 14,
                              color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Folders (${folderGroups.length})',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                      CategoryViewMode.allFiles: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              CupertinoIcons.square_grid_2x2,
                              size: 14,
                              color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'All Files (${_currentItems.length})',
                              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                            ),
                          ],
                        ),
                      ),
                    },
                    onValueChanged: (val) {
                      if (val != null) setState(() => _viewMode = val);
                    },
                  ),
                ),
              ),

            // Filter chips bar in All Files mode
            if (!isViewingFolderDetail && _viewMode == CategoryViewMode.allFiles && !_isSelectionMode)
              _buildFolderChipsBar(isDark),

            // Main Content Area
            Expanded(
              child: isFolderMode
                  // FOLDERS VIEW (Cx File Explorer style)
                  ? (folderGroups.isEmpty
                      ? Center(
                          child: Text(
                            'No folders found',
                            style: TextStyle(
                              color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                            ),
                          ),
                        )
                      : _isGrid
                          ? GridView.builder(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 220,
                                childAspectRatio: 0.86,
                                crossAxisSpacing: 12,
                                mainAxisSpacing: 12,
                              ),
                              itemCount: folderGroups.length,
                              itemBuilder: (context, index) {
                                return _buildFolderGridCard(folderGroups[index], isDark);
                              },
                            )
                          : ListView.separated(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                              itemCount: folderGroups.length,
                              separatorBuilder: (context, i) => const SizedBox(height: 10),
                              itemBuilder: (context, index) {
                                return _buildFolderListTile(folderGroups[index], isDark);
                              },
                            ))
                  // FILES VIEW (Inside a folder OR in All Files view)
                  : (displayedItems.isEmpty
                      ? Center(
                          child: Text(
                            _viewMode == CategoryViewMode.recent
                                ? 'Files you open show up here'
                                : _viewMode == CategoryViewMode.favorites
                                    ? 'Tap the heart on a file or folder to add it here'
                                    : 'No files found',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                            ),
                          ),
                        )
                      : _isGrid
                          ? GridView.builder(
                              padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                                maxCrossAxisExtent: 130,
                                childAspectRatio: 0.82,
                                crossAxisSpacing: 12,
                                mainAxisSpacing: 12,
                              ),
                              itemCount: displayedItems.length,
                              itemBuilder: (context, index) {
                                final node = displayedItems[index];
                                final isSelected = _selectedPaths.contains(node.path);

                                return FileTile(
                                  node: node,
                                  isGrid: true,
                                  isSelectable: _isSelectionMode,
                                  isSelected: isSelected,
                                  vfs: widget.localVfs,
                                  onTap: () => _handleNodeTap(node),
                                  onLongPress: () => _handleNodeLongPress(node),
                                );
                              },
                            )
                          : ListView.builder(
                              padding: const EdgeInsets.only(bottom: 24),
                              itemCount: displayedItems.length,
                              itemBuilder: (context, index) {
                                final node = displayedItems[index];
                                final isSelected = _selectedPaths.contains(node.path);

                                return FileTile(
                                  node: node,
                                  isGrid: false,
                                  isSelectable: _isSelectionMode,
                                  isSelected: isSelected,
                                  vfs: widget.localVfs,
                                  onTap: () => _handleNodeTap(node),
                                  onLongPress: () => _handleNodeLongPress(node),
                                  onMenuPressed: () => _showSingleNodeOptions(node),
                                );
                              },
                            )),
            ),

            // Multi-Select Bottom Action Toolbar
            if (_isSelectionMode)
              AeroSelectionBar(
                title: '${_selectedNodes.length} selected',
                actions: _actionsFor(_selectedNodes),
              ),
          ],
        ),
      ),
    );
  }

}

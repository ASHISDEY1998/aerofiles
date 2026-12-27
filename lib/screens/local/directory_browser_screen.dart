import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../../widgets/active_page.dart';
import '../../services/folder_tools_service.dart';
import '../../services/offline_service.dart';
import '../player/image_tools_screen.dart';
import 'folder_size_screen.dart';
import 'offline_sync.dart';
import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/security/encrypted_folder_service.dart';
import '../../services/security/encrypted_folder_vfs.dart';
import '../../services/security/safe_vault_service.dart';
import '../../services/settings_service.dart';
import '../../services/transfer_manager_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/remote_files.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../services/feedback_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/breadcrumb_bar.dart';
import '../../widgets/file_tile.dart';
import '../../widgets/motion.dart';
import '../../widgets/skeleton_list.dart';
import '../../widgets/media_quick_preview_modal.dart';
import '../common/archive_unpack_dialog.dart';
import '../common/destination_picker_screen.dart';
import '../common/save_to_server.dart';
import '../player/image_viewer_screen.dart';
import '../player/universal_audio_player_screen.dart';
import '../player/universal_video_player_screen.dart';
import '../player/video_merge_dialog.dart';
import '../player/video_trim_screen.dart';
import '../security/vault_pin_dialog.dart';
import '../security/encrypted_folder_dialogs.dart';
import '../security/encrypted_folder_unlock.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/file_prompts.dart';
import '../../widgets/aero_selection_bar.dart';
import '../../widgets/compress_dialog.dart';
import '../../services/quick_access_service.dart';
import '../common/batch_rename_screen.dart';
import '../viewer/file_opener.dart';
import 'split_browser_screen.dart';

enum SortBy { name, date, size, type }

class _CategoryFilterSpec {
  final FileCategory? category;
  final String label;
  final IconData icon;

  const _CategoryFilterSpec(this.category, this.label, this.icon);
}

class DirectoryBrowserScreen extends StatefulWidget {
  final VfsProvider vfs;
  final String initialPath;
  final String title;

  /// False inside the split view, which already shows two folders.
  final bool showSplitButton;

  /// Called when this pane is closed from its own back button at the top folder (split view).
  final VoidCallback? onClose;

  /// Gets this pane's folder whenever it changes (split view).
  final ValueNotifier<String>? pathOut;

  /// The other pane of the split view, for Copy and Move to Other Side.
  final ({VfsProvider vfs, ValueNotifier<String> path})? otherSide;

  const DirectoryBrowserScreen({
    super.key,
    required this.vfs,
    required this.initialPath,
    this.title = 'Files',
    this.showSplitButton = true,
    this.onClose,
    this.pathOut,
    this.otherSide,
  });

  /// Applies hidden-file, category, and search query filters cleanly.
  static List<VfsNode> applyFilters(
    List<VfsNode> items, {
    required bool showHiddenFiles,
    FileCategory? categoryFilter,
    String searchQuery = '',
  }) {
    Iterable<VfsNode> result = items;
    if (!showHiddenFiles) {
      result = result.where((e) => !e.name.startsWith('.'));
    }
    if (categoryFilter != null) {
      result = result.where((e) => !e.isDirectory && e.category == categoryFilter);
    }
    if (searchQuery.isNotEmpty) {
      final q = searchQuery.toLowerCase();
      result = result.where((e) => e.name.toLowerCase().contains(q));
    }
    return result.toList();
  }

  @override
  State<DirectoryBrowserScreen> createState() => _DirectoryBrowserScreenState();
}

class _DirectoryBrowserScreenState extends State<DirectoryBrowserScreen> {
  late String _currentPath;
  List<VfsNode> _items = [];
  // When the current list's items were set — drives the staggered entrance animation.
  DateTime _listEpoch = DateTime.now();
  bool _isLoading = true;
  // True while the current folder is an encrypted one waiting to be unlocked.
  bool _lockedHere = false;
  late bool _isGrid;
  String _searchQuery = '';
  bool _showSearch = false;
  // The order picked last time, in every folder
  SortBy _sortBy = SortBy.values.where((b) => b.name == SettingsService.instance.folderSort).firstOrNull ?? SortBy.name;
  bool _sortAscending = SettingsService.instance.folderSortAscending;
  FileCategory? _selectedCategoryFilter;

  static const List<_CategoryFilterSpec> _categorySpecs = [
    _CategoryFilterSpec(null, 'All', CupertinoIcons.square_grid_2x2_fill),
    _CategoryFilterSpec(FileCategory.video, 'Videos', CupertinoIcons.play_rectangle_fill),
    _CategoryFilterSpec(FileCategory.image, 'Photos', CupertinoIcons.photo_fill),
    _CategoryFilterSpec(FileCategory.archive, 'ZIP', CupertinoIcons.archivebox_fill),
    _CategoryFilterSpec(FileCategory.document, 'Docs', CupertinoIcons.doc_text_fill),
    _CategoryFilterSpec(FileCategory.audio, 'Audio', CupertinoIcons.music_note),
  ];

  // Multi-select state
  bool _isSelectionMode = false;
  final Set<String> _selectedPaths = {};

  // Subfolder navigation history
  final List<String> _navigationHistory = [];
  String? _errorMessage;
  dynamic _transferSub;
  StreamSubscription<BinChange>? _binSub;
  AppLifecycleListener? _lifecycle;
  bool _isReloading = false;
  bool _reloadAgain = false;
  int _lastLoad = 0;
  bool _isDeleting = false;

  @override
  void initState() {
    super.initState();
    _isGrid = SettingsService.instance.isGridView;
    _currentPath = widget.initialPath;
    _transferSub = TransferManagerService.instance.onTransferFinished.listen((_) {
      if (mounted) _loadDirectory();
    });
    if (widget.vfs is LocalVfs) {
      _binSub = RecycleBinService.instance.onChanged.listen((change) {
        // Restoring can also bring back the folder the file was in
        if (!_isDeleting && change.paths.any((path) => p.isWithin(_currentPath, path))) {
          _reloadQuietly();
        }
      });
      // Other apps may have saved files here
      _lifecycle = AppLifecycleListener(onResume: _reloadQuietly);
    }
    _loadDirectory();
  }

  @override
  void dispose() {
    // Leaving an encrypted folder re-locks it (unless the user chose to hold it open), so re-entering
    // asks for the fingerprint/password again. A vault is exactly one screen, so this fires on exit.
    final vfs = widget.vfs;
    if (vfs is EncryptedFolderVfs && SettingsService.instance.lockEncryptedOnExit) {
      EncryptedFolderService.instance.lockSession(vfs.inner, vfs.innerRoot);
    }
    _transferSub?.cancel();
    _binSub?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  /// Many changes in a row take one or two reloads, not one each.
  Future<void> _reloadQuietly() async {
    _reloadAgain = true;
    if (_isReloading) return;
    _isReloading = true;
    while (_reloadAgain && mounted) {
      _reloadAgain = false;
      await _loadDirectory(quiet: true);
    }
    _isReloading = false;
  }

  /// With [quiet], what is on screen stays until the new list is there. [preloaded] skips the
  /// listing call when the caller already has it (e.g. from the encryption peek).
  Future<void> _loadDirectory({bool quiet = false, List<VfsNode>? preloaded}) async {
    // Only the latest load counts: an earlier one may be for another folder, or out of date
    final load = ++_lastLoad;
    widget.pathOut?.value = _currentPath;
    if (!quiet) {
      setState(() {
        _isLoading = true;
        _errorMessage = null;
      });
    }
    try {
      final list = preloaded ?? await widget.vfs.listDirectory(_currentPath);
      // A folder with the vault marker is encrypted: never show its scrambled contents — unlock it.
      if (widget.vfs is! EncryptedFolderVfs && EncryptedFolderService.instance.listingIsEncrypted(list)) {
        if (mounted && load == _lastLoad) {
          setState(() {
            _items = [];
            _errorMessage = null;
            _isLoading = false;
            _lockedHere = true;
          });
          unawaited(_unlockHere());
        }
        return;
      }
      if (mounted && load == _lastLoad) {
        setState(() {
          _lockedHere = false;
          _items = list;
          _listEpoch = DateTime.now();
          if (_selectedPaths.isNotEmpty) {
            _selectedPaths.retainAll({for (final e in list) e.path});
            if (_selectedPaths.isEmpty) _isSelectionMode = false;
          }
          _errorMessage = null;
          _isLoading = false;
        });
      }
    } catch (e) {
      if (mounted && load == _lastLoad) {
        setState(() {
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
          _items = [];
          _isLoading = false;
        });
      }
    }
  }

  void _navigateTo(String path, {bool recordHistory = true, List<VfsNode>? preloaded}) {
    if (recordHistory && _currentPath != path) {
      _navigationHistory.add(_currentPath);
    }
    setState(() {
      _currentPath = path;
      _searchQuery = '';
      _showSearch = false;
      _selectedCategoryFilter = null;
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
    _loadDirectory(preloaded: preloaded);
  }

  // ---- encrypted folders ----

  /// Opening a folder: peek once to see if it is encrypted. If so, unlock and open the decrypted
  /// view; otherwise navigate normally, reusing the listing we just fetched (no extra round trip).
  Future<void> _enterFolder(VfsNode node) async {
    if (widget.vfs is EncryptedFolderVfs) {
      _navigateTo(node.path, recordHistory: true); // already inside a vault; no nested vaults
      return;
    }
    List<VfsNode> peek;
    try {
      peek = await widget.vfs.listDirectory(node.path);
    } catch (_) {
      _navigateTo(node.path, recordHistory: true); // let the normal path surface the error
      return;
    }
    if (!mounted) return;
    if (EncryptedFolderService.instance.listingIsEncrypted(peek)) {
      await _openEncryptedFolder(node.path, node.name.isEmpty ? widget.title : node.name);
    } else {
      _navigateTo(node.path, recordHistory: true, preloaded: peek);
    }
  }

  Future<void> _openEncryptedFolder(String path, String label) async {
    final vfs = await _unlockFolder(path, label);
    if (vfs == null || !mounted) return;
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(vfs: vfs, initialPath: '', title: label, showSplitButton: false),
      ),
    );
  }

  /// When the browser lands directly on an encrypted folder (e.g. a favourite): unlock and push the
  /// decrypted view; on cancel, step back out so the scrambled names are never shown.
  Future<void> _unlockHere() async {
    final label = p.basename(_currentPath).isEmpty ? widget.title : p.basename(_currentPath);
    final vfs = await _unlockFolder(_currentPath, label);
    if (!mounted) return;
    if (vfs == null) {
      if (_navigateUp()) await Navigator.maybePop(context);
      return;
    }
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(vfs: vfs, initialPath: '', title: label, showSplitButton: false),
      ),
    );
    if (!mounted) return;
    if (_navigateUp()) await Navigator.maybePop(context);
  }

  /// Session cache → fingerprint (if remembered) → password → recovery code. Returns an open vault,
  /// or null if cancelled / failed. Shared with the destination picker so both write through the
  /// encrypting layer.
  Future<VfsProvider?> _unlockFolder(String path, String label) =>
      unlockEncryptedFolder(context, widget.vfs, path, label);

  Future<void> _offerRemember(String path, String label) =>
      offerRememberEncrypted(context, widget.vfs, path);

  /// Turns the current folder into an encrypted one.
  /// Security menu for an open encrypted folder: change password, set/change a decoy password, or
  /// lock it now. A decoy view only offers "Lock Now" (its session has no real key).
  Future<void> _showVaultOptions() async {
    final vfs = widget.vfs;
    if (vfs is! EncryptedFolderVfs) return;
    final isDecoy = vfs.isDecoy;
    final hasDecoy = isDecoy ? false : await EncryptedFolderService.instance.hasDecoy(vfs.inner, vfs.innerRoot);
    if (!mounted) return;
    showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Folder Security'),
        closeLabel: 'Cancel',
        actions: [
          if (!isDecoy)
            AeroSheetAction(
              icon: CupertinoIcons.lock,
              label: 'Change Password',
              onPressed: () {
                Navigator.pop(ctx);
                _changeVaultPassword(vfs);
              },
            ),
          if (!isDecoy)
            AeroSheetAction(
              icon: CupertinoIcons.eye_slash,
              label: hasDecoy ? 'Change Decoy Password' : 'Set Decoy Password',
              onPressed: () {
                Navigator.pop(ctx);
                _setVaultDecoy(vfs);
              },
            ),
          AeroSheetAction(
            icon: CupertinoIcons.lock_fill,
            label: 'Lock Now',
            onPressed: () {
              Navigator.pop(ctx);
              EncryptedFolderService.instance.lockSession(vfs.inner, vfs.innerRoot);
              if (mounted) Navigator.pop(context); // leave the vault; it asks again next time
            },
          ),
        ],
      ),
    );
  }

  Future<void> _changeVaultPassword(EncryptedFolderVfs vfs) async {
    final pw = await promptChangePassword(context);
    if (pw == null || !mounted) return;
    final ok = await EncryptedFolderService.instance.changePassword(vfs.inner, vfs.innerRoot, pw);
    if (mounted) _showNotice(ok ? 'Password changed.' : 'Could not change the password.');
  }

  Future<void> _setVaultDecoy(EncryptedFolderVfs vfs) async {
    final pw = await promptDecoyPassword(context);
    if (pw == null || !mounted) return;
    final ok = await EncryptedFolderService.instance.setDecoyPassword(vfs.inner, vfs.innerRoot, pw);
    if (mounted) {
      _showNotice(ok ? 'Decoy password set. Entering it opens an empty folder.' : 'Could not set the decoy password.');
    }
  }

  /// Encrypts the non-encrypted ("foreign") files already in this encrypted folder, in place.
  Future<void> _encryptExistingHere() async {
    final vfs = widget.vfs;
    if (vfs is! EncryptedFolderVfs) return;
    final total = vfs.lastForeignCount;
    final progress = ValueNotifier<int>(0);
    showCupertinoDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => ValueListenableBuilder<int>(
        valueListenable: progress,
        builder: (_, done, _) => AeroDialog(
          title: const Text('Encrypting Files'),
          content: Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CupertinoActivityIndicator(),
                const SizedBox(height: 10),
                Text('$done of $total…', style: const TextStyle(fontSize: 13)),
              ],
            ),
          ),
        ),
      ),
    );
    var encrypted = 0;
    try {
      encrypted = await vfs.encryptExistingFiles(onProgress: (d, _) => progress.value = d);
    } catch (_) {
      // fall through to the notice below
    }
    progress.dispose();
    if (!mounted) return;
    Navigator.pop(context); // close the progress dialog
    _showNotice(encrypted > 0
        ? 'Encrypted $encrypted file(s). They are now protected.'
        : 'Could not encrypt those files — try from a computer instead.');
    await _loadDirectory();
  }

  Future<void> _encryptCurrentFolder() async {
    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }
    // Don't nest: if a subfolder here is already encrypted, wrapping this folder would hide that
    // vault (it would become a "foreign" item) and stack one encryption on top of another.
    final svc = EncryptedFolderService.instance;
    for (final d in _items.where((e) => e.isDirectory)) {
      List<VfsNode> sub;
      try {
        sub = await widget.vfs.listDirectory(d.path);
      } catch (_) {
        continue;
      }
      if (!mounted) return;
      if (svc.listingIsEncrypted(sub)) {
        await showCupertinoDialog<void>(
          context: context,
          builder: (ctx) => AeroDialog(
            title: const Text('Already Encrypted Inside'),
            content: Text(
              '“${d.name}” inside this folder is already an encrypted folder. Encrypting this level '
              'would hide it and stack two layers of encryption. Open “${d.name}” directly instead.',
              style: const TextStyle(fontSize: 13),
            ),
            actions: [
              AeroDialogAction(child: const Text('OK'), isDefaultAction: true, onPressed: () => Navigator.pop(ctx)),
            ],
          ),
        );
        return;
      }
    }
    final label = p.basename(_currentPath).isEmpty ? widget.title : p.basename(_currentPath);
    final hasExisting = _items.any((e) => !e.name.startsWith('.'));
    if (hasExisting) {
      final proceed = await showCupertinoDialog<bool>(
        context: context,
        builder: (ctx) => AeroDialog(
          title: const Text('Folder Not Empty'),
          content: const Text(
            'Files already in this folder will NOT be encrypted, and they will be hidden while the '
            'folder is locked. To keep them, move them somewhere else first, or add them again after '
            'encrypting. Encrypt this folder anyway?',
            style: TextStyle(fontSize: 13),
          ),
          actions: [
            AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(ctx, false)),
            AeroDialogAction(child: const Text('Encrypt'), isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, true)),
          ],
        ),
      );
      if (proceed != true || !mounted) return;
    }
    final pw = await promptNewEncryptionPassword(context, folderName: label);
    if (pw == null || !mounted) return;
    final res = await EncryptedFolderService.instance.create(widget.vfs, _currentPath, pw, label: label);
    if (res == null) {
      if (mounted) _showNotice('Could not set up encryption in this folder.');
      return;
    }
    if (!mounted) return;
    await showEncryptedRecoveryCode(context, res.recoveryCode);
    if (mounted) await _offerRemember(_currentPath, label);
    if (!mounted) return;
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(vfs: res.vfs, initialPath: '', title: label, showSplitButton: false),
      ),
    );
    if (mounted) _loadDirectory();
  }

  bool _navigateUp() {
    if (_isSelectionMode) {
      setState(() {
        _isSelectionMode = false;
        _selectedPaths.clear();
      });
      return false;
    }

    if (_navigationHistory.isNotEmpty) {
      final previousPath = _navigationHistory.removeLast();
      _navigateTo(previousPath, recordHistory: false);
      return false;
    }

    final root = widget.initialPath;
    if (_currentPath != root &&
        _currentPath.isNotEmpty &&
        _currentPath != '/' &&
        _currentPath != widget.vfs.rootPath) {
      final parent = p.posix.dirname(_currentPath);
      final isSlashRoot = root == '/' || widget.vfs.rootPath == '/';
      final normalizedParent = (parent == '.' || parent == '/')
          ? (isSlashRoot ? '/' : '')
          : parent;
      _navigateTo(normalizedParent, recordHistory: false);
      return false;
    }

    return true; // Reached root, can exit screen
  }

  List<VfsNode> get _filteredAndSortedItems {
    final result = DirectoryBrowserScreen.applyFilters(
      _items,
      showHiddenFiles: SettingsService.instance.showHiddenFiles,
      categoryFilter: _selectedCategoryFilter,
      searchQuery: _searchQuery,
    );

    result.sort((a, b) {
      if (a.isDirectory && !b.isDirectory) return -1;
      if (!a.isDirectory && b.isDirectory) return 1;

      int comp = 0;
      switch (_sortBy) {
        case SortBy.name:
          comp = a.name.toLowerCase().compareTo(b.name.toLowerCase());
          break;
        case SortBy.date:
          comp = a.modified.compareTo(b.modified);
          break;
        case SortBy.size:
          comp = a.size.compareTo(b.size);
          break;
        case SortBy.type:
          comp = a.extension.compareTo(b.extension);
          break;
      }
      return _sortAscending ? comp : -comp;
    });

    return result;
  }

  void _toggleSelection(VfsNode node) {
    AppFeedback.select();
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
    final displayed = _filteredAndSortedItems;
    setState(() {
      if (_selectedPaths.length == displayed.length) {
        _selectedPaths.clear();
        _isSelectionMode = false;
      } else {
        _selectedPaths.addAll(displayed.map((e) => e.path));
      }
    });
  }

  List<VfsNode> get _selectedNodes {
    final Map<String, VfsNode> itemMap = {for (final e in _items) e.path: e};
    final List<VfsNode> ordered = [];
    for (final p in _selectedPaths) {
      final node = itemMap[p];
      if (node != null) ordered.add(node);
    }
    return ordered;
  }

  /// Gets server files onto this phone for an editor. Null if that did not happen.
  Future<List<VfsNode>?> _localCopiesForEdit(List<VfsNode> nodes) async {
    if (nodes.every((n) => !n.isRemote)) return nodes;
    if (_isReadOnly) {
      _showReadOnlyAlert();
      return null;
    }
    final files = await RemoteFiles.instance.fetch(context, nodes, vfs: widget.vfs);
    if (files == null || files.length != nodes.length) return null;
    return [for (var i = 0; i < nodes.length; i++) RemoteFiles.localNode(nodes[i], files[i])];
  }

  Future<void> _saveToServer(String localPath) async {
    if (await saveToServer(context, localPath, widget.vfs, _currentPath) && mounted) _loadDirectory();
  }

  Future<void> _openTrimScreen(VfsNode node) async {
    final onServer = node.isRemote;
    final local = await _localCopiesForEdit([node]);
    if (local == null || !mounted) return;
    String? saved;
    final changed = await Navigator.push<bool>(
      context,
      CupertinoPageRoute(
        builder: (ctx) => VideoTrimScreen(
          node: local.single,
          vfs: onServer ? LocalVfs() : widget.vfs,
          allowReplace: !onServer,
          onSaved: (path) => saved = path,
        ),
      ),
    );
    if (onServer) {
      _leaveSelection();
      if (changed == true && saved != null) await _saveToServer(saved!);
      return;
    }
    if (changed == true && mounted) {
      setState(() {
        _selectedPaths.clear();
        _isSelectionMode = false;
      });
      await _loadDirectory();
      if (mounted) {
        AeroToast.show(
          context,
          message: 'Video trimmed successfully',
          tone: AeroToastTone.success,
        );
      }
    }
  }

  Future<void> _openMergeDialog(List<VfsNode> nodes) async {
    final onServer = nodes.any((n) => n.isRemote);
    final local = await _localCopiesForEdit(nodes);
    if (local == null || !mounted) return;
    String? saved;
    final changed = await VideoMergeDialog.show(
      context,
      orderedVideos: local,
      allowReplace: !onServer,
      onSaved: onServer ? (path) => saved = path : null,
    );
    if (onServer) {
      _leaveSelection();
      if (changed && saved != null) await _saveToServer(saved!);
      return;
    }
    if (changed && mounted) {
      setState(() {
        _selectedPaths.clear();
        _isSelectionMode = false;
      });
      await _loadDirectory();
    }
  }

  bool _opening = false;

  void _handleNodeTap(VfsNode node) async {
    if (_isSelectionMode) {
      _toggleSelection(node);
      return;
    }
    if (_opening) return; // ignore repeat taps while a file is being prepared/opened
    _opening = true;
    try {
      await _openNode(node);
    } finally {
      _opening = false;
    }
  }

  /// Resolves a playback URI, showing a "Decrypting…" dialog for encrypted media (which must be
  /// downloaded and decrypted first, and can take a while for large videos). Returns null on failure.
  Future<String?> _resolvePlaybackUri(VfsNode node) async {
    final vfs = widget.vfs;
    if (vfs is! EncryptedFolderVfs) {
      try {
        return await vfs.getPlaybackUri(node.path);
      } catch (_) {
        if (mounted) _showNotice('Could not open this file.');
        return null;
      }
    }
    var open = true;
    showCupertinoDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AeroDialog(
        title: const Text('Decrypting'),
        content: Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CupertinoActivityIndicator(),
              const SizedBox(height: 10),
              Text(
                'Preparing “${node.name}” — large files take a moment.',
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
    String? uri;
    try {
      uri = await vfs.getPlaybackUri(node.path);
    } catch (_) {
      uri = null;
    }
    if (mounted && open) {
      open = false;
      Navigator.pop(context); // close the decrypting dialog
    }
    if (uri == null && mounted) _showNotice('Could not decrypt this file.');
    return uri;
  }

  Future<void> _openNode(VfsNode node) async {
    if (!node.isDirectory) QuickAccessService.instance.addRecent(node);
    if (node.isDirectory) {
      await _enterFolder(node);
    } else if (node.isVideo) {
      final videoItems = _filteredAndSortedItems.where((e) => e.isVideo).toList();
      final index = videoItems.indexWhere((e) => e.path == node.path);
      final playbackUri = await _resolvePlaybackUri(node);
      if (playbackUri == null || !mounted) return;
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => UniversalVideoPlayerScreen(
            title: node.name,
            playbackUri: playbackUri,
            playlist: videoItems.isNotEmpty ? videoItems : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.vfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _loadDirectory();
      }
    } else if (node.isImage) {
      final allImages = _filteredAndSortedItems.where((e) => e.isImage).toList();
      final index = allImages.indexWhere((e) => e.path == node.path);
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => ImageViewerScreen(
            images: allImages.isNotEmpty ? allImages : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.vfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _loadDirectory();
      }
    } else if (node.isAudio) {
      final audioItems = _filteredAndSortedItems.where((e) => e.isAudio).toList();
      final index = audioItems.indexWhere((e) => e.path == node.path);
      final deleted = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => UniversalAudioPlayerScreen(
            playlist: audioItems.isNotEmpty ? audioItems : [node],
            initialIndex: index != -1 ? index : 0,
            vfs: widget.vfs,
          ),
        ),
      );
      if (deleted == true && mounted) {
        _loadDirectory();
      }
    } else if (node.isArchive) {
      await _openArchiveUnpack(node);
    } else if (!await openInBuiltInViewer(context, node, vfs: widget.vfs) && mounted) {
      await FileOperationService.instance.openFile(context, node, vfs: widget.vfs);
    }
  }

  Future<void> _openArchiveUnpack(VfsNode node) async {
    final localVfs = widget.vfs is LocalVfs ? (widget.vfs as LocalVfs) : LocalVfs();
    final outcome = await ArchiveUnpackSheet.show(
      context,
      archiveNode: node,
      sourceVfs: widget.vfs,
      localVfs: localVfs,
    );
    if (outcome != null && outcome.success && mounted) {
      setState(() {
        _isSelectionMode = false;
        _selectedPaths.clear();
      });
      if (outcome.openTargetFolder &&
          outcome.outputPath.isNotEmpty &&
          (outcome.outputVfs == null ||
              outcome.outputVfs.runtimeType == widget.vfs.runtimeType)) {
        _navigateTo(outcome.outputPath, recordHistory: true);
      } else {
        await _loadDirectory();
      }
    }
  }

  Future<void> _handleNodeLongPress(VfsNode node) async {
    AppFeedback.select();
    if (node.isImage || node.isVideo) {
      final isSelected = _selectedPaths.contains(node.path);
      final action = await MediaQuickPreviewModal.show(
        context,
        node: node,
        vfs: widget.vfs,
        isSelected: isSelected,
        readOnly: _isReadOnly,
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
    AeroSheetAction option(SortBy by, String label, IconData icon) => AeroSheetAction(
          icon: icon,
          label: label,
          selected: _sortBy == by,
          onPressed: () {
            setState(() => _sortBy = by);
            SettingsService.instance.setFolderSort(_sortBy.name, _sortAscending);
            Navigator.pop(context);
          },
        );
    final showHidden = SettingsService.instance.showHiddenFiles;
    showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Sort Items By'),
        closeLabel: 'Done',
        actions: [
          option(SortBy.name, 'Name', CupertinoIcons.textformat),
          option(SortBy.date, 'Date Modified', CupertinoIcons.calendar),
          option(SortBy.size, 'Size', CupertinoIcons.chart_bar),
          option(SortBy.type, 'Type', CupertinoIcons.square_grid_2x2),
          AeroSheetAction(
            icon: _sortAscending ? CupertinoIcons.arrow_up : CupertinoIcons.arrow_down,
            label: _sortAscending ? 'Order: Ascending' : 'Order: Descending',
            onPressed: () {
              setState(() => _sortAscending = !_sortAscending);
              SettingsService.instance.setFolderSort(_sortBy.name, _sortAscending);
              Navigator.pop(ctx);
            },
          ),
          AeroSheetAction(
            icon: showHidden ? CupertinoIcons.eye_slash : CupertinoIcons.eye,
            label: showHidden ? 'Hide Hidden Files' : 'Show Hidden Files & Folders',
            onPressed: () {
              Navigator.pop(ctx);
              SettingsService.instance.setShowHiddenFiles(!showHidden);
              setState(() {});
            },
          ),
        ],
      ),
    );
  }

  /// AeroLink folders whose owner did not allow changes, and the list of shared folders itself.
  bool get _isReadOnly {
    final vfs = widget.vfs;
    return vfs is AeroLinkVfs && !vfs.canWrite(_currentPath);
  }

  bool get _isNetwork => widget.vfs is! LocalVfs;

  void _showNotice(String message) {
    if (mounted) AeroToast.show(context, message: message, tone: AeroToastTone.warning);
  }

  void _showReadOnlyAlert() {
    _showNotice('This shared folder is view-only. Its owner can allow changes in AeroLink settings.');
  }

  Future<void> _showCreateFolderDialog() async {
    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }
    final name = await askFolderName(context);
    if (name == null) return;
    if (!await widget.vfs.createDirectory(_currentPath, name)) {
      _showNotice('Could not create the folder "$name"');
    }
    if (mounted) _loadDirectory();
  }

  Future<void> _handleBatchDelete() async {
    final selected = _selectedNodes;
    if (selected.isEmpty) return;

    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }
    final moveToTrash = await askHowToDelete(context, selected, isNetwork: _isNetwork);
    if (moveToTrash != null && mounted) await _executeBatchDelete(selected, moveToTrash: moveToTrash);
  }

  Future<void> _executeBatchDelete(List<VfsNode> selected, {required bool moveToTrash}) async {
    RecycleBinService.instance.clearRecentlyTrashed();
    final deleted = <VfsNode>[];
    _isDeleting = true; // One reload at the end instead of one per file
    try {
      for (final node in selected) {
        if (await widget.vfs.delete(node.path, moveToTrash: moveToTrash)) deleted.add(node);
      }
    } finally {
      _isDeleting = false;
    }
    if (!mounted) return;
    _loadDirectory();
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
    final failed = selected.length - deleted.length;
    if (deleted.isEmpty) {
      _showNotice(failed == 1 ? 'Could not delete "${selected.first.name}"' : 'Could not delete the $failed items');
    } else {
      AeroToast.show(
        context,
        message: [
          if (moveToTrash)
            deleted.length == 1
                ? '"${deleted.first.name}" moved to Recycle Bin'
                : '${deleted.length} items moved to Recycle Bin'
          else
            '${deleted.length} item${deleted.length == 1 ? '' : 's'} permanently deleted',
          if (failed > 0) '$failed could not be deleted',
        ].join(', '),
        tone: moveToTrash ? AeroToastTone.trash : AeroToastTone.error,
        actionLabel: moveToTrash ? 'Undo' : null,
        onAction: moveToTrash
            ? () async {
                final count = await RecycleBinService.instance.restoreRecentlyTrashed();
                if (mounted) {
                  _loadDirectory();
                  AeroToast.show(
                    context,
                    message: '$count item${count == 1 ? '' : 's'} restored',
                    tone: AeroToastTone.success,
                    duration: const Duration(seconds: 2),
                  );
                }
              }
            : null,
      );
    }
  }

  Future<void> _handleMoveToVault(List<VfsNode> nodes) async {
    if (nodes.isEmpty) {
      _showNotice('Folders can\'t be moved to the Safe Vault. Select files instead.');
      return;
    }
    if (FileOperationService.instance.blockedForNetwork(context, nodes, NetworkBlockedAction.vault)) return;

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
      setState(() {
        _isSelectionMode = false;
        _selectedPaths.clear();
      });
      _loadDirectory();
      AeroToast.show(
        context,
        message: success
            ? 'Moved ${nodes.length} ${nodes.length == 1 ? "file" : "files"} to Safe Vault'
            : 'Some files could not be moved to Safe Vault',
        tone: success ? AeroToastTone.success : AeroToastTone.warning,
      );
    }
  }

  void _handleKeyboardCopy() {
    if (_selectedNodes.isEmpty) return;
    final count = _selectedNodes.length;
    FileOperationService.instance.clipboardItems = List.from(_selectedNodes);
    FileOperationService.instance.isClipboardCut = false;
    FileOperationService.instance.clipboardSourceVfs = widget.vfs;
    AeroToast.show(
      context,
      message: 'Copied $count item${count == 1 ? '' : 's'} to clipboard',
      tone: AeroToastTone.info,
      duration: const Duration(seconds: 2),
    );
  }

  void _handleKeyboardCut() {
    if (_selectedNodes.isEmpty) return;
    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }
    final count = _selectedNodes.length;
    FileOperationService.instance.clipboardItems = List.from(_selectedNodes);
    FileOperationService.instance.isClipboardCut = true;
    FileOperationService.instance.clipboardSourceVfs = widget.vfs;
    AeroToast.show(
      context,
      message: 'Cut $count item${count == 1 ? '' : 's'} to clipboard',
      tone: AeroToastTone.info,
      duration: const Duration(seconds: 2),
    );
  }

  Future<void> _handleKeyboardPaste() async {
    final clip = FileOperationService.instance.clipboardItems;
    if (clip.isEmpty) return;

    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }

    final isCut = FileOperationService.instance.isClipboardCut;
    final sourceVfs = FileOperationService.instance.clipboardSourceVfs ?? widget.vfs;

    final resolvedItems = await FileOperationService.instance.resolveConflicts(
      context: context,
      items: clip,
      targetDirPath: _currentPath,
      targetVfs: widget.vfs,
      sourceVfs: FileOperationService.instance.clipboardSourceVfs,
      isMove: isCut,
    );

    if (resolvedItems == null || !mounted) return;
    if (resolvedItems.isEmpty) {
      if (mounted) {
        AeroToast.show(
          context,
          message: 'Existing items skipped. Nothing pasted.',
          tone: AeroToastTone.info,
          duration: const Duration(seconds: 2),
        );
      }
      return;
    }

    AeroToast.show(
      context,
      message: 'Pasting ${resolvedItems.length} item${resolvedItems.length == 1 ? '' : 's'}...',
      tone: AeroToastTone.info,
      duration: const Duration(seconds: 2),
    );

    if (isCut) {
      await FileOperationService.instance.moveItems(
        items: resolvedItems,
        targetDirPath: _currentPath,
        targetVfs: widget.vfs,
        sourceVfs: sourceVfs,
      );
      FileOperationService.instance.clipboardItems.clear();
    } else {
      await FileOperationService.instance.copyItems(
        items: resolvedItems,
        targetDirPath: _currentPath,
        targetVfs: widget.vfs,
        sourceVfs: sourceVfs,
      );
    }
    // The transfer runs in the background from here and shows its own result
  }

  Future<void> _handleBatchTransfer({required bool isMove}) async {
    final selected = _selectedNodes;
    if (selected.isEmpty) return;
    if (isMove && _isReadOnly) {
      _showReadOnlyAlert();
      return;
    }

    final localVfs = widget.vfs is LocalVfs ? (widget.vfs as LocalVfs) : LocalVfs();

    final result = await Navigator.push<Map<String, dynamic>>(
      context,
      CupertinoPageRoute(
        builder: (_) => DestinationPickerScreen(
          actionTitle: isMove ? 'Move to' : 'Copy to',
          itemsToTransfer: selected,
          localVfs: localVfs,
          // Starts where the files are: on the same server, a move or copy stays on it
          initialVfs: _isNetwork ? widget.vfs : localVfs,
          initialPath: _currentPath,
        ),
      ),
    );

    if (result != null && mounted) {
      final targetPath = (result['targetPath'] ?? result['path']) as String;
      final targetVfs = (result['targetVfs'] ?? result['vfs']) as VfsProvider;
      await _transferTo(selected, targetPath, targetVfs, isMove: isMove);
    }
  }

  Future<void> _transferTo(List<VfsNode> selected, String targetPath, VfsProvider targetVfs, {required bool isMove}) async {
    {
      if (isMove && _isReadOnly) {
        _showReadOnlyAlert();
        return;
      }

      final resolvedItems = await FileOperationService.instance.resolveConflicts(
        context: context,
        items: selected,
        targetDirPath: targetPath,
        targetVfs: targetVfs,
        sourceVfs: widget.vfs,
        isMove: isMove,
      );

      if (resolvedItems == null || !mounted) return;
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

      setState(() {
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
        sourceVfs: widget.vfs,
        isMove: isMove,
      );

      if (mounted) {
        _loadDirectory();
      }
    }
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
    final actions = fileActions(
      nodes: nodes,
      vaultEnabled: SafeVaultService.instance.isVaultEnabled,
      onInfo: () => files.showInfo(context, nodes),
      onShare: () => files.shareItems(context, nodes, vfs: widget.vfs),
      onOpenWith: () => files.openWith(context, nodes.first, vfs: widget.vfs),
      onUnpack: () => _openArchiveUnpack(nodes.first),
      onTrim: () => _openTrimScreen(nodes.first),
      onMerge: () => _openMergeDialog(nodes),
      onCopy: onSelection(() => _handleBatchTransfer(isMove: false)),
      onMove: onSelection(() => _handleBatchTransfer(isMove: true)),
      onRename: () => _promptRename(nodes.first),
      onVault: () => _handleMoveToVault(nodes.where((n) => !n.isDirectory).toList()),
      onDelete: onSelection(_handleBatchDelete),
      onBatchRename: _isReadOnly ? null : () => _batchRename(nodes),
      onCompress: widget.vfs is LocalVfs ? () => _compress(nodes) : null,
      onFavorite: () => _toggleFavorites(nodes),
      isFavorite: QuickAccessService.instance.allFavorite(nodes),
      onFolderSize: widget.vfs is LocalVfs ? () => FolderSizeScreen.open(context, nodes.first.path) : null,
      onGallery: widget.vfs is LocalVfs ? () => _toggleGallery(nodes.first) : null,
      hiddenFromGallery: widget.vfs is LocalVfs &&
          nodes.length == 1 &&
          nodes.first.isDirectory &&
          FolderToolsService.isHiddenFromGallery(nodes.first.path),
      onEditImage: () => _editImage(nodes.first),
      onMakeOffline: widget.vfs is LocalVfs || !SettingsService.instance.offlineCopies
          ? null
          : onSelection(() => _toggleOffline(nodes)),
      isOffline: widget.vfs is! LocalVfs &&
          SettingsService.instance.offlineCopies &&
          nodes.every((n) => OfflineService.isOffline(n, widget.vfs.displayName)),
      onSyncOffline: widget.vfs is LocalVfs || !SettingsService.instance.offlineCopies
          ? null
          : onSelection(() => _syncOfflineNodes(nodes)),
    );
    final other = widget.otherSide;
    if (other != null && nodes.isNotEmpty) {
      Future<void> send(bool isMove) => _transferTo(nodes, other.path.value, other.vfs, isMove: isMove);
      // Before Delete, which stays last
      actions.insertAll(actions.length - 1, [
        AeroAction(
          icon: CupertinoIcons.arrow_right_square,
          label: 'Copy →',
          menuLabel: 'Copy to Other Side',
          onTap: onSelection(() => send(false)),
        ),
        AeroAction(
          icon: CupertinoIcons.arrow_right_circle,
          label: 'Move →',
          menuLabel: 'Move to Other Side',
          onTap: onSelection(() => send(true)),
        ),
      ]);
    }
    return actions;
  }

  Future<void> _toggleGallery(VfsNode folder) async {
    final hide = !FolderToolsService.isHiddenFromGallery(folder.path);
    final ok = await FolderToolsService.setHiddenFromGallery(folder.path, hide);
    _leaveSelection();
    if (!mounted) return;
    AeroToast.show(
      context,
      message: !ok
          ? 'Could not change "${folder.name}"'
          : hide
              ? '"${folder.name}" is hidden from gallery apps. It can take a minute to disappear there.'
              : '"${folder.name}" shows in gallery apps again',
      tone: ok ? AeroToastTone.success : AeroToastTone.error,
    );
    // The .nomedia file shows when hidden files do
    _loadDirectory();
  }

  Future<void> _editImage(VfsNode image) async {
    final local = await _localCopiesForEdit([image]);
    if (local == null || !mounted) return;
    final saved = await ImageToolsScreen.open(context, local.single.path);
    _leaveSelection();
    if (saved == null) return;
    if (image.isRemote) {
      await _saveToServer(saved);
    } else {
      _loadDirectory();
    }
  }

  Future<void> _toggleOffline(List<VfsNode> nodes) async {
    final server = widget.vfs.displayName;
    final remove = nodes.every((n) => OfflineService.isOffline(n, server));
    _leaveSelection();
    if (remove) {
      await OfflineService.removeOffline(nodes, server);
      if (mounted) {
        AeroToast.show(context, message: 'Offline copy removed. The files stay on $server.', tone: AeroToastTone.success);
      }
      return;
    }
    final result = await OfflineService.makeOffline(nodes, widget.vfs);
    if (!mounted) return;
    final count = result.downloads;
    AeroToast.show(
      context,
      message: count == 0
          ? 'Already available offline'
          : 'Downloading $count ${count == 1 ? 'file' : 'files'} for offline use. Find them in Local → Offline Files.',
      tone: count == 0 ? AeroToastTone.info : AeroToastTone.success,
      duration: const Duration(seconds: 4),
    );
  }

  /// Brings the offline copies of [nodes] up to date with this server.
  Future<void> _syncOfflineNodes(List<VfsNode> nodes) async {
    _leaveSelection();
    final result = await OfflineService.makeOffline(nodes, widget.vfs);
    if (!mounted) return;
    AeroToast.show(
      context,
      message: OfflineService.describe(result),
      tone: result.unreadable > 0 ? AeroToastTone.warning : AeroToastTone.success,
      duration: const Duration(seconds: 4),
    );
  }

  void _leaveSelection() {
    if (!mounted) return;
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
  }

  Future<void> _batchRename(List<VfsNode> nodes) async {
    // In the order shown, so numbers follow the list
    final chosen = nodes.map((n) => n.path).toSet();
    final ordered = _filteredAndSortedItems.where((n) => chosen.contains(n.path)).toList();
    final renamed = await BatchRenameScreen.open(
      context,
      nodes: ordered.length == nodes.length ? ordered : nodes,
      otherNames: _items.map((n) => n.name).toList(),
      rename: widget.vfs.rename,
    );
    if (!renamed) return;
    _leaveSelection();
    _loadDirectory();
  }

  Future<void> _compress(List<VfsNode> nodes) async {
    final zip = await compressToZip(context, nodes, _currentPath);
    if (zip == null) return;
    _leaveSelection();
    _loadDirectory();
  }

  Future<void> _toggleFavorites(List<VfsNode> nodes) async {
    final added = await QuickAccessService.instance.toggleFavorites(nodes);
    _leaveSelection();
    if (mounted) {
      final what = nodes.length == 1 ? '"${nodes.first.name}"' : '${nodes.length} items';
      AeroToast.show(
        context,
        message: added ? 'Added $what to Favorites' : 'Removed $what from Favorites',
        tone: AeroToastTone.success,
      );
    }
  }

  /// A folder of its own can be a favorite too, from the menu at the top.
  /// Inside "AeroFiles Offline", where copies of server files are.
  bool get _inOfflineCopies {
    if (widget.vfs is! LocalVfs) return false;
    final root = OfflineService.rootPath(root: widget.vfs.rootPath);
    return _currentPath == root || _currentPath.startsWith('$root/');
  }

  Future<void> _syncOffline() async {
    final result = await syncOfflineCopies(context);
    if (result == null || !mounted) return;
    // Downloads show up when the transfer finishes, like any other
    _loadDirectory();
  }

  VfsNode get _currentFolderNode {
    final base = p.basename(_currentPath);
    return VfsNode(
      path: _currentPath,
      name: base.isEmpty || base == '/' ? widget.title : base,
      size: 0,
      isDirectory: true,
      modified: DateTime.now(),
      remoteStorageId: widget.vfs is LocalVfs ? null : widget.vfs.providerId,
    );
  }

  /// The top of a server is the server itself, which is added from the Network tab.
  bool get _canFavoriteFolder =>
      widget.vfs is LocalVfs || (_currentPath.isNotEmpty && _currentPath != '/' && _currentPath != widget.vfs.rootPath);

  Future<void> _toggleCurrentFolderFavorite() async {
    await _toggleFavorites([_currentFolderNode]);
    if (mounted) setState(() {});
  }

  void _showNodeOptions(VfsNode node) {
    showActionMenu(
      context,
      title: node.name,
      message: node.isDirectory ? null : node.formattedSize,
      actions: _actionsFor([node]),
    );
  }

  /// Wraps a list row with swipe actions: swipe right to Share, swipe left to Delete. The actions
  /// run through the existing flows (share sheet, delete confirmation) and reload the list, so the
  /// row always snaps back rather than vanishing out of sync.
  Widget _swipeable({
    required VfsNode node,
    required bool enabled,
    required bool isDark,
    required Widget child,
  }) {
    if (!enabled) return child;
    return Dismissible(
      key: ValueKey('sw_${node.path}'),
      background: _swipeBg(Alignment.centerLeft, AppleColors.systemTeal, CupertinoIcons.share, 'Share'),
      secondaryBackground: _swipeBg(Alignment.centerRight, AppleColors.systemRed, CupertinoIcons.trash_fill, 'Delete'),
      confirmDismiss: (dir) async {
        if (dir == DismissDirection.startToEnd) {
          AppFeedback.tap();
          await FileOperationService.instance.shareItems(context, [node], vfs: widget.vfs);
        } else {
          AppFeedback.impact();
          final moveToTrash = await askHowToDelete(context, [node], isNetwork: _isNetwork);
          if (moveToTrash != null && mounted) await _executeBatchDelete([node], moveToTrash: moveToTrash);
        }
        return false;
      },
      child: child,
    );
  }

  Widget _swipeBg(Alignment align, Color color, IconData icon, String label) {
    return Container(
      color: color.withValues(alpha: 0.16),
      alignment: align,
      padding: const EdgeInsets.symmetric(horizontal: 22),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 22),
          const SizedBox(width: 8),
          Text(label, style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 14)),
        ],
      ),
    );
  }

  Future<void> _promptRename(VfsNode node) async {
    if (_isReadOnly) {
      _showReadOnlyAlert();
      return;
    }
    final newName = await askRename(context, node);
    if (newName == null) return;
    if (!await widget.vfs.rename(node.path, newName)) {
      _showNotice('Could not rename "${node.name}". "$newName" may already exist.');
    } else {
      await QuickAccessService.instance.pathChanged(
        node.path,
        p.join(p.dirname(node.path), newName),
        storage: widget.vfs is LocalVfs ? null : widget.vfs.providerId,
      );
    }
    if (!mounted) return;
    setState(() {
      _selectedPaths.clear();
      _isSelectionMode = false;
    });
    _loadDirectory();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final displayedItems = _filteredAndSortedItems;
    final bool isAtRoot = _navigationHistory.isEmpty &&
        (_currentPath == widget.initialPath ||
            _currentPath.isEmpty ||
            _currentPath == widget.vfs.rootPath ||
            _currentPath == '/');

    // In the split view both panes share one page: the system back closes it, and each pane's own
    // back arrow goes up in that pane
    final inSplit = widget.onClose != null;
    // A page kept alive behind another one (tablet sidebar) is still told about back
    final onScreen = ActivePage.of(context);
    return PopScope(
      canPop: !onScreen || inSplit || (isAtRoot && !_isSelectionMode),
      onPopInvokedWithResult: (didPop, result) {
        if (didPop || inSplit || !onScreen) return;
        final canExit = _navigateUp();
        // At the home screen there is nothing to close: popping it left a black screen
        if (canExit && mounted && Navigator.of(context).canPop()) {
          Navigator.of(context).pop();
        }
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: (node, event) {
          if (event is! KeyDownEvent) return KeyEventResult.ignored;

          final isCmdOrCtrl = HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed;

          // Cmd/Ctrl + A: Select All
          if (isCmdOrCtrl && event.logicalKey == LogicalKeyboardKey.keyA) {
            if (!_isSelectionMode) {
              setState(() => _isSelectionMode = true);
            }
            _selectAll();
            return KeyEventResult.handled;
          }

          // Cmd/Ctrl + C: Copy selected
          if (isCmdOrCtrl && event.logicalKey == LogicalKeyboardKey.keyC) {
            if (_selectedNodes.isNotEmpty) {
              _handleKeyboardCopy();
              return KeyEventResult.handled;
            }
          }

          // Cmd/Ctrl + X: Cut selected
          if (isCmdOrCtrl && event.logicalKey == LogicalKeyboardKey.keyX) {
            if (_selectedNodes.isNotEmpty) {
              _handleKeyboardCut();
              return KeyEventResult.handled;
            }
          }

          // Cmd/Ctrl + V: Paste clipboard
          if (isCmdOrCtrl && event.logicalKey == LogicalKeyboardKey.keyV) {
            if (FileOperationService.instance.clipboardItems.isNotEmpty) {
              _handleKeyboardPaste();
              return KeyEventResult.handled;
            }
          }

          // Delete or Backspace: Move to Recycle Bin
          if (event.logicalKey == LogicalKeyboardKey.delete || event.logicalKey == LogicalKeyboardKey.backspace) {
            if (_selectedNodes.isNotEmpty) {
              _handleBatchDelete();
              return KeyEventResult.handled;
            }
          }

          // Space: Quick Preview
          if (event.logicalKey == LogicalKeyboardKey.space) {
            if (_selectedNodes.length == 1) {
              _handleNodeTap(_selectedNodes.first);
              return KeyEventResult.handled;
            } else if (_filteredAndSortedItems.isNotEmpty && _selectedNodes.isEmpty) {
              _handleNodeTap(_filteredAndSortedItems.first);
              return KeyEventResult.handled;
            }
          }

          // Escape: Clear selection
          if (event.logicalKey == LogicalKeyboardKey.escape) {
            if (_isSelectionMode) {
              setState(() {
                _isSelectionMode = false;
                _selectedPaths.clear();
              });
              return KeyEventResult.handled;
            }
          }

          return KeyEventResult.ignored;
        },
        child: Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        appBar: AppBar(
          title: Text(
            _isSelectionMode
                ? '${_selectedPaths.length} Selected'
                : (p.basename(_currentPath).isEmpty ? widget.title : p.basename(_currentPath)),
          ),
          leading: _isSelectionMode
              ? IconButton(
                  icon: const Icon(CupertinoIcons.xmark),
                  onPressed: () => setState(() {
                    _isSelectionMode = false;
                    _selectedPaths.clear();
                  }),
                )
              : IconButton(
                  icon: const Icon(CupertinoIcons.chevron_back),
                  onPressed: () {
                    final canExit = _navigateUp();
                    if (canExit) {
                      if (widget.onClose != null) {
                        widget.onClose!();
                      } else {
                        Navigator.of(context).pop();
                      }
                    }
                  },
                ),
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
              IconButton(
                icon: const Icon(CupertinoIcons.folder_badge_plus),
                onPressed: _showCreateFolderDialog,
              ),
              if (_isNetwork && !_isReadOnly && widget.vfs is! EncryptedFolderVfs)
                IconButton(
                  icon: const Icon(CupertinoIcons.lock_shield),
                  tooltip: 'Encrypt this folder',
                  onPressed: _encryptCurrentFolder,
                ),
              if (widget.vfs is EncryptedFolderVfs)
                IconButton(
                  icon: const Icon(CupertinoIcons.lock_fill),
                  tooltip: 'Folder security',
                  onPressed: _showVaultOptions,
                ),
              if (_inOfflineCopies)
                ValueListenableBuilder<bool>(
                  valueListenable: OfflineService.syncing,
                  builder: (context, busy, _) => IconButton(
                    key: const ValueKey('offline_sync_button'),
                    icon: busy ? const CupertinoActivityIndicator() : const Icon(CupertinoIcons.arrow_2_circlepath),
                    tooltip: 'Sync with Server',
                    onPressed: busy ? null : _syncOffline,
                  ),
                ),
              if (_canFavoriteFolder)
                IconButton(
                  icon: Icon(
                    QuickAccessService.instance.isFavoriteNode(_currentFolderNode)
                        ? CupertinoIcons.heart_fill
                        : CupertinoIcons.heart,
                    color: QuickAccessService.instance.isFavoriteNode(_currentFolderNode) ? AppleColors.systemPink : null,
                  ),
                  tooltip: QuickAccessService.instance.isFavoriteNode(_currentFolderNode)
                      ? 'Remove from Favorites'
                      : 'Add to Favorites',
                  onPressed: _toggleCurrentFolderFavorite,
                ),
              if (widget.showSplitButton && SplitBrowserScreen.fits(context))
                IconButton(
                  icon: const Icon(CupertinoIcons.rectangle_split_3x1),
                  tooltip: 'Two folders side by side',
                  onPressed: () => SplitBrowserScreen.open(
                    context,
                    vfs: widget.vfs,
                    path: _currentPath,
                    title: p.basename(_currentPath).isEmpty ? widget.title : p.basename(_currentPath),
                  ),
                ),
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
            // Search Bar
            if (_showSearch && !_isSelectionMode)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: CupertinoSearchTextField(
                  style: TextStyle(color: isDark ? Colors.white : Colors.black),
                  onChanged: (val) => setState(() => _searchQuery = val),
                ),
              ),

            // Breadcrumbs
            BreadcrumbBar(
              currentPath: _currentPath,
              rootPath: widget.initialPath,
              rootName: widget.title,
              onPathSelected: (targetPath) => _navigateTo(targetPath, recordHistory: true),
            ),

            // Quick Category Filter Strip
            if (!_isLoading && _errorMessage == null)
              _buildCategoryFilterBar(isDark),

          // Content
          Expanded(
            child: _lockedHere
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.lock_shield_fill, size: 56, color: AppleColors.systemBlue),
                        const SizedBox(height: 14),
                        const Text('Locked folder', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 6),
                        CupertinoButton(onPressed: _unlockHere, child: const Text('Unlock')),
                      ],
                    ),
                  )
                : _isLoading
                ? const SkeletonList()
                : _errorMessage != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 32),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                _isNetwork ? CupertinoIcons.wifi_exclamationmark : CupertinoIcons.lock_fill,
                                size: 56,
                                color: AppleColors.systemOrange,
                              ),
                              const SizedBox(height: 16),
                              Text(
                                'Could Not Open Folder',
                                style: TextStyle(
                                  color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _errorMessage!,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                  fontSize: 14,
                                ),
                              ),
                              const SizedBox(height: 20),
                              CupertinoButton.filled(
                                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
                                onPressed: _loadDirectory,
                                child: const Text('Try Again', style: TextStyle(fontWeight: FontWeight.w600)),
                              ),
                            ],
                          ),
                        ),
                      )
                    : displayedItems.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  _selectedCategoryFilter != null
                                      ? _categorySpecs
                                          .firstWhere((s) => s.category == _selectedCategoryFilter)
                                          .icon
                                      : (widget.vfs is EncryptedFolderVfs && _searchQuery.isEmpty
                                          ? CupertinoIcons.lock_shield
                                          : CupertinoIcons.folder),
                                  size: 44,
                                  color: widget.vfs is EncryptedFolderVfs && _selectedCategoryFilter == null && _searchQuery.isEmpty
                                      ? AppleColors.systemBlue
                                      : (isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
                                ),
                                const SizedBox(height: 12),
                                Text(
                                  _selectedCategoryFilter != null
                                      ? 'No ${_categorySpecs.firstWhere((s) => s.category == _selectedCategoryFilter).label.toLowerCase()} in this folder'
                                      : (_searchQuery.isNotEmpty
                                          ? 'No matching files for "$_searchQuery"'
                                          : (widget.vfs is EncryptedFolderVfs
                                              ? 'Encrypted folder is ready'
                                              : 'This folder is empty')),
                                  style: TextStyle(
                                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                  ),
                                ),
                                if (widget.vfs is EncryptedFolderVfs && _selectedCategoryFilter == null && _searchQuery.isEmpty) ...[
                                  const SizedBox(height: 6),
                                  Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 36),
                                    child: Text(
                                      'Add files here and they are encrypted automatically. Only your password or recovery code can open them.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                      ),
                                    ),
                                  ),
                                  if ((widget.vfs as EncryptedFolderVfs).lastForeignCount > 0) ...[
                                    const SizedBox(height: 10),
                                    Padding(
                                      padding: const EdgeInsets.symmetric(horizontal: 36),
                                      child: Text(
                                        '${(widget.vfs as EncryptedFolderVfs).lastForeignCount} file(s) here are not encrypted and are hidden — added before encryption or from outside AeroFiles. Encrypt them now, or open this folder on a computer to move them out.',
                                        textAlign: TextAlign.center,
                                        style: const TextStyle(fontSize: 12, color: AppleColors.systemOrange),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    Center(
                                      child: CupertinoButton(
                                        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                                        color: AppleColors.systemBlue,
                                        borderRadius: BorderRadius.circular(10),
                                        minSize: 0,
                                        onPressed: _encryptExistingHere,
                                        child: Text(
                                          'Encrypt ${(widget.vfs as EncryptedFolderVfs).lastForeignCount} hidden file(s)',
                                          style: const TextStyle(
                                            color: CupertinoColors.white,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                                if (_selectedCategoryFilter != null || _searchQuery.isNotEmpty) ...[
                                  const SizedBox(height: 12),
                                  CupertinoButton(
                                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                                    onPressed: () {
                                      setState(() {
                                        _selectedCategoryFilter = null;
                                        _searchQuery = '';
                                      });
                                    },
                                    child: Text(
                                      'Show All Files',
                                      style: TextStyle(
                                        color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          )
                        : RefreshIndicator.adaptive(
                            color: AppleColors.systemBlue,
                            onRefresh: () => _loadDirectory(quiet: true),
                            child: _isGrid
                            ? GridView.builder(
                                padding: const EdgeInsets.all(16),
                                physics: const AlwaysScrollableScrollPhysics(),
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

                                return AnimatedEntrance(
                                  key: ValueKey('ent_${node.path}'),
                                  index: index,
                                  epoch: _listEpoch,
                                  child: FileTile(
                                    node: node,
                                    isGrid: true,
                                    isSelectable: _isSelectionMode,
                                    isSelected: isSelected,
                                    vfs: widget.vfs,
                                    onTap: () => _handleNodeTap(node),
                                    onLongPress: () => _handleNodeLongPress(node),
                                  ),
                                );
                              },
                            )
                          : ListView.builder(
                              physics: const AlwaysScrollableScrollPhysics(),
                              itemCount: displayedItems.length,
                              itemBuilder: (context, index) {
                                final node = displayedItems[index];
                                final isSelected = _selectedPaths.contains(node.path);

                                return AnimatedEntrance(
                                  key: ValueKey('ent_${node.path}'),
                                  index: index,
                                  epoch: _listEpoch,
                                  child: _swipeable(
                                    node: node,
                                    enabled: !_isSelectionMode && !_isReadOnly,
                                    isDark: isDark,
                                    child: FileTile(
                                      node: node,
                                      isGrid: false,
                                      isSelectable: _isSelectionMode,
                                      isSelected: isSelected,
                                      vfs: widget.vfs,
                                      onTap: () => _handleNodeTap(node),
                                      onLongPress: () => _handleNodeLongPress(node),
                                      onMenuPressed: () => _showNodeOptions(node),
                                    ),
                                  ),
                                );
                            },
                          ),
                          ),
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
  ),
);
}

  Widget _buildCategoryFilterBar(bool isDark) {
    final visibleItems = SettingsService.instance.showHiddenFiles
        ? _items
        : _items.where((e) => !e.name.startsWith('.')).toList();

    final counts = <FileCategory, int>{};
    for (final item in visibleItems) {
      if (!item.isDirectory) {
        counts[item.category] = (counts[item.category] ?? 0) + 1;
      }
    }

    final activeBg = isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight;
    final inactiveBg = isDark ? AppleColors.darkCard : AppleColors.lightCard;
    final borderColor = isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke;

    return SizedBox(
      height: 44,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        itemCount: _categorySpecs.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (context, index) {
          final spec = _categorySpecs[index];
          final isSelected = _selectedCategoryFilter == spec.category;
          final count = spec.category == null
              ? visibleItems.length
              : (counts[spec.category] ?? 0);

          final iconColor = isSelected
              ? Colors.white
              : _categoryAccentColor(spec.category, isDark);
          final labelColor = isSelected
              ? Colors.white
              : (isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight);

          return Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: () {
                setState(() {
                  if (spec.category != null && isSelected) {
                    _selectedCategoryFilter = null;
                  } else {
                    _selectedCategoryFilter = spec.category;
                  }
                });
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                decoration: BoxDecoration(
                  color: isSelected ? activeBg : inactiveBg,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: isSelected ? activeBg : borderColor,
                    width: 1,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(spec.icon, size: 14, color: iconColor),
                    const SizedBox(width: 6),
                    Text(
                      count > 0 ? '${spec.label} · $count' : spec.label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: isSelected ? FontWeight.w600 : FontWeight.w500,
                        color: labelColor,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Color _categoryAccentColor(FileCategory? category, bool isDark) {
    switch (category) {
      case FileCategory.video:
        return AppleColors.catVideos;
      case FileCategory.image:
        return AppleColors.catImages;
      case FileCategory.archive:
        return AppleColors.systemOrange;
      case FileCategory.document:
        return AppleColors.catDocs;
      case FileCategory.audio:
        return AppleColors.systemPurple;
      default:
        return isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    }
  }

}

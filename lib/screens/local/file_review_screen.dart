import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import '../../models/vfs_node.dart';
import '../../services/file_review_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/file_info_sheet.dart';
import '../../widgets/file_thumb.dart';
import '../viewer/file_opener.dart';
import '../../models/file_size.dart';

/// Title, description, icon and color of each kind of file to review.
const reviewDetails = {
  ReviewCategory.largeFiles: (
    'Large Files',
    'Files of 100 MB or more',
    CupertinoIcons.arrow_up_circle_fill,
    AppleColors.systemRed,
  ),
  ReviewCategory.oldDownloads: (
    'Old Downloads',
    'In Download, not changed for over 90 days',
    CupertinoIcons.arrow_down_circle_fill,
    AppleColors.systemOrange,
  ),
  ReviewCategory.apkFiles: (
    'APK Files',
    'App installers. Apps you installed from them stay',
    CupertinoIcons.app_badge_fill,
    AppleColors.systemPurple,
  ),
  ReviewCategory.whatsAppReceived: (
    'WhatsApp Received Media',
    'Photos, videos, documents and audio sent to you',
    CupertinoIcons.chat_bubble_2_fill,
    AppleColors.systemGreen,
  ),
  ReviewCategory.emptyFolders: (
    'Empty Folders',
    'Folders with no files in them',
    CupertinoIcons.folder_fill,
    AppleColors.systemBlue,
  ),
};

/// Lets the user look through files and choose which to delete. Nothing is selected at first.
/// Pops with true if anything was deleted or restored.
class FileReviewScreen extends StatefulWidget {
  final String rootPath;
  final ReviewCategory category;
  final List<VfsNode> items;

  const FileReviewScreen({
    super.key,
    required this.rootPath,
    required this.category,
    required this.items,
  });

  @override
  State<FileReviewScreen> createState() => _FileReviewScreenState();
}

class _FileReviewScreenState extends State<FileReviewScreen> {
  final _service = FileReviewService();
  final _selected = <String>{};
  late List<VfsNode> _items = widget.items;
  bool _changed = false;
  int? _done; // non-null while deleting

  bool get _busy => _done != null;
  bool get _isFolders => widget.category == ReviewCategory.emptyFolders;
  List<VfsNode> get _selectedItems => _items.where((n) => _selected.contains(n.path)).toList();
  static int _bytes(Iterable<VfsNode> items) => items.fold(0, (sum, n) => sum + n.size);

  Future<void> _reload() async {
    final scan = await _service.scan(widget.rootPath);
    if (!mounted) return;
    setState(() {
      _items = scan[widget.category]!;
      _selected.retainAll(_items.map((n) => n.path).toSet());
    });
  }

  void _toggle(VfsNode node) {
    if (_busy) return;
    setState(() {
      if (!_selected.remove(node.path)) _selected.add(node.path);
    });
  }

  void _toggleAll() => setState(() {
        _selected.length == _items.length
            ? _selected.clear()
            : _selected.addAll(_items.map((n) => n.path));
      });

  /// Opens the file to see what it is. If it was deleted there, it leaves the list.
  Future<void> _preview(VfsNode node) async {
    if (_busy) return;
    if (node.isDirectory) {
      _toggle(node);
      return;
    }
    await openSingleFile(context, node, LocalVfs(), remember: false);
    if (!mounted || File(node.path).existsSync()) return;
    setState(() {
      _changed = true;
      _selected.remove(node.path);
      _items = _items.where((n) => n.path != node.path).toList();
    });
  }

  Future<void> _deleteFolders(List<VfsNode> folders) async {
    final count = folders.length;
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text('Delete $count empty ${count == 1 ? 'folder' : 'folders'}?'),
        content: const Text('They hold no files, so nothing is lost. A folder that has a file by now is kept.'),
        actions: [
          AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(ctx, false)),
          AeroDialogAction(
            isDestructiveAction: true,
            child: const Text('Delete'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _done = 0);
    final removed = await _service.deleteFolders(folders);
    _changed = _changed || removed.isNotEmpty;
    await _reload();
    if (!mounted) return;
    setState(() => _done = null);
    final kept = count - removed.length;
    AeroToast.show(
      context,
      message: [
        '${removed.length} empty ${removed.length == 1 ? 'folder' : 'folders'} deleted',
        if (kept > 0) '$kept kept',
      ].join('. '),
      tone: kept > 0 ? AeroToastTone.warning : AeroToastTone.success,
    );
  }

  Future<void> _deleteFiles(List<VfsNode> files) async {
    final count = files.length;
    final permanently = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text('Delete $count ${count == 1 ? 'file' : 'files'}?'),
        content: Text(
          '${formatBytes(_bytes(files), gbDecimals: 1)} in total.'
          '${widget.category == ReviewCategory.whatsAppReceived ? ' You will no longer be able to open them in your WhatsApp chats.' : ''}'
          '\n\nItems in the Recycle Bin still use space until you empty it.',
        ),
        actions: [
          AeroDialogAction(
            isDefaultAction: true,
            child: const Text('Move to Recycle Bin'),
            onPressed: () => Navigator.pop(ctx, false),
          ),
          AeroDialogAction(
            isDestructiveAction: true,
            child: const Text('Delete Forever'),
            onPressed: () => Navigator.pop(ctx, true),
          ),
          AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(ctx)),
        ],
      ),
    );
    if (permanently == null || !mounted) return;
    setState(() => _done = 0);
    final removed = await _service.deleteFiles(
      files,
      permanently: permanently,
      onProgress: (done) {
        if (mounted && (done % 10 == 0 || done == count)) setState(() => _done = done);
      },
    );
    _changed = _changed || removed.isNotEmpty;
    await _reload();
    if (!mounted) return;
    setState(() => _done = null);
    final failed = count - removed.length;
    final canUndo = !permanently && removed.isNotEmpty;
    AeroToast.show(
      context,
      message: [
        permanently
            ? 'Freed ${formatBytes(_bytes(files.where((n) => removed.contains(n.path))), gbDecimals: 1)}'
            : '${removed.length} moved to Recycle Bin',
        if (failed > 0) '$failed could not be deleted',
      ].join('. '),
      tone: failed > 0
          ? AeroToastTone.warning
          : permanently
              ? AeroToastTone.success
              : AeroToastTone.trash,
      actionLabel: canUndo ? 'Undo' : null,
      onAction: canUndo
          ? () async {
              await RecycleBinService.instance.restoreRecentlyTrashed();
              if (mounted) await _reload();
            }
          : null,
    );
  }

  Widget _row(VfsNode node, bool isDark) {
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    final folder = p.relative(p.dirname(node.path), from: widget.rootPath);
    return InkWell(
      key: ValueKey('review_${node.path}'),
      onTap: () => _preview(node),
      onLongPress: () => showNodeInfo(context, [node]),
      child: Padding(
        padding: const EdgeInsets.only(left: 16, right: 6, top: 6, bottom: 6),
        child: Row(
          children: [
            FileThumb(node: node, isDark: isDark),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    node.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: primary, fontSize: 14.5, fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    _isFolders
                        ? 'Empty folder'
                        : '${formatBytes(node.size, gbDecimals: 1)} • ${DateFormat('d MMM yyyy').format(node.modified)}',
                    style: TextStyle(color: secondary, fontSize: 12),
                  ),
                  Text(
                    folder == '.' ? 'Main Storage' : 'Main Storage/$folder',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: secondary, fontSize: 11.5),
                  ),
                ],
              ),
            ),
            Checkbox(
              value: _selected.contains(node.path),
              activeColor: AppleColors.systemBlue,
              onChanged: _busy ? null : (_) => _toggle(node),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selected = _selectedItems;
    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        appBar: AppBar(
          title: Text(reviewDetails[widget.category]!.$1),
          actions: [
            if (_items.isNotEmpty)
              TextButton(
                onPressed: _busy ? null : _toggleAll,
                child: Text(selected.length == _items.length ? 'Deselect All' : 'Select All'),
              ),
          ],
        ),
        bottomNavigationBar: selected.isEmpty
            ? null
            : SafeArea(
                minimum: const EdgeInsets.all(16),
                child: CupertinoButton(
                  color: AppleColors.systemRed,
                  borderRadius: BorderRadius.circular(14),
                  onPressed: _busy
                      ? null
                      : () => _isFolders ? _deleteFolders(selected) : _deleteFiles(selected),
                  child: _busy
                      ? const CupertinoActivityIndicator()
                      : Text(
                          _isFolders
                              ? 'Delete ${selected.length}'
                              : 'Delete ${selected.length} (${formatBytes(_bytes(selected), gbDecimals: 1)})',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                        ),
                ),
              ),
        body: _items.isEmpty
            ? const Center(
                child: Text('Nothing left here', style: TextStyle(color: AppleColors.textSecondary)),
              )
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
                    child: Text(
                      _isFolders
                          ? '${_items.length} folders'
                          : '${_items.length} files • ${formatBytes(_bytes(_items), gbDecimals: 1)} • Tap to open, hold for info',
                      style: const TextStyle(color: AppleColors.textSecondary, fontSize: 12),
                    ),
                  ),
                  Expanded(
                    child: ListView.builder(
                      itemCount: _items.length,
                      itemBuilder: (_, i) => _row(_items[i], isDark),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

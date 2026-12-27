import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../services/feedback_service.dart';
import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/whatsapp_sent_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/file_tile.dart';
import '../../widgets/media_quick_preview_modal.dart';
import '../../widgets/aero_dialog.dart';
import '../../models/file_size.dart';

/// Select and delete media sent from WhatsApp, grouped by type. Pops with true if items changed.
class WhatsAppSentScreen extends StatefulWidget {
  final String rootPath;

  const WhatsAppSentScreen({super.key, required this.rootPath});

  @override
  State<WhatsAppSentScreen> createState() => _WhatsAppSentScreenState();
}

class _WhatsAppSentScreenState extends State<WhatsAppSentScreen> {
  static const _labels = {
    WhatsAppSentType.images: 'Images',
    WhatsAppSentType.videos: 'Videos',
    WhatsAppSentType.documents: 'Docs',
    WhatsAppSentType.audio: 'Audio',
  };

  final _service = WhatsAppSentService();
  final _selected = <String>{};
  WhatsAppSentItems? _items;
  WhatsAppSentType _type = WhatsAppSentType.images;
  bool _changed = false;
  int? _deleted; // non-null while deleting
  int _deleteTotal = 0;

  bool get _busy => _deleted != null;
  List<VfsNode> get _current => _items![_type]!;

  /// Selection is kept across tabs, so it may include other types.
  List<VfsNode> get _selectedItems => [
        for (final list in _items!.values) ...list.where((n) => _selected.contains(n.path)),
      ];

  static int _bytes(List<VfsNode> items) => items.fold(0, (sum, n) => sum + n.size);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final items = await _service.scan(widget.rootPath);
    if (!mounted) return;
    setState(() {
      final isFirstLoad = _items == null;
      _items = items;
      _selected.retainAll({for (final list in items.values) ...list.map((n) => n.path)});
      if (isFirstLoad) {
        _type = WhatsAppSentType.values
            .firstWhere((t) => items[t]!.isNotEmpty, orElse: () => WhatsAppSentType.images);
      }
    });
  }

  void _toggle(VfsNode node) {
    if (_busy) return;
    setState(() {
      if (!_selected.remove(node.path)) _selected.add(node.path);
    });
  }

  void _toggleAll() {
    final paths = _current.map((n) => n.path).toSet();
    setState(() {
      _selected.containsAll(paths) ? _selected.removeAll(paths) : _selected.addAll(paths);
    });
  }

  Future<void> _preview(VfsNode node) async {
    if (_busy) return;
    AppFeedback.vibrateMedium();
    if (!node.isImage && !node.isVideo) {
      await _open(node);
      return;
    }
    final action = await MediaQuickPreviewModal.show(
      context,
      node: node,
      isSelected: _selected.contains(node.path),
    );
    if (!mounted) return;
    switch (action) {
      case MediaQuickPreviewAction.toggleSelect:
        _toggle(node);
      case MediaQuickPreviewAction.openFullscreen:
        await _open(node);
      case MediaQuickPreviewAction.delete:
        await _delete([node]);
      case null:
        break;
    }
  }

  Future<void> _open(VfsNode node) async {
    await FileOperationService.instance.openFile(context, node);
  }

  Future<void> _delete(List<VfsNode> items) async {
    final permanently = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text('Delete ${items.length} sent ${items.length == 1 ? 'item' : 'items'}?'),
        content: Text(
          '${formatBytes(_bytes(items), gbDecimals: 1)} in total. You will no longer be able to open '
          'them in your WhatsApp chats. People you sent them to keep their copies.\n\n'
          'Items in the Recycle Bin still use space until you empty it.',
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
          AeroDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
      ),
    );
    if (permanently == null || !mounted) return;

    setState(() {
      _deleted = 0;
      _deleteTotal = items.length;
    });
    final removed = await _service.delete(
      items,
      permanently: permanently,
      onProgress: (done) {
        if (mounted && (done % 10 == 0 || done == items.length)) setState(() => _deleted = done);
      },
    );
    _changed = _changed || removed.isNotEmpty;
    await _load();
    if (!mounted) return;
    setState(() => _deleted = null);

    final freed = formatBytes(
        _bytes(items.where((n) => removed.contains(n.path)).toList()), gbDecimals: 1);
    final failed = items.length - removed.length;
    AeroToast.show(
      context,
      message: [
        permanently ? 'Freed $freed' : '${removed.length} moved to Recycle Bin',
        if (failed > 0) '$failed could not be deleted',
      ].join('. '),
      tone: failed > 0
          ? AeroToastTone.warning
          : permanently
              ? AeroToastTone.success
              : AeroToastTone.trash,
      actionLabel: permanently || removed.isEmpty ? null : 'Undo',
      onAction: permanently || removed.isEmpty
          ? null
          : () async {
              await RecycleBinService.instance.restoreRecentlyTrashed();
              if (mounted) await _load();
            },
    );
  }

  Widget _tile(VfsNode node, {required bool isGrid}) => FileTile(
        node: node,
        isGrid: isGrid,
        isSelectable: true,
        isSelected: _selected.contains(node.path),
        onTap: () => _toggle(node),
        onLongPress: () => _preview(node),
      );

  Widget _buildItems() {
    final items = _current;
    if (items.isEmpty) {
      return Center(
        child: Text(
          'No sent ${_labels[_type]!.toLowerCase()} found',
          style: const TextStyle(color: AppleColors.textSecondary),
        ),
      );
    }
    final isGrid = _type == WhatsAppSentType.images || _type == WhatsAppSentType.videos;
    return isGrid
        ? GridView.builder(
            key: ValueKey(_type),
            padding: const EdgeInsets.all(12),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 130,
              childAspectRatio: 0.82,
              crossAxisSpacing: 8,
              mainAxisSpacing: 8,
            ),
            itemCount: items.length,
            itemBuilder: (_, i) => _tile(items[i], isGrid: true),
          )
        : ListView.builder(
            key: ValueKey(_type),
            itemCount: items.length,
            itemBuilder: (_, i) => _tile(items[i], isGrid: false),
          );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final items = _items;
    final selected = items == null ? const <VfsNode>[] : _selectedItems;
    final allSelected = items != null &&
        _current.isNotEmpty &&
        _current.every((n) => _selected.contains(n.path));

    return PopScope<bool>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_busy) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
        appBar: AppBar(
          title: const Text('WhatsApp Sent'),
          actions: [
            if (items != null && _current.isNotEmpty)
              TextButton(
                onPressed: _busy ? null : _toggleAll,
                child: Text(allSelected ? 'Deselect All' : 'Select All'),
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
                  onPressed: _busy ? null : () => _delete(selected),
                  child: Text(
                    _busy
                        ? 'Deleting $_deleted of $_deleteTotal...'
                        : 'Delete ${selected.length} (${formatBytes(_bytes(selected), gbDecimals: 1)})',
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
        body: items == null
            ? const Center(child: CupertinoActivityIndicator(radius: 16))
            : Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    child: SizedBox(
                      width: double.infinity,
                      child: CupertinoSegmentedControl<WhatsAppSentType>(
                        groupValue: _type,
                        selectedColor: AppleColors.systemBlue,
                        unselectedColor: isDark ? AppleColors.pureBlack : Colors.white,
                        borderColor: AppleColors.systemBlue.withValues(alpha: 0.5),
                        children: {
                          for (final type in WhatsAppSentType.values)
                            type: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 6),
                              child: Text(
                                '${_labels[type]}\n${items[type]!.length}',
                                textAlign: TextAlign.center,
                                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                              ),
                            ),
                        },
                        onValueChanged: (type) => setState(() => _type = type),
                      ),
                    ),
                  ),
                  Text(
                    '${formatBytes(_bytes(_current), gbDecimals: 1)} • Tap to select, hold to preview',
                    style: const TextStyle(color: AppleColors.textSecondary, fontSize: 12),
                  ),
                  const SizedBox(height: 6),
                  Expanded(child: _buildItems()),
                ],
              ),
      ),
    );
  }
}

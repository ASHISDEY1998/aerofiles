import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../models/vfs_node.dart';
import '../theme/apple_theme.dart';
import 'aero_dialog.dart';

/// Something that can be done with the selected files.
class AeroAction {
  final IconData icon;

  /// Short name, for the selection bar.
  final String label;

  /// Full name, for menus.
  final String menuLabel;
  final VoidCallback onTap;
  final bool enabled;
  final bool isDestructive;

  const AeroAction({
    required this.icon,
    required this.label,
    String? menuLabel,
    required this.onTap,
    this.enabled = true,
    this.isDestructive = false,
  }) : menuLabel = menuLabel ?? label;
}

/// Everything that can be done with [nodes], in the one order used across the app.
/// The last action is always Delete.
List<AeroAction> fileActions({
  required List<VfsNode> nodes,
  required bool vaultEnabled,
  required VoidCallback onInfo,
  required VoidCallback onShare,
  required VoidCallback onOpenWith,
  required VoidCallback onUnpack,
  required VoidCallback onTrim,
  required VoidCallback onMerge,
  required VoidCallback onCopy,
  required VoidCallback onMove,
  required VoidCallback onRename,
  required VoidCallback onVault,
  required VoidCallback onDelete,
  VoidCallback? onBatchRename,
  VoidCallback? onCompress,
  VoidCallback? onFavorite,

  /// Opens the folder a file is in, for lists that mix folders (Recent, Favorites)
  VoidCallback? onShowInFolder,

  /// All of [nodes] are favorites already
  bool isFavorite = false,

  /// Shows which folders take the most space, for one folder on the phone
  VoidCallback? onFolderSize,

  /// Adds or removes the folder's `.nomedia`, for one folder on the phone
  VoidCallback? onGallery,
  bool hiddenFromGallery = false,

  /// Rotate, crop, convert and more, for one photo on the phone
  VoidCallback? onEditImage,

  /// Downloads server files to keep on the phone
  VoidCallback? onMakeOffline,

  /// All of [nodes] are on the phone already: the action removes the copies
  bool isOffline = false,

  /// Brings offline copies up to date with the server
  VoidCallback? onSyncOffline,
}) {
  final onPhone = nodes.isNotEmpty && nodes.every((n) => !n.isRemote);
  final any = nodes.isNotEmpty;
  final single = nodes.length == 1 ? nodes.first : null;
  return [
    AeroAction(
      icon: CupertinoIcons.info_circle,
      label: 'Info',
      menuLabel: single == null
          ? 'Details'
          : single.isVideo
              ? 'Video Info'
              : single.isDirectory
                  ? 'Folder Details'
                  : 'File Details',
      enabled: any,
      onTap: onInfo,
    ),
    if (single != null && single.isVideo)
      AeroAction(icon: CupertinoIcons.scissors, label: 'Trim', menuLabel: 'Trim Video', onTap: onTrim),
    if (nodes.length >= 2 && nodes.every((n) => n.isVideo))
      AeroAction(icon: CupertinoIcons.layers_alt, label: 'Merge', menuLabel: 'Merge Videos', onTap: onMerge),
    if (single != null && single.isArchive)
      AeroAction(
        icon: CupertinoIcons.archivebox,
        label: 'Unpack',
        menuLabel: 'Unpack / Extract...',
        onTap: onUnpack,
      ),
    AeroAction(icon: CupertinoIcons.doc_on_doc, label: 'Copy', menuLabel: 'Copy to...', enabled: any, onTap: onCopy),
    AeroAction(
      icon: CupertinoIcons.arrow_right_arrow_left,
      label: 'Move',
      menuLabel: 'Move to...',
      enabled: any,
      onTap: onMove,
    ),
    AeroAction(
      icon: CupertinoIcons.share,
      label: 'Share',
      menuLabel: single == null ? 'Share' : 'Share File',
      enabled: any,
      onTap: onShare,
    ),
    if (single != null) AeroAction(icon: CupertinoIcons.pencil, label: 'Rename', onTap: onRename),
    if (nodes.length >= 2 && onBatchRename != null)
      AeroAction(icon: CupertinoIcons.pencil, label: 'Rename', menuLabel: 'Batch Rename...', onTap: onBatchRename),
    if (single != null && !single.isDirectory)
      AeroAction(
        icon: CupertinoIcons.arrow_up_right_square,
        label: 'Open with',
        menuLabel: 'Open with...',
        onTap: onOpenWith,
      ),
    if (single != null && onShowInFolder != null)
      AeroAction(
        icon: CupertinoIcons.folder,
        label: 'Folder',
        menuLabel: 'Show in Folder',
        onTap: onShowInFolder,
      ),
    if (single != null && single.isImage && onEditImage != null)
      AeroAction(
        icon: CupertinoIcons.slider_horizontal_3,
        label: 'Edit',
        menuLabel: 'Edit Photo (Rotate, Crop, Convert)',
        onTap: onEditImage,
      ),
    if (single != null && single.isDirectory && onPhone && onFolderSize != null)
      AeroAction(
        icon: CupertinoIcons.chart_pie,
        label: 'Size',
        menuLabel: 'Folder Size',
        onTap: onFolderSize,
      ),
    if (single != null && single.isDirectory && onPhone && onGallery != null)
      AeroAction(
        icon: hiddenFromGallery ? CupertinoIcons.eye : CupertinoIcons.eye_slash,
        label: hiddenFromGallery ? 'Show' : 'Hide',
        menuLabel: hiddenFromGallery ? 'Show in Gallery' : 'Hide from Gallery',
        onTap: onGallery,
      ),
    if (any && nodes.every((n) => n.isRemote) && onMakeOffline != null)
      AeroAction(
        icon: isOffline ? CupertinoIcons.xmark_circle : CupertinoIcons.arrow_down_circle,
        label: 'Offline',
        menuLabel: isOffline ? 'Remove Offline Copy' : 'Make Available Offline',
        onTap: onMakeOffline,
      ),
    if (any && isOffline && nodes.every((n) => n.isRemote) && onSyncOffline != null)
      AeroAction(
        icon: CupertinoIcons.arrow_2_circlepath,
        label: 'Sync',
        menuLabel: 'Sync Offline Copy',
        onTap: onSyncOffline,
      ),
    if (onPhone && onCompress != null)
      AeroAction(
        icon: CupertinoIcons.archivebox_fill,
        label: 'Compress',
        menuLabel: 'Compress to ZIP...',
        onTap: onCompress,
      ),
    if (onFavorite != null)
      AeroAction(
        icon: isFavorite ? CupertinoIcons.heart_slash : CupertinoIcons.heart,
        label: isFavorite ? 'Unfavorite' : 'Favorite',
        menuLabel: isFavorite ? 'Remove from Favorites' : 'Add to Favorites',
        onTap: onFavorite,
      ),
    if (vaultEnabled && nodes.any((n) => !n.isDirectory))
      AeroAction(
        icon: CupertinoIcons.lock_shield,
        label: 'Vault',
        menuLabel: 'Move to Safe Vault',
        onTap: onVault,
      ),
    AeroAction(
      icon: CupertinoIcons.trash,
      label: 'Delete',
      enabled: any,
      isDestructive: true,
      onTap: onDelete,
    ),
  ];
}

/// Shows [actions] as a bottom menu.
Future<void> showActionMenu(
  BuildContext context, {
  required String title,
  String? message,
  required List<AeroAction> actions,
}) {
  return showCupertinoModalPopup<void>(
    context: context,
    builder: (ctx) => AeroActionSheet(
      title: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
      message: message == null ? null : Text(message, maxLines: 2, overflow: TextOverflow.ellipsis),
      actions: [
        for (final action in actions)
          AeroSheetAction(
            icon: action.icon,
            label: action.menuLabel,
            isDestructiveAction: action.isDestructive,
            onPressed: !action.enabled
                ? null
                : () {
                    Navigator.pop(ctx);
                    action.onTap();
                  },
          ),
      ],
    ),
  );
}

/// The toolbar shown while files are selected. Actions that don't fit go into a More menu; the last
/// action always stays visible.
class AeroSelectionBar extends StatelessWidget {
  final List<AeroAction> actions;

  /// Title of the More menu, such as "2 selected".
  final String title;

  const AeroSelectionBar({super.key, required this.actions, required this.title});

  static const double _slot = 52;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
        border: Border(
          top: BorderSide(
            color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
            width: 0.5,
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: LayoutBuilder(
            builder: (context, box) {
              final slots = math.max(3, box.maxWidth ~/ _slot);
              var visible = actions;
              if (actions.length > slots) {
                final hidden = actions.sublist(slots - 2, actions.length - 1);
                visible = [
                  ...actions.take(slots - 2),
                  actions.last,
                  AeroAction(
                    icon: CupertinoIcons.ellipsis_circle,
                    label: 'More',
                    onTap: () => showActionMenu(context, title: title, actions: hidden),
                  ),
                ];
              }
              return Row(
                children: [for (final action in visible) Expanded(child: _BarButton(action, isDark: isDark))],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _BarButton extends StatelessWidget {
  final AeroAction action;
  final bool isDark;

  const _BarButton(this.action, {required this.isDark});

  @override
  Widget build(BuildContext context) {
    final color = !action.enabled
        ? (isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight)
        : action.isDestructive
            ? AppleColors.systemRed
            : (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight);

    return CupertinoButton(
      padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
      onPressed: action.enabled ? action.onTap : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(action.icon, color: color, size: 22),
          const SizedBox(height: 4),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              action.label,
              maxLines: 1,
              style: TextStyle(color: color, fontSize: 11, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }
}

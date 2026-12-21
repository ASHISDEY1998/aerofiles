import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import '../models/vfs_node.dart';
import '../widgets/aero_toast.dart';
import '../widgets/aero_dialog.dart';
import '../widgets/file_info_sheet.dart';
import 'log_service.dart';
import 'safe_files.dart';
import 'transfer_manager_service.dart';
import 'vfs/local_vfs.dart';
import 'vfs/remote_files.dart';
import 'vfs/vfs_provider.dart';

enum ConflictResolution {
  replace,
  skip,
  cancel,
}

/// Actions that need the file on this phone.
enum NetworkBlockedAction {
  vault("Network files can't be moved to the Safe Vault.");

  const NetworkBlockedAction(this.reason);
  final String reason;
}

class FileOperationService {
  static final FileOperationService instance = FileOperationService._();
  FileOperationService._();

  List<VfsNode> clipboardItems = [];
  bool isClipboardCut = false;
  VfsProvider? clipboardSourceVfs;

  static const MethodChannel _storageChannel = MethodChannel('com.aerofiles.app/storage');

  /// Checks whether any items to transfer already exist in [targetDirPath] on [targetVfs].
  /// If collisions exist, prompts the user with an alert to Cancel, Skip, or Replace.
  /// Items that already are in [targetDirPath] never count as a collision with themselves: a copy
  /// gets a new name, and a move is left out because there is nothing to do.
  /// Returns the resolved list of items to transfer, or `null` if user cancelled.
  Future<List<VfsNode>?> resolveConflicts({
    required BuildContext context,
    required List<VfsNode> items,
    required String targetDirPath,
    required VfsProvider targetVfs,
    required bool isMove,
  }) async {
    if (items.isEmpty) return items;

    final alreadyThere = <VfsNode>{};
    if (targetVfs is LocalVfs) {
      for (final item in items) {
        if (!item.isRemote && await isSameEntity(item.path, p.join(targetDirPath, item.name))) {
          alreadyThere.add(item);
        }
      }
    }
    if (isMove && alreadyThere.isNotEmpty) {
      items = items.where((i) => !alreadyThere.contains(i)).toList();
      if (items.isEmpty) {
        if (context.mounted) {
          _showNotice(
            context,
            alreadyThere.length == 1
                ? '"${alreadyThere.first.name}" is already in this folder'
                : 'These items are already in this folder',
          );
        }
        return null;
      }
    }

    List<VfsNode> existingFiles = [];
    try {
      existingFiles = await targetVfs.listDirectory(targetDirPath);
    } catch (e) {
      // Without the list, existing files could be overwritten without asking
      LogService.instance.warn('FILE_OPS', 'Could not read the destination $targetDirPath: $e');
      if (context.mounted) _showNotice(context, 'Could not open the destination folder. $e');
      return null;
    }

    final existingNames = existingFiles.map((e) => e.name.toLowerCase()).toSet();
    final conflictingItems = items
        .where((i) => !alreadyThere.contains(i) && existingNames.contains(i.name.toLowerCase()))
        .toList();

    if (conflictingItems.isEmpty) {
      return items;
    }

    if (!context.mounted) return items;

    final isSingle = conflictingItems.length == 1;
    final title = isSingle ? 'File Already Exists' : 'Files Already Exist';
    final content = isSingle
        ? '"${conflictingItems.first.name}" already exists in the destination folder. Do you want to replace it or skip?'
        : '"${conflictingItems.first.name}" and ${conflictingItems.length - 1} other item${conflictingItems.length - 1 == 1 ? '' : 's'} already exist in the destination folder. Do you want to replace existing files or skip them?';

    final choice = await showCupertinoDialog<ConflictResolution>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AeroDialog(
        title: Text(title),
        content: Padding(
          padding: const EdgeInsets.only(top: 8.0),
          child: Text(content),
        ),
        actions: [
          AeroDialogAction(
            onPressed: () => Navigator.pop(ctx, ConflictResolution.cancel),
            child: const Text('Cancel'),
          ),
          AeroDialogAction(
            onPressed: () => Navigator.pop(ctx, ConflictResolution.skip),
            child: Text(isSingle ? 'Skip' : 'Skip Existing'),
          ),
          AeroDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, ConflictResolution.replace),
            child: Text(isSingle ? 'Replace' : 'Replace All'),
          ),
        ],
      ),
    );

    if (choice == null || choice == ConflictResolution.cancel) {
      return null;
    }

    if (choice == ConflictResolution.skip) {
      final conflictingSet = conflictingItems.map((e) => e.name.toLowerCase()).toSet();
      return items
          .where((i) => alreadyThere.contains(i) || !conflictingSet.contains(i.name.toLowerCase()))
          .toList();
    }

    // Replace All
    return items;
  }

  Future<void> copyItems({
    required List<VfsNode> items,
    required String targetDirPath,
    required VfsProvider targetVfs,
    required VfsProvider sourceVfs,
  }) async {
    await TransferManagerService.instance.startTransfer(
      items: items,
      targetDirPath: targetDirPath,
      targetVfs: targetVfs,
      sourceVfs: sourceVfs,
      isMove: false,
    );
  }

  Future<void> moveItems({
    required List<VfsNode> items,
    required String targetDirPath,
    required VfsProvider targetVfs,
    required VfsProvider sourceVfs,
  }) async {
    await TransferManagerService.instance.startTransfer(
      items: items,
      targetDirPath: targetDirPath,
      targetVfs: targetVfs,
      sourceVfs: sourceVfs,
      isMove: true,
    );
  }

  /// Explains why [action] does nothing for files on a network drive or another AeroLink device.
  /// Returns true if the action has to stop. Pass [onTop] in players, whose controls are at the bottom.
  bool blockedForNetwork(
    BuildContext context,
    Iterable<VfsNode> items,
    NetworkBlockedAction action, {
    bool onTop = false,
  }) {
    final remote = items.where((e) => e.isRemote).length;
    if (remote == 0) return false;
    _showNotice(
      context,
      '${action.reason} Copy ${remote == 1 ? 'it' : 'them'} to your phone first.',
      onTop: onTop,
    );
    return true;
  }

  void _showNotice(BuildContext context, String message, {bool onTop = false}) {
    if (!context.mounted) return;
    AeroToast.show(
      context,
      message: message,
      tone: AeroToastTone.warning,
      position: onTop ? AeroToastPosition.top : AeroToastPosition.bottom,
      topOffset: onTop ? MediaQuery.of(context).padding.top + 64 : null,
    );
  }

  /// Shares files. Files on a server or AeroLink device are downloaded to this phone first.
  Future<void> shareItems(
    BuildContext context,
    List<VfsNode> items, {
    bool onTop = false,
    VfsProvider? vfs,
  }) async {
    if (items.isEmpty) return;
    final chosen = items.where((e) => !e.isDirectory).toList();
    if (chosen.isEmpty) {
      _showNotice(context, "Folders can't be shared. Open the folder and select files.", onTop: onTop);
      return;
    }
    final local = await RemoteFiles.instance.fetch(context, chosen, vfs: vfs, onTop: onTop);
    if (local == null || local.isEmpty) return;
    final files = [for (final f in local) XFile(f.path)];
    try {
      await SharePlus.instance.share(ShareParams(files: files));
    } catch (e) {
      LogService.instance.error('FILE_OPS', 'Share failed: $e');
      if (context.mounted) _showNotice(context, 'Could not share the selected files', onTop: onTop);
    }
  }

  /// Opens a file in the phone's default app for it. A file on a server or AeroLink device is
  /// downloaded to this phone first.
  Future<void> openFile(BuildContext context, VfsNode node, {bool onTop = false, VfsProvider? vfs}) async {
    if (node.isDirectory) return;
    if (node.extension == '.apk') return explainApk(context, node);
    if (node.isRemote) {
      final local = await RemoteFiles.instance.fetch(context, [node], vfs: vfs, onTop: onTop);
      if (local == null || local.isEmpty || !context.mounted) return;
      node = RemoteFiles.localNode(node, local.first);
    }
    String? problem;
    try {
      final result = await OpenFilex.open(node.path);
      problem = switch (result.type) {
        ResultType.done => null,
        ResultType.noAppToOpen => 'No app found to open "${node.name}"',
        _ => 'Could not open "${node.name}"',
      };
    } catch (_) {
      problem = 'Could not open "${node.name}"';
    }
    if (problem != null && context.mounted) _showNotice(context, problem, onTop: onTop);
  }

  /// Lets the user choose an app for the file.
  Future<void> openWith(BuildContext context, VfsNode node, {bool onTop = false, VfsProvider? vfs}) async {
    if (node.isDirectory) return;
    if (node.extension == '.apk') return explainApk(context, node);
    if (node.isRemote) {
      final local = await RemoteFiles.instance.fetch(context, [node], vfs: vfs, onTop: onTop);
      if (local == null || local.isEmpty || !context.mounted) return;
      node = RemoteFiles.localNode(node, local.first);
    }
    try {
      if (Platform.isAndroid) {
        final success = await _storageChannel.invokeMethod<bool>('openWith', {
          'path': node.path,
          'mimeType': node.mimeType,
        });
        if (success == true) return;
      }
    } catch (_) {}

    if (context.mounted) await openFile(context, node, onTop: onTop);
  }

  /// AeroFiles does not ask for the permission to install apps, and Android refuses an install
  /// started by an app without it. The phone's own Files app can do it.
  Future<void> explainApk(BuildContext context, VfsNode node) async {
    final open = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: const Text('Install This App?'),
        content: Text(
          node.isRemote
              ? 'AeroFiles can\'t install apps. Copy "${node.name}" to your phone, then open it from '
                  'your phone\'s own Files app.'
              : 'AeroFiles can\'t install apps. Open "${node.name}" from your phone\'s own Files app '
                  'instead. It is in:\n\n${p.dirname(node.path).replaceFirst('/storage/emulated/0', 'Main Storage')}',
        ),
        actions: [
          AeroDialogAction(child: const Text('Close'), onPressed: () => Navigator.pop(ctx, false)),
          if (!node.isRemote)
            AeroDialogAction(
              isDefaultAction: true,
              child: const Text('Open Files App'),
              onPressed: () => Navigator.pop(ctx, true),
            ),
        ],
      ),
    );
    if (open == true && context.mounted) await openSystemFiles(context);
  }

  /// Opens the phone's own Files app, at Downloads or at the main storage.
  Future<void> openSystemFiles(BuildContext context, {bool downloads = false}) async {
    var opened = false;
    try {
      opened = await _storageChannel
              .invokeMethod<bool>('openSystemFiles', {'downloads': downloads}) ??
          false;
    } catch (_) {}
    if (!opened && context.mounted) _showNotice(context, 'Could not open the Files app');
  }

  /// Opens a web page in the browser.
  Future<void> openUrl(BuildContext context, String url) async {
    try {
      if (await _storageChannel.invokeMethod<bool>('openUrl', {'url': url}) == true) return;
    } catch (_) {}
    if (context.mounted) _showNotice(context, 'No browser found to open the link');
  }

  /// Shows what is known about the files. For a single video or song on this phone that includes its
  /// length, resolution and formats.
  void showInfo(BuildContext context, List<VfsNode> nodes) => showNodeInfo(context, nodes);
}

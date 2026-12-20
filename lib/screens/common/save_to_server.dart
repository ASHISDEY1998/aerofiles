import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:path/path.dart' as p;

import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../widgets/aero_toast.dart';

/// Sends a file made on this phone from server files (a trimmed clip, a merged video, an
/// edited photo) into [folder] on [vfs], through the transfer queue. The copy on this phone
/// is removed once it is there. False if nothing was sent.
Future<bool> saveToServer(BuildContext context, String localPath, VfsProvider vfs, String folder) async {
  final file = File(localPath);
  if (!await file.exists() || !context.mounted) return false;
  final stat = await file.stat();
  if (!context.mounted) return false;
  final node = VfsNode(
    path: localPath,
    name: p.basename(localPath),
    size: stat.size,
    isDirectory: false,
    modified: stat.modified,
  );
  final items = await FileOperationService.instance.resolveConflicts(
    context: context,
    items: [node],
    targetDirPath: folder,
    targetVfs: vfs,
    isMove: true,
  );
  if (items == null || items.isEmpty || !context.mounted) return false;
  AeroToast.show(context, message: 'Saving "${node.name}" to ${vfs.displayName}', tone: AeroToastTone.info);
  await FileOperationService.instance.moveItems(
    items: items,
    targetDirPath: folder,
    targetVfs: vfs,
    sourceVfs: LocalVfs(),
  );
  return true;
}

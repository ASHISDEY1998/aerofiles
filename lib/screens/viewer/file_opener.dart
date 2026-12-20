import 'package:flutter/cupertino.dart';

import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/quick_access_service.dart';
import '../../services/vfs/remote_files.dart';
import '../../services/vfs/vfs_provider.dart';
import '../player/image_viewer_screen.dart';
import '../player/universal_audio_player_screen.dart';
import '../player/universal_video_player_screen.dart';
import 'pdf_viewer_screen.dart';
import 'text_viewer_screen.dart';

/// Opens [node] in AeroFiles' own viewer for it: PDF or text. False if it has none.
/// The viewers read a real file, so one on a server or AeroLink device is downloaded first.
/// True also when that download was canceled or failed (the user was told), so nothing else opens.
Future<bool> openInBuiltInViewer(
  BuildContext context,
  VfsNode node, {
  bool remember = true,
  VfsProvider? vfs,
}) async {
  if (node.isDirectory) return false;
  final isPdf = node.extension == '.pdf';
  if (!isPdf && !TextViewerScreen.canShow(node)) return false;
  if (remember) QuickAccessService.instance.addRecent(node);
  var shown = node;
  if (node.isRemote) {
    final local = await RemoteFiles.instance.fetch(context, [node], vfs: vfs);
    if (local == null || local.isEmpty || !context.mounted) return true;
    shown = RemoteFiles.localNode(node, local.first);
  }
  final original = identical(shown, node) ? null : node;
  final Widget screen =
      isPdf ? PdfViewerScreen(node: shown, original: original) : TextViewerScreen(node: shown, original: original);
  await Navigator.push(context, CupertinoPageRoute(builder: (_) => screen));
  return true;
}

/// Opens one file on its own, as from Recent Files or a home screen widget.
/// [remember] adds it to Recent Files; not for a look from the duplicate finder.
Future<void> openSingleFile(BuildContext context, VfsNode node, VfsProvider vfs, {bool remember = true}) async {
  if (remember) QuickAccessService.instance.addRecent(node);
  if (node.isVideo) {
    final uri = await vfs.getPlaybackUri(node.path);
    if (!context.mounted) return;
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => UniversalVideoPlayerScreen(
          title: node.name,
          playbackUri: uri,
          playlist: [node],
          initialIndex: 0,
          vfs: vfs,
        ),
      ),
    );
  } else if (node.isImage) {
    await Navigator.push(
      context,
      CupertinoPageRoute(builder: (_) => ImageViewerScreen(images: [node], initialIndex: 0, vfs: vfs)),
    );
  } else if (node.isAudio) {
    await Navigator.push(
      context,
      CupertinoPageRoute(builder: (_) => UniversalAudioPlayerScreen(playlist: [node], initialIndex: 0, vfs: vfs)),
    );
  } else if (!await openInBuiltInViewer(context, node, remember: false, vfs: vfs) && context.mounted) {
    await FileOperationService.instance.openFile(context, node, vfs: vfs);
  }
}

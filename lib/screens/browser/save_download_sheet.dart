import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../models/vfs_node.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/remote_files.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../services/web/browser_store.dart';
import '../../services/web/download_service.dart';
import '../../services/web/hls.dart';
import '../../services/web/web_links.dart';
import '../../widgets/aero_toast.dart';
import '../common/destination_picker_screen.dart';

/// The folder picker for a download: a folder on this phone or on a saved server.
Future<(VfsProvider, String)?> pickDownloadFolder(BuildContext context, String name) async {
  final node = VfsNode(path: '/$name', name: name, size: 0, isDirectory: false, modified: DateTime.now());
  final result = await Navigator.of(context, rootNavigator: true).push<Map<String, dynamic>>(
    CupertinoPageRoute(
      builder: (_) => DestinationPickerScreen(actionTitle: 'Save', itemsToTransfer: [node], localVfs: LocalVfs()),
    ),
  );
  if (result == null) return null;
  return (result['vfs'] as VfsProvider, result['path'] as String);
}

/// Asks for the name and the folder, then starts the download. True if it started.
Future<bool> askAndDownload(
  BuildContext context, {
  required String url,
  required String name,
  String? referer,
  String? userAgent,
  bool hls = false,
  bool dash = false,
  int estimate = -1,
  String? audioUrl,
  Map<String, String> sent = const {},
}) async {
  if (isBlockedForDownload(url) || (referer != null && isBlockedForDownload(referer))) {
    AeroToast.show(context, message: 'Downloading from YouTube is not allowed', tone: AeroToastTone.warning);
    return false;
  }
  // A link to a stream is only its list of pieces: find the video behind it
  if (!hls && (isHlsUrl(url) || isDashUrl(url))) {
    VideoChoice? best;
    try {
      best = (await DownloadService.instance.findVideos([url], referer: referer, userAgent: userAgent, sent: sent)).firstOrNull;
    } on HlsError catch (e) {
      if (context.mounted) AeroToast.show(context, message: e.message, tone: AeroToastTone.warning);
      return false;
    }
    if (!context.mounted) return false;
    if (best == null) {
      AeroToast.show(context, message: 'Could not reach the video', tone: AeroToastTone.error);
      return false;
    }
    (url, hls, dash, audioUrl, estimate) = (best.url, true, best.dash, best.audio, best.size);
    name = videoName('', name, stream: true);
  }
  final nameField = TextEditingController(text: name);
  VfsProvider vfs = LocalVfs();
  var folder = BrowserStore.downloadFolder;
  // The chosen server, if it answers now
  final chosen = BrowserStore.downloadServer;
  if (chosen != null) {
    final server = await RemoteFiles.instance.vfsFor(chosen.id, turnOnTailscale: false);
    if (server != null) (vfs, folder) = (server, chosen.path);
    if (!context.mounted) return false;
  }

  final start = await showModalBottomSheet<bool>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    builder: (sheet) => StatefulBuilder(
      builder: (sheet, setSheet) => Padding(
        padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + MediaQuery.of(sheet).viewInsets.bottom),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Download', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
              const SizedBox(height: 12),
              TextField(
                controller: nameField,
                decoration: const InputDecoration(labelText: 'File name'),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(CupertinoIcons.folder),
                title: Text(vfs is LocalVfs ? 'This phone' : vfs.displayName),
                subtitle: Text(folder, maxLines: 2, overflow: TextOverflow.ellipsis),
                trailing: const Text('Change'),
                onTap: () async {
                  final picked = await pickDownloadFolder(sheet, safeFileName(nameField.text));
                  if (picked != null) setSheet(() => (vfs, folder) = picked);
                },
              ),
              if (nameField.text.toLowerCase().endsWith('.apk'))
                const Padding(
                  padding: EdgeInsets.only(bottom: 8),
                  child: Text(
                    'This is an app installer. Only install it if you trust this site.',
                    style: TextStyle(color: Colors.orange),
                  ),
                ),
              CupertinoButton.filled(onPressed: () => Navigator.pop(sheet, true), child: const Text('Download')),
            ],
          ),
        ),
      ),
    ),
  );
  if (start != true || !context.mounted) return false;

  var finalName = safeFileName(nameField.text);
  // Keep the ending if it was typed away
  final dot = name.lastIndexOf('.');
  if (dot > 0 && !finalName.contains('.')) finalName += name.substring(dot);
  final local = vfs is LocalVfs;
  try {
    await DownloadService.instance.add(
      url: url,
      sent: sent,
      name: finalName,
      folder: local ? folder : '',
      referer: referer,
      userAgent: userAgent,
      hls: hls,
      dash: dash,
      estimate: estimate,
      audioUrl: audioUrl,
      server: local ? null : vfs,
      serverFolder: local ? null : folder,
    );
    return true;
  } catch (e) {
    if (context.mounted) {
      AeroToast.show(context, message: 'Could not start the download', tone: AeroToastTone.error);
    }
    return false;
  }
}

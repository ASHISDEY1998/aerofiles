import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../services/security/encrypted_folder_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../services/web/browser_store.dart';
import '../../services/web/download_service.dart';
import '../../services/web/web_links.dart';
import '../../models/vfs_node.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import '../common/destination_picker_screen.dart';

/// Asks first, then removes history, cookies and cache.
Future<void> confirmClearBrowsingData(BuildContext context) async {
  final yes = await showCupertinoDialog<bool>(
    context: context,
    builder: (dialog) => AeroDialog(
      title: const Text('Clear browsing data?'),
      content: const Text(
        'History, cookies and cache are removed. You will be signed out of websites. '
        'Bookmarks and downloads stay.',
      ),
      actions: [
        AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
        AeroDialogAction(
          isDestructiveAction: true,
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('Clear'),
        ),
      ],
    ),
  );
  if (yes != true) return;
  await BrowserStore.clearBrowsingData();
  if (context.mounted) AeroToast.show(context, message: 'Browsing data cleared');
}

class BrowserSettingsScreen extends StatefulWidget {
  const BrowserSettingsScreen({super.key});

  @override
  State<BrowserSettingsScreen> createState() => _BrowserSettingsScreenState();
}

class _BrowserSettingsScreenState extends State<BrowserSettingsScreen> {
  Future<void> _choose<T>(String title, T current, Map<T, String> options, Future<void> Function(T) set) async {
    final picked = await showCupertinoModalPopup<T>(
      context: context,
      builder: (sheet) => AeroActionSheet(
        title: Text(title),
        actions: [
          for (final e in options.entries)
            AeroSheetAction(label: e.value, selected: e.key == current, onPressed: () => Navigator.pop(sheet, e.key)),
        ],
      ),
    );
    if (picked == null) return;
    await set(picked);
    if (mounted) setState(() {});
  }

  Future<void> _pickFolder() async {
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      CupertinoPageRoute(
        builder: (_) => DestinationPickerScreen(
          actionTitle: 'Use',
          itemsToTransfer: [
            VfsNode(path: '/download', name: 'download', size: 0, isDirectory: false, modified: DateTime.now()),
          ],
          localVfs: LocalVfs(),
        ),
      ),
    );
    if (result == null) return;
    final vfs = result['vfs'] as VfsProvider;
    final path = result['path'] as String;
    if (vfs is EncryptedFolderVfs) {
      if (mounted) {
        AeroToast.show(context, message: 'An encrypted folder cannot be the download folder', tone: AeroToastTone.warning);
      }
      return;
    }
    if (vfs is LocalVfs) {
      await BrowserStore.setDownloadFolder(path);
    } else {
      await BrowserStore.setDownloadServer(vfs.providerId, path, vfs.displayName);
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final connections = DownloadService.instance.connections;
    return Scaffold(
      appBar: AppBar(title: const Text('Browser settings')),
      body: ListView(
        children: [
          ListTile(
            leading: const Icon(CupertinoIcons.folder),
            title: const Text('Download folder'),
            subtitle: Text(BrowserStore.downloadPlace),
            onTap: _pickFolder,
          ),
          SwitchListTile(
            secondary: const Icon(CupertinoIcons.wifi),
            title: const Text('Download on Wi-Fi only'),
            subtitle: const Text('Downloads wait while you are on mobile data'),
            value: DownloadService.instance.wifiOnly,
            onChanged: (only) async {
              await BrowserStore.setWifiOnly(only);
              if (mounted) setState(() {});
            },
          ),
          ListTile(
            leading: const Icon(CupertinoIcons.bolt),
            title: const Text('Connections per download'),
            subtitle: Text(connections == 1 ? '1 (no splitting)' : '$connections parts at once'),
            onTap: () => _choose<int>('Connections per download', connections, const {
              1: '1 (no splitting)',
              4: '4 (recommended)',
              8: '8',
            }, BrowserStore.setConnections),
          ),
          SwitchListTile(
            secondary: const Icon(CupertinoIcons.shield),
            title: const Text('Block ads and pop-ups'),
            subtitle: const Text('Stops common ad and tracker sites. Turn off if a page breaks, then reload'),
            value: BrowserStore.blockAds,
            onChanged: (block) async {
              await BrowserStore.setBlockAds(block);
              if (mounted) setState(() {});
            },
          ),
          ListTile(
            leading: const Icon(CupertinoIcons.search),
            title: const Text('Search engine'),
            subtitle: Text(BrowserStore.searchEngine),
            onTap: () => _choose<String>('Search engine', BrowserStore.searchEngine, {
              for (final name in searchEngines.keys) name: name,
            }, BrowserStore.setSearchEngine),
          ),
          ListTile(
            leading: const Icon(CupertinoIcons.trash),
            title: const Text('Clear browsing data'),
            onTap: () => confirmClearBrowsingData(context),
          ),
        ],
      ),
    );
  }
}

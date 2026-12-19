import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../../models/vfs_node.dart';
import '../../services/quick_access_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/file_tile.dart';
import '../viewer/file_opener.dart';
import 'directory_browser_screen.dart';

/// [recents] as files, skipping any that can no longer be read.
List<VfsNode> recentNodes(List<RecentFile> recents) {
  final nodes = <VfsNode>[];
  for (final r in recents) {
    try {
      final stat = File(r.path).statSync();
      if (stat.type != FileSystemEntityType.file) continue;
      nodes.add(VfsNode(
        path: r.path,
        name: p.basename(r.path),
        size: stat.size,
        isDirectory: false,
        modified: stat.modified,
      ));
    } catch (_) {}
  }
  return nodes;
}

/// Files opened lately, newest first.
class RecentFilesScreen extends StatelessWidget {
  final LocalVfs localVfs;

  const RecentFilesScreen({super.key, required this.localVfs});

  Future<void> _showOptions(BuildContext context, VfsNode node) {
    return showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: Text(node.name, maxLines: 2, overflow: TextOverflow.ellipsis),
        actions: [
          AeroSheetAction(
            icon: CupertinoIcons.folder,
            label: 'Show in Folder',
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(
                context,
                CupertinoPageRoute(
                  builder: (_) => DirectoryBrowserScreen(
                    vfs: localVfs,
                    initialPath: p.dirname(node.path),
                    title: p.basename(p.dirname(node.path)),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return ListenableBuilder(
      listenable: QuickAccessService.instance,
      builder: (context, _) {
        final nodes = recentNodes(QuickAccessService.instance.recents);
        return Scaffold(
          backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
          appBar: AppBar(
            title: const Text('Recent Files'),
            actions: [
              if (nodes.isNotEmpty)
                TextButton(
                  onPressed: () async {
                    final ok = await showCupertinoDialog<bool>(
                      context: context,
                      builder: (ctx) => AeroDialog(
                        title: const Text('Clear Recent Files?'),
                        content: const Text('Only the list is cleared. The files stay where they are.'),
                        actions: [
                          AeroDialogAction(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
                          AeroDialogAction(
                            isDestructiveAction: true,
                            onPressed: () => Navigator.pop(ctx, true),
                            child: const Text('Clear'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) QuickAccessService.instance.clearRecents();
                  },
                  child: const Text('Clear'),
                ),
            ],
          ),
          body: nodes.isEmpty
              ? Center(
                  child: Text(
                    'Files you open appear here.',
                    style: TextStyle(color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  itemCount: nodes.length,
                  itemBuilder: (_, i) => FileTile(
                    node: nodes[i],
                    vfs: localVfs,
                    onTap: () => openSingleFile(context, nodes[i], localVfs),
                    onLongPress: () => _showOptions(context, nodes[i]),
                    onMenuPressed: () => _showOptions(context, nodes[i]),
                  ),
                ),
        );
      },
    );
  }
}

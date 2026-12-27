import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../models/vfs_node.dart';
import '../../services/media/thumbnail_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/web/download_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import '../viewer/file_opener.dart';
import 'browser_tab.dart';
import 'save_download_sheet.dart';

String sizeText(int bytes) =>
    bytes < 1048576 ? '${(bytes / 1024).toStringAsFixed(0)} KB' : '${(bytes / 1048576).toStringAsFixed(1)} MB';

/// How much has arrived, out of how much.
String _amount(WebDownload d) {
  final got = sizeText(d.received);
  if (d.status == DownloadStatus.done || d.status == DownloadStatus.sent) return sizeText(d.total);
  if (d.total > 0) return '$got / ${sizeText(d.total)}';
  return d.estimate > 0 ? '$got / about ${sizeText(d.estimate)}' : got;
}

/// What is happening, in one line.
String downloadStatusText(WebDownload d) => switch (d.status) {
  DownloadStatus.queued => 'Waiting',
  DownloadStatus.running =>
    d.error ??
        [
          d.speed > 0 ? '${sizeText(d.speed.round())}/s' : 'Starting',
          if (d.openConnections > 1) '${d.openConnections} parts at once',
          if (d.direct) 'straight to server',
        ].join(' · '),
  DownloadStatus.paused => 'Paused',
  DownloadStatus.failed => d.error ?? 'Failed',
  DownloadStatus.done => 'Saved. Tap to open',
  DownloadStatus.ready => d.error ?? 'Downloaded. Choose a server folder',
  DownloadStatus.sent => d.direct ? 'Saved on your server' : 'Handed to the transfer queue for your server',
};

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final service = DownloadService.instance;
    return DefaultTabController(
      length: 2,
      child: ListenableBuilder(
        listenable: service,
        builder: (context, _) {
          final finished = service.items.where((d) => d.status == DownloadStatus.done || d.status == DownloadStatus.sent);
          final progress = service.items.where((d) => !finished.contains(d));
          return Scaffold(
            appBar: AppBar(
              title: const Text('Downloads'),
              bottom: TabBar(
                tabs: [
                  Tab(text: 'Progress (${progress.length})'),
                  Tab(text: 'Finished (${finished.length})'),
                ],
              ),
            ),
            body: TabBarView(
              children: [
                _list(progress.toList(), 'Nothing is downloading'),
                finished.isEmpty
                    ? _list(const [], 'No finished downloads')
                    : Column(
                        children: [
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton.icon(
                              onPressed: () => _confirmClear(context),
                              icon: const Icon(CupertinoIcons.trash, size: 18),
                              label: const Text('Clear all records'),
                            ),
                          ),
                          Expanded(child: _list(finished.toList(), 'No finished downloads')),
                        ],
                      ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _confirmClear(BuildContext context) async {
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => AeroDialog(
        title: const Text('Clear all records?'),
        content: const Text('Only this list is emptied. The downloaded files are not deleted.'),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          AeroDialogAction(onPressed: () => Navigator.pop(dialog, true), child: const Text('Clear')),
        ],
      ),
    );
    if (yes == true) DownloadService.instance.clearFinished();
  }

  Widget _list(List<WebDownload> items, String empty) {
    if (items.isEmpty) return Center(child: Text(empty));
    return ListView.separated(
      itemCount: items.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, i) => _DownloadRow(items[i]),
    );
  }
}

class _DownloadRow extends StatelessWidget {
  const _DownloadRow(this.d);
  final WebDownload d;

  /// Opens in AeroFiles' own player or viewer.
  Future<void> _open(BuildContext context) async {
    final file = File(d.path);
    if (!await file.exists()) {
      if (context.mounted) {
        AeroToast.show(context, message: 'This file was moved or deleted', tone: AeroToastTone.warning);
      }
      return;
    }
    final stat = await file.stat();
    if (!context.mounted) return;
    await openSingleFile(
      context,
      VfsNode(path: d.path, name: d.name, size: stat.size, isDirectory: false, modified: stat.modified),
      LocalVfs(),
    );
  }

  /// Removing a finished one only forgets it; anything else throws data away, so it asks.
  Future<void> _remove(BuildContext context) async {
    if (d.status != DownloadStatus.done && d.status != DownloadStatus.sent) {
      final yes = await showCupertinoDialog<bool>(
        context: context,
        builder: (dialog) => AeroDialog(
          title: const Text('Delete this download?'),
          content: Text('${d.name} is not finished. What has arrived is deleted.'),
          actions: [
            AeroDialogAction(onPressed: () => Navigator.pop(dialog, false), child: const Text('Keep')),
            AeroDialogAction(
              isDestructiveAction: true,
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (yes != true) return;
    }
    await DownloadService.instance.remove(d);
  }

  @override
  Widget build(BuildContext context) {
    final service = DownloadService.instance;
    final theme = Theme.of(context);
    final small = theme.textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]);
    final unfinished = d.status != DownloadStatus.done && d.status != DownloadStatus.sent;
    return InkWell(
      onTap: d.status == DownloadStatus.done ? () => _open(context) : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Thumb(d),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(d.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 8),
                  if (unfinished) ...[
                    SizedBox(
                      height: 5,
                      width: double.infinity,
                      child: CustomPaint(
                        painter: _PartsBar(
                          d.filled,
                          track: theme.colorScheme.onSurface.withValues(alpha: 0.12),
                          fill: d.isActive ? AppleColors.systemBlue : Colors.orange,
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                  ],
                  Text(_amount(d), style: small),
                  Text(downloadStatusText(d), style: small?.copyWith(color: d.isActive ? AppleColors.systemBlue : null)),
                ],
              ),
            ),
            Column(
              children: [
                IconButton(
                  tooltip: 'Remove from list',
                  icon: const Icon(CupertinoIcons.xmark, size: 18),
                  onPressed: () => _remove(context),
                ),
                if (d.isActive)
                  IconButton(tooltip: 'Pause', icon: const Icon(CupertinoIcons.pause), onPressed: () => service.pause(d))
                else if (d.expired && d.referer != null)
                  IconButton(
                    tooltip: 'Open the page for a new link',
                    icon: const Icon(CupertinoIcons.compass),
                    onPressed: () {
                      BrowserTab.openRequest.value = d.referer;
                      Navigator.pop(context);
                    },
                  )
                else if (d.status == DownloadStatus.paused || d.status == DownloadStatus.failed)
                  IconButton(tooltip: 'Resume', icon: const Icon(CupertinoIcons.play), onPressed: () => service.resume(d))
                else if (d.status == DownloadStatus.ready)
                  IconButton(
                    tooltip: 'Send to server',
                    icon: const Icon(CupertinoIcons.cloud_upload),
                    onPressed: () async {
                      if (await service.sendToChosenServer(d) || !context.mounted) return;
                      final picked = await pickDownloadFolder(context, d.name);
                      if (picked != null) await service.sendToServer(d, picked.$1, picked.$2);
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// A picture of a finished video or image; an icon until there is one.
class _Thumb extends StatelessWidget {
  const _Thumb(this.d);
  final WebDownload d;

  @override
  Widget build(BuildContext context) {
    final node = VfsNode(path: d.path, name: d.name, size: 0, isDirectory: false, modified: DateTime(0));
    final blank = ColoredBox(
      color: AppleColors.systemBlue,
      child: Icon(node.isVideo ? CupertinoIcons.film : CupertinoIcons.doc, color: Colors.white),
    );
    Widget child = blank;
    if (d.status == DownloadStatus.done && node.isVideo) {
      child = FutureBuilder(
        future: ThumbnailService.instance.getVideoThumbnail(d.path),
        builder: (context, shot) =>
            shot.data == null ? blank : Image.memory(shot.data!, fit: BoxFit.cover, gaplessPlayback: true),
      );
    } else if (d.status == DownloadStatus.done && node.isImage) {
      child = Image.file(File(d.path), fit: BoxFit.cover, cacheWidth: 168, errorBuilder: (_, _, _) => blank);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(10),
      child: SizedBox(width: 56, height: 56, child: child),
    );
  }
}

/// A bar that fills wherever bytes have arrived, so parts fetched side by side can be seen.
class _PartsBar extends CustomPainter {
  _PartsBar(this.filled, {required this.track, required this.fill});
  final List<(double, double)> filled;
  final Color track;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = track);
    final paint = Paint()..color = fill;
    for (final (from, to) in filled) {
      canvas.drawRect(Rect.fromLTRB(from * size.width, 0, to * size.width, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_PartsBar old) => true;
}

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';

import '../../services/web/download_service.dart';
import '../../theme/apple_theme.dart';
import 'downloads_screen.dart';

/// The card at the top right of the page that shows downloads while you keep browsing.
class DownloadsPanel extends StatelessWidget {
  const DownloadsPanel({super.key, required this.onClose, required this.onSeeAll});
  final VoidCallback onClose;
  final VoidCallback onSeeAll;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final service = DownloadService.instance;
    return Material(
      color: dark ? AppleColors.darkCard : AppleColors.lightCard,
      elevation: 8,
      borderRadius: BorderRadius.circular(16),
      clipBehavior: Clip.antiAlias,
      child: ListenableBuilder(
        listenable: service,
        builder: (context, _) {
          // What is running first, then the newest
          final shown = [
            ...service.items.where((d) => d.isActive),
            ...service.items.where((d) => !d.isActive),
          ].take(3).toList();
          return Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const SizedBox(width: 16),
                  const Expanded(
                    child: Text('Downloads', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  IconButton(tooltip: 'Hide', icon: const Icon(CupertinoIcons.xmark, size: 18), onPressed: onClose),
                ],
              ),
              if (shown.isEmpty) const Padding(padding: EdgeInsets.all(16), child: Text('No downloads yet')),
              for (final d in shown)
                InkWell(
                  onTap: d.status == DownloadStatus.done ? () => OpenFilex.open(d.path) : null,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 4, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(d.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                              const SizedBox(height: 4),
                              if (d.isActive) ...[
                                LinearProgressIndicator(
                                  value: d.progress,
                                  minHeight: 4,
                                  borderRadius: BorderRadius.circular(2),
                                ),
                                const SizedBox(height: 4),
                              ],
                              Text(
                                downloadStatusText(d),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(
                                  context,
                                ).textTheme.bodySmall?.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
                              ),
                            ],
                          ),
                        ),
                        if (d.isActive)
                          IconButton(
                            tooltip: 'Pause',
                            icon: const Icon(CupertinoIcons.pause, size: 20),
                            onPressed: () => service.pause(d),
                          )
                        else if (d.status == DownloadStatus.paused || d.status == DownloadStatus.failed)
                          IconButton(
                            tooltip: 'Resume',
                            icon: const Icon(CupertinoIcons.play, size: 20),
                            onPressed: () => service.resume(d),
                          )
                        else
                          const Padding(
                            padding: EdgeInsets.all(12),
                            child: Icon(CupertinoIcons.checkmark_circle_fill, size: 20, color: AppleColors.systemBlue),
                          ),
                      ],
                    ),
                  ),
                ),
              TextButton(onPressed: onSeeAll, child: const Text('All downloads')),
            ],
          );
        },
      ),
    );
  }
}

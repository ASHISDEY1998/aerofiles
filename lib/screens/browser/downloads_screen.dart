import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';

import '../../services/web/download_service.dart';
import 'save_download_sheet.dart';

String sizeText(int bytes) =>
    bytes < 1048576 ? '${(bytes / 1024).toStringAsFixed(0)} KB' : '${(bytes / 1048576).toStringAsFixed(1)} MB';

String _amount(WebDownload d) {
  final got = sizeText(d.received);
  if (d.total > 0) return '$got of ${sizeText(d.total)}';
  return d.estimate > 0 ? '$got of about ${sizeText(d.estimate)}' : got;
}

/// One line about where a download stands.
String downloadStatusText(WebDownload d) {
  final speed = d.speed > 0 ? ' · ${sizeText(d.speed.round())}/s' : '';
  return switch (d.status) {
    DownloadStatus.queued => 'Waiting',
    DownloadStatus.running => d.error ?? _amount(d) + speed,
    DownloadStatus.paused => 'Paused · ${sizeText(d.received)}',
    DownloadStatus.failed => d.error ?? 'Failed',
    DownloadStatus.done => 'Saved · ${sizeText(d.total)}',
    DownloadStatus.ready => d.error ?? 'Downloaded. Choose a server folder',
    DownloadStatus.sent => 'Handed to the transfer queue for your server',
  };
}

class DownloadsScreen extends StatelessWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final service = DownloadService.instance;
    return Scaffold(
      appBar: AppBar(title: const Text('Downloads')),
      body: ListenableBuilder(
        listenable: service,
        builder: (context, _) {
          if (service.items.isEmpty) return const Center(child: Text('No downloads yet'));
          return ListView.builder(
            itemCount: service.items.length,
            itemBuilder: (context, i) {
              final d = service.items[i];
              return ListTile(
                title: Text(d.name, maxLines: 2, overflow: TextOverflow.ellipsis),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(downloadStatusText(d)),
                    if (d.status == DownloadStatus.running)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: LinearProgressIndicator(value: d.progress),
                      ),
                  ],
                ),
                onTap: d.status == DownloadStatus.done ? () => OpenFilex.open(d.path) : null,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (d.isActive)
                      IconButton(
                        tooltip: 'Pause',
                        icon: const Icon(CupertinoIcons.pause),
                        onPressed: () => service.pause(d),
                      ),
                    if (d.status == DownloadStatus.paused || d.status == DownloadStatus.failed)
                      IconButton(
                        tooltip: 'Resume',
                        icon: const Icon(CupertinoIcons.play),
                        onPressed: () => service.resume(d),
                      ),
                    if (d.status == DownloadStatus.ready)
                      IconButton(
                        tooltip: 'Send to server',
                        icon: const Icon(CupertinoIcons.cloud_upload),
                        onPressed: () async {
                          final picked = await pickDownloadFolder(context, d.name);
                          if (picked != null) await service.sendToServer(d, picked.$1, picked.$2);
                        },
                      ),
                    IconButton(
                      tooltip: 'Remove from list',
                      icon: const Icon(CupertinoIcons.xmark),
                      onPressed: () => service.remove(d),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

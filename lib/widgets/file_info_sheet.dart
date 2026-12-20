import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../models/vfs_node.dart';
import '../services/media/video_editor_service.dart';
import '../services/vfs/remote_files.dart';
import '../theme/apple_theme.dart';
import 'aero_dialog.dart';
import 'aero_toast.dart';

class InfoRow {
  final String label;
  final String value;
  final bool copyable;
  const InfoRow(this.label, this.value, {this.copyable = false});
}

String formatInfoDate(DateTime date) => DateFormat('d MMM yyyy, HH:mm').format(date);

String _bytes(int size) {
  final exact = '${NumberFormat('#,###').format(size)} bytes';
  if (size < 1024) return exact;
  return '${VfsNode(path: '', name: '', size: size, isDirectory: false, modified: DateTime(0)).formattedSize} ($exact)';
}

/// The app's only details view.
Future<void> showInfoSheet(
  BuildContext context, {
  required String title,
  required List<InfoRow> rows,
  Future<List<InfoRow>>? moreRows,
}) {
  return showCupertinoModalPopup<void>(
    context: context,
    builder: (_) => AeroActionSheet(
      title: Text(title, maxLines: 3, overflow: TextOverflow.ellipsis),
      closeLabel: 'Done',
      actions: [
        if (moreRows != null)
          FutureBuilder<List<InfoRow>>(
            future: moreRows,
            builder: (_, snapshot) => snapshot.connectionState != ConnectionState.done
                ? const Padding(padding: EdgeInsets.all(12), child: CupertinoActivityIndicator())
                : _InfoRows(snapshot.data ?? const []),
          ),
        _InfoRows(rows),
      ],
    ),
  );
}

void showNodeInfo(BuildContext context, List<VfsNode> nodes) {
  if (nodes.isEmpty) return;
  if (nodes.length > 1) {
    final folders = nodes.where((n) => n.isDirectory).length;
    final files = nodes.length - folders;
    final size = nodes.where((n) => !n.isDirectory).fold(0, (sum, n) => sum + n.size);
    showInfoSheet(context, title: '${nodes.length} items', rows: [
      if (files > 0) InfoRow('Files', '$files'),
      if (folders > 0) InfoRow('Folders', '$folders'),
      if (files > 0) InfoRow(folders > 0 ? 'Files size' : 'Total size', _bytes(size)),
    ]);
    return;
  }

  final node = nodes.single;
  final isMedia = node.isVideo || node.isAudio;
  showInfoSheet(
    context,
    title: node.name,
    moreRows: isMedia ? _mediaRows(node) : null,
    rows: [
      InfoRow(
        'Type',
        node.isDirectory
            ? 'Folder'
            : node.extension.isEmpty
                ? 'File'
                : node.extension.substring(1).toUpperCase(),
      ),
      if (!node.isDirectory) InfoRow('Size', _bytes(node.size)),
      InfoRow('Modified', formatInfoDate(node.modified)),
      InfoRow('Path', node.path, copyable: true),
    ],
  );
}

Future<List<InfoRow>> _mediaRows(VfsNode node) async {
  var source = node.path;
  if (node.isRemote) {
    // Read over the network through the same local stream the player uses
    try {
      final vfs = await RemoteFiles.instance.vfsFor(node.remoteStorageId);
      if (vfs == null) {
        return [InfoRow(node.isVideo ? 'Video' : 'Audio', "Can't reach the server to read its length and formats")];
      }
      source = await vfs.getPlaybackUri(node.path);
    } catch (_) {
      return [InfoRow(node.isVideo ? 'Video' : 'Audio', "Can't reach the server to read its length and formats")];
    }
  }
  final details = await VideoEditorService.instance
      .getMediaDetails(source)
      .timeout(const Duration(seconds: 25), onTimeout: () => const <String, Object?>{});
  final rows = mediaInfoRows(details);
  return rows.isEmpty
      ? [InfoRow(node.isVideo ? 'Video' : 'Audio', 'Android can\'t read the details of this format')]
      : rows;
}

/// Turns the details read by Android into rows, leaving out what it could not tell.
List<InfoRow> mediaInfoRows(Map<String, Object?> details) {
  int number(String key) => (details[key] as num?)?.toInt() ?? 0;
  String? codec(String key) => codecName(details[key] as String?);

  final rows = <InfoRow>[];
  final length = Duration(milliseconds: number('durationMs'));
  if (length > Duration.zero) {
    String two(int n) => n.toString().padLeft(2, '0');
    final rest = '${two(length.inMinutes % 60)}:${two(length.inSeconds % 60)}';
    rows.add(InfoRow('Length', length.inHours > 0 ? '${length.inHours}:$rest' : rest));
  }

  var width = number('width');
  var height = number('height');
  if (width > 0 && height > 0) {
    if (number('rotation') % 180 != 0) (width, height) = (height, width);
    rows.add(InfoRow('Resolution', '$width × $height'));
  }
  final fps = (details['frameRate'] as num?)?.toDouble() ?? 0;
  if (fps > 0) rows.add(InfoRow('Frame rate', '${NumberFormat('0.##').format(fps)} fps'));

  final video = codec('videoMime');
  if (video != null) rows.add(InfoRow('Video', video));
  final audio = codec('audioMime');
  if (audio != null) {
    final channels = number('channels');
    final rate = number('sampleRate');
    rows.add(InfoRow('Audio', [
      audio,
      if (channels > 0) switch (channels) { 1 => 'Mono', 2 => 'Stereo', 6 => '5.1', 8 => '7.1', _ => '$channels channels' },
      if (rate > 0) '${NumberFormat('0.#').format(rate / 1000)} kHz',
    ].join(', ')));
  }
  final bitrate = number('bitrate');
  if (bitrate > 0) {
    rows.add(InfoRow(
      'Bitrate',
      bitrate >= 1000000
          ? '${NumberFormat('0.0').format(bitrate / 1000000)} Mbps'
          : '${(bitrate / 1000).round()} kbps',
    ));
  }
  return rows;
}

String? codecName(String? mime) {
  if (mime == null || mime.isEmpty) return null;
  return switch (mime.toLowerCase()) {
    'video/avc' => 'H.264 (AVC)',
    'video/hevc' => 'H.265 (HEVC)',
    'video/av01' => 'AV1',
    'video/x-vnd.on2.vp8' => 'VP8',
    'video/x-vnd.on2.vp9' => 'VP9',
    'video/mp4v-es' => 'MPEG-4',
    'video/mpeg2' => 'MPEG-2',
    'video/3gpp' => 'H.263',
    'video/dolby-vision' => 'Dolby Vision',
    'audio/mp4a-latm' => 'AAC',
    'audio/mpeg' => 'MP3',
    'audio/ac3' => 'Dolby Digital (AC-3)',
    'audio/eac3' || 'audio/eac3-joc' => 'Dolby Digital Plus (E-AC-3)',
    'audio/opus' => 'Opus',
    'audio/vorbis' => 'Vorbis',
    'audio/flac' => 'FLAC',
    'audio/raw' => 'PCM',
    'audio/3gpp' || 'audio/amr-wb' => 'AMR',
    final other => other.split('/').last.toUpperCase(),
  };
}

class _InfoRows extends StatelessWidget {
  final List<InfoRow> rows;
  const _InfoRows(this.rows);

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Column(
      children: [
        for (final row in rows)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 92,
                  child: Text(
                    row.label,
                    style: TextStyle(
                      color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                      fontSize: 14,
                    ),
                  ),
                ),
                Expanded(
                  child: Text(
                    row.value,
                    maxLines: 4,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                if (row.copyable)
                  CupertinoButton(
                    padding: const EdgeInsets.only(left: 12),
                    minimumSize: const Size(34, 24),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: row.value));
                      AeroToast.show(
                        context,
                        message: '${row.label} copied',
                        tone: AeroToastTone.success,
                        duration: const Duration(seconds: 2),
                      );
                    },
                    child: Icon(
                      CupertinoIcons.doc_on_doc,
                      size: 18,
                      color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                      semanticLabel: 'Copy',
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

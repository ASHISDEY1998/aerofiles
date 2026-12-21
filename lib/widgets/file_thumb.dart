import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../models/vfs_node.dart';
import '../services/media/thumbnail_service.dart';
import '../theme/apple_theme.dart';

/// A small picture of the file: the photo itself, a video frame, or an icon.
class FileThumb extends StatelessWidget {
  final VfsNode node;
  final bool isDark;

  const FileThumb({super.key, required this.node, required this.isDark});

  @override
  Widget build(BuildContext context) {
    const size = 48.0;
    final dpr = MediaQuery.of(context).devicePixelRatio;
    Widget icon(IconData data) => Icon(data, size: 24, color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight);
    Widget child;
    if (node.isImage) {
      child = Image.file(
        File(node.path),
        fit: BoxFit.cover,
        cacheWidth: (size * dpr).round(),
        errorBuilder: (_, _, _) => icon(CupertinoIcons.photo),
      );
    } else if (node.isVideo) {
      child = FutureBuilder(
        future: ThumbnailService.instance.getVideoThumbnail(node.path),
        builder: (_, snap) => snap.data == null
            ? icon(CupertinoIcons.play_rectangle)
            : Stack(fit: StackFit.expand, children: [
                Image.memory(snap.data!, fit: BoxFit.cover),
                const Center(child: Icon(CupertinoIcons.play_circle_fill, color: Colors.white70, size: 20)),
              ]),
      );
    } else if (node.isDirectory) {
      child = icon(CupertinoIcons.folder);
    } else if (node.isAudio) {
      child = icon(CupertinoIcons.music_note);
    } else if (node.extension == '.pdf' || node.isDocument) {
      child = icon(CupertinoIcons.doc_text);
    } else {
      child = icon(CupertinoIcons.doc);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: size,
        height: size,
        color: isDark ? AppleColors.darkTertiary : AppleColors.lightBorderStroke,
        alignment: Alignment.center,
        child: child,
      ),
    );
  }
}

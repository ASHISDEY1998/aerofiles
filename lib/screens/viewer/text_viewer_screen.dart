import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/favorite_button.dart';

/// A text file's lines, read in the background.
class TextContent {
  final List<String> lines;

  /// Only the start of a large file was read.
  final bool cut;

  /// The file is not text.
  final bool binary;

  const TextContent(this.lines, {this.cut = false, this.binary = false});

  /// Reads at most [maxBytes]. A NUL byte near the start means it is not text.
  static Future<TextContent> read(String path, {int maxBytes = 2 * 1024 * 1024}) => Isolate.run(() {
        final file = File(path).openSync();
        try {
          final length = file.lengthSync();
          final bytes = file.readSync(maxBytes);
          final probe = bytes.length < 8192 ? bytes : bytes.sublist(0, 8192);
          if (probe.contains(0)) return const TextContent([], binary: true);
          var text = utf8.decode(bytes, allowMalformed: true);
          if (text.startsWith('﻿')) text = text.substring(1);
          return TextContent(const LineSplitter().convert(text), cut: length > maxBytes);
        } finally {
          file.closeSync();
        }
      });
}

/// Shows text files: notes, logs, subtitles, settings and code.
class TextViewerScreen extends StatefulWidget {
  final VfsNode node;

  /// The file on its server when [node] is a copy of it on this phone: favorites keep that one.
  final VfsNode? original;

  const TextViewerScreen({super.key, required this.node, this.original});

  /// Files this viewer opens.
  static bool canShow(VfsNode node) {
    if (node.isDirectory || node.isVideo || node.isAudio || node.isImage) return false;
    return _extensions.contains(node.extension) || node.mimeType.startsWith('text/');
  }

  static const _extensions = {
    '.txt', '.text', '.md', '.markdown', '.log', '.json', '.xml', '.csv', '.tsv', '.yaml', '.yml', '.ini',
    '.conf', '.cfg', '.properties', '.toml', '.env', '.srt', '.vtt', '.ass', '.ssa', '.nfo', '.sh', '.bat',
    '.py', '.js', '.dart', '.kt', '.java', '.c', '.cpp', '.h', '.css', '.html', '.htm', '.sql', '.gradle',
  };

  @override
  State<TextViewerScreen> createState() => _TextViewerScreenState();
}

class _TextViewerScreenState extends State<TextViewerScreen> {
  TextContent? _content;
  String? _error;
  double _fontSize = 14;
  bool _wrap = true;
  bool _searching = false;
  final _query = TextEditingController();

  @override
  void initState() {
    super.initState();
    TextContent.read(widget.node.path).then((c) {
      if (mounted) setState(() => _content = c);
    }).catchError((Object e) {
      if (mounted) setState(() => _error = 'Could not read this file.');
    });
    _query.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  /// Line numbers (from 0) to show: all, or those with the search text.
  List<int> _visible(List<String> lines) {
    final q = _query.text.toLowerCase();
    if (!_searching || q.isEmpty) return List.generate(lines.length, (i) => i);
    return [for (var i = 0; i < lines.length; i++) if (lines[i].toLowerCase().contains(q)) i];
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final content = _content;
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final tertiary = isDark ? AppleColors.textTertiary : AppleColors.textTertiaryLight;

    Widget body;
    if (_error != null || (content?.binary ?? false)) {
      body = Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(CupertinoIcons.doc_text, size: 44),
              const SizedBox(height: 12),
              Text(_error ?? 'This file is not plain text.', textAlign: TextAlign.center),
              const SizedBox(height: 16),
              CupertinoButton.filled(
                onPressed: () => FileOperationService.instance.openWith(context, widget.node),
                child: const Text('Open with…'),
              ),
            ],
          ),
        ),
      );
    } else if (content == null) {
      body = const Center(child: CupertinoActivityIndicator(radius: 14));
    } else {
      final visible = _visible(content.lines);
      final digits = content.lines.length.toString().length;
      final style = TextStyle(color: primary, fontSize: _fontSize, fontFamily: 'monospace', height: 1.35);
      final list = ListView.builder(
        padding: const EdgeInsets.fromLTRB(8, 8, 12, 32),
        itemCount: visible.length + (content.cut ? 1 : 0),
        itemBuilder: (_, i) {
          if (i == visible.length) {
            return Padding(
              padding: const EdgeInsets.all(16),
              child: Text('Only the first 2 MB are shown.', style: TextStyle(color: tertiary, fontSize: 12)),
            );
          }
          final n = visible[i];
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: (digits + 1) * _fontSize * 0.62,
                child: Text('${n + 1}', textAlign: TextAlign.right, style: style.copyWith(color: tertiary)),
              ),
              const SizedBox(width: 10),
              _wrap ? Expanded(child: Text(content.lines[n], style: style)) : Text(content.lines[n], style: style, softWrap: false),
            ],
          );
        },
      );
      body = _wrap
          ? SelectionArea(child: list)
          : SelectionArea(
              child: LayoutBuilder(
                builder: (_, box) => SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: SizedBox(width: box.maxWidth * 3, child: list),
                ),
              ),
            );
    }

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: _searching
            ? CupertinoSearchTextField(
                controller: _query,
                autofocus: true,
                placeholder: 'Find lines',
                style: TextStyle(color: primary),
              )
            : Text(widget.node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          FavoriteButton(node: widget.original ?? widget.node, color: IconTheme.of(context).color ?? Colors.white),
          IconButton(
            icon: Icon(_searching ? CupertinoIcons.xmark : CupertinoIcons.search),
            tooltip: _searching ? 'Close search' : 'Find',
            onPressed: () => setState(() {
              _searching = !_searching;
              if (!_searching) _query.clear();
            }),
          ),
          if (!_searching) ...[
            IconButton(
              icon: Icon(_wrap ? CupertinoIcons.text_alignleft : CupertinoIcons.arrow_right_arrow_left),
              tooltip: _wrap ? 'Don\'t wrap lines' : 'Wrap lines',
              onPressed: () => setState(() => _wrap = !_wrap),
            ),
            IconButton(
              icon: const Icon(CupertinoIcons.textformat_size),
              tooltip: 'Text size',
              onPressed: () => setState(() => _fontSize = _fontSize >= 20 ? 11 : _fontSize + 3),
            ),
            IconButton(
              icon: const Icon(CupertinoIcons.doc_on_clipboard),
              tooltip: 'Copy all',
              onPressed: content == null || content.binary
                  ? null
                  : () {
                      Clipboard.setData(ClipboardData(text: content.lines.join('\n')));
                      AeroToast.show(context, message: 'Copied', tone: AeroToastTone.success);
                    },
            ),
          ],
        ],
      ),
      body: body,
    );
  }
}

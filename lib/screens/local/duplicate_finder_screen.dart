import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import '../../models/vfs_node.dart';
import '../../services/duplicate_finder_service.dart';
import '../../services/media/thumbnail_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/apple_card.dart';
import '../../widgets/file_info_sheet.dart';
import '../viewer/file_opener.dart';

String _size(int bytes) {
  if (bytes >= 1 << 30) return '${(bytes / (1 << 30)).toStringAsFixed(1)} GB';
  if (bytes >= 1 << 20) return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
  return '${(bytes / 1024).toStringAsFixed(0)} KB';
}

/// Finds identical files and moves the extra copies to the Recycle Bin.
class DuplicateFinderScreen extends StatefulWidget {
  final String rootPath;

  const DuplicateFinderScreen({super.key, required this.rootPath});

  @override
  State<DuplicateFinderScreen> createState() => _DuplicateFinderScreenState();
}

class _DuplicateFinderScreenState extends State<DuplicateFinderScreen> {
  List<DuplicateGroup>? _groups;
  String _stage = 'Looking at files…';
  double _progress = 0;
  bool _deleting = false;

  /// Copies chosen to go. One file of each group always stays.
  final Set<String> _remove = {};

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _groups = null;
      _remove.clear();
      _progress = 0;
    });
    final groups = await DuplicateFinderService.find(
      widget.rootPath,
      onProgress: (stage, v) {
        if (mounted) {
          setState(() {
            _stage = stage;
            _progress = v;
          });
        }
      },
    );
    if (!mounted) return;
    setState(() {
      _groups = groups;
      _keepOldest();
    });
  }

  /// Keeps the oldest copy of each group (usually the original) and marks the rest.
  void _keepOldest() {
    _remove.clear();
    for (final g in _groups ?? const <DuplicateGroup>[]) {
      final order = List.generate(g.paths.length, (i) => i)
        ..sort((a, b) => g.stats[a].modified.compareTo(g.stats[b].modified));
      _remove.addAll(order.skip(1).map((i) => g.paths[i]));
    }
  }

  void _toggle(DuplicateGroup g, String path) {
    setState(() {
      if (_remove.contains(path)) {
        _remove.remove(path);
      } else if (g.paths.where((x) => x != path).any((x) => !_remove.contains(x))) {
        _remove.add(path);
      } else {
        AeroToast.show(context, message: 'One copy always stays', tone: AeroToastTone.warning);
      }
    });
  }

  /// Opens the file to see what it is. If it was deleted there, it leaves the list.
  Future<void> _preview(VfsNode node) async {
    await openSingleFile(context, node, LocalVfs(), remember: false);
    if (!mounted || File(node.path).existsSync()) return;
    setState(() {
      _remove.remove(node.path);
      _groups = [
        for (final g in _groups!)
          if (g.paths.where((x) => x != node.path).length > 1)
            DuplicateGroup(
              paths: [for (final x in g.paths) if (x != node.path) x],
              stats: [for (final (i, x) in g.paths.indexed) if (x != node.path) g.stats[i]],
              size: g.size,
            ),
      ];
    });
  }

  int get _freed {
    var total = 0;
    for (final g in _groups ?? const <DuplicateGroup>[]) {
      total += g.size * g.paths.where(_remove.contains).length;
    }
    return total;
  }

  Future<void> _delete() async {
    final paths = _remove.toList();
    final ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text('Move ${paths.length} copies to the Recycle Bin?'),
        content: Text('Frees ${_size(_freed)}. One copy of each file stays, and you can restore them from the bin.'),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          AeroDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Move to Bin'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _deleting = true);
    final moved = await RecycleBinService.instance.moveAllToTrash(paths);
    if (!mounted) return;
    setState(() {
      _deleting = false;
      _groups = [
        for (final g in _groups!)
          if (g.paths.where((x) => !moved.contains(x)).length > 1)
            DuplicateGroup(
              paths: [for (final x in g.paths) if (!moved.contains(x)) x],
              stats: [for (final (i, x) in g.paths.indexed) if (!moved.contains(x)) g.stats[i]],
              size: g.size,
            ),
      ];
      _remove.removeAll(moved);
    });
    AeroToast.show(
      context,
      message: moved.length == paths.length
          ? 'Moved ${moved.length} copies to the Recycle Bin'
          : 'Moved ${moved.length} of ${paths.length}; the rest could not be moved',
      tone: moved.length == paths.length ? AeroToastTone.success : AeroToastTone.warning,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final groups = _groups;
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: const Text('Duplicate Files'),
        actions: [
          if (groups != null && groups.isNotEmpty)
            IconButton(icon: const Icon(CupertinoIcons.refresh), tooltip: 'Search again', onPressed: _scan),
        ],
      ),
      body: groups == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const CupertinoActivityIndicator(radius: 14),
                    const SizedBox(height: 16),
                    Text(_stage, style: TextStyle(color: secondary)),
                    const SizedBox(height: 10),
                    LinearProgressIndicator(value: _progress == 0 ? null : _progress, minHeight: 3),
                  ],
                ),
              ),
            )
          : groups.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(CupertinoIcons.checkmark_seal_fill, size: 44, color: AppleColors.systemGreen),
                      const SizedBox(height: 12),
                      const Text('No duplicate files', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                      const SizedBox(height: 4),
                      Text('Every file over 4 KB is unique.', style: TextStyle(color: secondary)),
                    ],
                  ),
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${groups.length} files have copies. Tap one to see it. The oldest copy of each is kept.',
                              style: TextStyle(color: secondary, fontSize: 12.5),
                            ),
                          ),
                          TextButton(
                            onPressed: () => setState(_remove.isEmpty ? _keepOldest : _remove.clear),
                            child: Text(_remove.isEmpty ? 'Select Copies' : 'Clear'),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        itemCount: groups.length,
                        itemBuilder: (_, i) => _GroupCard(
                          group: groups[i],
                          remove: _remove,
                          isDark: isDark,
                          onToggle: (path) => _toggle(groups[i], path),
                          onPreview: _preview,
                        ),
                      ),
                    ),
                    SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: SizedBox(
                          width: double.infinity,
                          child: CupertinoButton(
                            color: AppleColors.systemRed,
                            disabledColor: AppleColors.systemRed.withValues(alpha: 0.3),
                            borderRadius: BorderRadius.circular(14),
                            onPressed: _remove.isEmpty || _deleting ? null : _delete,
                            child: _deleting
                                ? const CupertinoActivityIndicator(color: Colors.white)
                                : Text(
                                    _remove.isEmpty
                                        ? 'Select copies to remove'
                                        : 'Remove ${_remove.length} copies • frees ${_size(_freed)}',
                                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                                  ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}

class _GroupCard extends StatelessWidget {
  final DuplicateGroup group;
  final Set<String> remove;
  final bool isDark;
  final void Function(String path) onToggle;
  final void Function(VfsNode node) onPreview;

  const _GroupCard({
    required this.group,
    required this.remove,
    required this.isDark,
    required this.onToggle,
    required this.onPreview,
  });

  @override
  Widget build(BuildContext context) {
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final date = DateFormat('d MMM yyyy, HH:mm');
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: AppleCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${p.basename(group.paths.first)}  •  ${_size(group.size)} × ${group.paths.length}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: primary, fontWeight: FontWeight.w600, fontSize: 14.5),
            ),
            const SizedBox(height: 4),
            for (final (i, path) in group.paths.indexed)
              Builder(builder: (context) {
                final node = VfsNode(
                  path: path,
                  name: p.basename(path),
                  size: group.size,
                  isDirectory: false,
                  modified: group.stats[i].modified,
                );
                final removing = remove.contains(path);
                return InkWell(
                  key: ValueKey('dup_preview_$path'),
                  // Tap to see the file; the button on the right picks keep or remove
                  onTap: () => onPreview(node),
                  onLongPress: () => showNodeInfo(context, [node]),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        _Thumb(node: node, isDark: isDark),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                p.dirname(path).replaceFirst(RegExp(r'^/storage/emulated/0'), 'Main Storage'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: primary, fontSize: 13),
                              ),
                              Text(
                                '${date.format(group.stats[i].modified)}'
                                '${p.basename(path) != p.basename(group.paths.first) ? ' • ${p.basename(path)}' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: secondary, fontSize: 11.5),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        CupertinoButton(
                          key: ValueKey('dup_toggle_$path'),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: const Size(0, 32),
                          color: (removing ? AppleColors.systemRed : AppleColors.systemGreen).withValues(alpha: 0.16),
                          borderRadius: BorderRadius.circular(10),
                          onPressed: () => onToggle(path),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                removing ? CupertinoIcons.trash : CupertinoIcons.checkmark_alt,
                                size: 14,
                                color: removing ? AppleColors.systemRed : AppleColors.systemGreen,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                removing ? 'Remove' : 'Keep',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  color: removing ? AppleColors.systemRed : AppleColors.systemGreen,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }
}

/// A small picture of the file: the photo itself, a video frame, or an icon.
class _Thumb extends StatelessWidget {
  final VfsNode node;
  final bool isDark;

  const _Thumb({required this.node, required this.isDark});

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

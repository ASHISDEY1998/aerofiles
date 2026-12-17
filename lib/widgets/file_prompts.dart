import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../models/vfs_node.dart';
import '../services/settings_service.dart';
import '../theme/apple_theme.dart';
import 'aero_dialog.dart';

String _describe(List<VfsNode> nodes) => nodes.length == 1 ? '"${nodes.first.name}"' : '${nodes.length} items';

/// Asks how to delete [nodes], following the user's default from Settings.
/// Returns true for the Recycle Bin, false for a permanent delete and null if nothing may be deleted.
/// Network drives have no Recycle Bin, so deleting there is final and always asks.
Future<bool?> askHowToDelete(BuildContext context, List<VfsNode> nodes, {required bool isNetwork}) async {
  if (nodes.isEmpty) return null;
  final settings = SettingsService.instance;

  if (isNetwork || settings.deleteBehavior == DeleteBehavior.permanent) {
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text('Permanently delete ${_describe(nodes)}?'),
        content: Text(
          isNetwork ? 'Network drives have no Recycle Bin. This cannot be undone.' : 'This cannot be undone.',
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          AeroDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete Permanently'),
          ),
        ],
      ),
    );
    return confirmed == true ? false : null;
  }
  if (settings.deleteBehavior == DeleteBehavior.recycleBin) return true;

  final choice = await showCupertinoDialog<({bool moveToTrash, bool remember})>(
    context: context,
    builder: (_) => _DeleteChooser(title: 'Delete ${_describe(nodes)}?'),
  );
  if (choice == null) return null;
  if (choice.remember) {
    await settings.setDeleteBehavior(choice.moveToTrash ? DeleteBehavior.recycleBin : DeleteBehavior.permanent);
  }
  return choice.moveToTrash;
}

class _DeleteChooser extends StatefulWidget {
  final String title;
  const _DeleteChooser({required this.title});

  @override
  State<_DeleteChooser> createState() => _DeleteChooserState();
}

class _DeleteChooserState extends State<_DeleteChooser> {
  bool _moveToTrash = true;
  bool _remember = false;

  Widget _option({required bool trash, required String title, required String subtitle}) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final selected = _moveToTrash == trash;
    final color = trash ? AppleColors.systemBlue : AppleColors.systemRed;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => _moveToTrash = trash),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? color.withValues(alpha: 0.16) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Icon(
              selected ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.circle,
              color: selected ? color : AppleColors.textTertiary,
              size: 21,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                    ),
                  ),
                  Text(subtitle, style: const TextStyle(fontSize: 12)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AeroDialog(
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 4),
          _option(trash: true, title: 'Move to Recycle Bin', subtitle: 'You can restore it later'),
          const SizedBox(height: 4),
          _option(trash: false, title: 'Delete Permanently', subtitle: 'Cannot be undone'),
          const SizedBox(height: 14),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _remember = !_remember),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  Icon(
                    _remember ? CupertinoIcons.checkmark_square_fill : CupertinoIcons.square,
                    size: 20,
                    color: _remember ? AppleColors.systemBlue : AppleColors.textTertiary,
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text('Make this the default choice', textAlign: TextAlign.start, style: TextStyle(fontSize: 13)),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      actions: [
        AeroDialogAction(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        AeroDialogAction(
          isDefaultAction: _moveToTrash,
          isDestructiveAction: !_moveToTrash,
          onPressed: () => Navigator.pop(context, (moveToTrash: _moveToTrash, remember: _remember)),
          child: Text(_moveToTrash ? 'Move to Bin' : 'Delete'),
        ),
      ],
    );
  }
}

/// Why [name] cannot be used as a file or folder name, or null if it can.
String? fileNameProblem(String name) {
  if (name.contains('/') || name.contains('\\')) return 'A name can\'t contain / or \\';
  if (name == '.' || name == '..') return 'This name is reserved';
  return null;
}

/// Asks for a new name. Returns null if it was cancelled or not changed.
Future<String?> askRename(BuildContext context, VfsNode node) async {
  final name = await showCupertinoDialog<String>(
    context: context,
    builder: (_) => _NameDialog(
      title: node.isDirectory ? 'Rename Folder' : 'Rename File',
      confirmLabel: 'Rename',
      initial: node.name,
      // The extension stays as it is unless the user goes for it
      selectedLength: node.isDirectory ? node.name.length : p.basenameWithoutExtension(node.name).length,
    ),
  );
  return name == node.name ? null : name;
}

Future<String?> askFolderName(BuildContext context) => showCupertinoDialog<String>(
      context: context,
      builder: (_) => const _NameDialog(title: 'New Folder', confirmLabel: 'Create', placeholder: 'Folder Name'),
    );

class _NameDialog extends StatefulWidget {
  final String title;
  final String confirmLabel;
  final String initial;
  final String? placeholder;
  final int selectedLength;

  const _NameDialog({
    required this.title,
    required this.confirmLabel,
    this.initial = '',
    this.placeholder,
    this.selectedLength = 0,
  });

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _controller = TextEditingController.fromValue(TextEditingValue(
    text: widget.initial,
    selection: TextSelection(baseOffset: 0, extentOffset: widget.selectedLength),
  ));

  String get _name => _controller.text.trim();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_name.isEmpty || fileNameProblem(_name) != null) return;
    Navigator.pop(context, _name);
  }

  @override
  Widget build(BuildContext context) {
    final problem = fileNameProblem(_name);
    return AeroDialog(
      title: Text(widget.title),
      content: AeroDialogField(
        controller: _controller,
        placeholder: widget.placeholder,
        error: problem,
        onChanged: (_) => setState(() {}),
        onSubmitted: _submit,
      ),
      actions: [
        AeroDialogAction(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        AeroDialogAction(
          isDefaultAction: true,
          onPressed: _name.isEmpty || problem != null ? null : _submit,
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

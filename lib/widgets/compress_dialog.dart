import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../models/vfs_node.dart';
import '../screens/common/destination_picker_screen.dart';
import '../services/vfs/local_vfs.dart';
import '../services/zip_creator_service.dart';
import '../theme/apple_theme.dart';
import 'aero_dialog.dart';
import 'aero_toast.dart';

/// Asks for a ZIP name, an optional password and where to save it (starting in [folder]), packs
/// [nodes] and returns the new ZIP's path. Null if cancelled or it failed; the user was told why.
Future<String?> compressToZip(BuildContext context, List<VfsNode> nodes, String folder) async {
  final startFolder = folder;
  if (nodes.isEmpty) return null;
  final suggested = nodes.length == 1
      ? (nodes.first.isDirectory ? nodes.first.name : p.basenameWithoutExtension(nodes.first.name))
      : p.basename(folder).isEmpty
          ? 'Archive'
          : p.basename(folder);
  final choice = await showCupertinoDialog<({String name, String? password})>(
    context: context,
    builder: (_) => _CompressDialog(suggested: suggested, count: nodes.length),
  );
  if (choice == null || !context.mounted) return null;

  final picked = await Navigator.push<Map<String, dynamic>>(
    context,
    CupertinoPageRoute(
      builder: (_) => DestinationPickerScreen(
        actionTitle: 'Save ZIP',
        itemsToTransfer: nodes,
        localVfs: LocalVfs(),
        initialPath: startFolder,
        localOnly: true,
      ),
    ),
  );
  final target = (picked?['targetPath'] ?? picked?['path']) as String?;
  if (target == null || !context.mounted) return null;
  folder = target;

  final zipPath = ZipCreatorService.freeZipPath(folder, choice.name);
  final progress = ValueNotifier<double>(0);
  showCupertinoDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => AeroDialog(
      title: const Text('Creating ZIP…'),
      content: ValueListenableBuilder<double>(
        valueListenable: progress,
        builder: (_, value, _) => Padding(
          padding: const EdgeInsets.only(top: 12),
          child: Column(
            children: [
              LinearProgressIndicator(value: value, minHeight: 4, borderRadius: BorderRadius.circular(2)),
              const SizedBox(height: 8),
              Text('${(value * 100).round()}%  •  ${p.basename(zipPath)}', maxLines: 1, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
      ),
    ),
  );

  String? error;
  try {
    await ZipCreatorService.create(
      paths: nodes.map((n) => n.path).toList(),
      zipPath: zipPath,
      password: choice.password,
      onProgress: (v) => progress.value = v,
    );
  } on ZipCreateException catch (e) {
    error = e.message;
  } catch (e) {
    error = 'Could not create the ZIP: $e';
  }
  if (context.mounted) Navigator.of(context).pop();
  progress.dispose();
  if (!context.mounted) return null;
  AeroToast.show(
    context,
    message: error ?? 'Created ${p.basename(zipPath)}${choice.password != null ? ' with a password' : ''}',
    tone: error == null ? AeroToastTone.success : AeroToastTone.error,
  );
  return error == null ? zipPath : null;
}

class _CompressDialog extends StatefulWidget {
  final String suggested;
  final int count;

  const _CompressDialog({required this.suggested, required this.count});

  @override
  State<_CompressDialog> createState() => _CompressDialogState();
}

class _CompressDialogState extends State<_CompressDialog> {
  late final _name = TextEditingController(text: widget.suggested);
  final _password = TextEditingController();
  final _again = TextEditingController();
  bool _usePassword = false;
  bool _hidden = true;

  @override
  void dispose() {
    _name.dispose();
    _password.dispose();
    _again.dispose();
    super.dispose();
  }

  String? get _problem {
    final name = _name.text.trim();
    if (name.isEmpty) return 'Enter a name';
    if (name.contains('/') || name.contains('\\')) return 'A name can\'t contain / or \\';
    if (!_usePassword) return null;
    if (_password.text.length < 4) return 'Use at least 4 characters for the password';
    if (_password.text != _again.text) return 'The passwords are not the same';
    return null;
  }

  Widget _secret(TextEditingController c, String placeholder, bool isDark) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: CupertinoTextField(
          controller: c,
          placeholder: placeholder,
          obscureText: _hidden,
          autocorrect: false,
          enableSuggestions: false,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          style: TextStyle(color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight, fontSize: 15),
          decoration: BoxDecoration(
            color: isDark ? const Color(0x1FFFFFFF) : const Color(0x0F000000),
            borderRadius: BorderRadius.circular(12),
          ),
          suffix: c == _password
              ? CupertinoButton(
                  padding: const EdgeInsets.only(right: 8),
                  minimumSize: const Size(32, 32),
                  onPressed: () => setState(() => _hidden = !_hidden),
                  child: Icon(_hidden ? CupertinoIcons.eye : CupertinoIcons.eye_slash, size: 18),
                )
              : null,
          onChanged: (_) => setState(() {}),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final problem = _problem;
    final showProblem = problem != null && (_name.text.trim().isEmpty || _password.text.isNotEmpty || !_usePassword);
    return AeroDialog(
      title: Text(widget.count == 1 ? 'Compress to ZIP' : 'Compress ${widget.count} Items'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AeroDialogField(controller: _name, placeholder: 'ZIP name', onChanged: (_) => setState(() {})),
          const SizedBox(height: 10),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _usePassword = !_usePassword),
            child: Row(
              children: [
                const Expanded(child: Text('Protect with a password', textAlign: TextAlign.left)),
                CupertinoSwitch(
                  key: const ValueKey('zip_password_switch'),
                  value: _usePassword,
                  activeTrackColor: AppleColors.systemBlue,
                  onChanged: (v) => setState(() => _usePassword = v),
                ),
              ],
            ),
          ),
          if (_usePassword) ...[
            _secret(_password, 'Password', isDark),
            _secret(_again, 'Password again', isDark),
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'AES-256. Opens with 7-Zip, WinRAR, Keka or AeroFiles; the built-in Mac and Windows unzip '
                'can\'t open it. Files over 300 MB can\'t have a password.',
                textAlign: TextAlign.left,
                style: TextStyle(fontSize: 11.5),
              ),
            ),
          ],
          if (showProblem)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(problem, style: const TextStyle(color: AppleColors.systemRed, fontSize: 12)),
            ),
        ],
      ),
      actions: [
        AeroDialogAction(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        AeroDialogAction(
          isDefaultAction: true,
          onPressed: problem != null
              ? null
              : () => Navigator.pop(
                    context,
                    (name: _name.text.trim(), password: _usePassword ? _password.text : null),
                  ),
          child: const Text('Create'),
        ),
      ],
    );
  }
}

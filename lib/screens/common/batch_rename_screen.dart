import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/vfs_node.dart';
import '../../services/batch_rename.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';

/// Renames several files at once, showing every new name before anything changes.
class BatchRenameScreen extends StatefulWidget {
  final List<VfsNode> nodes;

  /// Names of everything else in the folder, which must not be taken.
  final List<String> otherNames;

  /// Renames one item; the same call the folder uses for a single rename.
  final Future<bool> Function(String path, String newName) rename;

  const BatchRenameScreen({super.key, required this.nodes, required this.otherNames, required this.rename});

  /// Returns true if anything was renamed.
  static Future<bool> open(
    BuildContext context, {
    required List<VfsNode> nodes,
    required List<String> otherNames,
    required Future<bool> Function(String path, String newName) rename,
  }) async {
    final done = await Navigator.push<bool>(
      context,
      CupertinoPageRoute(
        fullscreenDialog: true,
        builder: (_) => BatchRenameScreen(nodes: nodes, otherNames: otherNames, rename: rename),
      ),
    );
    return done == true;
  }

  @override
  State<BatchRenameScreen> createState() => _BatchRenameScreenState();
}

class _BatchRenameScreenState extends State<BatchRenameScreen> {
  BatchRenameMode _mode = BatchRenameMode.numbered;
  final _base = TextEditingController();
  final _start = TextEditingController(text: '1');
  final _find = TextEditingController();
  final _replace = TextEditingController();
  bool _working = false;

  @override
  void initState() {
    super.initState();
    // A sensible start: the first file's name without its number or extension
    final first = widget.nodes.first;
    final stem = first.isDirectory ? first.name : first.name.replaceAll(RegExp(r'\.[^.]*$'), '');
    _base.text = stem.replaceAll(RegExp(r'[\s_\-]*\(?\d+\)?$'), '').trim();
    for (final c in [_base, _start, _find, _replace]) {
      c.addListener(() => setState(() {}));
    }
  }

  @override
  void dispose() {
    for (final c in [_base, _start, _find, _replace]) {
      c.dispose();
    }
    super.dispose();
  }

  List<RenameStep> get _steps => BatchRename.plan(
        widget.nodes,
        BatchRenameRule(
          mode: _mode,
          baseName: _base.text,
          startAt: int.tryParse(_start.text) ?? 1,
          find: _find.text,
          replaceWith: _replace.text,
        ),
        widget.otherNames,
      );

  Future<void> _apply(List<RenameStep> steps) async {
    setState(() => _working = true);
    final failed = await BatchRename.apply(steps, widget.rename);
    if (!mounted) return;
    final renamed = steps.where((s) => s.changes && s.problem == null).length - failed;
    AeroToast.show(
      context,
      message: failed == 0
          ? 'Renamed $renamed item${renamed == 1 ? '' : 's'}'
          : 'Renamed $renamed, $failed could not be renamed',
      tone: failed == 0 ? AeroToastTone.success : AeroToastTone.warning,
    );
    Navigator.pop(context, renamed > 0);
  }

  Widget _field(TextEditingController c, String placeholder, {bool digits = false, required bool isDark}) {
    return CupertinoTextField(
      controller: c,
      placeholder: placeholder,
      autocorrect: false,
      keyboardType: digits ? TextInputType.number : TextInputType.text,
      inputFormatters: digits ? [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)] : null,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      style: TextStyle(color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight, fontSize: 15),
      decoration: BoxDecoration(
        color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke, width: 0.6),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final steps = _steps;
    final problems = steps.where((s) => s.problem != null).length;
    final changes = steps.where((s) => s.changes && s.problem == null).length;
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    final blue = isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight;

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: Text('Rename ${widget.nodes.length} Items'),
        leading: IconButton(
          icon: const Icon(CupertinoIcons.xmark),
          tooltip: 'Cancel',
          onPressed: _working ? null : () => Navigator.pop(context, false),
        ),
        actions: [
          TextButton(
            key: const ValueKey('batch_rename_apply'),
            onPressed: _working || problems > 0 || changes == 0 ? null : () => _apply(steps),
            child: Text(
              'Rename',
              style: TextStyle(
                color: _working || problems > 0 || changes == 0 ? secondary : blue,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: CupertinoSlidingSegmentedControl<BatchRenameMode>(
              groupValue: _mode,
              onValueChanged: (m) => setState(() => _mode = m ?? _mode),
              children: const {
                BatchRenameMode.numbered: Padding(padding: EdgeInsets.all(6), child: Text('Name + Number')),
                BatchRenameMode.byDate: Padding(padding: EdgeInsets.all(6), child: Text('By Date')),
                BatchRenameMode.replace: Padding(padding: EdgeInsets.all(6), child: Text('Replace')),
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: _mode == BatchRenameMode.replace
                ? Column(children: [
                    _field(_find, 'Find text', isDark: isDark),
                    const SizedBox(height: 8),
                    _field(_replace, 'Replace with (empty removes it)', isDark: isDark),
                  ])
                : Row(children: [
                    Expanded(
                      child: _field(
                        _base,
                        _mode == BatchRenameMode.byDate ? 'Text before the date (optional)' : 'New name, e.g. Trip',
                        isDark: isDark,
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(width: 84, child: _field(_start, 'Start', digits: true, isDark: isDark)),
                  ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 6),
            child: Text(
              problems > 0
                  ? '$problems name${problems == 1 ? '' : 's'} can\'t be used. Change the rule to rename.'
                  : _mode == BatchRenameMode.byDate
                      ? 'Uses each file\'s modified date. Extensions are kept.'
                      : 'In the order shown. Extensions are kept.',
              style: TextStyle(color: problems > 0 ? AppleColors.systemRed : secondary, fontSize: 12.5),
            ),
          ),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              itemCount: steps.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (_, i) {
                final s = steps[i];
                return Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  decoration: BoxDecoration(
                    color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(s.node.name,
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: secondary, fontSize: 12)),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Icon(
                            s.problem != null ? CupertinoIcons.exclamationmark_circle_fill : CupertinoIcons.arrow_turn_down_right,
                            size: 14,
                            color: s.problem != null ? AppleColors.systemRed : blue,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              s.newName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: primary, fontSize: 14.5, fontWeight: FontWeight.w500),
                            ),
                          ),
                          if (s.problem != null)
                            Text(s.problem!, style: const TextStyle(color: AppleColors.systemRed, fontSize: 11.5)),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          if (_working) const LinearProgressIndicator(minHeight: 2),
        ],
      ),
    );
  }
}

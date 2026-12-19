import 'package:intl/intl.dart';
import 'package:path/path.dart' as p;

import '../models/vfs_node.dart';

enum BatchRenameMode {
  /// Trip_001.jpg, Trip_002.jpg …
  numbered,

  /// 2026-12-19_001.jpg … by each file's date
  byDate,

  /// Replaces text in the current names
  replace,
}

class BatchRenameRule {
  final BatchRenameMode mode;

  /// numbered: the new name; byDate: put before the date (may be empty)
  final String baseName;
  final int startAt;
  final String find;
  final String replaceWith;

  const BatchRenameRule({
    required this.mode,
    this.baseName = '',
    this.startAt = 1,
    this.find = '',
    this.replaceWith = '',
  });
}

/// One file's new name, or why it can't have it.
class RenameStep {
  final VfsNode node;
  final String newName;
  final String? problem;

  const RenameStep(this.node, this.newName, this.problem);

  bool get changes => newName != node.name;
}

class BatchRename {
  BatchRename._();

  static final _badChars = RegExp(r'[/\\]');

  /// The new names for [nodes], in their order. [otherNames] are the names of the other items in
  /// the folder, which must not be taken.
  static List<RenameStep> plan(List<VfsNode> nodes, BatchRenameRule rule, Iterable<String> otherNames) {
    final digits = (rule.startAt + nodes.length - 1).toString().length.clamp(3, 9);
    String number(int i) => (rule.startAt + i).toString().padLeft(digits, '0');
    final dateFormat = DateFormat('yyyy-MM-dd');

    final names = <String>[];
    final emptyStem = <bool>[];
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      // Folders have no extension: "My.Trip" stays one name
      final ext = node.isDirectory ? '' : p.extension(node.name);
      final stem = node.isDirectory ? node.name : p.basenameWithoutExtension(node.name);
      switch (rule.mode) {
        case BatchRenameMode.numbered:
          final base = rule.baseName.trim();
          names.add('${base.isEmpty ? 'File' : base}_${number(i)}$ext');
        case BatchRenameMode.byDate:
          final base = rule.baseName.trim();
          names.add('${base.isEmpty ? '' : '${base}_'}${dateFormat.format(node.modified)}_${number(i)}$ext');
        case BatchRenameMode.replace:
          final newStem = rule.find.isEmpty ? stem : stem.replaceAll(rule.find, rule.replaceWith);
          names.add('$newStem$ext');
          emptyStem.add(newStem.trim().isEmpty);
          continue;
      }
      emptyStem.add(false);
    }

    // Names are compared ignoring case: Android's storage does too
    final taken = {for (final n in otherNames) n.toLowerCase()}..removeAll(nodes.map((n) => n.name.toLowerCase()));
    final counts = <String, int>{};
    for (final n in names) {
      counts.update(n.toLowerCase(), (c) => c + 1, ifAbsent: () => 1);
    }

    return [
      for (var i = 0; i < nodes.length; i++)
        RenameStep(nodes[i], names[i], emptyStem[i] ? 'Empty name' : _problem(names[i], taken, counts)),
    ];
  }

  static String? _problem(String name, Set<String> taken, Map<String, int> counts) {
    final stem = p.basenameWithoutExtension(name).trim();
    if (name.trim().isEmpty || stem.isEmpty || name == '.' || name == '..') return 'Empty name';
    if (_badChars.hasMatch(name)) return 'Contains / or \\';
    if (name.length > 255) return 'Too long';
    if (taken.contains(name.toLowerCase())) return 'Already exists';
    if ((counts[name.toLowerCase()] ?? 0) > 1) return 'Same name twice';
    return null;
  }

  /// Renames along [steps]. Names that one file gives up and another takes (a → b, b → a) go through
  /// a temporary name first. Returns how many could not be renamed.
  static Future<int> apply(
    List<RenameStep> steps,
    Future<bool> Function(String path, String newName) rename,
  ) async {
    final todo = steps.where((s) => s.changes && s.problem == null).toList();
    final oldNames = {for (final s in todo) s.node.name.toLowerCase()};
    final needsDetour = todo.any((s) => oldNames.contains(s.newName.toLowerCase()));

    var failed = 0;
    if (!needsDetour) {
      for (final step in todo) {
        if (!await rename(step.node.path, step.newName)) failed++;
      }
      return failed;
    }

    final stamp = DateTime.now().microsecondsSinceEpoch;
    final parked = <(RenameStep, String)>[];
    for (var i = 0; i < todo.length; i++) {
      final temp = '.aero_rename_${stamp}_$i';
      if (await rename(todo[i].node.path, temp)) {
        parked.add((todo[i], p.join(p.dirname(todo[i].node.path), temp)));
      } else {
        failed++;
      }
    }
    for (final (step, tempPath) in parked) {
      if (!await rename(tempPath, step.newName)) {
        failed++;
        // Never leave a hidden temporary name behind
        await rename(tempPath, step.node.name);
      }
    }
    return failed;
  }
}

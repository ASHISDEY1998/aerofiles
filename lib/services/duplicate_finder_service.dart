import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

/// Files with exactly the same content.
class DuplicateGroup {
  final List<FileStat> stats;
  final List<String> paths;
  final int size;

  const DuplicateGroup({required this.paths, required this.stats, required this.size});

  /// Space freed by keeping just one.
  int get wasted => size * (paths.length - 1);
}

/// Finds identical files by content, not by name: first by size, then by the start and end of each
/// file, and only then by reading all of it.
class DuplicateFinderService {
  DuplicateFinderService._();

  /// Smaller files are left out: they free almost nothing and there are many of them.
  static const minSize = 4 * 1024;
  static const _sample = 64 * 1024;

  /// Folders never searched: other apps' data, the app's own hidden folders, and the system trash.
  static bool skipFolder(String path) {
    final name = p.basename(path);
    if (name.startsWith('.')) return true; // .thumbnails, .aerofiles_vault, .Trash …
    final lower = path.toLowerCase();
    return lower.contains('/android/data') || lower.contains('/android/obb');
  }

  /// Searches under [root]. [onProgress] gets (stage, 0..1). Groups come biggest waste first.
  static Future<List<DuplicateGroup>> find(String root, {void Function(String stage, double progress)? onProgress}) async {
    final port = ReceivePort();
    final sub = port.listen((m) {
      if (m is List && m.length == 2) onProgress?.call(m[0] as String, (m[1] as num).toDouble());
    });
    try {
      final found = await _run(root, port.sendPort);
      return [
        for (final g in found)
          DuplicateGroup(
            paths: g,
            stats: [for (final path in g) FileStat.statSync(path)],
            size: File(g.first).lengthSync(),
          ),
      ]..sort((a, b) => b.wasted.compareTo(a.wasted));
    } finally {
      await sub.cancel();
      port.close();
    }
  }

  // Its own function, so the isolate gets only what it needs and not the ReceivePort
  static Future<List<List<String>>> _run(String root, SendPort send) =>
      Isolate.run(() => _find(root, (stage, v) => send.send([stage, v])));

  @visibleForTesting
  static List<List<String>> findSync(String root) => _find(root, (_, _) {});

  static List<List<String>> _find(String root, void Function(String stage, double progress) report) {
    report('Looking at files…', 0);
    final bySize = <int, List<String>>{};
    final pending = [Directory(root)];
    var seen = 0;
    while (pending.isNotEmpty) {
      final dir = pending.removeLast();
      List<FileSystemEntity> children;
      try {
        children = dir.listSync(followLinks: false);
      } catch (_) {
        continue; // No access
      }
      for (final e in children) {
        if (e is Directory) {
          if (!skipFolder(e.path)) pending.add(e);
        } else if (e is File) {
          final size = (() {
            try {
              return e.lengthSync();
            } catch (_) {
              return 0;
            }
          })();
          if (size >= minSize && !p.basename(e.path).startsWith('.')) {
            (bySize[size] ??= []).add(e.path);
          }
          if (++seen % 500 == 0) report('Looking at files… $seen', 0);
        }
      }
    }

    final sameSize = bySize.entries.where((e) => e.value.length > 1).toList();
    final groups = <List<String>>[];
    var checked = 0;
    final toCheck = sameSize.fold<int>(0, (sum, e) => sum + e.value.length);
    for (final entry in sameSize) {
      // Start and end first: cheap, and enough to tell most files apart
      final bySample = <String, List<String>>{};
      for (final path in entry.value) {
        final key = _hash(path, entry.key, sampleOnly: true);
        if (key != null) (bySample[key] ??= []).add(path);
        report('Comparing files…', toCheck == 0 ? 1 : ++checked / toCheck);
      }
      for (final candidates in bySample.values.where((l) => l.length > 1)) {
        final byContent = <String, List<String>>{};
        for (final path in candidates) {
          final key = entry.key <= 2 * _sample ? 'whole' : _hash(path, entry.key, sampleOnly: false);
          if (key != null) (byContent[key] ??= []).add(path);
        }
        groups.addAll(byContent.values.where((l) => l.length > 1).map((l) => l..sort()));
      }
    }
    report('Done', 1);
    return groups;
  }

  static String? _hash(String path, int size, {required bool sampleOnly}) {
    RandomAccessFile? file;
    try {
      file = File(path).openSync();
      if (sampleOnly) {
        final head = file.readSync(_sample);
        file.setPositionSync(size > _sample ? size - _sample : 0);
        final tail = file.readSync(_sample);
        return sha256.convert([...head, ...tail]).toString();
      }
      final out = _Digest();
      final input = sha256.startChunkedConversion(out);
      while (true) {
        final chunk = file.readSync(1 << 20);
        if (chunk.isEmpty) break;
        input.add(chunk);
      }
      input.close();
      return out.value.toString();
    } catch (_) {
      return null;
    } finally {
      file?.closeSync();
    }
  }
}

class _Digest implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

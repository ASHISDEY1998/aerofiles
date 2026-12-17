import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// True if both paths lead to the same file or folder, also when they only differ in upper and
/// lower case on storage that ignores it. A link counts as the file it leads to with [followLinks].
Future<bool> isSameEntity(String a, String b, {bool followLinks = true}) async {
  if (p.equals(a, b)) return true;
  try {
    if (!followLinks) return await FileSystemEntity.identical(a, b);
    return await FileSystemEntity.identical(
      await File(a).resolveSymbolicLinks(),
      await File(b).resolveSymbolicLinks(),
    );
  } catch (_) {
    return false;
  }
}

/// `photo.jpg` -> `photo (1).jpg`
String numberedName(String name, int number, {bool isDirectory = false}) {
  final ext = isDirectory ? '' : p.extension(name);
  return '${name.substring(0, name.length - ext.length)} ($number)$ext';
}

/// [path] itself if nothing is there, otherwise the first free numbered name next to it.
Future<String> freePath(
  String path, {
  bool isDirectory = false,
  bool Function(String path)? isTaken,
}) async {
  var candidate = path;
  for (var i = 1;; i++) {
    final exists = await FileSystemEntity.type(candidate, followLinks: false) !=
        FileSystemEntityType.notFound;
    if (!exists && !(isTaken?.call(candidate) ?? false)) return candidate;
    candidate = p.join(p.dirname(path), numberedName(p.basename(path), i, isDirectory: isDirectory));
  }
}

/// A list stored as JSON. Saves happen one at a time and replace the file in one step, so the app
/// being killed while saving can never leave a half-written list behind.
class JsonListFile {
  JsonListFile(this.file);

  final File file;
  Future<void> _lastSave = Future.value();

  /// A damaged file is set aside instead of being overwritten by the next save.
  /// Throws if the file exists but cannot be read.
  Future<List<dynamic>> read() async {
    if (!await file.exists()) return [];
    try {
      final content = await file.readAsString();
      return content.isEmpty ? [] : jsonDecode(content) as List<dynamic>;
    } on FileSystemException catch (e) {
      // An I/O error, unless the text itself cannot be decoded
      if (e.osError != null) rethrow;
    } on FormatException catch (_) {
    } on TypeError catch (_) {}
    await file.rename('${file.path}.damaged_${DateTime.now().millisecondsSinceEpoch}');
    return [];
  }

  Future<void> write(List<dynamic> list) {
    final text = jsonEncode(list);
    final save = _lastSave.then((_) async {
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(text, flush: true);
      await temp.rename(file.path);
    });
    _lastSave = save.catchError((_) {});
    return save;
  }
}

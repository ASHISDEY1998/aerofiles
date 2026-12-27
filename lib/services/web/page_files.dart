/// Files a page builds itself (`blob:` and `data:` addresses): only the page can read them, so
/// they are handed over in one piece instead of being downloaded.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../recycle_bin_service.dart';
import '../safe_files.dart';
import 'web_links.dart';

/// Larger than this would not fit through the page in one piece.
const maxPageFile = 50 * 1024 * 1024;

/// Read by the page itself; gives back the file as a `data:` address.
const readPageFile = '''
const blob = await (await fetch(url)).blob();
if (blob.size > max) return {tooBig: true};
return await new Promise((done, failed) => {
  const reader = new FileReader();
  reader.onload = () => done({data: reader.result});
  reader.onerror = () => failed(reader.error);
  reader.readAsDataURL(blob);
});
''';

/// The bytes of a `data:` address, or null if it is not one or is too large.
Uint8List? dataUrlBytes(String url) {
  try {
    final bytes = Uri.parse(url).data?.contentAsBytes();
    return bytes == null || bytes.length > maxPageFile ? null : bytes;
  } catch (_) {
    return null;
  }
}

/// Writes [bytes] into [folder] under a name that is free there, and returns that name.
Future<String> savePageFile(Uint8List bytes, String folder, String name) async {
  await Directory(folder).create(recursive: true);
  final path = await freePath(p.join(folder, safeFileName(name)));
  await File(path).writeAsBytes(bytes);
  await RecycleBinService.notifyMediaScanner(path);
  return p.basename(path);
}

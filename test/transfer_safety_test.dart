import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A saved "server" that is a folder of this computer and writes over files in place, as SMB does.
class _Entry with NetworkTransfers implements VfsProvider {
  _Entry(this.id, {this.drops = false, this.noRename = false});
  final String id;
  final bool drops;
  final bool noRename;

  @override
  String get providerId => id;
  @override
  String get displayName => id;
  @override
  Object? get lastTransferError => null;

  @override
  Future<List<VfsNode>> listDirectory(String path) async => [
    await for (final e in Directory(path).list())
      VfsNode(path: e.path, name: p.basename(e.path), size: 0, isDirectory: e is Directory, modified: DateTime.now()),
  ];

  @override
  Future<bool> createDirectory(String parent, String name) async {
    await Directory(p.join(parent, name)).create();
    return true;
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    await (FileSystemEntity.isDirectorySync(path) ? Directory(path) : File(path)).delete(recursive: true);
    return true;
  }

  @override
  Future<bool> rename(String path, String newName) async {
    if (noRename) return false;
    await File(path).rename(p.join(p.dirname(path), newName));
    return true;
  }

  @override
  Future<bool> move(String from, String to, {void Function(double)? onProgress}) async => false;

  @override
  Future<int?> remoteFileSize(String path) async => await File(path).exists() ? File(path).length() : null;

  @override
  Future<bool> readToLocalFile(String path, File file,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    await file.writeAsBytes(await File(path).readAsBytes());
    return true;
  }

  @override
  Future<bool> writeLocalFile(String path, File file,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    final bytes = await file.readAsBytes();
    await File(path).writeAsBytes(drops ? bytes.sublist(0, 2) : bytes);
    return !drops;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late Directory server;
  final manager = TransferManagerService.instance;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    manager.clearFinished();
    dir = Directory.systemTemp.createTempSync('aero_safety');
    server = Directory('${dir.path}/server')..createSync();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> send(String path, VfsProvider source, VfsProvider target, {required bool move, String? into}) async {
    final name = p.basename(path);
    final node = VfsNode(path: path, name: name, size: File(path).lengthSync(), isDirectory: false, modified: DateTime.now());
    await manager.startTransfer(
        items: [node], targetDirPath: into ?? server.path, sourceVfs: source, targetVfs: target, isMove: move);
    for (var i = 0; i < 500 && manager.tasks.value.any((t) => t.isActive && t.status != TransferStatus.paused); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  List<String> names() => [for (final e in server.listSync()) p.basename(e.path)]..sort();

  test('a move into the same folder through another saved entry keeps the file', () async {
    final file = File('${server.path}/photo.jpg')..writeAsStringSync('precious');
    await send(file.path, _Entry('home'), _Entry('tailscale'), move: true);
    expect(file.readAsStringSync(), 'precious');
    expect(names(), ['photo.jpg']);
  });

  test('a copy into the same folder through another saved entry gets its own name', () async {
    final file = File('${server.path}/photo.jpg')..writeAsStringSync('precious');
    await send(file.path, _Entry('home'), _Entry('tailscale'), move: false);
    expect(file.readAsStringSync(), 'precious');
    expect(names(), hasLength(2));
  });

  test('a move between really different folders still moves', () async {
    final other = Directory('${dir.path}/other')..createSync();
    final file = File('${other.path}/photo.jpg')..writeAsStringSync('new one');
    File('${server.path}/photo.jpg').writeAsStringSync('old');
    await send(file.path, _Entry('home'), _Entry('tailscale'), move: true);
    expect(file.existsSync(), isFalse);
    expect(File('${server.path}/photo.jpg').readAsStringSync(), 'new one');
    expect(names(), ['photo.jpg']);
  });

  test('a replace that drops halfway keeps the old file and leaves nothing behind', () async {
    final source = File('${dir.path}/new.txt')..writeAsStringSync('newcontent');
    final old = File('${server.path}/new.txt')..writeAsStringSync('OLD GOOD FILE');
    await send(source.path, LocalVfs(), _Entry('s', drops: true), move: false);
    expect(old.readAsStringSync(), 'OLD GOOD FILE');
    manager.cancelAll();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(names(), ['new.txt']);
  });

  test('if the old file cannot be swapped out, both are kept', () async {
    final source = File('${dir.path}/new.txt')..writeAsStringSync('newcontent');
    final old = File('${server.path}/new.txt')..writeAsStringSync('OLD GOOD FILE');
    await send(source.path, LocalVfs(), _Entry('s', noRename: true), move: true);
    expect(old.readAsStringSync(), 'OLD GOOD FILE');
    expect(source.existsSync(), isTrue);
    expect(names(), hasLength(2));
  });
}

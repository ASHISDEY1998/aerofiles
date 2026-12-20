import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A server kept in memory. [canMove] is false for servers that cannot move files themselves.
class _Server with NetworkTransfers implements VfsProvider {
  _Server(this.providerId, {this.canMove = true, this.canCopy = false});

  @override
  final String providerId;
  final bool canMove;
  final bool canCopy;
  final files = <String, List<int>>{};
  final dirs = <String>{'/'};
  final calls = <String>[];

  @override
  String get displayName => providerId;
  @override
  String get rootPath => '/';

  @override
  Future<List<VfsNode>> listDirectory(String path) async => [
        for (final f in files.entries)
          if (p.posix.dirname(f.key) == path)
            VfsNode(path: f.key, name: p.posix.basename(f.key), size: f.value.length, isDirectory: false, modified: DateTime(2026), remoteStorageId: providerId),
        for (final d in dirs)
          if (d != '/' && p.posix.dirname(d) == path)
            VfsNode(path: d, name: p.posix.basename(d), size: 0, isDirectory: true, modified: DateTime(2026), remoteStorageId: providerId),
      ];

  @override
  Future<VfsNode?> getMetadata(String path) async => null;
  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    calls.add('mkdir ${p.posix.join(parentPath, dirName)}');
    return dirs.add(p.posix.join(parentPath, dirName));
  }

  @override
  Future<bool> rename(String path, String newName) async => false;

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    calls.add('delete $path');
    final had = files.remove(path) != null || dirs.remove(path);
    files.removeWhere((k, _) => k.startsWith('$path/'));
    dirs.removeWhere((k) => k.startsWith('$path/'));
    return had;
  }

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    if (!canCopy || !files.containsKey(sourcePath)) return false;
    calls.add('copy $sourcePath');
    files[destPath] = List.of(files[sourcePath]!);
    return true;
  }

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async {
    if (!canMove) return false;
    calls.add('move $sourcePath');
    if (files.containsKey(sourcePath)) {
      files[destPath] = files.remove(sourcePath)!;
      return true;
    }
    if (!dirs.contains(sourcePath)) return false;
    for (final k in files.keys.where((k) => k.startsWith('$sourcePath/')).toList()) {
      files[destPath + k.substring(sourcePath.length)] = files.remove(k)!;
    }
    for (final d in dirs.where((d) => d == sourcePath || d.startsWith('$sourcePath/')).toList()) {
      dirs.remove(d);
      dirs.add(destPath + d.substring(sourcePath.length));
    }
    return true;
  }

  @override
  Future<String> getPlaybackUri(String path) async => '';

  @override
  Future<int?> remoteFileSize(String path) async => files[path]?.length;

  @override
  Future<bool> readToLocalFile(String remotePath, File localFile,
      {void Function(int sent, int total)? onProgress, bool Function()? isCanceled}) async {
    calls.add('read $remotePath');
    final data = files[remotePath];
    if (data == null) return false;
    await localFile.parent.create(recursive: true);
    await localFile.writeAsBytes(data);
    onProgress?.call(data.length, data.length);
    return true;
  }

  @override
  Future<bool> writeLocalFile(String remotePath, File localFile,
      {void Function(int sent, int total)? onProgress, bool Function()? isCanceled}) async {
    calls.add('write $remotePath');
    files[remotePath] = await localFile.readAsBytes();
    dirs.add(p.posix.dirname(remotePath));
    return true;
  }
}

VfsNode _file(_Server s, String path) => VfsNode(
      path: path,
      name: p.posix.basename(path),
      size: s.files[path]!.length,
      isDirectory: false,
      modified: DateTime(2026),
      remoteStorageId: s.providerId,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final mgr = TransferManagerService.instance;

  setUp(() => mgr.tasks.value = []);
  tearDown(() {
    mgr.cancelAll();
    mgr.tasks.value = [];
  });

  Future<void> run(List<VfsNode> items, String to, VfsProvider source, VfsProvider target, {required bool move}) async {
    await mgr.startTransfer(items: items, targetDirPath: to, targetVfs: target, sourceVfs: source, isMove: move);
    for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  test('a move on one server is done by the server, without passing through the phone', () async {
    final nas = _Server('nas')
      ..files['/Movies/a.mp4'] = [1, 2, 3]
      ..dirs.addAll({'/Movies', '/Archive'});
    // The picker may hand back its own connection to the same server
    final sameNas = _Server('nas');
    await run([_file(nas, '/Movies/a.mp4')], '/Archive', nas, sameNas, move: true);
    expect(mgr.tasks.value.single.status, TransferStatus.completed);
    expect(nas.files.keys, ['/Archive/a.mp4']);
    expect(nas.calls, ['move /Movies/a.mp4']); // No download, no upload, no delete
  });

  test('a whole folder moves on the server in one step', () async {
    final nas = _Server('nas')
      ..files['/Movies/2024/a.mp4'] = [1]
      ..files['/Movies/2024/b.mp4'] = [2]
      ..dirs.addAll({'/Movies', '/Movies/2024', '/Archive'});
    final folder = VfsNode(path: '/Movies/2024', name: '2024', size: 0, isDirectory: true, modified: DateTime(2026), remoteStorageId: 'nas');
    await run([folder], '/Archive', nas, nas, move: true);
    expect(nas.files.keys, containsAll(['/Archive/2024/a.mp4', '/Archive/2024/b.mp4']));
    expect(nas.calls, ['move /Movies/2024']);
  });

  test('moving into its own folder, or a folder into itself, does nothing', () async {
    final nas = _Server('nas')
      ..files['/Movies/a.mp4'] = [1]
      ..dirs.addAll({'/Movies', '/Movies/Sub'});
    await run([_file(nas, '/Movies/a.mp4')], '/Movies', nas, nas, move: true);
    final folder = VfsNode(path: '/Movies', name: 'Movies', size: 0, isDirectory: true, modified: DateTime(2026), remoteStorageId: 'nas');
    await run([folder], '/Movies/Sub', nas, nas, move: true);
    expect(mgr.tasks.value, isEmpty);
    expect(nas.calls, isEmpty);
    expect(nas.files.keys, ['/Movies/a.mp4']);
  });

  test('a copy on a server that cannot copy goes through the phone, and keeps the original', () async {
    final nas = _Server('nas')
      ..files['/Movies/a.mp4'] = [1, 2, 3]
      ..dirs.addAll({'/Movies', '/Backup'});
    await run([_file(nas, '/Movies/a.mp4')], '/Backup', nas, nas, move: false);
    expect(mgr.tasks.value.single.status, TransferStatus.completed);
    expect(nas.files['/Backup/a.mp4'], [1, 2, 3]);
    expect(nas.files['/Movies/a.mp4'], [1, 2, 3]);
    expect(nas.calls, ['read /Movies/a.mp4', 'write /Backup/a.mp4']);
    // The temporary copy on the phone is gone
    final relay = Directory(p.join(Directory.systemTemp.path, 'aerofiles_relay'));
    expect(relay.existsSync() ? relay.listSync() : const [], isEmpty);
  });

  test('when the server cannot move a file itself (another share), it goes through the phone', () async {
    final smb = _Server('smb', canMove: false)
      ..files['/Movies/a.mp4'] = [5]
      ..dirs.addAll({'/Movies', '/Photos'});
    await run([_file(smb, '/Movies/a.mp4')], '/Photos', smb, smb, move: true);
    expect(mgr.tasks.value.single.status, TransferStatus.completed);
    expect(smb.files, {'/Photos/a.mp4': [5]});
    expect(smb.calls, ['read /Movies/a.mp4', 'write /Photos/a.mp4', 'delete /Movies/a.mp4']);
  });

  test('a server that copies itself is asked to', () async {
    final dav = _Server('dav', canCopy: true)
      ..files['/a.txt'] = [7]
      ..dirs.add('/Backup');
    await run([_file(dav, '/a.txt')], '/Backup', dav, dav, move: false);
    expect(dav.calls, ['copy /a.txt']);
    expect(dav.files['/Backup/a.txt'], [7]);
  });

  test('a move between two servers copies through the phone, then deletes the original', () async {
    final nas = _Server('nas')
      ..files['/Movies/a.mp4'] = [1, 2]
      ..dirs.add('/Movies');
    final other = _Server('cloud')..dirs.add('/In');
    await run([_file(nas, '/Movies/a.mp4')], '/In', nas, other, move: true);
    expect(mgr.tasks.value.single.status, TransferStatus.completed);
    expect(other.files['/In/a.mp4'], [1, 2]);
    expect(nas.files, isEmpty);
    expect(nas.calls, ['read /Movies/a.mp4', 'delete /Movies/a.mp4']);
  });

  test('the phone is never taken for a server', () {
    expect(TransferManagerService.isSameServer(LocalVfs(), LocalVfs()), isFalse);
    expect(TransferManagerService.isSameServer(_Server('a'), _Server('a')), isTrue);
    expect(TransferManagerService.isSameServer(_Server('a'), _Server('b')), isFalse);
  });
}

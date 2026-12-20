import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/offline_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/remote_files.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A server kept in memory. [canMove] is false for servers that cannot move files themselves.
class _Server with NetworkTransfers implements VfsProvider {
  _Server(this.providerId);

  @override
  final String providerId;
  final bool canMove = true;
  final bool canCopy = false;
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


VfsNode _dir(String path, String id) =>
    VfsNode(path: path, name: p.posix.basename(path), size: 0, isDirectory: true, modified: DateTime(2026), remoteStorageId: id);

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
  late Directory temp;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
    temp = Directory.systemTemp.createTempSync('offline_sync');
    OfflineService.rootOverride = temp.path;
    OfflineService.resetForTest();
    mgr.tasks.value = [];
  });
  tearDown(() {
    mgr.cancelAll();
    mgr.tasks.value = [];
    OfflineService.rootOverride = null;
    OfflineService.resetForTest();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  Future<void> settle() async {
    for (var i = 0; i < 300 && mgr.tasks.value.any((t) => t.isActive); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  String copy(String rel) => p.join(temp.path, OfflineService.folderName, 'nas', rel);

  test('a folder kept offline follows new, changed and deleted files on the server', () async {
    final nas = _Server('nas')
      ..files['/Music/a.mp3'] = [1]
      ..files['/Music/Live/b.mp3'] = [2, 2]
      ..dirs.addAll({'/Music', '/Music/Live'});
    RemoteFiles.instance.register(nas);

    final first = await OfflineService.makeOffline([_dir('/Music', 'nas')], nas);
    await settle();
    expect(first.downloads, 2);
    expect(File(copy('Music/a.mp3')).readAsBytesSync(), [1]);
    expect(File(copy('Music/Live/b.mp3')).readAsBytesSync(), [2, 2]);

    // On the server: one new, one changed, one deleted
    nas.files['/Music/c.mp3'] = [3];
    nas.files['/Music/a.mp3'] = [9, 9, 9];
    nas.files.remove('/Music/Live/b.mp3');
    nas.calls.clear();

    final result = await OfflineService.syncAll();
    await settle();
    expect(result.downloads, 2);
    expect(result.removed, 1);
    expect(File(copy('Music/c.mp3')).existsSync(), isTrue);
    expect(File(copy('Music/a.mp3')).readAsBytesSync(), [9, 9, 9]);
    expect(File(copy('Music/Live/b.mp3')).existsSync(), isFalse);
    // Only what changed was downloaded again
    expect(nas.calls.where((c) => c.startsWith('read')).toSet(), {'read /Music/c.mp3', 'read /Music/a.mp3'});

    final again = await OfflineService.syncAll();
    expect(again.changedAnything, isFalse);
    expect(OfflineService.describe(again), 'Offline copies are up to date.');
    expect(OfflineService.lastSync.value, isNotNull);
  });

  test('a single file is removed when it is deleted on the server', () async {
    final nas = _Server('nas')
      ..files['/Docs/x.pdf'] = [1, 2]
      ..dirs.add('/Docs');
    RemoteFiles.instance.register(nas);
    await OfflineService.makeOffline([_file(nas, '/Docs/x.pdf')], nas);
    await settle();
    expect(File(copy('Docs/x.pdf')).existsSync(), isTrue);

    nas.files.remove('/Docs/x.pdf');
    final result = await OfflineService.syncAll();
    expect(result.removed, 1);
    expect(File(copy('Docs/x.pdf')).existsSync(), isFalse);
    expect(await OfflineService.items(), isEmpty);
  });

  test('nothing is removed when the server cannot be read or looks suddenly empty', () async {
    final nas = _Server('nas')
      ..files['/Music/a.mp3'] = [1]
      ..dirs.add('/Music');
    RemoteFiles.instance.register(nas);
    await OfflineService.makeOffline([_dir('/Music', 'nas')], nas);
    await settle();

    nas.files.clear(); // The share shows nothing
    final empty = await OfflineService.syncAll();
    expect(empty.removed, 0);
    expect(empty.unreadable, 1);
    expect(File(copy('Music/a.mp3')).existsSync(), isTrue);
  });

  test('removing the offline copy stops syncing it', () async {
    final nas = _Server('nas')
      ..files['/Music/a.mp3'] = [1]
      ..dirs.add('/Music');
    RemoteFiles.instance.register(nas);
    await OfflineService.makeOffline([_dir('/Music', 'nas')], nas);
    await settle();
    await OfflineService.removeOffline([_dir('/Music', 'nas')], 'nas');
    expect(Directory(copy('Music')).existsSync(), isFalse);
    expect(await OfflineService.items(), isEmpty);

    nas.files['/Music/new.mp3'] = [5];
    final result = await OfflineService.syncAll();
    expect(result.downloads, 0);
    expect(Directory(copy('Music')).existsSync(), isFalse);
  });

  test('a file inside a kept folder is covered by that folder', () async {
    final nas = _Server('nas')
      ..files['/Music/a.mp3'] = [1]
      ..dirs.add('/Music');
    RemoteFiles.instance.register(nas);
    await OfflineService.makeOffline([_dir('/Music', 'nas')], nas);
    await settle();
    await OfflineService.makeOffline([_file(nas, '/Music/a.mp3')], nas);
    final items = await OfflineService.items();
    expect(items.map((i) => i.path), ['/Music']);
  });
}


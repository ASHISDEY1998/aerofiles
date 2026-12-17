import 'dart:io';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/screens/local/recycle_bin_screen.dart';
import 'package:aerofiles/services/media/video_editor_service.dart';
import 'package:aerofiles/services/recycle_bin_service.dart';
import 'package:aerofiles/services/security/safe_vault_service.dart';
import 'package:aerofiles/services/security/vault_item_vfs.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/folder_error.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/sftp_vfs.dart';
import 'package:aerofiles/services/vfs/smb_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:aerofiles/services/vfs/webdav_vfs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

NetworkConnection _connection(ProtocolType protocol, int port) => NetworkConnection(
      id: 'nas',
      name: 'NAS',
      protocol: protocol,
      host: '127.0.0.1',
      port: port,
      path: '',
      username: 'u',
      password: 'p',
      lastConnected: DateTime(2026),
    );

/// A network drive kept in a local folder. Like real servers, deleting a folder deletes its content,
/// and folders are created one level at a time.
class _FolderNas extends SmbVfs {
  _FolderNas(this.root, {int port = 1}) : super(_connection(ProtocolType.smb, port));

  final String root;
  String _real(String path) => p.join(root, path);

  @override
  Future<List<VfsNode>> listDirectory(String path) async => [
        for (final e in Directory(_real(path)).listSync())
          VfsNode(
            path: p.join(path, p.basename(e.path)),
            name: p.basename(e.path),
            size: e is File ? e.lengthSync() : 0,
            isDirectory: e is Directory,
            modified: DateTime(2026),
            remoteStorageId: 'nas',
          ),
      ];

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    if (FileSystemEntity.isDirectorySync(_real(path))) {
      Directory(_real(path)).deleteSync(recursive: true);
    } else {
      File(_real(path)).deleteSync();
    }
    return true;
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    final dir = Directory(_real(p.join(parentPath, dirName)));
    if (dir.existsSync() || !dir.parent.existsSync()) return false;
    dir.createSync();
    return true;
  }

  @override
  Future<int?> remoteFileSize(String path) async {
    final file = File(_real(path));
    return file.existsSync() ? file.lengthSync() : null;
  }

  @override
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    if (remotePath.contains('broken')) {
      lastTransferError = const FileSystemException('disk error');
      return false;
    }
    localFile.parent.createSync(recursive: true);
    File(_real(remotePath)).copySync(localFile.path);
    return true;
  }

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    File(_real(remotePath)).parent.createSync(recursive: true);
    localFile.copySync(_real(remotePath));
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;

  String at(String name) => p.join(temp.path, name);
  File file(String name, [String content = 'x']) => File(at(name))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  setUpAll(() => SharedPreferences.setMockInitialValues({}));
  setUp(() async {
    HttpOverrides.global = null;
    temp = Directory.systemTemp.createTempSync('aerofiles_honest_');
    messenger.setMockMethodCallHandler(pathChannel, (_) async => temp.path);
    await SettingsService.instance.init();
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    temp.deleteSync(recursive: true);
  });

  group('opening folders', () {
    test('hidden files are listed, the bin and the vault never', () async {
      file('.hidden');
      file('seen');
      file('.aerofiles_trash/a');
      file('.aerofiles_vault/b');
      final names = (await LocalVfs().listDirectory(temp.path)).map((e) => e.name);
      expect(names, unorderedEquals(['.hidden', 'seen']));
    });

    test('a folder that cannot be opened is an error, not an empty folder', () async {
      Future<void> fails(VfsProvider vfs, String path, String message) => expectLater(
            vfs.listDirectory(path),
            throwsA(isA<FolderException>().having((e) => e.message, 'message', contains(message))),
          );

      await fails(LocalVfs(), at('missing'), 'no longer exists');
      final locked = Directory(at('locked'))..createSync();
      Process.runSync('chmod', ['000', locked.path]);
      await fails(LocalVfs(), locked.path, 'no permission');
      Process.runSync('chmod', ['700', locked.path]);

      // Nothing listens here any more
      final closed = await ServerSocket.bind('127.0.0.1', 0);
      final port = closed.port;
      await closed.close();
      await fails(SftpVfs(_connection(ProtocolType.sftp, port)), '/', 'did not answer');
      await fails(WebDavVfs(_connection(ProtocolType.webdav, port)), '/', 'did not answer');

      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response.statusCode = request.uri.path.contains('secret') ? 403 : 404;
        request.response.close();
      });
      final dav = WebDavVfs(_connection(ProtocolType.webdav, server.port));
      await fails(dav, '/secret', 'no permission');
      await fails(dav, '/gone', 'no longer exists');
    });

    testWidgets('the browser shows the reason', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: DirectoryBrowserScreen(vfs: LocalVfs(), initialPath: at('missing')),
      ));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await tester.pump();
      expect(find.text('Could Not Open Folder'), findsOneWidget);
      expect(find.text('This folder no longer exists.'), findsOneWidget);
      expect(find.text('This folder is empty'), findsNothing);
    });
  });

  group('moving and copying folders', () {
    final mgr = TransferManagerService.instance;
    setUp(() => mgr.tasks.value = []);
    tearDown(() {
      mgr.cancelAll();
      mgr.tasks.value = [];
    });

    Future<void> transfer(VfsProvider source, String path, VfsProvider target, String to, {bool move = true}) async {
      await mgr.startTransfer(
        items: [
          VfsNode(path: path, name: p.basename(path), size: 0, isDirectory: true, modified: DateTime(2026)),
        ],
        targetDirPath: to,
        targetVfs: target,
        sourceVfs: source,
        isMove: move,
      );
      for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }

    test('on the phone: nothing is left behind and empty folders come along', () async {
      file('trip/day 1/a.jpg');
      Directory(at('trip/empty/deep')).createSync(recursive: true);
      Directory(at('out')).createSync();
      await transfer(LocalVfs(), at('trip'), LocalVfs(), at('out'));
      expect(File(at('out/trip/day 1/a.jpg')).existsSync(), isTrue);
      expect(Directory(at('out/trip/empty/deep')).existsSync(), isTrue);
      expect(Directory(at('trip')).existsSync(), isFalse);
    });

    test('an empty folder can be copied', () async {
      Directory(at('empty')).createSync();
      Directory(at('out')).createSync();
      await transfer(LocalVfs(), at('empty'), LocalVfs(), at('out'), move: false);
      expect(Directory(at('out/empty')).existsSync(), isTrue);
      expect(Directory(at('empty')).existsSync(), isTrue);
    });

    test('to and from a network drive', () async {
      file('trip/a.jpg');
      Directory(at('trip/empty/deep')).createSync(recursive: true);
      Directory(at('nas/share')).createSync(recursive: true);
      final nas = _FolderNas(at('nas'));
      await transfer(LocalVfs(), at('trip'), nas, 'share');
      expect(File(at('nas/share/trip/a.jpg')).existsSync(), isTrue);
      expect(Directory(at('nas/share/trip/empty/deep')).existsSync(), isTrue);
      expect(Directory(at('trip')).existsSync(), isFalse);

      Directory(at('back')).createSync();
      await transfer(nas, 'share/trip', LocalVfs(), at('back'));
      expect(File(at('back/trip/a.jpg')).existsSync(), isTrue);
      expect(Directory(at('back/trip/empty/deep')).existsSync(), isTrue);
      expect(Directory(at('nas/share/trip')).existsSync(), isFalse);
      expect(Directory(at('nas/share')).existsSync(), isTrue);
    });

    test('a file that could not be moved is never deleted with its folder', () async {
      file('nas/share/trip/a.jpg');
      final broken = file('nas/share/trip/sub/broken.jpg');
      Directory(at('back')).createSync();
      // Reachable, so that the failure counts as one instead of waiting for the network
      final online = await ServerSocket.bind('127.0.0.1', 0);
      addTearDown(online.close);
      online.listen((socket) => socket.destroy());
      await transfer(_FolderNas(at('nas'), port: online.port), 'share/trip', LocalVfs(), at('back'));
      expect(mgr.tasks.value.where((t) => t.status == TransferStatus.failed), hasLength(1));
      expect(File(at('back/trip/a.jpg')).existsSync(), isTrue);
      expect(broken.existsSync(), isTrue);
    });
  });

  group('recycle bin', () {
    test('auto-empty deletes only what had its full 30 days', () async {
      final bin = RecycleBinService();
      await bin.moveToTrash(file('a.txt').path);
      final now = DateTime.now();
      final longAgo = now.subtract(const Duration(days: 400));
      // Just switched on: nothing yet, however old the files are
      expect(await bin.deleteExpired(since: now, now: now.add(const Duration(days: 29))), 0);
      expect(await bin.deleteExpired(since: longAgo, now: now.add(const Duration(days: 29))), 0);
      expect(bin.items, hasLength(1));
      expect(await bin.deleteExpired(since: now, now: now.add(const Duration(days: 31))), 1);
      expect(bin.items, isEmpty);
      expect(Directory(at('.aerofiles_trash')).listSync().map((e) => p.basename(e.path)), ['metadata.json']);
    });

    test('auto-empty starts counting when it is switched on', () async {
      final settings = SettingsService.instance;
      await settings.setAutoEmptyTrash(false);
      await settings.setAutoEmptyTrash(true);
      final since = await settings.autoEmptySince();
      expect(DateTime.now().difference(since).inMinutes, 0);
      expect(await settings.autoEmptySince(), since);
    });

    testWidgets('deleting one item for good asks first', (tester) async {
      final bin = RecycleBinService();
      await tester.runAsync(() => bin.moveToTrash(file('a.txt').path));
      await tester.pumpWidget(MaterialApp(home: RecycleBinScreen(recycleBinService: bin)));
      await tester.tap(find.byTooltip('Delete Permanently'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(bin.items, hasLength(1));

      await tester.tap(find.byTooltip('Delete Permanently'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete Permanently'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      }
      expect(bin.items, isEmpty);
    });
  });

  test('deleting a vault file while viewing it deletes it in the vault, not into the bin', () async {
    final vault = SafeVaultService.instance;
    await vault.init(directory: Directory(at('vault')));
    await vault.setVaultPin('1111');
    final secret = file('secret.jpg', 'private');
    await vault.moveToVault([
      VfsNode(path: secret.path, name: 'secret.jpg', size: 7, isDirectory: false, modified: DateTime(2026)),
    ]);
    final item = vault.items.single;
    final preview = (await vault.getDecryptedPreviewFile(item))!;
    expect(await VaultItemVfs(item).delete(preview.path), isTrue);
    expect(vault.items, isEmpty);
    expect(preview.existsSync(), isFalse);
    expect(File(at('vault/${item.id}.aef')).existsSync(), isFalse);
    expect(Directory(at('.aerofiles_trash')).existsSync(), isFalse);
  });

  test('replacing a video keeps the original in the bin, and in place if it fails', () async {
    final bin = RecycleBinService();
    final original = file('v.mp4', 'original');
    Future<void> replace(File rendered, {required bool useBin}) => VideoEditorService.replaceOriginal(
          rendered,
          original.path,
          useRecycleBin: useBin,
          recycleBin: bin,
        );

    await replace(file('.tmp.mp4', 'trimmed'), useBin: true);
    expect(original.readAsStringSync(), 'trimmed');
    expect(bin.items.single.originalPath, original.path);

    await replace(file('.tmp.mp4', 'again'), useBin: false);
    expect(original.readAsStringSync(), 'again');
    expect(bin.items, hasLength(1));

    await expectLater(replace(File(at('missing.mp4')), useBin: true), throwsException);
    await expectLater(replace(file('.tmp.mp4', ''), useBin: true), throwsException);
    expect(original.readAsStringSync(), 'again');
  });
}

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/recycle_bin_service.dart';
import 'package:aerofiles/services/safe_files.dart';
import 'package:aerofiles/services/security/safe_vault_service.dart';
import 'package:aerofiles/services/storage_analyzer_service.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;

  File file(String name, [String content = 'x']) => File(p.join(temp.path, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  VfsNode node(FileSystemEntity e) => VfsNode(
        path: e.path,
        name: p.basename(e.path),
        size: e is File ? e.lengthSync() : 0,
        isDirectory: e is Directory,
        modified: DateTime(2026),
      );

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aerofiles_safety_');
    messenger.setMockMethodCallHandler(pathChannel, (_) async => temp.path);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    temp.deleteSync(recursive: true);
  });

  group('copy and move', () {
    final mgr = TransferManagerService.instance;

    Future<void> transfer(List<FileSystemEntity> items, String target, {required bool move}) async {
      final vfs = LocalVfs();
      await mgr.startTransfer(
        items: [for (final i in items) node(i)],
        targetDirPath: target,
        targetVfs: vfs,
        sourceVfs: vfs,
        isMove: move,
      );
      for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    test('the same video moved twice is queued once and nothing fails', () async {
      final video = file('WhatsApp/VID-0028.mp4', 'video-bytes');
      final dest = Directory(p.join(temp.path, 'Movies'))..createSync();
      final vfs = LocalVfs();
      mgr.clearFinished();
      final before = mgr.tasks.value.length;
      // Two taps on Move before the folder list caught up
      for (var i = 0; i < 2; i++) {
        await mgr.startTransfer(items: [node(video)], targetDirPath: dest.path, targetVfs: vfs, sourceVfs: vfs, isMove: true);
      }
      for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final mine = mgr.tasks.value.skip(before).toList();
      expect(mine, hasLength(1));
      expect(mine.single.status, TransferStatus.completed);
      expect(File(p.join(dest.path, 'VID-0028.mp4')).readAsStringSync(), 'video-bytes');
      expect(video.existsSync(), isFalse);

      // Moving the old entry again after it finished: no "Transfer failed", it is already there
      final stale = VfsNode(path: video.path, name: 'VID-0028.mp4', size: 11, isDirectory: false, modified: DateTime(2026));
      await mgr.startTransfer(items: [stale], targetDirPath: dest.path, targetVfs: vfs, sourceVfs: vfs, isMove: true);
      for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(mgr.tasks.value.where((t) => t.isFailedOrPaused), isEmpty);
    });

    test('a move whose file vanished says so', () async {
      final dest = Directory(p.join(temp.path, 'Movies'))..createSync();
      final vfs = LocalVfs();
      final gone = VfsNode(path: p.join(temp.path, 'gone.mp4'), name: 'gone.mp4', size: 5, isDirectory: false, modified: DateTime(2026));
      await mgr.startTransfer(items: [gone], targetDirPath: dest.path, targetVfs: vfs, sourceVfs: vfs, isMove: true);
      for (var i = 0; i < 200 && mgr.tasks.value.any((t) => t.isActive); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final task = mgr.tasks.value.lastWhere((t) => t.name == 'gone.mp4');
      expect(task.status, TransferStatus.failed);
      expect(task.errorMessage, contains('no longer in its folder'));
      mgr.clearFinished();
    });

    test('a move into its own folder changes nothing', () async {
      final f = file('a.txt', 'content');
      final inside = file('folder/b.txt', 'inside');
      await transfer([f, inside.parent], temp.path, move: true);
      expect(f.readAsStringSync(), 'content');
      expect(inside.readAsStringSync(), 'inside');
    });

    test('a copy into its own folder gets a new name', () async {
      final f = file('a.txt', 'content');
      file('folder/sub/b.txt', 'inside');
      await transfer([f, Directory(p.join(temp.path, 'folder'))], temp.path, move: false);
      expect(f.readAsStringSync(), 'content');
      expect(File(p.join(temp.path, 'a (1).txt')).readAsStringSync(), 'content');
      expect(File(p.join(temp.path, 'folder (1)/sub/b.txt')).readAsStringSync(), 'inside');
      expect(File(p.join(temp.path, 'folder/sub/b.txt')).readAsStringSync(), 'inside');
    });

    test('same-named files from different folders are all kept', () async {
      final target = Directory(p.join(temp.path, 'target'))..createSync();
      await transfer([file('1/a.txt', 'one'), file('2/a.txt', 'two')], target.path, move: true);
      expect(File(p.join(target.path, 'a.txt')).readAsStringSync(), 'one');
      expect(File(p.join(target.path, 'a (1).txt')).readAsStringSync(), 'two');
    });

    test('a file is never written onto itself', () async {
      final f = file('a.txt', 'content');
      expect(await LocalVfs().copy(f.path, f.path, onProgress: (_) {}), isFalse);
      expect(f.readAsStringSync(), 'content');
    });
  });

  test('rename never overwrites another file, but can change upper and lower case', () async {
    final a = file('a.txt', 'A');
    final b = file('b.txt', 'B');
    expect(await LocalVfs().rename(a.path, 'b.txt'), isFalse);
    expect(a.readAsStringSync(), 'A');
    expect(b.readAsStringSync(), 'B');
    expect(await LocalVfs().rename(a.path, 'A.txt'), isTrue);
    expect(temp.listSync().map((e) => p.basename(e.path)), contains('A.txt'));
  });

  group('recycle bin', () {
    test('restoring keeps a newer file or folder of the same name', () async {
      final bin = RecycleBinService();
      final f = file('a.txt', 'old');
      await bin.moveToTrash(f.path);
      file('a.txt', 'new');
      expect(await bin.restoreItem(bin.items.single), p.join(temp.path, 'a (1).txt'));
      expect(f.readAsStringSync(), 'new');
      expect(File(p.join(temp.path, 'a (1).txt')).readAsStringSync(), 'old');

      final inside = file('v1.0/x.txt', 'old');
      await bin.moveToTrash(inside.parent.path);
      file('v1.0/x.txt', 'new');
      expect(await bin.restoreItem(bin.items.single), p.join(temp.path, 'v1.0 (1)'));
      expect(inside.readAsStringSync(), 'new');
      expect(bin.items, isEmpty);
    });

    test('files missing from the list show up again', () async {
      final bin = RecycleBinService();
      await bin.moveToTrash(file('listed.txt').path);
      file('.aerofiles_trash/1700000000000_lost.txt', 'lost');
      final reloaded = RecycleBinService();
      await reloaded.init();
      expect(reloaded.items.map((i) => i.name), unorderedEquals(['listed.txt', 'lost.txt']));
      final lost = reloaded.items.firstWhere((i) => i.name == 'lost.txt');
      expect(await reloaded.restoreItem(lost), p.join(temp.path, 'Download', 'lost.txt'));
    });

    test('a damaged list loses no files', () async {
      final bin = RecycleBinService();
      await bin.moveToTrash(file('a.txt').path);
      file('.aerofiles_trash/metadata.json', '[{"trashId":');
      final reloaded = RecycleBinService();
      await reloaded.init();
      expect(reloaded.items.single.name, 'a.txt');
    });

    test('deleting at the same time lists every file', () async {
      final bin = RecycleBinService();
      await Future.wait([for (var i = 0; i < 20; i++) bin.moveToTrash(file('$i.txt').path)]);
      final reloaded = RecycleBinService();
      await reloaded.init();
      expect(reloaded.items.length, 20);
      expect(await JsonListFile(File(p.join(temp.path, '.aerofiles_trash/metadata.json'))).read(),
          hasLength(20));
    });
  });

  test('only byte for byte identical files count as duplicates', () async {
    final data = Uint8List(2000000);
    File write(String name, Uint8List bytes) => File(p.join(temp.path, name))..writeAsBytesSync(bytes);
    final a = write('a.bin', data);
    final same = write('same.bin', data);
    final other = write('other.bin', Uint8List.fromList(data)..[1234567] = 1);
    final links = Link(p.join(temp.path, 'link.bin'))..createSync(a.path);
    expect(
      await StorageAnalyzerService.identicalCopies(a.path, [same.path, other.path, links.path, 'missing']),
      {same.path},
    );
    expect(await StorageAnalyzerService.identicalCopies('missing', [same.path]), isEmpty);
  });

  group('vault', () {
    final vault = SafeVaultService.instance;
    late File secret;

    // The service keeps the first instance, so it is shared and cleared
    setUpAll(() => SharedPreferences.setMockInitialValues({}));

    setUp(() async {
      vault.lock();
      await (await SharedPreferences.getInstance()).clear();
      await vault.init(directory: Directory(p.join(temp.path, 'vault')));
      secret = file('secret.txt', 'my secret');
    });

    File encrypted(VaultItem item) => File(p.join(temp.path, 'vault', '${item.id}.aef'));

    test('files stay readable after changing the PIN', () async {
      await vault.setVaultPin('1111');
      expect(await vault.moveToVault([node(secret)]), isTrue);
      expect(secret.existsSync(), isFalse);

      await vault.setVaultPin('2222');
      vault.lock();
      expect(await vault.verifyPin('1111'), isFalse);
      expect(await vault.verifyPin('2222'), isTrue);
      final result = await vault.restoreFromVault(vault.items);
      expect(result.restored, hasLength(1));
      expect(secret.readAsStringSync(), 'my secret');
      expect(vault.items, isEmpty);
    });

    test('the decoy PIN opens a separate vault and never touches the real one', () async {
      await vault.setVaultPin('111111');
      expect(await vault.moveToVault([node(secret)]), isTrue);
      expect(await vault.setDecoyPin('111111'), isFalse); // Not the real PIN
      expect(await vault.setDecoyPin('12345'), isFalse); // Not another length
      expect(await vault.setDecoyPin('222222'), isTrue);
      vault.lock();

      // The decoy: empty, files can be added and opened like in the real one
      expect(await vault.verifyPin('222222'), isTrue);
      expect(vault.isDecoy, isTrue);
      expect(vault.items, isEmpty);
      final other = file('other.txt', 'decoy file');
      expect(await vault.moveToVault([node(other)]), isTrue);
      expect(vault.items.single.displayName, 'other.txt');
      // Nothing about the real vault can be changed from here
      expect(await vault.setVaultPin('333333'), isFalse);
      expect(await vault.saveRecoveryCode('ABCD-EFGH-IJKL-MNOP'), isFalse);
      expect(await vault.setDecoyPin('444444'), isFalse);
      vault.lock();
      expect(vault.isDecoy, isFalse);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      // The real vault: still its own file, with the real PIN, and no wrong PIN was counted
      expect(await vault.verifyPin('111111'), isTrue);
      expect(vault.isDecoy, isFalse);
      expect(vault.items.map((i) => i.displayName), ['secret.txt']);
      expect((await SharedPreferences.getInstance()).getInt('vault_wrong_pins'), isNull);
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(1));
      expect(secret.readAsStringSync(), 'my secret');

      // And the decoy's file is still in the decoy
      vault.lock();
      expect(await vault.verifyPin('222222'), isTrue);
      expect(vault.items.single.displayName, 'other.txt');
      vault.lock();
      await vault.removeDecoyPin();
      expect(await vault.verifyPin('222222'), isFalse);
    });

    test('a vault made by an older version keeps working through a PIN change', () async {
      final key = sha256.convert(utf8.encode('1111::salt::aerofiles_vault_v1')).bytes;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('vault_salt', 'salt');
      await prefs.setString('vault_pin_hash', sha256.convert(utf8.encode('1111::salt::hash_verifier')).toString());
      await prefs.setString('vault_key_backup', base64UrlEncode(key));
      expect(await vault.verifyPin('1111'), isTrue);
      await vault.moveToVault([node(secret)]);
      await vault.setVaultPin('2222');
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(1));
      expect(secret.readAsStringSync(), 'my secret');
    });

    test('the wrong key never destroys the encrypted copy', () async {
      await vault.setVaultPin('1111');
      await vault.moveToVault([node(secret)]);
      final item = vault.items.single;
      final old = VaultItem(
        id: item.id,
        fileName: item.fileName,
        originalPath: item.originalPath,
        size: item.size,
        dateAdded: item.dateAdded,
      );

      // As after a reinstall: a new key, but the old files are still there
      await (await SharedPreferences.getInstance()).clear();
      vault.lock();
      await vault.setVaultPin('1111');

      expect((await vault.restoreFromVault([item])).otherKey, hasLength(1));
      expect((await vault.restoreFromVault([old])).unverified, hasLength(1));
      expect(secret.existsSync(), isFalse);
      expect((await vault.restoreFromVault([old], keepCopies: true)).restored, hasLength(1));
      expect(encrypted(item).existsSync(), isTrue);
      expect(vault.items, hasLength(1));
    });

    test('restoring twice to the same name keeps every file', () async {
      await vault.setVaultPin('1111');
      for (final text in ['one', 'two', 'three']) {
        await vault.moveToVault([node(file('secret.txt', text))]);
      }
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(3));
      expect(
        {
          for (final n in ['secret.txt', 'secret (1).txt', 'secret (2).txt'])
            File(p.join(temp.path, n)).readAsStringSync(),
        },
        {'one', 'two', 'three'},
      );
    });

    test('the original is kept if the vault list cannot be saved', () async {
      await vault.setVaultPin('1111');
      // A folder in its place makes saving fail
      Directory(p.join(temp.path, 'vault', 'vault_index.json.tmp')).createSync();
      expect(await vault.moveToVault([node(secret)]), isFalse);
      expect(secret.readAsStringSync(), 'my secret');
      expect(vault.items, isEmpty);
    });

    test('tells readable files from noise', () {
      final random = Random(1);
      Uint8List noise(int n) => Uint8List.fromList(List.generate(n, (_) => random.nextInt(256)));
      for (var i = 0; i < 2000; i++) {
        expect(SafeVaultService.looksReadable(noise(4096)), isFalse);
        expect(SafeVaultService.looksReadable(noise(300)), isFalse);
      }
      for (final text in ['hi', 'पासवर्ड: गुप्त', 'é' * 3000, 'a${'é' * 2047}é']) {
        final bytes = utf8.encode(text);
        expect(SafeVaultService.looksReadable(bytes.sublist(0, min(4096, bytes.length))), isTrue, reason: text);
      }
      expect(SafeVaultService.looksReadable(Uint8List(4096)), isTrue);
      expect(
        SafeVaultService.looksReadable(Uint8List.fromList([0xFF, 0xD8, 0xFF, ...noise(4093)])),
        isTrue,
      );
    });
  });
}

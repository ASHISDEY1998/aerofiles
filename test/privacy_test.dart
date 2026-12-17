import 'dart:convert';
import 'dart:io';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/security/vault_pin_dialog.dart';
import 'package:aerofiles/services/log_service.dart';
import 'package:aerofiles/services/network/aerolink_service.dart';
import 'package:aerofiles/services/security/safe_vault_service.dart';
import 'package:aerofiles/services/security/vault_crypto.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  const storageChannel = MethodChannel('com.aerofiles.app/storage');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;

  String at(String name) => p.join(temp.path, name);
  File file(String name, [String content = 'x']) => File(at(name))
    ..createSync(recursive: true)
    ..writeAsStringSync(content);

  /// Stands in for the Android Keystore. [works] false: the Keystore lost its key.
  var works = true;
  void mockKeystore() {
    works = true;
    messenger.setMockMethodCallHandler(storageChannel, (call) async {
      final value = (call.arguments as Map?)?['value'] as String?;
      if (call.method == 'protectSecret') {
        return works ? 'ks:${base64Encode(utf8.encode(value!))}' : throw PlatformException(code: 'KEYSTORE');
      }
      if (call.method == 'revealSecret') {
        return works ? utf8.decode(base64Decode(value!.substring(3))) : throw PlatformException(code: 'KEYSTORE');
      }
      return null;
    });
  }

  setUpAll(() => SharedPreferences.setMockInitialValues({}));
  setUp(() async {
    HttpOverrides.global = null;
    temp = Directory.systemTemp.createTempSync('aerofiles_privacy_');
    messenger.setMockMethodCallHandler(pathChannel, (_) async => temp.path);
    mockKeystore();
    await (await SharedPreferences.getInstance()).clear();
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    messenger.setMockMethodCallHandler(storageChannel, null);
    temp.deleteSync(recursive: true);
  });

  group('vault', () {
    final vault = SafeVaultService.instance;
    late SharedPreferences prefs;
    late File secret;

    setUp(() async {
      vault.lock();
      prefs = await SharedPreferences.getInstance();
      await vault.init(directory: Directory(at('vault')));
      secret = file('My Tax Return.pdf', 'private');
    });

    Future<void> hide(File f) async => expect(
          await vault.moveToVault([
            VfsNode(
              path: f.path,
              name: p.basename(f.path),
              size: f.lengthSync(),
              isDirectory: false,
              modified: DateTime(2026),
            ),
          ]),
          isTrue,
        );

    Future<void> reinstall() async {
      vault.lock();
      await prefs.clear();
      await vault.init(directory: Directory(at('vault')));
    }

    String index() => File(at('vault/vault_index.json')).readAsStringSync();

    test('file names are not readable on the storage or while locked', () async {
      await vault.setVaultPin('1111');
      await hide(secret);
      expect(index(), isNot(contains('Tax')));
      vault.lock();
      expect(vault.items.single.isLocked, isTrue);
      await vault.init();
      expect(await vault.verifyPin('1111'), isTrue);
      expect(vault.items.single.fileName, 'My Tax Return.pdf');
      expect(vault.items.single.originalPath, secret.path);
    });

    test('names saved by an older version are encrypted at the next unlock', () async {
      await vault.setVaultPin('1111');
      vault.lock();
      File(at('vault/vault_index.json')).writeAsStringSync(jsonEncode([
        {'id': '1', 'fileName': 'Old Secret.txt', 'originalPath': '/x', 'size': 1, 'dateAdded': '2026-01-01'},
      ]));
      await vault.init();
      await vault.verifyPin('1111');
      expect(index(), isNot(contains('Old Secret')));
      expect(vault.items.single.fileName, 'Old Secret.txt');
    });

    test('the recovery code opens the vault after a reinstall', () async {
      await vault.setVaultPin('1111');
      await hide(secret);
      final code = RecoveryCode.generate();
      expect(await vault.saveRecoveryCode(code), isTrue);
      final recovery = Directory(at('vault')).listSync().singleWhere((f) => p.basename(f.path).startsWith('recovery_'));
      expect(File(recovery.path).readAsStringSync(), isNot(contains(code)));

      await reinstall();
      expect(vault.hasEarlierVault, isTrue);
      expect(await vault.needsRecovery(), isTrue);
      expect(await vault.recoverWithCode(RecoveryCode.generate()), VaultRecovery.wrongCode);
      expect(vault.isUnlocked, isFalse);
      // As somebody may type it
      expect(await vault.recoverWithCode(code.toLowerCase().replaceAll('-', ' ')), VaultRecovery.opened);
      await vault.setVaultPin('2222');
      vault.lock();
      expect(await vault.needsRecovery(), isFalse);
      expect(await vault.verifyPin('2222'), isTrue);
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(1));
      expect(secret.readAsStringSync(), 'private');
    });

    test('the key is only handed to the Keystore once there is a recovery code', () async {
      await vault.setVaultPin('1111');
      expect(prefs.getString('vault_key_backup'), isNotNull);
      final code = RecoveryCode.generate();
      await vault.saveRecoveryCode(code);
      expect(prefs.getString('vault_key_backup'), isNull);
      vault.lock();
      expect(await vault.verifyPin('1111'), isTrue);
      await hide(secret);

      // The Keystore loses its key: no new or wrong key may take its place
      vault.lock();
      works = false;
      expect(await vault.verifyPin('1111'), isFalse);
      expect(await vault.setVaultPin('3333'), isFalse);
      expect(await vault.needsRecovery(), isTrue);
      expect(await vault.recoverWithCode(code), VaultRecovery.opened);
      expect(vault.items.single.fileName, 'My Tax Return.pdf');
      vault.lock();
      expect(await vault.verifyPin('1111'), isTrue);
    });

    test('only the newest code works, and codes of an earlier vault cannot replace the key', () async {
      await vault.setVaultPin('1111');
      final first = RecoveryCode.generate();
      final second = RecoveryCode.generate();
      await vault.saveRecoveryCode(first);
      await vault.saveRecoveryCode(second);
      expect(await vault.recoverWithCode(first), VaultRecovery.wrongCode);

      await reinstall();
      await vault.startOver();
      await vault.setVaultPin('2222');
      await hide(secret);
      expect(await vault.recoverWithCode(second), VaultRecovery.otherVault);
      vault.lock();
      expect(await vault.verifyPin('2222'), isTrue);
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(1));
    });

    test('a deleted recovery file is noticed', () async {
      await vault.setVaultPin('1111');
      expect(vault.shouldOfferRecoveryCode, isTrue);
      await vault.markRecoveryCodeOffered();
      expect(vault.shouldOfferRecoveryCode, isFalse);
      await vault.saveRecoveryCode(RecoveryCode.generate());
      expect(vault.hasRecoveryCode, isTrue);
      for (final f in Directory(at('vault')).listSync()) {
        if (p.basename(f.path).startsWith('recovery_')) f.deleteSync();
      }
      expect(vault.shouldOfferRecoveryCode, isTrue);
    });

    testWidgets('setting up, then opening it with the code after a reinstall', (tester) async {
      tester.view.physicalSize = const Size(1080, 2400);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      bool? opened;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => opened = await VaultPinDialog.show(
              context,
              mode: vault.hasPin ? VaultPinMode.unlock : VaultPinMode.setup,
            ),
            child: const Text('GO'),
          ),
        ),
      ));
      Future<void> settle() async {
        for (var i = 0; i < 15; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<void> tap(String text) async {
        await tester.tap(find.text(text));
        await settle();
      }

      Future<void> pin() async {
        for (var i = 0; i < 8; i++) {
          await tester.tap(find.text('5'));
          await tester.pump();
          if (i == 3) await settle();
        }
        await settle();
      }

      await tap('GO');
      await pin();
      final code = tester
          .widgetList<Text>(find.byType(Text))
          .map((t) => t.data ?? '')
          .singleWhere((t) => RegExp(r'^[0-9A-Z-]+\n[0-9A-Z-]+$').hasMatch(t));
      await tap('I Saved It');
      await tester.enterText(find.byType(CupertinoTextField), 'UUUU');
      await tap('Confirm');
      expect(vault.hasRecoveryCode, isFalse);
      await tester.enterText(find.byType(CupertinoTextField), code.substring(code.length - 4));
      await tap('Confirm');
      expect(opened, isTrue);
      expect(vault.hasRecoveryCode, isTrue);

      opened = null;
      await tester.runAsync(reinstall);
      await tap('GO');
      expect(find.text('Enter Recovery Code'), findsOneWidget);
      await tester.enterText(find.byType(CupertinoTextField), code);
      await tap('Open Vault');
      expect(find.text('Create Vault PIN'), findsOneWidget);
      await pin();
      expect(opened, isTrue);
      expect(vault.isUnlocked, isTrue);
    });
  });

  group('AeroLink', () {
    final link = AeroLinkService.instance;
    late HttpServer server;

    Future<(int, String)> send(String path, {Map<String, Object?>? body}) async {
      final client = HttpClient();
      try {
        final uri = Uri.parse('http://127.0.0.1:${server.port}$path');
        final request = body == null ? await client.getUrl(uri) : await client.postUrl(uri);
        if (body != null) request.write(jsonEncode(body));
        final response = await request.close();
        return (response.statusCode, await utf8.decodeStream(response));
      } finally {
        client.close(force: true);
      }
    }

    Future<(int, String)> pair(String pin, {String id = 'tablet'}) =>
        send('/aerolink/pair', body: {'pin': pin, 'clientDeviceId': id});

    Future<String> token() async {
      final (status, body) = await pair(link.pairingPin);
      expect(status, 200);
      return (jsonDecode(body) as Map)['token'] as String;
    }

    setUp(() async {
      await link.init();
      await link.setPairingPin('111111');
      await link.setPairingPin('123456');
      for (final s in link.sharedFolders) {
        await link.removeShare(s.id);
      }
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen(link.handleHttpRequest);
    });
    tearDown(() => server.close(force: true));

    test('only shared files can be opened', () async {
      file('Movies/sub/ok.txt', 'shared');
      file('Movies/.hidden/h.txt', 'hidden');
      file('Movies Private/p.txt', 'private');
      file('secret.txt', 'private');
      Link(at('Movies/link.txt')).createSync(at('secret.txt'));
      await link.addShare(name: 'Movies', localPath: at('Movies'));
      final auth = await token();

      for (final endpoint in ['stream', 'download']) {
        Future<(int, String)> open(String path) =>
            send('/aerolink/$endpoint?shareId=Movies&path=${Uri.encodeComponent(path)}&auth=$auth');
        expect(await open('sub/ok.txt'), (200, 'shared'));
        for (final path in [
          '../secret.txt',
          'sub/../../secret.txt',
          '../Movies Private/p.txt',
          at('secret.txt'),
          'link.txt',
          '.hidden/h.txt',
          'sub',
        ]) {
          expect((await open(path)).$1, 404, reason: '$endpoint $path');
        }
      }
      Future<(int, String)> browse(String path) =>
          send('/aerolink/browse?shareId=Movies&subpath=${Uri.encodeComponent(path)}&auth=$auth');
      expect((await browse('')).$2, contains('sub'));
      expect((await browse('sub')).$2, contains('ok.txt'));
      expect((await browse('../Movies Private')).$1, 404);
      expect((await browse('..')).$1, 404);
    });

    test('a single shared file can be downloaded', () async {
      file('one.txt', 'one');
      await link.addShare(name: 'one.txt', localPath: at('one.txt'));
      final auth = await token();
      expect(await send('/aerolink/download?shareId=one.txt&path=&auth=$auth'), (200, 'one'));
      expect(await send('/aerolink/stream?shareId=one.txt&path=&auth=$auth'), (200, 'one'));
    });

    test('guessing the PIN is stopped', () async {
      for (var i = 0; i < 5; i++) {
        expect((await pair('00000$i', id: 'guess$i')).$1, 401);
      }
      final (status, body) = await pair(link.pairingPin);
      expect(status, 429);
      expect((jsonDecode(body) as Map)['waitSeconds'], inInclusiveRange(50, 61));
      expect(AeroLinkService.pairingLock(4), Duration.zero);
      expect(AeroLinkService.pairingLock(7), const Duration(minutes: 4));
      expect(AeroLinkService.pairingLock(1000), const Duration(minutes: 64));
      await link.regeneratePin();
      expect((await pair(link.pairingPin)).$1, 200);
    });

    test('a new PIN and unpairing end the access', () async {
      final first = await token();
      expect((await send('/aerolink/shares?auth=$first')).$1, 200);
      await link.setPairingPin(link.pairingPin); // Unchanged
      expect((await send('/aerolink/shares?auth=$first')).$1, 200);
      await link.setPairingPin('654321');
      expect((await send('/aerolink/shares?auth=$first')).$1, 403);
      final second = await token();
      link.unpairDevice('tablet');
      expect((await send('/aerolink/shares?auth=$second')).$1, 403);
    });
  });

  test('logs contain no passwords or tokens', () async {
    final log = LogService.instance;
    // Written directly, as by the player or an older version
    final logFile = file('debug.log', 'old https://me:pa%20ss@nas:5006/a.mp4\n');
    await log.configureForTesting(logFile);
    log.info('PLAYER', 'Opening sftp://bob:hunter2@10.0.0.2:22/a b/c@d.mp4 now');
    log.error('X', 'failed', 'http://10.0.0.3:52831/aerolink/stream?shareId=1&auth=tok-123&x=1');
    final text = await log.getLogContent();
    await log.configureForTesting(logFile, enabled: false);
    for (final secret in ['hunter2', 'bob', 'pa%20ss', 'tok-123']) {
      expect(text, isNot(contains(secret)));
    }
    expect(text, contains('sftp://***@10.0.0.2:22/a b/c@d.mp4 now'));
    expect(text, contains('auth=***&x=1'));
    expect(logFile.readAsStringSync(), isNot(contains('hunter2')));
  });

  test('network passwords are stored encrypted, also those of older versions', () async {
    final prefs = await SharedPreferences.getInstance();
    NetworkConnection nas(String id, String password) => NetworkConnection(
          id: id,
          name: id,
          protocol: ProtocolType.smb,
          host: 'h',
          port: 445,
          path: '',
          username: 'u',
          password: password,
          lastConnected: DateTime(2026),
        );
    await prefs.setString('saved_network_connections', jsonEncode([nas('old', 'hunter2').toJson()]));
    final settings = SettingsService.instance;
    await settings.init();
    expect(settings.savedConnections.single.password, 'hunter2');
    await settings.saveConnection(nas('new', 'swordfish'));

    final stored = prefs.getString('saved_network_connections')!;
    final backup = File(at('network_connections_backup.json')).readAsStringSync();
    for (final text in [stored, backup]) {
      expect(text, isNot(contains('hunter2')));
      expect(text, isNot(contains('swordfish')));
      expect((jsonDecode(text) as List).map((c) => (c as Map)['passwordSecret']), everyElement(startsWith('ks:')));
    }
  });
}

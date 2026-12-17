import 'dart:io';
import 'dart:math';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/library/library_tab.dart';
import 'package:aerofiles/screens/network/network_tab.dart';
import 'package:aerofiles/services/network/trusted_certificates.dart';
import 'package:aerofiles/services/security/safe_vault_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/storage_analyzer_service.dart';
import 'package:aerofiles/services/vfs/folder_error.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/webdav_vfs.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

NetworkConnection _dav(int port, {bool? https, String path = '', List<String> trusted = const []}) =>
    NetworkConnection(
      id: 'dav',
      name: 'NAS',
      protocol: ProtocolType.webdav,
      host: '127.0.0.1',
      port: port,
      path: path,
      username: 'u@x',
      password: 'p:w',
      lastConnected: DateTime(2026),
      https: https,
      trustedCertificates: trusted,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory temp;
  String at(String name) => p.join(temp.path, name);

  setUpAll(() => SharedPreferences.setMockInitialValues({}));
  setUp(() {
    HttpOverrides.global = null;
    temp = Directory.systemTemp.createTempSync('aerofiles_speed_');
    messenger.setMockMethodCallHandler(pathChannel, (_) async => temp.path);
  });
  tearDown(() {
    HttpOverrides.global = null;
    messenger.setMockMethodCallHandler(pathChannel, null);
    temp.deleteSync(recursive: true);
  });

  test('storages with many files are scanned completely', () async {
    for (var d = 0; d < 13; d++) {
      Directory(at('d$d')).createSync();
      for (var i = 0; i < 2000; i++) {
        File(at('d$d/$i.jpg')).writeAsStringSync('ab');
      }
    }
    final info = await StorageAnalyzerService().analyze(temp.path);
    expect(info.imageBytes, 26000 * 2);
    final library = await LibraryTab.scanInBackground(temp.path);
    expect(library.categorized[FileCategory.image], hasLength(26000));
    expect(await LocalVfs().listDirectory(at('d1')), hasLength(2000));
  });

  test('copying keeps the content, and stops when canceled', () async {
    final random = Random(1);
    final bytes = List.generate(3 * 1024 * 1024 + 17, (_) => random.nextInt(256));
    File(at('a')).writeAsBytesSync(bytes);
    final progress = <double>[];
    expect(await LocalVfs().copy(at('a'), at('b'), onProgress: progress.add), isTrue);
    expect(File(at('b')).readAsBytesSync(), bytes);
    expect(progress.last, 1.0);
    expect(progress.length, greaterThan(3));

    expect(await LocalVfs().copy(at('a'), at('c'), onProgress: (_) => throw Exception('canceled')), isFalse);
    expect(File(at('c')).existsSync(), isFalse);
    expect(File(at('a')).lengthSync(), bytes.length);
  });

  group('vault', () {
    final vault = SafeVaultService.instance;
    setUp(() async {
      vault.lock();
      await (await SharedPreferences.getInstance()).clear();
      await vault.init(directory: Directory(at('vault')));
      await vault.setVaultPin('1111');
    });

    test('large files come back unchanged', () async {
      final random = Random(2);
      final bytes = List.generate(2 * 1024 * 1024 + 5, (_) => random.nextInt(256));
      final file = File(at('v.mp4'))..writeAsBytesSync(bytes);
      await vault.moveToVault([
        VfsNode(path: file.path, name: 'v.mp4', size: bytes.length, isDirectory: false, modified: DateTime(2026)),
      ]);
      expect((await vault.getDecryptedPreviewFile(vault.items.single))!.readAsBytesSync(), bytes);
      expect((await vault.restoreFromVault(vault.items)).restored, hasLength(1));
      expect(file.readAsBytesSync(), bytes);
    });

    test('wrong PINs are limited, also after a restart', () async {
      vault.lock();
      for (var i = 0; i < 4; i++) {
        expect(await vault.verifyPin('000$i'), isFalse);
      }
      expect(vault.pinWait, Duration.zero);
      expect(await vault.verifyPin('1111'), isTrue); // Starts counting again
      vault.lock();
      for (var i = 0; i < 5; i++) {
        await vault.verifyPin('000$i');
      }
      expect(vault.pinWait.inSeconds, inInclusiveRange(25, 30));
      expect(await vault.verifyPin('1111'), isFalse);
      await vault.init();
      expect(vault.pinWait, greaterThan(Duration.zero));

      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('vault_pin_locked_until', DateTime.now().millisecondsSinceEpoch - 1);
      expect(await vault.verifyPin('9999'), isFalse);
      expect(vault.pinWait.inSeconds, inInclusiveRange(55, 60));
      await prefs.setInt('vault_pin_locked_until', DateTime.now().millisecondsSinceEpoch - 1);
      expect(await vault.verifyPin('1111'), isTrue);
      expect(vault.pinWait, Duration.zero);
      expect(SafeVaultService.pinLock(1000), const Duration(hours: 1));
    });
  });

  group('WebDAV', () {
    test('addresses', () async {
      Future<String> url(NetworkConnection c) => WebDavVfs(c).getPlaybackUri('/a b/c%23.mp4');
      expect(await url(_dav(443)), 'https://u%40x:p%3Aw@127.0.0.1/a%20b/c%23.mp4');
      expect(await url(_dav(80)), 'http://u%40x:p%3Aw@127.0.0.1/a%20b/c%23.mp4');
      expect(await url(_dav(5006, https: true, path: 'home/')), 'https://u%40x:p%3Aw@127.0.0.1:5006/home/a%20b/c%23.mp4');
      expect(await url(_dav(443, https: false)), startsWith('http://'));
      final saved = NetworkConnection.fromJson(_dav(5006, https: true, trusted: ['x']).toJson());
      expect(saved.usesHttps, isTrue);
      expect(saved.trustedCertificates, ['x']);
    });

    testWidgets('HTTPS can be chosen for any port', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      NetworkConnection? saved;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async => saved = await NetworkTab.showNetworkConnectionSheet(
              context,
              existing: _dav(8443, trusted: ['x']),
            ),
            child: const Text('GO'),
          ),
        ),
      ));
      await tester.tap(find.text('GO'));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('webdav_https'));
      final port = find.widgetWithText(CupertinoTextField, '8443');
      bool on() => tester.widget<CupertinoSwitch>(toggle).value;
      expect(on(), isFalse);
      await tester.enterText(port, '5006');
      await tester.pump();
      expect(on(), isTrue);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(CupertinoTextField, '5005'), findsOneWidget);
      await tester.enterText(find.widgetWithText(CupertinoTextField, '5005'), '8443');
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Save & Connect'));
      await tester.tap(find.text('Save & Connect'));
      await tester.pumpAndSettle();
      expect((saved!.port, saved!.https), (8443, true));
      expect(saved!.trustedCertificates, ['x']);
    });

    test('a home-made certificate only works after it was accepted, and only that one', () async {
      (String, String) certificate(String name) {
        final result = Process.runSync('openssl', [
          'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=$name', //
          '-keyout', at('$name.key'), '-out', at('$name.crt'),
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (at('$name.crt'), at('$name.key'));
      }

      Future<HttpServer> serve((String, String) cert, [int port = 0]) async {
        final server = await HttpServer.bindSecure(
          '127.0.0.1',
          port,
          SecurityContext()
            ..useCertificateChain(cert.$1)
            ..usePrivateKey(cert.$2),
        );
        server.listen((request) async {
          await request.drain<void>();
          request.response
            ..statusCode = 207
            ..write('<d:multistatus xmlns:d="DAV:">'
                '<d:response><d:href>/</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status>'
                '<d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>'
                '<d:response><d:href>/ok.txt</d:href><d:propstat><d:status>HTTP/1.1 200 OK</d:status>'
                '<d:prop><d:resourcetype/><d:getcontentlength>3</d:getcontentlength></d:prop></d:propstat></d:response>'
                '</d:multistatus>');
          await request.response.close();
        });
        return server;
      }

      HttpOverrides.global = TrustedCertificates();
      await SettingsService.instance.init();
      var server = await serve(certificate('nas'));
      final port = server.port;
      final refused = throwsA(isA<FolderException>().having((e) => e.message, 'message', contains('certificate')));

      final conn = _dav(port, https: true);
      await SettingsService.instance.saveConnection(conn);
      await expectLater(WebDavVfs(conn).listDirectory('/'), refused);

      final found = await TrustedCertificates.untrusted('127.0.0.1', port);
      expect(found, hasLength(1));
      final trusted = conn.trusting(found);
      expect(trusted.password, conn.password);
      await SettingsService.instance.saveConnection(trusted);
      expect((await WebDavVfs(trusted).listDirectory('/')).single.name, 'ok.txt');

      // Another device in its place
      await server.close(force: true);
      server = await serve(certificate('fake'), port);
      addTearDown(() => server.close(force: true));
      await expectLater(WebDavVfs(trusted).listDirectory('/'), refused);
      expect(await TrustedCertificates.untrusted('127.0.0.1', port), isNot(found));
    });
  });
}

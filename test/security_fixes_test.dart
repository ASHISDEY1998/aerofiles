import 'dart:io';

import 'package:aerofiles/services/app_update_service.dart';
import 'package:aerofiles/services/archive_service.dart';
import 'package:aerofiles/services/log_service.dart';
import 'package:aerofiles/services/network/aerolink_service.dart';
import 'package:aerofiles/services/vfs/byte_range.dart';
import 'package:aerofiles/services/vfs/loopback_secret.dart';
import 'package:aerofiles/services/vfs/sftp_vfs.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  setUp(() {
    HttpOverrides.global = null; // Real connections, not the test's fake ones
    temp = Directory.systemTemp.createTempSync('aerofiles_security_');
  });
  tearDown(() => temp.deleteSync(recursive: true));

  group('byte ranges', () {
    (int, int)? range(String header, [int length = 1000]) {
      final r = ByteRange.parse(header, length);
      if (r == null) return null;
      return r.isUnsatisfiable ? (-1, -1) : (r.start, r.end);
    }

    test('are read as the standard says', () {
      expect(range('bytes=0-'), (0, 999));
      expect(range('bytes=100-199'), (100, 199));
      expect(range('bytes=900-5000'), (900, 999)); // Past the end: up to the end
      expect(range('bytes=-100'), (900, 999)); // The last 100 bytes
      expect(range('bytes=-5000'), (0, 999));
      expect(range('bytes=10-20, 30-40'), (10, 20));
    });

    test('that cannot be served are told apart from nonsense', () {
      expect(range('bytes=1000-'), (-1, -1));
      expect(range('bytes=-0'), (-1, -1));
      expect(range('bytes=20-10'), isNull);
      expect(range('items=0-1'), isNull);
      expect(range('bytes=abc'), isNull);
      expect(range('bytes=0-', 0), isNull);
    });
  });

  test('a server on 127.0.0.1 only answers who knows its secret', () async {
    final secret = LoopbackSecret();
    expect(LoopbackSecret().value, isNot(secret.value));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (!await secret.admit(request)) return;
      request.response.write('file');
      await request.response.close();
    });
    final client = HttpClient();
    addTearDown(client.close);
    Future<int> get(String path) async =>
        (await (await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}$path'))).close()).statusCode;
    expect(await get('/${secret.value}/stream?path=/a.mp4'), 200);
    expect(await get('/stream?path=/a.mp4'), 403);
    expect(await get('/${LoopbackSecret().value}/stream?path=/a.mp4'), 403);
  });

  test('SFTP keys are shown as OpenSSH shows them', () {
    expect(SftpVfs.hostKeyId(List.filled(32, 0)), 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA');
    expect(SftpVfs.hostKeyChangedMessage('NAS'), contains('identity of NAS has changed'));
  });

  test('downloaded names keep quotes and letters outside of ASCII', () {
    expect(
      AeroLinkService.contentDisposition('Ma "vie" à Paris.mp4'),
      'attachment; filename="Ma _vie_ _ Paris.mp4"; filename*=UTF-8\'\'Ma%20%22vie%22%20%C3%A0%20Paris.mp4',
    );
  });

  test('the app cannot install apps itself', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, isNot(contains('REQUEST_INSTALL_PACKAGES')));
  });

  group('updates', () {
    AppUpdateInfo info(int size, String sha) => AppUpdateInfo(
          currentVersion: '1',
          latestVersion: '2',
          releaseTitle: '',
          releaseNotes: '',
          apkUrl: '',
          apkSize: size,
          apkSha256: sha,
          hasUpdate: true,
        );

    test('are only installed if the download is the file GitHub lists', () async {
      final apk = File(p.join(temp.path, 'a.apk'))..writeAsStringSync('apk');
      final right = sha256.convert('apk'.codeUnits).toString();
      expect(AppUpdateService.sha256Of({'digest': 'sha256:${right.toUpperCase()}'}), right);
      expect(AppUpdateService.sha256Of({'digest': null}), '');
      expect(await AppUpdateService.checkDownload(apk, info(3, right)), isNull);
      expect(await AppUpdateService.checkDownload(apk, info(3, '')), isNull); // GitHub lists none
      expect(await AppUpdateService.checkDownload(apk, info(30, right)), contains('incomplete'));
      expect(await AppUpdateService.checkDownload(apk, info(3, 'f' * 64)), contains('damaged'));
    });
  });

  test('an archive that does not fit is not unpacked', () async {
    final zip = File(p.join(temp.path, 'big.zip'));
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('a.bin', List.filled(300000, 0)))
      ..addFile(ArchiveFile.bytes('b/c.bin', List.filled(200000, 0)));
    zip.writeAsBytesSync(ZipEncoder().encode(archive));
    expect(await ArchiveService.unpackedSize(zip.path), 500000);

    const channel = MethodChannel('com.aerofiles.app/storage');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async => {'freeBytes': 100 * 1024 * 1024});
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final result = await ArchiveService.instance.extractArchive(archivePath: zip.path, destinationDir: temp.path);
    expect(result.success, isFalse);
    expect(result.errorMessage, startsWith('Not enough space'));
    expect(Directory(p.join(temp.path, 'big')).existsSync(), isFalse);
  });

  test('an uploaded log only keeps the start of network addresses', () {
    expect(
      LogService.hideAddresses('NAS 192.168.1.20 and 10.0.0.7:445 ok, version 2.12.0'),
      'NAS 192.168.x.x and 10.0.x.x:445 ok, version 2.12.0',
    );
  });
}

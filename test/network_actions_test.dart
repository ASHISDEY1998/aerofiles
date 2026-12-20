import 'dart:convert';
import 'dart:io';

import 'package:aerofiles/models/aerolink_models.dart';
import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/services/archive_service.dart';
import 'package:aerofiles/services/network/aerolink_identity.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/aerolink_vfs.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/remote_files.dart';
import 'package:aerofiles/services/vfs/smb_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:aerofiles/services/vfs/webdav_vfs.dart';
import 'package:aerofiles/widgets/aero_toast.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

NetworkConnection _connection(ProtocolType protocol, {int port = 445}) => NetworkConnection(
      id: 'nas',
      name: 'NAS',
      protocol: protocol,
      host: '127.0.0.1',
      port: port,
      path: '',
      lastConnected: DateTime(2026),
    );

VfsNode _node(String path, {bool isDirectory = false, String? name}) => VfsNode(
      path: path,
      name: name ?? p.basename(path),
      size: isDirectory ? 0 : 4,
      isDirectory: isDirectory,
      modified: DateTime(2026),
      remoteStorageId: 'nas',
    );

class _FakeNas extends SmbVfs {
  _FakeNas(this.folders, {this.works = true}) : super(_connection(ProtocolType.smb));

  final Map<String, List<VfsNode>> folders;
  final bool works;
  final deleted = <String>[];
  final uploaded = <String>[];

  @override
  Future<List<VfsNode>> listDirectory(String path) async =>
      folders[path] ?? (throw Exception('Cannot read $path'));

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    deleted.add(path);
    return works;
  }

  @override
  Future<bool> rename(String path, String newName) async => works;

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async => works;

  @override
  Future<int?> remoteFileSize(String path) async => 4;

  @override
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    await localFile.parent.create(recursive: true);
    await localFile.writeAsString('data');
    return true;
  }

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    if (works) uploaded.add(remotePath);
    return works;
  }
}

late AeroLinkIdentity _tablet;

AeroLinkVfs _aeroLink(int port, {String? certificate}) => AeroLinkVfs(
      device: AeroLinkDevice(
        deviceId: 'd',
        deviceName: 'Tablet',
        ip: '127.0.0.1',
        port: 1,
        securePort: port,
        certificate: certificate ?? _tablet.fingerprint,
        lastSeen: DateTime(2026),
      ),
      authToken: 't',
    );

void main() {
  setUpAll(() async => _tablet = await AeroLinkIdentity.create());

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
  });

  group('buttons on network files', () {
    Future<void> open(WidgetTester tester, VfsProvider vfs) async {
      await tester.pumpWidget(MaterialApp(
        home: DirectoryBrowserScreen(vfs: vfs, initialPath: '', title: 'NAS'),
      ));
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> tapMenu(WidgetTester tester, String item) async {
      await tester.tap(find.byIcon(CupertinoIcons.ellipsis).first);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text(item));
      await tester.tap(find.text(item));
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> closeToast(WidgetTester tester) async {
      AeroToast.dismiss();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('a server file is downloaded once for Share and Open with', (tester) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      })));
      final nas = _FakeNas({});
      final movie = VfsNode(
        path: 'Media/movie.mkv',
        name: 'movie.mkv',
        size: 4,
        isDirectory: false,
        modified: DateTime(2026, 12, 20),
        remoteStorageId: nas.providerId,
      );
      List<File>? files;
      await tester.runAsync(() async {
        final fetching = RemoteFiles.instance.fetch(context, [movie], vfs: nas);
        for (var i = 0; i < 40 && files == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          await tester.pump();
          if (i > 0) files ??= await fetching.timeout(Duration.zero, onTimeout: () => null);
        }
        files ??= await fetching;
      });
      await tester.pumpAndSettle();
      expect(files!.single.readAsStringSync(), 'data');
      expect(p.basename(files!.single.path), 'movie.mkv');
      expect(find.text('Downloading'), findsNothing);
      expect(find.textContaining('Copy it to your phone'), findsNothing);
    });

    testWidgets('tapping a text file opens it in the app', (tester) async {
      await open(tester, _FakeNas({
        '': [_node('notes.txt')],
      }));
      await tester.runAsync(() async {
        await tester.tap(find.text('notes.txt'));
        for (var i = 0; i < 20 && find.text('data').evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          await tester.pump();
        }
      });
      await tester.pumpAndSettle();
      expect(find.text('data'), findsOneWidget);
    });

    testWidgets('delete always asks, even when the default is the Recycle Bin', (tester) async {
      await SettingsService.instance.setDeleteBehavior(DeleteBehavior.recycleBin);
      final nas = _FakeNas({
        '': [_node('bill.pdf')],
      }, works: false);
      await open(tester, nas);
      await tapMenu(tester, 'Delete');
      await tester.pumpAndSettle();
      expect(nas.deleted, isEmpty);
      expect(find.textContaining('Network drives have no Recycle Bin'), findsOneWidget);

      await tester.tap(find.text('Delete Permanently'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(nas.deleted, ['bill.pdf']);
      expect(find.text('Could not delete "bill.pdf"'), findsOneWidget);
      await closeToast(tester);
    });

    testWidgets('moving from a view-only AeroLink folder is refused', (tester) async {
      await open(tester, _AeroLinkWithFile());
      await tapMenu(tester, 'Move to...');
      expect(find.textContaining('This shared folder is view-only'), findsOneWidget);
      await closeToast(tester);
    });
  });

  group('transfers', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    final mgr = TransferManagerService.instance;
    late Directory temp;
    setUp(() {
      HttpOverrides.global = null;
      temp = Directory.systemTemp.createTempSync('net_actions');
      mgr.tasks.value = [];
    });
    tearDown(() {
      mgr.cancelAll();
      mgr.tasks.value = [];
      temp.deleteSync(recursive: true);
    });

    Future<void> copy(VfsProvider source, VfsNode node, {VfsProvider? target}) async {
      await mgr.startTransfer(
        items: [node],
        targetDirPath: p.join(temp.path, 'phone'),
        targetVfs: target ?? LocalVfs(),
        sourceVfs: source,
        isMove: false,
      );
      final watch = Stopwatch()..start();
      while (mgr.tasks.value.any((t) => t.isActive)) {
        if (watch.elapsed > const Duration(seconds: 10)) fail('Timed out');
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }

    Future<HttpServer> serve(void Function(HttpRequest request) handler) async {
      final server = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => server.close(force: true));
      server.listen(handler);
      return server;
    }

    /// An AeroLink device: only reachable encrypted.
    Future<HttpServer> serveTablet(void Function(HttpRequest request) handler) async {
      final server = await HttpServer.bindSecure('127.0.0.1', 0, _tablet.context);
      addTearDown(() => server.close(force: true));
      server.listen(handler);
      return server;
    }

    test('a network folder is copied with its subfolders, never outside the target', () async {
      final nas = _FakeNas({
        'share/trip': [
          _node('share/trip/a.jpg'),
          _node('share/trip/day 2', isDirectory: true),
          _node('share/trip/locked', isDirectory: true),
          _node('share/trip/evil', name: '../../evil.sh'),
        ],
        'share/trip/day 2': [_node('share/trip/day 2/b.jpg')],
      });
      await copy(nas, _node('share/trip', isDirectory: true));

      final base = p.join(temp.path, 'phone', 'trip');
      expect(File(p.join(base, 'a.jpg')).existsSync(), isTrue);
      expect(File(p.join(base, 'day 2', 'b.jpg')).existsSync(), isTrue);
      expect(File(p.join(base, 'evil.sh')).existsSync(), isTrue);
      expect(File(p.join(temp.path, 'evil.sh')).existsSync(), isFalse);

      final failed = mgr.tasks.value.where((t) => t.status == TransferStatus.failed).single;
      expect(failed.name, 'locked');
      expect(failed.errorMessage, 'This folder could not be read');
    });

    test('AeroLink files can be copied to the phone', () async {
      final server = await serveTablet((request) async {
        expect(request.uri.path, '/aerolink/stream');
        expect(request.uri.queryParameters['path'], 'sub/clip 1.mp4');
        expect(request.uri.queryParameters.containsKey('auth'), isFalse);
        expect(request.headers.value('X-Aero-Auth'), 't');
        request.response.contentLength = 4;
        request.response.write('data');
        await request.response.close();
      });
      await copy(_aeroLink(server.port), _node('/Movies/sub/clip 1.mp4'));
      expect(mgr.tasks.value.single.status, TransferStatus.completed);
      expect(File(p.join(temp.path, 'phone', 'clip 1.mp4')).readAsStringSync(), 'data');
    });

    test('an AeroLink copy that breaks off or is refused is not reported as done', () async {
      final broken = await SecureServerSocket.bind('127.0.0.1', 0, _tablet.context);
      addTearDown(broken.close);
      broken.listen((socket) {
        socket.listen((_) async {
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\ndata');
          await socket.flush();
          socket.destroy();
        }, onError: (_) {});
      });
      final refused = await serveTablet((request) async {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      });
      for (final port in [broken.port, refused.port]) {
        final vfs = _aeroLink(port);
        expect(await vfs.readToLocalFile('/Movies/x.mp4', File(p.join(temp.path, 'x.mp4'))), isFalse);
        expect(vfs.lastTransferError, isNotNull);
      }
    });

    test('AeroLink only talks to the device it was paired with, and players get no token', () async {
      final server = await serveTablet((request) async {
        request.response.statusCode = request.headers.value(HttpHeaders.rangeHeader) == 'bytes=2-' ? 206 : 200;
        request.response.write(request.headers.value(HttpHeaders.rangeHeader) == 'bytes=2-' ? 'ta' : 'data');
        await request.response.close();
      });
      final impostor = _aeroLink(server.port, certificate: 'not the tablet');
      expect(await impostor.readToLocalFile('/Movies/x.mp4', File(p.join(temp.path, 'x.mp4'))), isFalse);

      final vfs = _aeroLink(server.port);
      final address = await vfs.getPlaybackUri('/Movies/x.mp4');
      addTearDown(vfs.closeBridge);
      expect(address, startsWith('http://127.0.0.1:'));
      expect(address, isNot(contains('auth')));
      final client = HttpClient();
      addTearDown(client.close);
      Future<(int, String)> get(String url, {String? range}) async {
        final request = await client.getUrl(Uri.parse(url));
        if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
        final response = await request.close();
        return (response.statusCode, await utf8.decodeStream(response));
      }

      expect(await get(address), (200, 'data'));
      expect(await get(address, range: 'bytes=2-'), (206, 'ta'));
      final withoutSecret = Uri.parse(address).replace(path: '/aerolink/stream').toString();
      expect((await get(withoutSecret)).$1, 403);
    });

    test('unpacking to a network drive uploads the files, and says so when that fails', () async {
      final archive = Archive()..addFile(ArchiveFile.string('docs/a.txt', 'hello'));
      final zip = File(p.join(temp.path, 'stuff.zip'))..writeAsBytesSync(ZipEncoder().encode(archive));

      final nas = _FakeNas({});
      final ok = await ArchiveService.instance
          .extractArchive(archivePath: zip.path, destinationDir: 'share', destinationVfs: nas);
      expect(ok.success, isTrue);
      expect(nas.uploaded, ['share/stuff/docs/a.txt']);

      final failed = await ArchiveService.instance.extractArchive(
        archivePath: zip.path,
        destinationDir: 'share',
        destinationVfs: _FakeNas({}, works: false),
      );
      expect(failed.success, isFalse);
      expect(failed.errorMessage, 'Could not upload "a.txt" to NAS');
    });

    test('WebDAV files and folders can be renamed', () async {
      final requests = <(String, String, String?)>[];
      final server = await serve((request) async {
        if (request.method == 'MOVE') {
          requests.add((
            request.uri.path,
            Uri.parse(request.headers.value('destination')!).path,
            request.headers.value('overwrite'),
          ));
          request.response.statusCode = request.uri.path.contains('taken') ? 412 : 201;
        }
        await utf8.decodeStream(request);
        await request.response.close();
      });
      final dav = WebDavVfs(_connection(ProtocolType.webdav, port: server.port));
      expect(await dav.rename('/docs/a.txt', 'b c.txt'), isTrue);
      expect(await dav.rename('/docs/old/', 'new'), isTrue);
      expect(await dav.rename('/docs/taken.txt', 'b.txt'), isFalse);
      expect(requests.take(2), [
        ('/docs/a.txt', '/docs/b%20c.txt', 'F'),
        ('/docs/old/', '/docs/new/', 'F'),
      ]);
    });
  });
}

class _AeroLinkWithFile extends AeroLinkVfs {
  _AeroLinkWithFile() : super(device: _aeroLink(1).device, authToken: 't');

  @override
  Future<List<VfsNode>> listDirectory(String path) async => [_node('/Movies/bill.pdf')];
}

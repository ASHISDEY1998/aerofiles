import 'dart:io';
import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/common/destination_picker_screen.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/smb_vfs.dart';
import 'package:aerofiles/widgets/breadcrumb_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeLocalVfs extends LocalVfs {
  _FakeLocalVfs(this._root, this._downloads);

  final String _root;
  final String _downloads;

  @override
  String get rootPath => _root;

  @override
  Future<String> getDownloadsPath() async => _downloads;

  @override
  Future<List<VfsNode>> listDirectory(String path, {bool showHidden = false}) async {
    final dir = Directory(path);
    if (!dir.existsSync()) return [];
    final entities = dir.listSync(followLinks: false);
    final nodes = <VfsNode>[];
    for (final e in entities) {
      final name = p.basename(e.path);
      final stat = e.statSync();
      nodes.add(
        VfsNode(
          path: e.path,
          name: name,
          size: stat.size,
          isDirectory: stat.type == FileSystemEntityType.directory,
          modified: stat.modified,
        ),
      );
    }
    return nodes;
  }
}

class _FakeSmbVfs extends SmbVfs {
  _FakeSmbVfs()
      : super(NetworkConnection(
          id: 'smb_1',
          name: 'Home server LAN',
          protocol: ProtocolType.smb,
          host: '192.168.1.50',
          port: 445,
          path: '',
          lastConnected: DateTime(2026),
        ));

  static final Map<String, List<String>> _tree = {
    '': ['Movies', 'Backups'],
    'Movies': ['Dhindora 2', 'Operation.Safed.Sagar'],
    'Movies/Dhindora 2': ['Season 1'],
    'Movies/Dhindora 2/Season 1': [],
  };

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    final names = _tree[path] ?? const <String>[];
    return names
        .map(
          (name) => VfsNode(
            path: path.isEmpty ? name : '$path/$name',
            name: name,
            size: 0,
            isDirectory: true,
            modified: DateTime(2026),
            remoteStorageId: providerId,
          ),
        )
        .toList();
  }
}

void main() {
  group('BreadcrumbBar path generation', () {
    test('preserves full hierarchy when rootPath is empty (SMB shares)', () {
      final atRoot = BreadcrumbBar.generateBreadcrumbs(
        currentPath: '',
        rootPath: '',
        rootName: 'Home server LAN',
      );
      expect(atRoot.map((e) => (e.name, e.path)).toList(), [
        ('Home server LAN', ''),
      ]);

      final inShare = BreadcrumbBar.generateBreadcrumbs(
        currentPath: 'Movies',
        rootPath: '',
        rootName: 'Home server LAN',
      );
      expect(inShare.map((e) => (e.name, e.path)).toList(), [
        ('Home server LAN', ''),
        ('Movies', 'Movies'),
      ]);

      final nested = BreadcrumbBar.generateBreadcrumbs(
        currentPath: 'Movies/Dhindora 2/Season 1',
        rootPath: '',
        rootName: 'Home server LAN',
      );
      expect(nested.map((e) => (e.name, e.path)).toList(), [
        ('Home server LAN', ''),
        ('Movies', 'Movies'),
        ('Dhindora 2', 'Movies/Dhindora 2'),
        ('Season 1', 'Movies/Dhindora 2/Season 1'),
      ]);
    });

    test('handles root slash (SFTP/WebDAV) and nested local roots cleanly', () {
      final sftp = BreadcrumbBar.generateBreadcrumbs(
        currentPath: '/media/Movies/',
        rootPath: '/',
        rootName: 'NAS SFTP',
      );
      expect(sftp.map((e) => (e.name, e.path)).toList(), [
        ('NAS SFTP', '/'),
        ('media', '/media'),
        ('Movies', '/media/Movies'),
      ]);

      final local = BreadcrumbBar.generateBreadcrumbs(
        currentPath: '/storage/emulated/0/Download/Films',
        rootPath: '/storage/emulated/0',
        rootName: 'Main',
      );
      expect(local.map((e) => (e.name, e.path)).toList(), [
        ('Main', '/storage/emulated/0'),
        ('Download', '/storage/emulated/0/Download'),
        ('Films', '/storage/emulated/0/Download/Films'),
      ]);
    });
  });

  group('DestinationPickerScreen parent path resolution', () {
    test('steps up one directory at a time on SMB, SFTP, and Local roots', () {
      // SMB: Movies/Dhindora 2 -> Movies -> '' -> null
      expect(DestinationPickerScreen.parentPathFor('Movies/Dhindora 2', ''), 'Movies');
      expect(DestinationPickerScreen.parentPathFor('Movies', ''), '');
      expect(DestinationPickerScreen.parentPathFor('', ''), isNull);

      // SFTP / WebDAV: /media/Movies -> /media -> / -> null
      expect(DestinationPickerScreen.parentPathFor('/media/Movies', '/'), '/media');
      expect(DestinationPickerScreen.parentPathFor('/media', '/'), '/');
      expect(DestinationPickerScreen.parentPathFor('/', '/'), isNull);

      // Local Storage bounded by rootPath
      expect(
        DestinationPickerScreen.parentPathFor(
          '/storage/emulated/0/Download/Films',
          '/storage/emulated/0',
        ),
        '/storage/emulated/0/Download',
      );
      expect(
        DestinationPickerScreen.parentPathFor(
          '/storage/emulated/0/Download',
          '/storage/emulated/0',
        ),
        '/storage/emulated/0',
      );
      expect(
        DestinationPickerScreen.parentPathFor('/storage/emulated/0', '/storage/emulated/0'),
        isNull,
      );
    });
  });

  group('DestinationPickerScreen navigation widget tests', () {
    late Directory tempRoot;
    late _FakeLocalVfs fakeLocal;

    setUp(() {
      tempRoot = Directory.systemTemp.createTempSync('dest_picker_test');
      final dl = Directory(p.join(tempRoot.path, 'Download'))..createSync();
      Directory(p.join(dl.path, 'Movies')).createSync();
      fakeLocal = _FakeLocalVfs(tempRoot.path, dl.path);
    });

    tearDown(() {
      tempRoot.deleteSync(recursive: true);
    });

    VfsNode sampleItem() => VfsNode(
          path: 'Movies/Dhindora 2/ep1.mp4',
          name: 'ep1.mp4',
          size: 1024,
          isDirectory: false,
          modified: DateTime(2026),
        );

    testWidgets('shows full SMB breadcrumbs and steps up one parent via Up button and system back', (
      tester,
    ) async {
      final smb = _FakeSmbVfs();
      final rootNavKey = GlobalKey<NavigatorState>();

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootNavKey,
          home: Builder(
            builder: (ctx) => Scaffold(
              body: ElevatedButton(
                onPressed: () => Navigator.of(ctx).push(
                  MaterialPageRoute<void>(
                    builder: (_) => DestinationPickerScreen(
                      actionTitle: 'Move to',
                      itemsToTransfer: [sampleItem()],
                      localVfs: fakeLocal,
                      initialVfs: smb,
                      initialPath: 'Movies/Dhindora 2',
                    ),
                  ),
                ),
                child: const Text('Open Picker'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Picker'));
      await tester.pumpAndSettle();

      // Breadcrumbs must display every level down to Dhindora 2
      expect(find.text('Home server LAN'), findsWidgets);
      expect(find.text('Movies'), findsOneWidget);
      expect(find.text('Dhindora 2'), findsWidgets);
      expect(find.text('Season 1'), findsOneWidget);
      expect(find.byKey(const ValueKey('breadcrumb_up_button')), findsOneWidget);

      // Tap Up button -> must move one folder back to 'Movies', NOT root ''
      await tester.tap(find.byKey(const ValueKey('breadcrumb_up_button')));
      await tester.pumpAndSettle();

      expect(find.text('Operation.Safed.Sagar'), findsOneWidget);
      expect(find.text('Move to Here'), findsOneWidget);
      // Picker is still open at 'Movies'
      expect(find.text('Move to (1 items)'), findsOneWidget);

      // System back (maybePop) -> moves one step up from 'Movies' to SMB root ''
      await rootNavKey.currentState!.maybePop();
      await tester.pumpAndSettle();
      expect(find.text('Move to (1 items)'), findsOneWidget);
      expect(find.text('Select a Drive/Folder'), findsOneWidget);
      expect(find.byKey(const ValueKey('breadcrumb_up_button')), findsNothing);

      // System back at root -> closes the picker
      await rootNavKey.currentState!.maybePop();
      await tester.pumpAndSettle();
      expect(find.text('Open Picker'), findsOneWidget);
    });

    testWidgets('opens at current Local folder and tapping a breadcrumb jumps there', (
      tester,
    ) async {
      final moviesPath = p.join(tempRoot.path, 'Download', 'Movies');
      await tester.pumpWidget(
        MaterialApp(
          home: DestinationPickerScreen(
            actionTitle: 'Move to',
            itemsToTransfer: [sampleItem()],
            localVfs: fakeLocal,
            initialVfs: fakeLocal,
            initialPath: moviesPath,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Main'), findsOneWidget);
      expect(find.text('Download'), findsOneWidget);
      expect(find.text('Movies'), findsWidgets);

      // Tap 'Main' breadcrumb -> navigates cleanly to root
      await tester.tap(find.text('Main'));
      await tester.pumpAndSettle();
      expect(find.text('Download'), findsOneWidget);
      expect(find.byKey(const ValueKey('breadcrumb_up_button')), findsNothing);
    });
  });
}

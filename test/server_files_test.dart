import 'dart:async';
import 'dart:io';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/quick_access_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/vfs/remote_files.dart';
import 'package:aerofiles/services/vfs/smb_vfs.dart';
import 'package:aerofiles/widgets/aero_selection_bar.dart';
import 'package:aerofiles/widgets/favorite_button.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

VfsNode _node(String path, {bool dir = false, String? remote, int size = 10, DateTime? modified}) => VfsNode(
      path: path,
      name: p.basename(path),
      size: size,
      isDirectory: dir,
      modified: modified ?? DateTime(2026, 12, 19, 10),
      remoteStorageId: remote,
    );

NetworkConnection _server(String id) => NetworkConnection(
      id: id,
      name: 'ZimaOS',
      host: '192.168.1.5',
      protocol: ProtocolType.smb,
      port: 445,
      username: 'me',
      password: 'pw',
      lastConnected: DateTime(2026, 12, 1),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('server_files');
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
    await QuickAccessService.instance.init();
    QuickAccessService.instance.resetForTest();
  });
  tearDown(() {
    QuickAccessService.instance.resetForTest();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('recent and favorite server files', () {
    test('are kept with their server and come back after a restart', () async {
      await SettingsService.instance.saveConnection(_server('zima'));
      final quick = QuickAccessService.instance;
      final movie = _node('Media/Movies/Trip.mp4', remote: 'zima', size: 5000);
      final folder = _node('Media/Movies', dir: true, remote: 'zima');

      await quick.addRecent(movie);
      await quick.toggleFavorites([folder, movie]);
      await quick.init(); // as after a restart

      final recent = quick.recentNodes().single;
      expect(recent.path, movie.path);
      expect(recent.remoteStorageId, 'zima');
      expect(recent.size, 5000);
      expect(recent.name, 'Trip.mp4');

      final favorites = quick.favoriteNodes();
      expect(favorites.map((n) => n.path), [movie.path, folder.path]);
      expect(favorites.every((n) => n.remoteStorageId == 'zima'), isTrue);
      expect(favorites.last.isDirectory, isTrue);
      expect(quick.isFavoriteNode(movie), isTrue);
      // The same path on this phone is another file
      expect(quick.isFavoriteNode(_node('Media/Movies/Trip.mp4')), isFalse);
      expect(quick.isFavoritePath('Media/Movies/Trip.mp4'), isFalse);
    });

    test('leave the lists when their server is removed, and follow a rename there', () async {
      await SettingsService.instance.saveConnection(_server('zima'));
      final quick = QuickAccessService.instance;
      final song = _node('Music/a.mp3', remote: 'zima');
      await quick.addRecent(song);
      await quick.toggleFavorites([song]);

      await quick.pathChanged('Music/a.mp3', 'Music/b.mp3', storage: 'zima');
      expect(quick.recentNodes().single.path, 'Music/b.mp3');
      expect(quick.recentNodes().single.name, 'b.mp3');
      expect(quick.favoriteNodes().single.name, 'b.mp3');

      // A rename on this phone with the same path leaves the server file alone
      await quick.pathChanged('Music/b.mp3', 'Music/c.mp3');
      expect(quick.recentNodes().single.path, 'Music/b.mp3');

      await SettingsService.instance.removeConnection('zima');
      expect(quick.recentNodes(), isEmpty);
      expect(quick.favoriteNodes(), isEmpty);
    });

    test('web addresses are not remembered', () async {
      await QuickAccessService.instance.addRecent(_node('http://example.com/a.mp4'));
      expect(QuickAccessService.instance.recents, isEmpty);
    });

    testWidgets('the heart shows for a server file too', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: FavoriteButton(node: _node('Media/x.mp4', remote: 'zima'))),
      ));
      expect(find.byIcon(CupertinoIcons.heart), findsOneWidget);
    });

    test('server files offer Favorite and photo Edit in the selection actions', () {
      List<String> labels(List<VfsNode> nodes) => fileActions(
            nodes: nodes,
            vaultEnabled: false,
            onInfo: () {},
            onShare: () {},
            onOpenWith: () {},
            onUnpack: () {},
            onTrim: () {},
            onMerge: () {},
            onCopy: () {},
            onMove: () {},
            onRename: () {},
            onVault: () {},
            onDelete: () {},
            onFavorite: () {},
            onEditImage: () {},
            onCompress: () {},
          ).map((a) => a.label).toList();
      final photo = labels([_node('Pics/a.jpg', remote: 'zima')]);
      expect(photo, containsAll(['Favorite', 'Edit', 'Share', 'Open with']));
      // Compress stays for files on this phone only
      expect(photo, isNot(contains('Compress')));
      expect(labels([_node('Pics/a.jpg')]), contains('Compress'));
    });
  });

  group('remote files', () {
    test('a server file maps to one copy until it changes', () {
      final a = _node('Docs/report.pdf', remote: 'zima', size: 100);
      final same = _node('Docs/report.pdf', remote: 'zima', size: 100);
      final changed = _node('Docs/report.pdf', remote: 'zima', size: 101);
      final other = _node('Docs/report.pdf', remote: 'other', size: 100);
      expect(RemoteFiles.cachePathFor('/c', a), RemoteFiles.cachePathFor('/c', same));
      expect(RemoteFiles.cachePathFor('/c', a), isNot(RemoteFiles.cachePathFor('/c', changed)));
      expect(RemoteFiles.cachePathFor('/c', a), isNot(RemoteFiles.cachePathFor('/c', other)));
      expect(p.basename(RemoteFiles.cachePathFor('/c', a)), 'report.pdf');
      expect(p.dirname(p.dirname(RemoteFiles.cachePathFor('/c', a))), '/c');
    });

    test('a copy keeps the name and date of the server file', () {
      final remote = _node('Docs/report.pdf', remote: 'zima', size: 100);
      final copy = RemoteFiles.localNode(remote, File('/tmp/x/report.pdf'));
      expect(copy.isRemote, isFalse);
      expect(copy.path, '/tmp/x/report.pdf');
      expect(copy.name, 'report.pdf');
      expect(copy.modified, remote.modified);
    });

    testWidgets('files on this phone are used as they are, without a download', (tester) async {
      late BuildContext context;
      await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      })));
      final local = File(p.join(temp.path, 'a.txt'))..writeAsStringSync('x');
      final files = await RemoteFiles.instance.fetch(context, [_node(local.path), _node(temp.path, dir: true)]);
      expect(files!.map((f) => f.path), [local.path]);
      expect(find.text('Downloading'), findsNothing);
    });

    test('a server nobody saved cannot be reached', () async {
      expect(await RemoteFiles.instance.vfsFor('nope'), isNull);
      expect(await RemoteFiles.instance.vfsFor(null), isNull);
    });

    test('an open server is found again by its id', () async {
      final vfs = SmbVfs(_server('nas'));
      expect(await RemoteFiles.instance.vfsFor('nas'), same(vfs));
      vfs.dispose();
    });
  });

  test('a lost connection is told apart from a server error', () {
    expect(SmbVfs.isConnectionFailure(const SocketException('reset')), isTrue);
    expect(SmbVfs.isConnectionFailure(TimeoutException('slow')), isTrue);
    expect(SmbVfs.isConnectionFailure(Exception('access denied')), isFalse);
  });

  test('the folder sort order is kept', () async {
    await SettingsService.instance.setFolderSort('date', false);
    await SettingsService.instance.init(); // as after a restart
    expect(SettingsService.instance.folderSort, 'date');
    expect(SettingsService.instance.folderSortAscending, isFalse);
  });
}

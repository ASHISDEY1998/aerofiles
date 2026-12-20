import 'dart:io';
import 'dart:math';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/screens/common/batch_rename_screen.dart';
import 'package:aerofiles/screens/library/category_browser_screen.dart';
import 'package:aerofiles/screens/common/destination_picker_screen.dart';
import 'package:aerofiles/screens/local/duplicate_finder_screen.dart';
import 'package:aerofiles/screens/local/split_browser_screen.dart';
import 'package:aerofiles/screens/settings/settings_screen.dart';
import 'package:aerofiles/screens/viewer/text_viewer_screen.dart';
import 'package:aerofiles/services/batch_rename.dart';
import 'package:aerofiles/services/duplicate_finder_service.dart';
import 'package:aerofiles/services/quick_access_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/usb_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/zip_creator_service.dart';
import 'package:aerofiles/widgets/aero_selection_bar.dart';
import 'package:aerofiles/widgets/favorite_button.dart';
import 'package:aerofiles/widgets/file_tile.dart';
import 'package:archive/archive_io.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

VfsNode _node(String path, {bool dir = false, DateTime? modified, String? remote}) => VfsNode(
      path: path,
      name: p.basename(path),
      size: 10,
      isDirectory: dir,
      modified: modified ?? DateTime(2026, 12, 19),
      remoteStorageId: remote,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('new_features');
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
  });
  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  group('batch rename', () {
    test('numbers names, keeps extensions, and keeps folder names whole', () {
      final steps = BatchRename.plan(
        [_node('/x/IMG_1.jpg'), _node('/x/IMG_2.PNG'), _node('/x/My.Trip', dir: true)],
        const BatchRenameRule(mode: BatchRenameMode.numbered, baseName: 'Goa', startAt: 9),
        const [],
      );
      expect(steps.map((s) => s.newName), ['Goa_009.jpg', 'Goa_010.PNG', 'Goa_011']);
      expect(steps.every((s) => s.problem == null), isTrue);
    });

    test('by date uses each file\'s date', () {
      final steps = BatchRename.plan(
        [_node('/x/a.mp4', modified: DateTime(2025, 1, 2)), _node('/x/b.mp4', modified: DateTime(2026, 3, 4))],
        const BatchRenameRule(mode: BatchRenameMode.byDate),
        const [],
      );
      expect(steps.map((s) => s.newName), ['2025-01-02_001.mp4', '2026-03-04_002.mp4']);
    });

    test('replace only touches the name, not the extension', () {
      final steps = BatchRename.plan(
        [_node('/x/WhatsApp Image jpg.jpg')],
        const BatchRenameRule(mode: BatchRenameMode.replace, find: 'jpg', replaceWith: ''),
        const [],
      );
      expect(steps.single.newName, 'WhatsApp Image .jpg');
    });

    test('refuses names that are taken, repeated, empty or have slashes', () {
      List<String?> problems(BatchRenameRule rule, {List<String> others = const []}) =>
          BatchRename.plan([_node('/x/a.txt'), _node('/x/b.txt')], rule, ['a.txt', 'b.txt', ...others])
              .map((s) => s.problem)
              .toList();
      expect(problems(const BatchRenameRule(mode: BatchRenameMode.replace, find: 'a', replaceWith: 'c'),
          others: ['C.txt']), ['Already exists', null]);
      expect(problems(const BatchRenameRule(mode: BatchRenameMode.replace, find: 'a', replaceWith: 'b')),
          ['Same name twice', 'Same name twice']);
      expect(problems(const BatchRenameRule(mode: BatchRenameMode.replace, find: 'a', replaceWith: '')).first,
          'Empty name');
      expect(problems(const BatchRenameRule(mode: BatchRenameMode.replace, find: 'a', replaceWith: 'x/y')).first,
          'Contains / or \\');
      // Swapping names among the selected files is fine
      expect(problems(const BatchRenameRule(mode: BatchRenameMode.numbered, baseName: 'a')), [null, null]);
    });

    test('renames on disk, including names the files swap', () async {
      for (final n in ['a.txt', 'b.txt', 'c.txt']) {
        File(p.join(temp.path, n)).writeAsStringSync(n);
      }
      final vfs = LocalVfs();
      // a → b, b → c, c → a: each takes a name another gives up
      final nodes = [for (final n in ['a.txt', 'b.txt', 'c.txt']) _node(p.join(temp.path, n))];
      final steps = [
        RenameStep(nodes[0], 'b.txt', null),
        RenameStep(nodes[1], 'c.txt', null),
        RenameStep(nodes[2], 'a.txt', null),
      ];
      expect(await BatchRename.apply(steps, vfs.rename), 0);
      expect(File(p.join(temp.path, 'b.txt')).readAsStringSync(), 'a.txt');
      expect(File(p.join(temp.path, 'c.txt')).readAsStringSync(), 'b.txt');
      expect(File(p.join(temp.path, 'a.txt')).readAsStringSync(), 'c.txt');
      expect(temp.listSync().map((e) => p.basename(e.path)).where((n) => n.startsWith('.')), isEmpty);
    });

    testWidgets('the screen shows every new name and blocks a clash', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: BatchRenameScreen(
          nodes: [_node('/x/IMG_1.jpg'), _node('/x/IMG_2.jpg')],
          otherNames: const ['IMG_1.jpg', 'IMG_2.jpg', 'Holiday_001.jpg'],
          rename: (_, _) async => true,
        ),
      ));
      expect(find.text('IMG_001.jpg'), findsOneWidget);
      expect(find.text('IMG_002.jpg'), findsOneWidget);
      await tester.enterText(find.byType(EditableText).first, 'Holiday');
      await tester.pump();
      expect(find.text('Already exists'), findsOneWidget);
      final apply = tester.widget<TextButton>(find.byKey(const ValueKey('batch_rename_apply')));
      expect(apply.onPressed, isNull);
    });
  });

  group('ZIP', () {
    test('packs files and folders, with and without a password', () async {
      final photos = Directory(p.join(temp.path, 'Photos', 'Trip'))..createSync(recursive: true);
      File(p.join(photos.path, 'a.txt')).writeAsStringSync('hello ' * 1000);
      File(p.join(temp.path, 'Photos', 'b.jpg')).writeAsBytesSync(List.generate(5000, (i) => i % 256));
      final notes = File(p.join(temp.path, 'notes.txt'))..writeAsStringSync('notes');

      final zip = ZipCreatorService.freeZipPath(temp.path, 'Backup');
      final progress = <double>[];
      await ZipCreatorService.create(
        paths: [p.join(temp.path, 'Photos'), notes.path],
        zipPath: zip,
        onProgress: progress.add,
      );
      final archive = ZipDecoder().decodeBytes(File(zip).readAsBytesSync());
      final names = archive.files.where((f) => f.isFile).map((f) => f.name).toSet();
      expect(names, {'Photos/Trip/a.txt', 'Photos/b.jpg', 'notes.txt'});
      expect(progress.last, 1.0);
      expect(p.basename(ZipCreatorService.freeZipPath(temp.path, 'Backup')), 'Backup (2).zip');

      final locked = ZipCreatorService.freeZipPath(temp.path, 'Secret');
      await ZipCreatorService.create(paths: [notes.path], zipPath: locked, password: 'pass1234');
      final opened = ZipDecoder().decodeBytes(File(locked).readAsBytesSync(), password: 'pass1234');
      expect(String.fromCharCodes(opened.files.single.content as List<int>), 'notes');
      expect(File(locked).readAsBytesSync().length, greaterThan(0));
      // A wrong password never gives the content
      String? wrong;
      try {
        wrong = String.fromCharCodes(
          ZipDecoder().decodeBytes(File(locked).readAsBytesSync(), password: 'wrong').files.single.content as List<int>,
        );
      } catch (_) {}
      expect(wrong, isNot('notes'));
      // Without a password the file name is visible but the content is not readable as plain bytes
      expect(String.fromCharCodes(File(locked).readAsBytesSync()).contains('notes.txt'), isTrue);
    });

    test('refuses a file too large for a password, and leaves no half ZIP', () async {
      final big = File(p.join(temp.path, 'big.mkv'))..createSync();
      big.openSync(mode: FileMode.write)
        ..truncateSync(ZipCreatorService.maxEncryptedFileBytes + 1)
        ..closeSync();
      final zip = p.join(temp.path, 'big.zip');
      await expectLater(
        ZipCreatorService.create(paths: [big.path], zipPath: zip, password: 'pass1234'),
        throwsA(isA<ZipCreateException>()),
      );
      expect(File(zip).existsSync(), isFalse);
      expect(ZipCreatorService.alreadyCompressed('/a/b.MP4'), isTrue);
    });
  });

  test('duplicates are found by content, not by name', () async {
    final rnd = Random(7);
    List<int> bytes(int n) => List.generate(n, (_) => rnd.nextInt(256));
    final photo = bytes(20 * 1024);
    final movie = bytes(400 * 1024);
    void write(String rel, List<int> data) =>
        (File(p.join(temp.path, rel))..createSync(recursive: true)).writeAsBytesSync(data);

    write('DCIM/IMG_1.jpg', photo);
    write('WhatsApp/photo copy.jpg', photo); // same content, other name
    write('Movies/film.mp4', movie);
    write('Download/film (1).mp4', movie);
    // Same size, start and end as the film, but a different middle
    write('Download/other.mp4', [...movie.sublist(0, 200 * 1024), 1, ...movie.sublist(200 * 1024 + 1)]);
    write('DCIM/tiny.txt', [1, 2, 3]);
    write('Notes/tiny copy.txt', [1, 2, 3]); // under 4 KB: left out
    write('.hidden/IMG_1.jpg', photo); // hidden folders are not searched
    write('Android/data/app/IMG_1.jpg', photo);

    final groups = DuplicateFinderService.findSync(temp.path)
        .map((g) => g.map((path) => p.relative(path, from: temp.path)).toSet())
        .toSet();
    expect(groups, {
      {'DCIM/IMG_1.jpg', 'WhatsApp/photo copy.jpg'},
      {'Movies/film.mp4', 'Download/film (1).mp4'},
    });

    // The same in the background, biggest waste first
    final stages = <String>[];
    final found = await DuplicateFinderService.find(temp.path, onProgress: (stage, _) => stages.add(stage));
    expect(found.map((g) => g.size), [400 * 1024, 20 * 1024]);
    expect(found.first.wasted, 400 * 1024);
    expect(stages, contains('Done'));
  });

  group('favorites and recent files', () {
    test('are kept, named after their server, and skip missing files', () async {
      final quick = QuickAccessService.instance;
      await quick.init();
      quick.resetForTest();
      await quick.toggleFavorite(const Favorite(kind: FavoriteKind.folder, target: '/storage/x/Camera', name: 'Camera'));
      await quick.toggleFavorite(const Favorite(kind: FavoriteKind.server, target: 'zima', name: 'Zima'));
      await quick.syncServer('zima', name: 'ZimaOS');

      final file = File(p.join(temp.path, 'song.mp3'))..writeAsStringSync('x');
      for (var i = 0; i < 3; i++) {
        await quick.addRecent(_node(file.path));
      }
      await quick.addRecent(_node(p.join(temp.path, 'gone.pdf')));
      await quick.addRecent(_node('smb://x/y.mp4', remote: 'zima'));

      await quick.init(); // as after a restart
      expect(quick.favorites.map((f) => f.name), ['Camera', 'ZimaOS']);
      expect(quick.isFavoriteFolder('/storage/x/Camera'), isTrue);
      expect(quick.recents.map((r) => r.path), [file.path]);

      await quick.syncServer('zima');
      expect(quick.favorites.map((f) => f.name), ['Camera']);
      quick.resetForTest();
    });

    test('the actions offer Compress, Favorite and batch Rename where they fit', () {
      List<String> labels(List<VfsNode> nodes, {bool favorite = false}) => fileActions(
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
            onBatchRename: () {},
            onCompress: () {},
            onFavorite: () {},
            isFavorite: favorite,
          ).map((a) => a.label).toList();
      expect(labels([_node('/x/Trip', dir: true)]), [
        'Info', 'Copy', 'Move', 'Share', 'Rename', 'Compress', 'Favorite', 'Delete', //
      ]);
      expect(labels([_node('/x/Trip', dir: true)], favorite: true), contains('Unfavorite'));
      // Files and several items can be favorites too
      expect(labels([_node('/x/a.jpg'), _node('/x/b.jpg')]),
          ['Info', 'Copy', 'Move', 'Share', 'Rename', 'Compress', 'Favorite', 'Delete']);
      // Nothing to pack on a network drive, but its folders can be favorites
      expect(labels([_node('/x/Trip', dir: true, remote: 'zima')]), isNot(contains('Compress')));
      expect(labels([_node('/x/Trip', dir: true, remote: 'zima')]), contains('Favorite'));
    });
  });

  group('file favorites and the Recent & Favorites screen', () {
    test('files and folders become favorites together, and follow a rename', () async {
      final quick = QuickAccessService.instance;
      await quick.init();
      quick.resetForTest();
      final video = File(p.join(temp.path, 'trip.mp4'))..writeAsStringSync('v');
      final folder = Directory(p.join(temp.path, 'Photos'))..createSync();
      final nodes = [_node(video.path), _node(folder.path, dir: true)];

      // The Shortcuts widget only gets folders and servers
      final sent = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('com.aerofiles.app/storage'),
        (call) async {
          sent.add(call);
          return null;
        },
      );
      expect(await quick.toggleFavorites(nodes), isTrue);
      final widgetFavorites = sent.lastWhere((c) => c.method == 'updateWidgets').arguments['favorites'] as String;
      expect(quick.allFavorite(nodes), isTrue);
      expect(quick.favorites.map((f) => f.kind), [FavoriteKind.file, FavoriteKind.folder]);
      expect(quick.favoriteNodes().map((n) => n.name), ['Photos', 'trip.mp4']); // last added first

      expect(widgetFavorites, contains('Photos'));
      expect(widgetFavorites, isNot(contains('trip.mp4')));

      await quick.addRecent(_node(video.path));
      final renamed = p.join(temp.path, 'holiday.mp4');
      video.renameSync(renamed);
      await quick.pathChanged(video.path, renamed);
      expect(quick.isFavoritePath(renamed), isTrue);
      expect(quick.recents.single.path, renamed);
      expect(quick.favorites.first.name, 'holiday.mp4');

      // All favorites already: the same action removes them
      expect(await quick.toggleFavorites([_node(renamed), _node(folder.path, dir: true)]), isFalse);
      expect(quick.favorites, isEmpty);
      quick.resetForTest();
    });

    testWidgets('two tabs, a working menu on each file, and the heart', (tester) async {
      final quick = QuickAccessService.instance;
      quick.resetForTest();
      final song = File(p.join(temp.path, 'song.mp3'))..writeAsStringSync('a');
      final notes = File(p.join(temp.path, 'notes.txt'))..writeAsStringSync('n');
      await tester.runAsync(() async {
        await quick.addRecent(_node(song.path));
        await quick.addRecent(_node(notes.path));
        await quick.toggleFavorite(const Favorite(kind: FavoriteKind.server, target: 'zima', name: 'ZimaOS'));
      });

      await tester.pumpWidget(MaterialApp(
        home: CategoryBrowserScreen.quick(localVfs: LocalVfs(), onOpenServer: (_) {}),
      ));
      await tester.pump();

      // Recent: newest opened first, whatever the file dates
      expect(find.text('Recent (2)'), findsOneWidget);
      final names = tester.widgetList<FileTile>(find.byType(FileTile)).map((t) => t.node.name).toList();
      expect(names, ['notes.txt', 'song.mp3']);

      // The 3 dots open the same actions as elsewhere, with Add to Favorites
      await tester.tap(find.byKey(ValueKey('file_menu_${song.path}')));
      await tester.pumpAndSettle();
      expect(find.text('Show in Folder'), findsOneWidget);
      expect(find.text('Rename'), findsOneWidget);
      await tester.ensureVisible(find.text('Add to Favorites'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Add to Favorites'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump(const Duration(seconds: 3));
      expect(quick.isFavoritePath(song.path), isTrue);

      // Favorites: the server and the song
      await tester.tap(find.text('Favorites (2)'));
      await tester.pump();
      expect(find.text('ZimaOS'), findsOneWidget);
      expect(tester.widgetList<FileTile>(find.byType(FileTile)).map((t) => t.node.name), ['song.mp3']);

      // Unfavoriting takes it off the list straight away
      await tester.runAsync(() => quick.toggleFavorites([_node(song.path)]));
      await tester.pump();
      expect(find.byType(FileTile), findsNothing);
      expect(find.textContaining('Tap the heart'), findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      quick.resetForTest();
    });

    testWidgets('the heart in a viewer adds and removes the file', (tester) async {
      final quick = QuickAccessService.instance;
      quick.resetForTest();
      final node = _node(p.join(temp.path, 'clip.mp4'));
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: FavoriteButton(node: node))));
      expect(find.byIcon(CupertinoIcons.heart), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('favorite_button')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
      expect(find.byIcon(CupertinoIcons.heart_fill), findsOneWidget);
      expect(quick.isFavoritePath(node.path), isTrue);
      await tester.pump(const Duration(seconds: 3));

      // A file on a network drive is its own favorite, apart from one on this phone
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: FavoriteButton(node: _node(node.path, remote: 'zima'))),
      ));
      expect(find.byIcon(CupertinoIcons.heart), findsOneWidget);
      quick.resetForTest();
    });
  });

  test('a widget tap that arrives twice while the app starts opens once', () async {
    const usb = MethodChannel('com.aerofiles.app/usb');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var pending = <String, String>{'kind': 'server', 'target': 'zima'};
    messenger.setMockMethodCallHandler(usb, (call) async {
      if (call.method == 'getInitialShortcut') {
        final p = pending;
        pending = {};
        return p.isEmpty ? null : p;
      }
      return null;
    });
    await UsbService.instance.init();
    final opened = <String>[];
    UsbService.instance.onShortcutRequested = (s) => opened.add('${s.kind}:${s.target}');
    // The same tap also comes in as a message
    await messenger.handlePlatformMessage(
      'com.aerofiles.app/usb',
      const StandardMethodCodec().encodeMethodCall(const MethodCall('onShortcut', {'kind': 'server', 'target': 'zima'})),
      (_) {},
    );
    await Future<void>.delayed(Duration.zero);
    expect(opened, ['server:zima']);
    UsbService.instance.onShortcutRequested = null;
    messenger.setMockMethodCallHandler(usb, null);
  });

  testWidgets('Settings: Auto PiP and Autoplay Next are on by default, and the switches keep the choice', (tester) async {
    PackageInfo.setMockInitialValues(
      appName: 'AeroFiles',
      packageName: 'com.aerofiles.app.aerofiles',
      version: '2.13.0',
      buildNumber: '82',
      buildSignature: '',
    );
    final settings = SettingsService.instance;
    expect(settings.autoPip, isTrue);
    expect(settings.autoPlayNext, isTrue);
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await tester.pump();
    await tester.scrollUntilVisible(find.byKey(const ValueKey('autoplay_switch')), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Auto Picture-in-Picture'), findsOneWidget);
    for (final key in ['auto_pip_switch', 'autoplay_switch']) {
      await tester.ensureVisible(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(ValueKey(key)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pump();
    }
    expect(settings.autoPip, isFalse);
    expect(settings.autoPlayNext, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('auto_pip'), isFalse);
    expect(prefs.getBool('auto_play_next'), isFalse);
    await settings.setAutoPip(true);
    await settings.setAutoPlayNext(true);
  });

  group('text viewer', () {
    test('opens text files, and tells binary files apart', () async {
      expect(TextViewerScreen.canShow(_node('/x/app.log')), isTrue);
      expect(TextViewerScreen.canShow(_node('/x/movie.srt')), isTrue);
      expect(TextViewerScreen.canShow(_node('/x/clip.ts')), isFalse); // a video
      expect(TextViewerScreen.canShow(_node('/x/notes', dir: true)), isFalse);

      final text = File(p.join(temp.path, 'a.txt'))..writeAsStringSync('﻿one\r\ntwo\nthree');
      final content = await TextContent.read(text.path);
      expect(content.lines, ['one', 'two', 'three']);
      expect(content.cut, isFalse);

      final bin = File(p.join(temp.path, 'a.bin'))..writeAsBytesSync([65, 0, 66]);
      expect((await TextContent.read(bin.path)).binary, isTrue);

      final long = File(p.join(temp.path, 'long.log'))..writeAsStringSync('line\n' * 1000);
      final start = await TextContent.read(long.path, maxBytes: 100);
      expect((start.cut, start.lines.length), (true, 20));
    });

    testWidgets('shows the lines and finds text', (tester) async {
      final file = File(p.join(temp.path, 'app.log'))..writeAsStringSync('start\nERROR disk full\nok');
      await tester.runAsync(() => TextContent.read(file.path)); // warm up the isolate
      await tester.pumpWidget(MaterialApp(home: TextViewerScreen(node: _node(file.path))));
      for (var i = 0; i < 20 && find.text('ok').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump();
      }
      expect(find.text('ERROR disk full'), findsOneWidget);
      await tester.tap(find.byTooltip('Find'));
      await tester.pump();
      await tester.enterText(find.byType(EditableText), 'error');
      await tester.pump();
      expect(find.text('ok'), findsNothing);
      expect(find.text('ERROR disk full'), findsOneWidget);
    });
  });

  testWidgets('side by side: two folders, and Copy to Other Side', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final left = Directory(p.join(temp.path, 'Left'))..createSync();
    final right = Directory(p.join(temp.path, 'Right'))..createSync();
    File(p.join(left.path, 'from-left.txt')).writeAsStringSync('x');
    File(p.join(right.path, 'from-right.txt')).writeAsStringSync('y');

    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (c) {
      ctx = c;
      return const SizedBox();
    })));
    expect(SplitBrowserScreen.fits(ctx), isTrue);

    final vfs = LocalVfs();
    await tester.pumpWidget(MaterialApp(
      home: SplitBrowserScreen(
        leftVfs: vfs,
        leftPath: left.path,
        leftTitle: 'Left',
        rightVfs: vfs,
        rightPath: right.path,
        rightTitle: 'Right',
      ),
    ));
    for (var i = 0; i < 20 && find.text('from-right.txt').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.text('from-left.txt'), findsOneWidget);
    expect(find.text('from-right.txt'), findsOneWidget);
    // No split button inside the split view
    expect(find.byTooltip('Two folders side by side'), findsNothing);

    await tester.tap(find.byKey(ValueKey('file_menu_${p.join(left.path, 'from-left.txt')}')));
    await tester.pumpAndSettle();
    expect(find.text('Copy to Other Side'), findsOneWidget);
    expect(find.text('Move to Other Side'), findsOneWidget);
  });

  testWidgets('duplicates show a preview, and Keep/Remove is its own button', (tester) async {
    final a = File(p.join(temp.path, 'Notes', 'list.txt'))..createSync(recursive: true);
    a.writeAsStringSync('milk eggs bread\n' * 400);
    final b = File(p.join(temp.path, 'Backup', 'list copy.txt'))..createSync(recursive: true);
    b.writeAsStringSync('milk eggs bread\n' * 400);
    b.setLastModifiedSync(DateTime(2030));

    await tester.pumpWidget(MaterialApp(home: DuplicateFinderScreen(rootPath: temp.path)));
    for (var i = 0; i < 50 && find.text('Keep').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
      await tester.pump();
    }
    // The older one stays, the newer copy is marked
    expect(find.text('Keep'), findsOneWidget);
    expect(find.text('Remove'), findsOneWidget);

    await tester.tap(find.byKey(ValueKey('dup_toggle_${b.path}')));
    await tester.pump();
    expect(find.text('Remove'), findsNothing); // Both kept now

    // Tapping the file itself shows it, without changing the choice
    await tester.tap(find.byKey(ValueKey('dup_preview_${a.path}')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(TextViewerScreen), findsOneWidget);
    expect(QuickAccessService.instance.recents, isEmpty);
  });

  testWidgets('saving a ZIP asks where, on this phone only', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: DestinationPickerScreen(
        actionTitle: 'Save ZIP',
        itemsToTransfer: [_node(p.join(temp.path, 'a.txt'))],
        localVfs: LocalVfs(),
        initialPath: temp.path,
        localOnly: true,
      ),
    ));
    await tester.pump();
    expect(find.byType(CupertinoSegmentedControl<int>), findsNothing);
    expect(find.text('Save ZIP Here'), findsOneWidget);
  });

  test('the widgets get the saved servers, and only when something changed', () async {
    const channel = MethodChannel('com.aerofiles.app/storage');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final sent = <Map>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'updateWidgets') sent.add(call.arguments as Map);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await QuickAccessService.instance.init();
    final conn = NetworkConnection(
      id: 'zima',
      name: 'ZimaOS',
      protocol: ProtocolType.smb,
      host: '192.168.1.41',
      port: 445,
      lastConnected: DateTime(2026),
    );
    await SettingsService.instance.saveConnection(conn);
    expect(sent.last['servers'], '[{"id":"zima","name":"ZimaOS"}]');
    final count = sent.length;
    await SettingsService.instance.setShowHiddenFiles(true); // not about servers
    expect(sent.length, count);
    await SettingsService.instance.removeConnection('zima');
    expect(sent.last['servers'], '[]');
  });
}

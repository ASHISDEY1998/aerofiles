import 'dart:io';

import 'package:aerofiles/screens/library/category_browser_screen.dart';
import 'package:aerofiles/screens/library/library_tab.dart';
import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/services/library_files.dart';
import 'package:aerofiles/services/recycle_bin_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/zip_creator_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _Vfs extends LocalVfs {
  _Vfs(this.rootPath);
  @override
  final String rootPath;
}

void main() {
  final messenger = TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  final bin = RecycleBinService.instance;
  late Directory temp; // The bin opens once, so all tests share it
  late String root;
  var run = 0;

  setUpAll(() {
    temp = Directory.systemTemp.createTempSync('undo_test');
    messenger.setMockMethodCallHandler(pathChannel, (_) async => p.join(temp.path, 'docs'));
  });
  tearDownAll(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    temp.deleteSync(recursive: true);
  });
  setUp(() {
    root = p.join(temp.path, 'storage${run++}');
    bin.clearRecentlyTrashed();
  });

  File file(String relative) => File(p.join(root, relative))
    ..createSync(recursive: true)
    ..writeAsStringSync('x');

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('an open folder shows files deleted and restored elsewhere', (tester) async {
    final photo = file('Download/photo.jpg');
    file('Download/other.jpg');
    await tester.pumpWidget(MaterialApp(
      home: DirectoryBrowserScreen(
          vfs: _Vfs(root), initialPath: p.join(root, 'Download'), title: 'Downloads'),
    ));
    await settle(tester);
    expect(find.text('photo.jpg'), findsOneWidget);
    await tester.runAsync(() => bin.moveAllToTrash([photo.path]));
    await settle(tester);
    expect(find.text('photo.jpg'), findsNothing);
    await tester.runAsync(bin.restoreRecentlyTrashed);
    await settle(tester);
    expect(find.text('photo.jpg'), findsOneWidget);
    expect(find.text('other.jpg'), findsOneWidget);
  });

  testWidgets('the Library counts follow delete and undo without leaving the tab', (tester) async {
    tester.view.physicalSize = const Size(500, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final apk = file('Download/a.apk');
    file('Download/b.apk');
    await tester.pumpWidget(MaterialApp(home: LibraryTab(localVfs: _Vfs(root))));
    await settle(tester);
    Finder count(int n) => find.textContaining('$n files •');
    expect(count(2), findsNWidgets(2)); // APK Files and Recent Files
    await tester.runAsync(() => bin.moveToTrash(apk.path));
    await tester.pump();
    expect(count(2), findsNothing);
    expect(count(1), findsNWidgets(2));
    await tester.runAsync(bin.restoreRecentlyTrashed);
    await tester.pump(); // At once: no scan in between
    expect(count(2), findsNWidgets(2));
  });

  testWidgets('a category opened while the file was deleted shows it after undo', (tester) async {
    final photo = file('Pictures/photo.jpg');
    file('Pictures/clip.mp4');
    await tester.runAsync(() => bin.moveToTrash(photo.path));
    await tester.pumpWidget(MaterialApp(
      home: CategoryBrowserScreen(title: 'Images', items: const [], localVfs: _Vfs(root)),
    ));
    await settle(tester);
    expect(find.text('Pictures'), findsNothing);
    await tester.runAsync(bin.restoreRecentlyTrashed);
    await settle(tester);
    expect(find.text('Pictures'), findsWidgets);
  });

  test('lists take only their own kind, whole folders, and nothing hidden', () async {
    final a = file('Trip/a.jpg').path;
    final b = file('Trip/deep/b.jpg').path;
    file('Trip/c.mp4');
    file('Trip/.cache/d.jpg');
    final folder = {p.join(root, 'Trip')};
    final images = LibraryFiles.apply((paths: folder, restored: true), 'Images', const []);
    expect({for (final n in images) n.path}, {a, b});
    expect(LibraryFiles.apply((paths: folder, restored: true), 'Images', images).length, 2);
    expect(LibraryFiles.apply((paths: folder, restored: false), 'Images', images), isEmpty);
    // A folder with a similar name is another folder
    expect(LibraryFiles.apply((paths: {p.join(root, 'Tri')}, restored: false), 'Images', images).length, 2);
  });

  test('many files are announced once', () async {
    final paths = [for (var i = 0; i < 60; i++) file('Many/$i.txt').path];
    final events = <BinChange>[];
    final sub = bin.onChanged.listen(events.add);
    await bin.moveAllToTrash(paths);
    await bin.restoreRecentlyTrashed();
    await pumpEventQueue();
    await sub.cancel();
    expect([for (final e in events) e.restored], [false, true]);
    expect(events.last.paths, paths.toSet());
  });

  testWidgets('an open folder follows permanent deletes, renames, new folders and other apps',
      (tester) async {
    final vfs = _Vfs(root);
    final a = file('Download/a.txt');
    file('Download/b.txt');
    await tester.pumpWidget(MaterialApp(
      home: DirectoryBrowserScreen(vfs: vfs, initialPath: p.join(root, 'Download'), title: 'Downloads'),
    ));
    await settle(tester);
    await tester.runAsync(() async {
      await vfs.delete(a.path, moveToTrash: false);
      await vfs.rename(p.join(root, 'Download', 'b.txt'), 'c.txt');
      await vfs.createDirectory(p.join(root, 'Download'), 'New');
    });
    await settle(tester);
    expect(find.text('a.txt'), findsNothing);
    expect(find.text('b.txt'), findsNothing);
    expect(find.text('c.txt'), findsOneWidget);
    expect(find.text('New'), findsOneWidget);

    file('Download/browser.txt'); // Saved by another app
    for (final state in [
      AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused,
      AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await settle(tester);
    expect(find.text('browser.txt'), findsOneWidget);
  });

  testWidgets('the Library and an open category find files other apps saved', (tester) async {
    file('Pictures/one.jpg');
    tester.view.physicalSize = const Size(500, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final vfs = _Vfs(root);
    await tester.pumpWidget(MaterialApp(
      home: Column(children: [
        Expanded(child: LibraryTab(localVfs: vfs)),
        Expanded(child: CategoryBrowserScreen(title: 'Images', items: const [], localVfs: vfs)),
      ]),
    ));
    await settle(tester);
    file('Camera/two.jpg');
    for (final state in [
      AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused,
      AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await settle(tester);
    expect(find.textContaining('2 files in 2 folders'), findsWidgets);
    expect(find.text('Camera'), findsWidgets);
    expect(find.text('Pictures'), findsWidgets);
  });

  test('renames, ZIPs and edited files reach the lists', () async {
    final vfs = _Vfs(root);
    final photo = file('Pictures/a.jpg');
    var images = LibraryFiles.apply((paths: {photo.path}, restored: true), 'Images', const []);
    var zips = LibraryFiles.apply((paths: const {}, restored: true), 'ZIP & Archives', const []);
    final sub = bin.onChanged.listen((c) {
      images = LibraryFiles.apply(c, 'Images', images);
      zips = LibraryFiles.apply(c, 'ZIP & Archives', zips);
    });
    await vfs.rename(photo.path, 'b.jpg');
    final renamed = File(p.join(root, 'Pictures/b.jpg'))..writeAsStringSync('longer now');
    await RecycleBinService.notifyMediaScanner(renamed.path);
    await ZipCreatorService.create(paths: [renamed.path], zipPath: p.join(root, 'z.zip'));
    await pumpEventQueue();
    await sub.cancel();
    expect([for (final n in images) (n.name, n.size)], [('b.jpg', 10)]);
    expect([for (final n in zips) n.name], ['z.zip']);
  });
}

import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/local/folder_size_screen.dart';
import 'package:aerofiles/services/folder_tools_service.dart';
import 'package:aerofiles/services/image_tools_service.dart';
import 'package:aerofiles/services/offline_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/widgets/aero_selection_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

VfsNode _node(String path, {bool dir = false, int size = 10, String? remote}) => VfsNode(
      path: path,
      name: p.basename(path),
      size: size,
      isDirectory: dir,
      modified: DateTime(2026, 12, 19),
      remoteStorageId: remote,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  const storage = MethodChannel('com.aerofiles.app/storage');
  final calls = <MethodCall>[];

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('seven_features');
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async {
      calls.add(call);
      return null;
    });
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(storage, null);
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  File file(String rel, int bytes) {
    final f = File(p.join(temp.path, rel));
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(List.filled(bytes, 1));
    return f;
  }

  group('folder size', () {
    test('adds up every folder, largest first, with files directly in the folder', () {
      file('Movies/a.mp4', 3000);
      file('Movies/Old/b.mkv', 2000);
      file('Docs/c.pdf', 100);
      file('note.txt', 500);
      Directory(p.join(temp.path, 'Empty')).createSync();
      final sizes = FolderToolsService.measure(temp.path);
      expect(sizes.map((e) => (e.name, e.bytes, e.files)), [
        ('Movies', 5000, 2),
        ('note.txt', 500, 1),
        ('Docs', 100, 1),
        ('Empty', 0, 0),
      ]);
      expect(sizes.first.isDirectory, isTrue);
      expect(FolderToolsService.measure(p.join(temp.path, 'missing')), isEmpty);
    });

    testWidgets('shows the total, a chart, and opens a folder one level down', (tester) async {
      Future<List<FolderEntrySize>> measure(String path) async => path == '/x'
          ? const [
              FolderEntrySize(path: '/x/Movies', name: 'Movies', isDirectory: true, bytes: 3 << 30, files: 12),
              FolderEntrySize(path: '/x/a.txt', name: 'a.txt', isDirectory: false, bytes: 1 << 30, files: 1),
            ]
          : const [FolderEntrySize(path: '/x/Movies/b.mp4', name: 'b.mp4', isDirectory: false, bytes: 3 << 30, files: 1)];
      await tester.pumpWidget(MaterialApp(home: FolderSizeScreen(path: '/x', measure: measure)));
      await tester.pumpAndSettle();
      expect(find.text('4.0 GB'), findsOneWidget);
      expect(find.text('13 files'), findsOneWidget);
      expect(find.byKey(const ValueKey('folder_size_chart')), findsOneWidget);
      expect(find.text('75% · 12 files'), findsOneWidget);
      await tester.tap(find.text('Movies'));
      await tester.pumpAndSettle();
      expect(find.text('b.mp4'), findsOneWidget);
    });
  });

  group('hide from gallery', () {
    test('adds and removes .nomedia and has Android look at the photos again', () async {
      final photo = file('Trip/IMG_1.JPG', 10);
      file('Trip/Sub/clip.mp4', 10);
      file('Trip/readme.txt', 10);
      final folder = p.join(temp.path, 'Trip');
      expect(FolderToolsService.isHiddenFromGallery(folder), isFalse);

      expect(await FolderToolsService.setHiddenFromGallery(folder, true), isTrue);
      expect(File(p.join(folder, '.nomedia')).existsSync(), isTrue);
      expect(FolderToolsService.isHiddenFromGallery(folder), isTrue);
      final scanned = (calls.single.arguments as Map)['paths'] as List;
      expect(calls.single.method, 'scanFiles');
      expect(scanned, containsAll([photo.path, p.join(folder, 'Sub', 'clip.mp4'), folder]));
      expect(scanned.any((s) => (s as String).endsWith('readme.txt')), isFalse);

      expect(await FolderToolsService.setHiddenFromGallery(folder, false), isTrue);
      expect(FolderToolsService.isHiddenFromGallery(folder), isFalse);
      expect(photo.existsSync(), isTrue); // Photos are never touched
    });
  });

  group('image tools', () {
    test('saves next to the photo under a new name, never over it', () {
      final photo = file('IMG_1.heic', 10);
      expect(ImageToolsService.canEdit(photo.path), isTrue);
      expect(ImageToolsService.canEdit('/x/clip.mp4'), isFalse);
      final first = ImageToolsService.outputPathFor(photo.path, ImageFormat.jpg);
      expect(p.basename(first), 'IMG_1_edited.jpg');
      File(first).writeAsStringSync('x');
      expect(p.basename(ImageToolsService.outputPathFor(photo.path, ImageFormat.jpg)), 'IMG_1_edited 2.jpg');
      expect(p.basename(ImageToolsService.outputPathFor(photo.path, ImageFormat.png)), 'IMG_1_edited.png');
    });

    test('sends the edit to Android as asked', () {
      const edit = ImageEdit(rotate: 90, crop: [0, 0.1, 1, 0.9], maxSide: 2048, format: ImageFormat.webp, quality: 80);
      expect(edit.toArguments('/a.jpg', '/b.webp'), {
        'input': '/a.jpg',
        'output': '/b.webp',
        'rotate': 90,
        'crop': [0, 0.1, 1, 0.9],
        'maxSide': 2048,
        'format': 'webp',
        'quality': 80,
        'removeLocation': true,
      });
    });
  });

  group('offline copies', () {
    test('keep the server folder, so same names never replace each other', () {
      final root = temp.path;
      final a = OfflineService.copyPathOf(_node('/Movies/2024/a.mp4', remote: 's'), 'Home NAS', root: root);
      final b = OfflineService.copyPathOf(_node('/Movies/2025/a.mp4', remote: 's'), 'Home NAS', root: root);
      expect(a, p.join(root, 'AeroFiles Offline', 'Home NAS', 'Movies', '2024', 'a.mp4'));
      expect(a, isNot(b));
      // WebDAV and AeroLink URLs: only the path, decoded, and nothing can leave the folder
      final url = OfflineService.copyPathOf(
        _node('https://nas.local:5006/dav/My%20Films/..%2F/x.mkv', remote: 's'),
        'Dav: 1/2',
        root: root,
      );
      expect(url, startsWith(p.join(root, 'AeroFiles Offline', 'Dav_ 1_2', 'dav', 'My Films')));
      expect(url, endsWith('x.mkv'));
      expect(p.isWithin(p.join(root, 'AeroFiles Offline'), url), isTrue);
    });

    test('counts a file as offline only when its copy is complete', () {
      final node = _node('/Movies/a.mp4', remote: 's', size: 100);
      expect(OfflineService.isOffline(node, 'NAS', root: temp.path), isFalse);
      final copy = File(OfflineService.copyPathOf(node, 'NAS', root: temp.path))..createSync(recursive: true);
      copy.writeAsBytesSync(List.filled(40, 0));
      expect(OfflineService.isOffline(node, 'NAS', root: temp.path), isFalse);
      copy.writeAsBytesSync(List.filled(100, 0));
      expect(OfflineService.isOffline(node, 'NAS', root: temp.path), isTrue);
    });
  });

  group('menus', () {
    List<String> labels(List<VfsNode> nodes, {bool hidden = false, bool offline = false}) => fileActions(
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
          onFolderSize: () {},
          onGallery: () {},
          hiddenFromGallery: hidden,
          onEditImage: () {},
          onMakeOffline: () {},
          isOffline: offline,
        ).map((a) => a.menuLabel).toList();

    test('show each tool only where it applies, with Delete last', () {
      final folder = labels([_node('/x/Trip', dir: true)]);
      expect(folder, containsAll(['Folder Size', 'Hide from Gallery']));
      expect(folder, isNot(contains('Make Available Offline')));
      expect(labels([_node('/x/Trip', dir: true)], hidden: true), contains('Show in Gallery'));
      expect(labels([_node('/x/a.jpg')]), contains('Edit Photo (Rotate, Crop, Convert)'));
      expect(labels([_node('/x/a.mp4')]), isNot(contains('Edit Photo (Rotate, Crop, Convert)')));
      final remote = labels([_node('/share/a.mp4', remote: 'nas'), _node('/share/Dir', dir: true, remote: 'nas')]);
      expect(remote, contains('Make Available Offline'));
      expect(remote, isNot(contains('Folder Size')));
      expect(labels([_node('/share/a.mp4', remote: 'nas')], offline: true), contains('Remove Offline Copy'));
      for (final l in [folder, remote]) {
        expect(l.last, 'Delete');
      }
    });
  });

  test('Offline Copies is off until turned on in Settings, and is remembered', () async {
    expect(SettingsService.instance.offlineCopies, isFalse);
    await SettingsService.instance.setOfflineCopies(true);
    expect((await SharedPreferences.getInstance()).getBool('offline_copies'), isTrue);
    await SettingsService.instance.init();
    expect(SettingsService.instance.offlineCopies, isTrue);
    await SettingsService.instance.setOfflineCopies(false);
  });

  test('Background Play is off until turned on, and is remembered', () async {
    expect(SettingsService.instance.backgroundPlay, isFalse);
    await SettingsService.instance.setBackgroundPlay(true);
    expect((await SharedPreferences.getInstance()).getBool('background_play'), isTrue);
    await SettingsService.instance.init();
    expect(SettingsService.instance.backgroundPlay, isTrue);
    await SettingsService.instance.setBackgroundPlay(false);
  });
}

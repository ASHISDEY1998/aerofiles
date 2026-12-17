import 'dart:io';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/library/library_tab.dart';
import 'package:aerofiles/screens/local/local_tab.dart';
import 'package:aerofiles/screens/network/network_tab.dart';
import 'package:aerofiles/services/recycle_bin_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _TestLocalVfs extends LocalVfs {
  _TestLocalVfs(this._root, {super.recycleBinService});

  final String _root;

  @override
  String get rootPath => _root;

  @override
  Future<String> getDownloadsPath() async => p.join(_root, 'Download');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const storageChannel = MethodChannel('com.aerofiles.app/storage');

  late Directory tempRoot;
  late _TestLocalVfs localVfs;
  late RecycleBinService recycleBin;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('lib_nav_test');
    Directory(p.join(tempRoot.path, 'Download')).createSync(recursive: true);
    Directory(p.join(tempRoot.path, 'Documents')).createSync(recursive: true);
    recycleBin = RecycleBinService();
    localVfs = _TestLocalVfs(tempRoot.path, recycleBinService: recycleBin);

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, (call) async {
      if (call.method == 'getStorageStats') {
        return {
          'totalBytes': 128 * 1024 * 1024 * 1024,
          'freeBytes': 64 * 1024 * 1024 * 1024,
          'usedBytes': 64 * 1024 * 1024 * 1024,
        };
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(storageChannel, null);
    tempRoot.deleteSync(recursive: true);
  });

  group('LibraryTab scanDirectoryTree', () {
    test('indexes ZIP/archives and APK files and ignores vault/trash directories', () {
      File(p.join(tempRoot.path, 'Download', 'backup.zip')).writeAsStringSync('zip');
      File(p.join(tempRoot.path, 'Download', 'bundle.7z')).writeAsStringSync('7z');
      File(p.join(tempRoot.path, 'Download', 'app-release.apk')).writeAsStringSync('apk');
      File(p.join(tempRoot.path, 'Download', 'setup.exe')).writeAsStringSync('exe');
      File(p.join(tempRoot.path, 'Documents', 'notes.pdf')).writeAsStringSync('pdf');
      Directory(p.join(tempRoot.path, '.aerofiles_trash')).createSync();
      File(p.join(tempRoot.path, '.aerofiles_trash', 'deleted.zip')).writeAsStringSync('old');

      final res = LibraryTab.scanDirectoryTree(tempRoot.path);
      final archives = res.categorized[FileCategory.archive]!.map((e) => e.name).toList();
      final apks = res.categorized[FileCategory.app]!.map((e) => e.name).toList();
      final docs = res.categorized[FileCategory.document]!.map((e) => e.name).toList();

      expect(archives, containsAll(['backup.zip', 'bundle.7z']));
      expect(archives, isNot(contains('deleted.zip')));
      expect(apks, ['app-release.apk']);
      expect(docs, ['notes.pdf']);
    });
  });

  group('Navigation Settings icon & Library categories across phone and tablet', () {
    testWidgets('LocalTab removes reload icon and aligns Settings button on same row as title', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: LocalTab(
            localVfs: localVfs,
            recycleBinService: recycleBin,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final titleFinder = find.text('Local Files');
      final settingsFinder = find.byKey(const ValueKey('nav_settings_button'));
      expect(titleFinder, findsOneWidget);
      expect(settingsFinder, findsOneWidget);
      expect(find.byIcon(CupertinoIcons.arrow_clockwise), findsNothing);

      final titleDy = tester.getCenter(titleFinder).dy;
      final settingsDy = tester.getCenter(settingsFinder).dy;
      expect((titleDy - settingsDy).abs(), lessThan(8.0));
    });

    testWidgets('LibraryTab aligns Settings button on same row and shows ZIP & APK categories', (
      tester,
    ) async {
      File(p.join(tempRoot.path, 'Download', 'photos.zip')).writeAsStringSync('zipdata');
      File(p.join(tempRoot.path, 'Download', 'installer.apk')).writeAsStringSync('apkdata');

      await tester.binding.setSurfaceSize(const Size(1024, 768));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: LibraryTab(localVfs: localVfs),
        ),
      );
      // The scan runs in the background
      for (var i = 0; i < 100 && find.text('APK Files').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      await tester.pumpAndSettle();

      final titleFinder = find.text('Media Library');
      final settingsFinder = find.byKey(const ValueKey('nav_settings_button'));
      expect(titleFinder, findsOneWidget);
      expect(settingsFinder, findsOneWidget);
      expect((tester.getCenter(titleFinder).dy - tester.getCenter(settingsFinder).dy).abs(), lessThan(8.0));
      expect(find.text('ZIP & Archives'), findsOneWidget);
      expect(find.text('APK Files'), findsOneWidget);

      // Toggle between Grid and List views and verify categories render cleanly
      await tester.tap(find.byKey(const ValueKey('library_view_toggle_button')));
      await tester.pumpAndSettle();
      expect(find.text('ZIP & Archives'), findsOneWidget);
      expect(find.text('APK Files'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('library_view_toggle_button')));
      await tester.pumpAndSettle();
      expect(find.text('ZIP & Archives'), findsOneWidget);
      expect(find.text('APK Files'), findsOneWidget);
    });

    testWidgets('NetworkTab aligns Settings button on same row as title', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkTab(localVfs: localVfs),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      final titleFinder = find.text('Network');
      final settingsFinder = find.byKey(const ValueKey('nav_settings_button'));
      expect(titleFinder, findsOneWidget);
      expect(settingsFinder, findsOneWidget);
      expect((tester.getCenter(titleFinder).dy - tester.getCenter(settingsFinder).dy).abs(), lessThan(8.0));
    });
  });
}

import 'dart:io';

import 'package:aerofiles/screens/local/storage_cleanup_screen.dart';
import 'package:aerofiles/services/storage_cleanup_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory temp;
  late String root;
  late String cache;
  final now = DateTime.now();

  setUp(() {
    temp = Directory.systemTemp.createTempSync('cleanup_test');
    root = p.join(temp.path, 'storage');
    cache = p.join(temp.path, 'cache');
    Directory(root).createSync();
    Directory(cache).createSync();
  });
  tearDown(() => temp.deleteSync(recursive: true));

  void file(String base, String relative, {Duration age = const Duration(days: 30)}) {
    File(p.join(base, relative))
      ..createSync(recursive: true)
      ..writeAsBytesSync(List.filled(100, 1))
      ..setLastModifiedSync(now.subtract(age));
  }

  CleanupScan scan() =>
      StorageCleanupService.scanSync(rootPath: root, appCachePath: cache, now: now);
  Set<String> names(CleanupCategory c) => scan()[c]!.map((f) => p.basename(f.path)).toSet();

  test('finds only old temp files and leaves user, vault, bin and Android files alone', () {
    file(root, 'Download/old.tmp');
    file(root, 'Download/OLD2.TEMP');
    file(root, 'Download/fresh.tmp', age: const Duration(hours: 2));
    file(root, 'Download/failed.crdownload');
    file(root, 'Download/paused.crdownload', age: const Duration(days: 3));
    file(root, 'Download/photo.jpg');
    file(root, 'Documents/backup.bak');
    file(root, 'Documents/cache_notes.txt');
    file(root, '.aerofiles_vault/secret.tmp');
    file(root, '.aerofiles_trash/deleted.tmp');
    file(root, 'Android/media/app/x.tmp');
    file(root, 'Download/app.log');

    expect(names(CleanupCategory.tempFiles), {'old.tmp', 'OLD2.TEMP', 'failed.crdownload'});
    expect(names(CleanupCategory.logFiles), {'app.log'});
    expect(StorageCleanupService.defaultSelection, isNot(contains(CleanupCategory.logFiles)));
  });

  test('keeps work in progress in the app cache and thumbnail bookkeeping files', () {
    file(cache, 'thumbnails/a.jpg', age: Duration.zero);
    file(cache, 'update.apk', age: const Duration(minutes: 1));
    file(cache, 'aerofiles_unpack_1/doc.pdf', age: const Duration(hours: 2));
    file(cache, 'external_view/old.mp4');
    file(root, 'DCIM/.thumbnails/1.jpg');
    file(root, 'DCIM/.thumbnails/.nomedia');

    expect(names(CleanupCategory.appCache), {'a.jpg', 'old.mp4'});
    expect(names(CleanupCategory.thumbnails), {'1.jpg'});
  });

  test('does not follow links out of the scanned folder', () {
    file(temp.path, 'outside/keep.tmp');
    Link(p.join(root, 'link')).createSync(p.join(temp.path, 'outside'));
    Link(p.join(root, 'link.tmp')).createSync(p.join(temp.path, 'outside/keep.tmp'));
    expect(names(CleanupCategory.tempFiles), isEmpty);
  });

  test('deletes listed files and counts only what it removed', () {
    file(root, 'a.tmp');
    file(root, 'b.tmp');
    file(root, 'keep.txt');
    final files = scan()[CleanupCategory.tempFiles]!;
    File(p.join(root, 'b.tmp')).deleteSync();
    final result = StorageCleanupService.deleteSync(files);
    expect(result.freedBytes, 100);
    expect(result.deletedCount, 1);
    expect(result.failedCount, 0);
    expect(result.removedPaths, [p.join(root, 'a.tmp')]); // only what it actually deleted
    expect(File(p.join(root, 'a.tmp')).existsSync(), isFalse);
    expect(File(p.join(root, 'keep.txt')).existsSync(), isTrue);
  });

  testWidgets('cleanup screen asks before deleting and fits a phone', (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    file(root, 'a.tmp');
    final target = File(p.join(root, 'a.tmp'));

    Future<void> settle() async {
      // Real isolate and file work alternates with fake-async continuations
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(MaterialApp(home: StorageCleanupScreen(rootPath: root)));
    await settle();
    await tester.tap(find.text('Clean 100 B'));
    await settle();
    expect(find.textContaining('permanently'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle();
    expect(target.existsSync(), isTrue);

    await tester.tap(find.text('Clean 100 B'));
    await settle();
    await tester.tap(find.text('Delete'));
    await settle();
    await settle();
    expect(target.existsSync(), isFalse);
    expect(find.text('Nothing to Clean'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
  });
}

import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/local/storage_cleanup_screen.dart';
import 'package:aerofiles/services/app_update_service.dart';
import 'package:aerofiles/services/file_operation_service.dart';
import 'package:aerofiles/services/file_review_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  final now = DateTime.now();

  setUp(() => root = Directory.systemTemp.createTempSync('review_test'));
  tearDown(() => root.deleteSync(recursive: true));

  File file(String relative, {int size = 10, int days = 1}) {
    final f = File(p.join(root.path, relative))..createSync(recursive: true);
    final raf = f.openSync(mode: FileMode.write)..truncateSync(size); // Sparse: takes no real space
    raf.closeSync();
    return f..setLastModifiedSync(now.subtract(Duration(days: days)));
  }

  void folder(String relative) => Directory(p.join(root.path, relative)).createSync(recursive: true);

  Set<String> found(ReviewCategory c) => FileReviewService.scanSync(root.path, now: now)[c]!
      .map((n) => p.relative(n.path, from: root.path))
      .toSet();

  test('finds large files, old downloads and APKs, but nothing private or synced', () {
    const big = FileReviewService.largeFileBytes;
    file('Movies/film.mkv', size: big);
    file('Movies/clip.mp4', size: big - 1);
    file('.aerofiles_vault/secret', size: big);
    file('.aerofiles_trash/gone.apk', size: big, days: 200);
    file('Android/data/game/data.obb', size: big);
    file('AeroFiles Offline/NAS/film.mkv', size: big);
    file('WhatsApp/Databases/msgstore.db.crypt14', size: big);
    file('Download/old.pdf', days: 91);
    file('Download/sub/old.zip', days: 400);
    file('Download/new.pdf', days: 89);
    file('Documents/old.pdf', days: 400);
    file('Download/App.APK');

    expect(found(ReviewCategory.largeFiles), {'Movies/film.mkv'});
    expect(found(ReviewCategory.oldDownloads), {'Download/old.pdf', 'Download/sub/old.zip'});
    expect(found(ReviewCategory.apkFiles), {'Download/App.APK'});
  });

  test('lists received WhatsApp media without sent items, voice notes or backups', () {
    const media = 'Android/media/com.whatsapp/WhatsApp/Media';
    file('$media/WhatsApp Images/in.jpg');
    file('$media/WhatsApp Images/Private/in2.jpg');
    file('$media/WhatsApp Images/Sent/out.jpg');
    file('$media/WhatsApp Voice Notes/202601/note.opus');
    file('$media/.Statuses/status.jpg');
    file('Android/media/com.whatsapp/WhatsApp/Databases/msgstore.db');
    expect(found(ReviewCategory.whatsAppReceived),
        {'$media/WhatsApp Images/in.jpg', '$media/WhatsApp Images/Private/in2.jpg'});
  });

  test('lists only folders that are certainly empty, once, and not the standard ones', () {
    folder('Trip/a/b');
    folder('Movies');
    folder('Movies/Old');
    folder('DCIM/Camera');
    folder('Android/data/x');
    file('Hidden/.nomedia');
    folder('Linked');
    Link(p.join(root.path, 'Linked', 'l')).createSync(root.path);
    file('Used/deep/file.txt');
    folder('Used/empty');
    expect(found(ReviewCategory.emptyFolders), {'Trip', 'Movies/Old', 'Used/empty'});
  });

  test('a folder that got a file since the scan is kept with its file', () {
    folder('Gone/inner');
    folder('Kept/inner');
    final folders = FileReviewService.scanSync(root.path, now: now)[ReviewCategory.emptyFolders]!;
    final late = file('Kept/inner/new.txt');
    expect(FileReviewService.deleteEmptyFolders(folders), {p.join(root.path, 'Gone')});
    expect(late.existsSync(), isTrue);
    expect(Directory(p.join(root.path, 'Gone')).existsSync(), isFalse);
  });

  testWidgets('nothing is selected at first, and only chosen files are deleted', (tester) async {
    tester.view.physicalSize = const Size(360, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = file('Download/a.apk');
    final b = file('Download/b.apk');

    Future<void> settle() async {
      for (var i = 0; i < 12; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(MaterialApp(home: StorageCleanupScreen(rootPath: root.path)));
    await settle();
    expect(find.text('Storage Cleaner'), findsOneWidget);
    await tester.tap(find.text('APK Files'));
    await settle();
    expect(find.textContaining('Delete'), findsNothing);
    await tester.tap(find.descendant(
        of: find.byKey(ValueKey('review_${a.path}')), matching: find.byType(Checkbox)));
    await settle();
    await tester.tap(find.textContaining('Delete 1'));
    await settle();
    await tester.tap(find.text('Delete Forever'));
    await settle();
    await settle();
    expect(a.existsSync(), isFalse);
    expect(b.existsSync(), isTrue);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('updates open in the browser and APKs in the Files app', (tester) async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('com.aerofiles.app/storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    late BuildContext context;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: (c) {
        context = c;
        return const SizedBox();
      })),
    ));

    AppUpdateService.instance.promptUpdate(
      context,
      AppUpdateInfo(
        currentVersion: '1',
        latestVersion: '2',
        releaseTitle: '',
        releaseNotes: '',
        apkUrl: 'https://example.com/a.apk',
        apkSize: 5,
        hasUpdate: true,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'openUrl');
    expect(calls.single.arguments, {'url': 'https://example.com/a.apk'});

    calls.clear();
    final node = VfsNode(
        path: '/storage/emulated/0/Download/a.apk', name: 'a.apk', size: 1, isDirectory: false, modified: now);
    FileOperationService.instance.openFile(context, node);
    await tester.pumpAndSettle();
    expect(find.textContaining('Main Storage/Download'), findsOneWidget);
    await tester.tap(find.text('Open Files App'));
    await tester.pumpAndSettle();
    expect(calls.single.method, 'openSystemFiles');
  });
}

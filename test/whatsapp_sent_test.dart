import 'dart:io';

import 'package:aerofiles/screens/local/storage_cleanup_screen.dart';
import 'package:aerofiles/screens/local/whatsapp_sent_screen.dart';
import 'package:aerofiles/services/recycle_bin_service.dart';
import 'package:aerofiles/services/whatsapp_sent_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory temp;
  late String root;
  const media = 'Android/media/com.whatsapp/WhatsApp/Media';
  const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
  const storageChannel = MethodChannel('com.aerofiles.app/storage');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('whatsapp_test');
    root = p.join(temp.path, 'storage');
    Directory(p.join(temp.path, 'docs')).createSync();
    messenger.setMockMethodCallHandler(pathChannel, (_) async => p.join(temp.path, 'docs'));
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(pathChannel, null);
    messenger.setMockMethodCallHandler(storageChannel, null);
    temp.deleteSync(recursive: true);
  });

  File file(String relative) => File(p.join(root, relative))
    ..createSync(recursive: true)
    ..writeAsBytesSync(List.filled(100, 1));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  void usePhoneSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  test('lists only sent items, grouped by type, across WhatsApp versions and accounts', () {
    file('$media/WhatsApp Images/Sent/a.jpg');
    file('$media/WhatsApp Images/Sent/.nomedia');
    file('$media/WhatsApp Images/Sent/Private/b.jpg');
    file('$media/WhatsApp Images/received.jpg');
    file('$media/WhatsApp Video/Sent/c.mp4');
    file('$media/WhatsApp Animated Gifs/Sent/d.mp4');
    file('$media/WhatsApp Documents/Sent/e.pdf');
    file('$media/WhatsApp Documents/received.pdf');
    file('$media/WhatsApp Audio/Sent/f.mp3');
    file('$media/WhatsApp Voice Notes/202450/PTT-1.opus');
    file('Android/media/com.whatsapp/WhatsApp/accounts/1001/Media/WhatsApp Images/Sent/g.jpg');
    file('Android/media/com.whatsapp.w4b/WhatsApp Business/Media/WhatsApp Business Images/Sent/h.jpg');
    file('WhatsApp/Media/WhatsApp Images/Sent/i.jpg');

    final items = WhatsAppSentService.scanSync(root);
    Set<String> names(WhatsAppSentType t) => items[t]!.map((n) => n.name).toSet();
    expect(names(WhatsAppSentType.images), {'a.jpg', 'b.jpg', 'g.jpg', 'h.jpg', 'i.jpg'});
    expect(names(WhatsAppSentType.videos), {'c.mp4', 'd.mp4'});
    expect(names(WhatsAppSentType.documents), {'e.pdf'});
    expect(names(WhatsAppSentType.audio), {'f.mp3'});
  });

  test('moving many same-named files to the bin keeps every one and can be undone', () async {
    final files = [for (var i = 0; i < 30; i++) file('$i/same.pdf')];
    final bin = RecycleBinService();
    final moved = await bin.moveAllToTrash([for (final f in files) f.path, '$root/missing.pdf']);
    expect(moved.length, 30);
    expect(files.any((f) => f.existsSync()), isFalse);

    final reloaded = RecycleBinService();
    await reloaded.init();
    expect(reloaded.items.length, 30);

    expect(await bin.restoreRecentlyTrashed(), 30);
    expect(files.every((f) => f.existsSync()), isTrue);
  });

  testWidgets('selects and deletes only the chosen sent document', (tester) async {
    usePhoneSize(tester);
    final chosen = file('$media/WhatsApp Documents/Sent/chosen.pdf');
    final other = file('$media/WhatsApp Documents/Sent/other.pdf');

    await tester.pumpWidget(MaterialApp(home: WhatsAppSentScreen(rootPath: root)));
    await settle(tester);
    await tester.tap(find.text('chosen.pdf'));
    await settle(tester);
    await tester.tap(find.text('Delete 1 (100 B)'));
    await settle(tester);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(chosen.existsSync(), isTrue);

    await tester.tap(find.text('Delete 1 (100 B)'));
    await settle(tester);
    await tester.tap(find.text('Delete Forever'));
    await settle(tester);
    await settle(tester);
    expect(chosen.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
    expect(find.text('chosen.pdf'), findsNothing);
    await tester.pump(const Duration(seconds: 10));
  });

  testWidgets('explains and offers settings when the phone blocks cache clearing', (tester) async {
    usePhoneSize(tester);
    final calls = <String>[];
    messenger.setMockMethodCallHandler(storageChannel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'clearOtherAppsCache' => 'blocked',
        'openStorageSettings' => true,
        _ => null,
      };
    });
    Directory(root).createSync(recursive: true);
    await tester.pumpWidget(MaterialApp(home: StorageCleanupScreen(rootPath: root)));
    await settle(tester);
    await tester.scrollUntilVisible(find.text('Clear App Cache'), 100);
    await tester.pump();
    await tester.tap(find.text('Clear App Cache'));
    await settle(tester);
    await tester.tap(find.text('Open Settings'));
    await settle(tester);
    expect(calls, contains('openStorageSettings'));
  });
}

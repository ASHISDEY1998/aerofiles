import 'dart:io';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/widgets/aero_dialog.dart';
import 'package:aerofiles/widgets/aero_selection_bar.dart';
import 'package:aerofiles/widgets/file_info_sheet.dart';
import 'package:aerofiles/widgets/file_prompts.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

VfsNode _node(String name, {bool isDirectory = false, String? remote}) => VfsNode(
      path: '/storage/emulated/0/Movies/$name',
      name: name,
      size: 5 * 1024 * 1024,
      isDirectory: isDirectory,
      modified: DateTime(2026, 12, 17, 9, 5),
      remoteStorageId: remote,
    );

List<AeroAction> _actions(List<VfsNode> nodes, {bool vault = true, void Function(String)? log}) {
  VoidCallback call(String name) => () => log?.call(name);
  return fileActions(
    nodes: nodes,
    vaultEnabled: vault,
    onInfo: call('info'),
    onShare: call('share'),
    onOpenWith: call('open'),
    onUnpack: call('unpack'),
    onTrim: call('trim'),
    onMerge: call('merge'),
    onCopy: call('copy'),
    onMove: call('move'),
    onRename: call('rename'),
    onVault: call('vault'),
    onDelete: call('delete'),
  );
}

void _phone(WidgetTester tester, [Size size = const Size(360, 760)]) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Future<BuildContext> _host(WidgetTester tester) async {
  late BuildContext context;
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: Builder(builder: (c) {
      context = c;
      return const SizedBox.expand();
    })),
  ));
  return context;
}

void main() {
  const channel = MethodChannel('com.aerofiles.app/video_editor');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await SettingsService.instance.init();
    await SettingsService.instance.setDeleteBehavior(DeleteBehavior.ask);
  });

  test('every popup uses the shared design', () {
    final old = RegExp(
      r'CupertinoAlertDialog|CupertinoDialogAction|CupertinoActionSheet|PopupMenuButton|\bAlertDialog\(|showSnackBar',
    );
    final offenders = [
      for (final file in Directory('lib').listSync(recursive: true).whereType<File>())
        if (file.path.endsWith('.dart') && old.hasMatch(file.readAsStringSync())) file.path,
    ];
    expect(offenders, isEmpty);
  });

  test('actions follow what is selected', () {
    List<String> labels(List<VfsNode> nodes) => _actions(nodes).map((a) => a.label).toList();
    expect(labels([_node('a.mp4')]),
        ['Info', 'Trim', 'Copy', 'Move', 'Share', 'Rename', 'Open with', 'Vault', 'Delete']);
    expect(labels([_node('a.mp4'), _node('b.mkv')]),
        ['Info', 'Merge', 'Copy', 'Move', 'Share', 'Vault', 'Delete']);
    expect(labels([_node('a.zip')]), contains('Unpack'));
    expect(labels([_node('a.mp4'), _node('b.jpg')]), isNot(contains('Merge')));
    expect(labels([_node('Trip', isDirectory: true)]), ['Info', 'Copy', 'Move', 'Share', 'Rename', 'Delete']);
    expect(_actions([]).every((a) => !a.enabled), isTrue);
  });

  testWidgets('on a phone every action stays reachable, with Info and Delete always visible', (tester) async {
    _phone(tester);
    final done = <String>[];
    final actions = _actions([_node('a.mp4')], log: done.add);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(bottomNavigationBar: AeroSelectionBar(title: '1 selected', actions: actions)),
    ));
    expect(tester.takeException(), isNull);
    for (final label in ['Info', 'Trim', 'Delete', 'More']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    for (final action in actions) {
      if (find.text(action.label).evaluate().isNotEmpty) {
        await tester.tap(find.text(action.label));
      } else {
        await tester.tap(find.text('More'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(action.menuLabel));
      }
      await tester.pumpAndSettle();
    }
    expect(done, ['info', 'trim', 'copy', 'move', 'share', 'rename', 'open', 'vault', 'delete']);
  });

  testWidgets('selecting a video and tapping Info shows its details', (tester) async {
    _phone(tester);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getMediaDetails');
      return {
        'durationMs': 3725000, 'width': 1920, 'height': 1080, 'rotation': 90, 'bitrate': 8200000, //
        'frameRate': 29.97, 'videoMime': 'video/hevc', 'audioMime': 'audio/mp4a-latm', 'channels': 2,
        'sampleRate': 48000,
      };
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final context = await _host(tester);
    showNodeInfo(context, [_node('a.mp4')]);
    await tester.pumpAndSettle();
    for (final text in [
      '1:02:05', '1080 × 1920', '29.97 fps', 'H.265 (HEVC)', 'AAC, Stereo, 48 kHz', '8.2 Mbps', 'MP4', //
      '5.0 MB (5,242,880 bytes)', '17 Dec 2026, 09:05', '/storage/emulated/0/Movies/a.mp4',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('MP4'), findsNothing);
  });

  testWidgets('info explains what it cannot tell', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => <String, Object?>{});
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final context = await _host(tester);
    showNodeInfo(context, [_node('a.mp4', remote: 'nas')]);
    await tester.pumpAndSettle();
    expect(find.textContaining('Copy the file to your phone'), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    showNodeInfo(context, [_node('a.rmvb')]);
    await tester.pumpAndSettle();
    expect(find.textContaining("can't read the details"), findsOneWidget);
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();

    showNodeInfo(context, [_node('a.mp4'), _node('b.mp4'), _node('Trip', isDirectory: true)]);
    await tester.pumpAndSettle();
    expect(find.text('10.0 MB (10,485,760 bytes)'), findsOneWidget);
    expect(find.text('Files size'), findsOneWidget);
  });

  testWidgets('rename keeps the extension and refuses names that would move the file', (tester) async {
    final context = await _host(tester);
    String? result;
    var finished = false;
    void ask() => askRename(context, _node('a.b.mp4')).then((name) {
          result = name;
          finished = true;
        });
    ask();
    await tester.pumpAndSettle();
    final field = tester.widget<CupertinoTextField>(find.byType(CupertinoTextField));
    expect(field.controller!.selection.textInside(field.controller!.text), 'a.b');

    await tester.enterText(find.byType(CupertinoTextField), '../secret.mp4');
    await tester.pump();
    expect(find.textContaining("can't contain"), findsOneWidget);
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(finished, isFalse);

    await tester.enterText(find.byType(CupertinoTextField), ' new.mp4 ');
    await tester.pump();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(result, 'new.mp4');

    finished = false;
    ask();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();
    expect(finished, isTrue);
    expect(result, isNull);
  });

  testWidgets('delete asks, remembers the choice, and is always final on a network drive', (tester) async {
    final context = await _host(tester);
    final nodes = [_node('a.mp4')];
    Object? result = 'none';
    Future<void> ask({bool isNetwork = false}) async {
      result = 'none';
      askHowToDelete(context, nodes, isNetwork: isNetwork).then((v) => result = v);
      await tester.pumpAndSettle();
    }

    await ask();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(result, isNull);

    await ask();
    await tester.tap(find.text('Delete Permanently'));
    await tester.pump();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(result, isFalse);
    expect(SettingsService.instance.deleteBehavior, DeleteBehavior.ask);

    await ask();
    await tester.tap(find.text('Make this the default choice'));
    await tester.tap(find.text('Move to Bin'));
    await tester.pumpAndSettle();
    expect(result, isTrue);
    expect(SettingsService.instance.deleteBehavior, DeleteBehavior.recycleBin);

    await ask();
    expect(result, isTrue);
    await ask(isNetwork: true);
    expect(result, 'none');
    await tester.tap(find.text('Delete Permanently'));
    await tester.pumpAndSettle();
    expect(result, isFalse);
  });

  testWidgets('dialogs and menus fit small screens, big text and the keyboard', (tester) async {
    _phone(tester, const Size(320, 480));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final context = await _host(tester);

    askRename(context, _node('a.mp4'));
    await tester.pumpAndSettle();
    tester.view.viewInsets = const FakeViewPadding(bottom: 220);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getBottomLeft(find.byType(AeroDialogAction).last).dy, lessThanOrEqualTo(260));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    showActionMenu(context, title: 'a.mp4', actions: _actions([_node('a.mp4')]));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.scrollUntilVisible(find.text('Delete'), 100);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('renaming from the selection bar renames the file on disk', (tester) async {
    final dir = Directory.systemTemp.createTempSync('std_ui');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/old.mp4').writeAsStringSync('x');
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.pumpWidget(MaterialApp(
      home: DirectoryBrowserScreen(vfs: LocalVfs(), initialPath: dir.path, title: 'Test'),
    ));
    await settle();
    await tester.tap(find.byIcon(CupertinoIcons.ellipsis).first);
    await settle();
    expect(find.text('Video Info'), findsOneWidget);
    await tester.tap(find.text('Rename'));
    await settle();
    await tester.enterText(find.byType(CupertinoTextField).last, 'new.mp4');
    await tester.pump();
    await tester.tap(find.text('Rename'));
    await settle();
    expect(File('${dir.path}/new.mp4').existsSync(), isTrue);
    expect(find.text('new.mp4'), findsOneWidget);
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/screens/network/network_tab.dart';
import 'package:aerofiles/services/network/aerolink_service.dart';
import 'package:aerofiles/services/media/media_player_service.dart';
import 'package:aerofiles/services/network/server_route.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Local extends LocalVfs {
  _Local(this._root);
  final String _root;
  @override
  String get rootPath => _root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.aerofiles.app/storage');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  final server = NetworkConnection(
    id: 'zima',
    name: 'ZimaOS',
    protocol: ProtocolType.smb,
    host: '192.168.1.41',
    port: 445,
    lastConnected: DateTime(2026),
    remoteHost: '100.116.124.56',
  );

  // What answers right now, and what Tailscale was asked to do
  late Set<String> reachable;
  late List<String> calls;
  late bool installed;
  Duration? offAfter;

  setUp(() {
    reachable = {};
    calls = [];
    installed = true;
    ServerRoute.probe = (host, port) async => reachable.contains(host) ? 5 : null;
    ServerRoute.tailscaleWait = const Duration(milliseconds: 300);
    ServerRoute.retryEvery = const Duration(milliseconds: 10);
    offAfter = const Duration(milliseconds: 20);
    ServerRoute.offDelay = () => offAfter;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      if (call.method == 'tailscaleInstalled') return installed;
      if (call.method == 'tailscaleConnect') {
        reachable.add(server.remoteHost); // The tailnet comes up
        return true;
      }
      if (call.method == 'tailscaleDisconnect') return true;
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  group('a server with a remote address', () {
    test('keeps its home address when saved, also while it goes through Tailscale', () {
      final away = server.viaRemote;
      expect(away.host, '100.116.124.56');
      expect(away.isRemoteRoute, isTrue);
      expect(away.toJson()['host'], '192.168.1.41');
      expect(away.trusting(['abc']).host, '100.116.124.56');
      final saved = NetworkConnection.fromJson(jsonDecode(jsonEncode(away.toJson())) as Map<String, dynamic>);
      expect((saved.host, saved.remoteHost, saved.isRemoteRoute), ('192.168.1.41', '100.116.124.56', false));
      expect(server.copyWithoutRemote.hasRemote, isFalse);
    });

    test('is opened at home without Tailscale', () async {
      reachable = {'192.168.1.41'};
      final route = await ServerRoute.reach(server);
      expect(route.connection!.host, '192.168.1.41');
      expect(calls, isNot(contains('tailscaleConnect')));
    });

    test('uses Tailscale when it is already on', () async {
      reachable = {'100.116.124.56'};
      final route = await ServerRoute.reach(server);
      expect(route.connection!.host, '100.116.124.56');
      expect(calls, isNot(contains('tailscaleConnect')));
      expect(ServerRoute.startedTailscale, isFalse);
    });

    test('switches Tailscale on when away, and off again after use', () async {
      final status = <String>[];
      final route = await ServerRoute.reach(server, onStatus: status.add);
      expect(route.connection!.host, '100.116.124.56');
      expect(calls, contains('tailscaleConnect'));
      expect(status.first, 'Turning on Tailscale…');
      expect(ServerRoute.startedTailscale, isTrue);

      // While the app is open it stays on, whatever time passes
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, isNot(contains('tailscaleDisconnect')));

      // Leaving the app and coming back before the time is up keeps it on
      ServerRoute.appLeft();
      ServerRoute.appReturned();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, isNot(contains('tailscaleDisconnect')));

      // Music from the server playing in the background keeps it on too
      MediaPlayerService.playingNow.value = 1;
      ServerRoute.appLeft();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, isNot(contains('tailscaleDisconnect')));
      MediaPlayerService.playingNow.value = 0; // It stopped
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, contains('tailscaleDisconnect'));
      expect(ServerRoute.startedTailscale, isFalse);
    });

    test('"Never" keeps Tailscale on, also when the app closes', () async {
      offAfter = null;
      await ServerRoute.reach(server);
      expect(ServerRoute.startedTailscale, isTrue);
      ServerRoute.appLeft();
      ServerRoute.appClosing();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, isNot(contains('tailscaleDisconnect')));

      // With a time set, closing the app switches it off right away
      offAfter = const Duration(hours: 1);
      ServerRoute.appClosing();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(calls, contains('tailscaleDisconnect'));
    });

    test('says what is missing when it cannot be reached', () async {
      installed = false;
      expect((await ServerRoute.reach(server)).problem, RouteProblem.noTailscale);
      installed = true;
      messenger.setMockMethodCallHandler(channel, (call) async => call.method == 'tailscaleInstalled' ? true : true);
      expect((await ServerRoute.reach(server)).problem, RouteProblem.unreachable);
      ServerRoute.appClosing();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
  });

  test('a server without a remote address is left as it is', () async {
    final plain = NetworkConnection(
      id: 'p',
      name: 'P',
      protocol: ProtocolType.smb,
      host: '10.0.0.2',
      port: 445,
      lastConnected: DateTime(2026),
    );
    expect((await ServerRoute.reach(plain)).connection, same(plain));
    expect(calls, isEmpty);
  });

  testWidgets('the list shows when a server is away, or reached through Tailscale', (tester) async {
    final temp = Directory.systemTemp.createTempSync('route_tab');
    addTearDown(() => temp.deleteSync(recursive: true));
    SharedPreferences.setMockInitialValues({'saved_network_connections': jsonEncode([server.toJson()])});
    await SettingsService.instance.init();
    addTearDown(() => SettingsService.instance.removeConnection(server.id));
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final answers = <String, int?>{};
    await tester.pumpWidget(MaterialApp(
      home: NetworkTab(
        localVfs: _Local(temp.path),
        pingInterval: const Duration(milliseconds: 250),
        probeHost: (host, port) async => answers[host],
      ),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.text('Away • tap to connect • '), findsOneWidget);

    answers['100.116.124.56'] = 40;
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    expect(find.text('Online via Tailscale • '), findsOneWidget);
    expect(find.textContaining('100.116.124.56:445'), findsOneWidget);

    answers['192.168.1.41'] = 3;
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    expect(find.text('Online • '), findsOneWidget);
    expect(find.textContaining('192.168.1.41:445'), findsOneWidget);
    AeroLinkService.instance.dispose();
  });
}

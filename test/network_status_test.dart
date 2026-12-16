import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/screens/network/network_tab.dart';
import 'package:aerofiles/services/network/aerolink_service.dart';
import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _TestLocalVfs extends LocalVfs {
  _TestLocalVfs(this._root);

  final String _root;

  @override
  String get rootPath => _root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late _TestLocalVfs localVfs;

  final lanConn = NetworkConnection(
    id: 'lan_1',
    name: 'Home server LAN',
    protocol: ProtocolType.smb,
    host: '192.168.1.41',
    port: 445,
    lastConnected: DateTime(2026),
  );

  final remoteConn = NetworkConnection(
    id: 'remote_1',
    name: 'Remote HomeServer',
    protocol: ProtocolType.smb,
    host: '100.116.124.56',
    port: 445,
    lastConnected: DateTime(2026),
  );

  setUp(() async {
    tempRoot = Directory.systemTemp.createTempSync('net_status_test');
    localVfs = _TestLocalVfs(tempRoot.path);
    SharedPreferences.setMockInitialValues({
      'saved_network_connections': jsonEncode([lanConn.toJson(), remoteConn.toJson()]),
    });
    await SettingsService.instance.init();
    await SettingsService.instance.saveConnection(lanConn);
    await SettingsService.instance.saveConnection(remoteConn);
  });

  tearDown(() async {
    AeroLinkService.instance.dispose();
    await SettingsService.instance.removeConnection(lanConn.id);
    await SettingsService.instance.removeConnection(remoteConn.id);
    tempRoot.deleteSync(recursive: true);
  });

  testWidgets('tracks Online/Offline status in real time without Checking flicker', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final statusByHost = <String, int?>{
      '192.168.1.41': 18,
      '100.116.124.56': null,
    };

    await tester.pumpWidget(
      MaterialApp(
        home: NetworkTab(
          localVfs: localVfs,
          pingInterval: const Duration(milliseconds: 250),
          probeHost: (host, port) async => statusByHost[host],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('18ms'), findsOneWidget);
    expect(find.text('Online • '), findsOneWidget);
    expect(find.text('Offline • '), findsOneWidget);

    // Flip LAN offline and Remote online -> next periodic poll updates live without Checking flicker
    statusByHost['192.168.1.41'] = null;
    statusByHost['100.116.124.56'] = 42;

    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();

    expect(find.text('Checking • '), findsNothing);
    expect(find.text('42ms'), findsOneWidget);
    expect(find.text('18ms'), findsNothing);
    expect(find.text('Online • '), findsOneWidget);
    expect(find.text('Offline • '), findsOneWidget);
    AeroLinkService.instance.dispose();
  });

  testWidgets('pauses pings when inactive and immediately refreshes when returning active or resumed', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    int probeCount = 0;
    int? remoteLatency;

    Widget buildTab({required bool active}) => MaterialApp(
          home: NetworkTab(
            localVfs: localVfs,
            isActive: active,
            pingInterval: const Duration(milliseconds: 200),
            probeHost: (host, port) async {
              probeCount++;
              return host == '192.168.1.41' ? 10 : remoteLatency;
            },
          ),
        );

    await tester.pumpWidget(buildTab(active: false));
    await tester.pump(const Duration(milliseconds: 450));
    expect(probeCount, 0);

    // Switching to Network tab triggers an immediate probe
    remoteLatency = 35;
    await tester.pumpWidget(buildTab(active: true));
    await tester.pump();
    await tester.pump();
    expect(probeCount, 2);
    expect(find.text('35ms'), findsOneWidget);

    // Backgrounding pauses timer, resuming immediately re-probes
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final countWhilePaused = probeCount;
    await tester.pump(const Duration(milliseconds: 450));
    expect(probeCount, countWhilePaused);

    remoteLatency = null;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    await tester.pump();
    expect(probeCount, greaterThan(countWhilePaused));
    expect(find.text('35ms'), findsNothing);
    expect(find.text('Offline • '), findsOneWidget);
    AeroLinkService.instance.dispose();
  });

  testWidgets('fast online server updates before slow offline server times out', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final slowOffline = Completer<int?>();

    await tester.pumpWidget(
      MaterialApp(
        home: NetworkTab(
          localVfs: localVfs,
          pingInterval: const Duration(seconds: 30),
          probeHost: (host, port) {
            if (host == '192.168.1.41') return Future.value(15);
            return slowOffline.future;
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    // Fast server is already Online while slow server is still Checking
    expect(find.text('15ms'), findsOneWidget);
    expect(find.text('Online • '), findsOneWidget);
    expect(find.text('Checking • '), findsOneWidget);

    slowOffline.complete(null);
    await tester.pump();
    await tester.pump();
    expect(find.text('Offline • '), findsOneWidget);
    AeroLinkService.instance.dispose();
  });
}

import 'dart:io';

import 'package:aerofiles/models/network_connection.dart';
import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/background_transfer_service.dart';
import 'package:aerofiles/services/transfer_manager_service.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/smb_vfs.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// SMB share whose downloads fail [failures] times before they work.
class _FakeSmb extends SmbVfs {
  _FakeSmb(int port, {this.failures = 0})
      : super(NetworkConnection(
          id: 'fake_$port',
          name: 'NAS',
          protocol: ProtocolType.smb,
          host: '127.0.0.1',
          port: port,
          path: '/share',
          lastConnected: DateTime(2026),
        ));

  int failures;
  int resets = 0;
  final downloads = <String>[];

  @override
  void resetConnection() => resets++;

  @override
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    downloads.add(remotePath);
    if (failures > 0) {
      failures--;
      return false;
    }
    await localFile.writeAsString('data');
    onProgress?.call(4, 4);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final mgr = TransferManagerService.instance;
  final calls = <MethodCall>[];
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('bg_transfer');
    calls.clear();
    mgr.tasks.value = [];
    BackgroundTransferService.enabled = true;
    messenger.setMockMethodCallHandler(BackgroundTransferService.channel, (call) async {
      calls.add(call);
      return null;
    });
  });
  tearDown(() {
    mgr.cancelAll();
    mgr.tasks.value = [];
    BackgroundTransferService.enabled = false;
    messenger.setMockMethodCallHandler(BackgroundTransferService.channel, null);
    temp.deleteSync(recursive: true);
  });

  Future<void> download(SmbVfs source, String name) => mgr.startTransfer(
        items: [
          VfsNode(path: 'share/$name', name: name, size: 4, isDirectory: false, modified: DateTime(2026)),
        ],
        targetDirPath: temp.path,
        targetVfs: LocalVfs(),
        sourceVfs: source,
        isMove: false,
      );

  Future<void> waitFor(bool Function() done) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > const Duration(seconds: 12)) fail('Timed out');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<int> closedPort() async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    final port = server.port;
    await server.close();
    return port;
  }

  test('runs in the background until the queue is done, then reports the result', () async {
    await download(_FakeSmb(await closedPort()), 'a.txt');
    await waitFor(() => calls.any((c) => c.method == 'stop'));
    expect(calls.first.method, 'update');
    expect(calls.last.arguments['title'], 'Transfer complete');
    expect(calls.last.arguments['content'], '1 file transferred');
  });

  test('each queued transfer uses its own server', () async {
    final first = _FakeSmb(await closedPort());
    final second = _FakeSmb(await closedPort());
    await Future.wait([download(first, 'a.txt'), download(second, 'b.txt')]);
    await waitFor(() => mgr.tasks.value.every((t) => t.status == TransferStatus.completed));
    expect(first.downloads, ['share/a.txt']);
    expect(second.downloads, ['share/b.txt']);
  });

  test('waits in the background when the server is gone and resumes by itself', () async {
    final port = await closedPort();
    final smb = _FakeSmb(port, failures: 1);
    await download(smb, 'a.txt');
    await waitFor(() => calls.any((c) => c.arguments?['waiting'] == true));
    expect(mgr.tasks.value.single.status, TransferStatus.paused);
    expect(smb.resets, 1);
    expect(calls.any((c) => c.method == 'stop'), isFalse);

    final server = await ServerSocket.bind('127.0.0.1', port);
    addTearDown(server.close);
    await waitFor(() => mgr.tasks.value.single.status == TransferStatus.completed);
    await waitFor(() => calls.last.method == 'stop');
    expect(File(p.join(temp.path, 'a.txt')).existsSync(), isTrue);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('reconnects and retries once after a short drop, then gives up', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final flaky = _FakeSmb(server.port, failures: 1);
    await download(flaky, 'a.txt');
    await waitFor(() => mgr.tasks.value.single.status == TransferStatus.completed);
    expect(flaky.downloads.length, 2);

    mgr.tasks.value = [];
    final broken = _FakeSmb(server.port, failures: 99);
    await download(broken, 'b.txt');
    await waitFor(() => mgr.tasks.value.single.status == TransferStatus.failed);
    expect(broken.downloads.length, 2);
  });

  test('cancelling ends background mode', () async {
    await download(_FakeSmb(await closedPort(), failures: 99), 'a.txt');
    await waitFor(() => calls.any((c) => c.arguments?['waiting'] == true));
    mgr.cancelAll();
    await waitFor(() => calls.last.method == 'stop');
    expect(mgr.hasNetworkError.value, isFalse);
  });
}

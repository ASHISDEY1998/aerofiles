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
  _FakeSmb(int port, {this.failures = 0, this.text = 'data'})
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
  final String text;
  int resets = 0;
  final downloads = <String>[];

  @override
  void resetConnection() => resets++;

  @override
  Future<int?> remoteFileSize(String path) async => 4;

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
      lastTransferError = const SocketException('Connection reset');
      return false;
    }
    await localFile.writeAsString(text);
    onProgress?.call(4, 4);
    return true;
  }
}

/// SMB share that receives [arrives] bytes of an upload and then answers with success or an error.
class _FakeUpload extends SmbVfs {
  _FakeUpload(int port, {required this.arrives, this.reportsError = false})
      : super(NetworkConnection(
          id: 'up_$port',
          name: 'NAS',
          protocol: ProtocolType.smb,
          host: '127.0.0.1',
          port: port,
          path: '/share',
          lastConnected: DateTime(2026),
        ));

  final int arrives;
  final bool reportsError;
  int uploads = 0;
  int? onServer;

  @override
  void resetConnection() {}

  @override
  Future<int?> remoteFileSize(String path) async => onServer;

  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    uploads++;
    final total = await localFile.length();
    onProgress?.call(total, total);
    onServer = arrives;
    lastTransferError = reportsError ? Exception('500 after saving') : null;
    return !reportsError;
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

  Future<(File, TransferTask)> moveToServer(_FakeUpload target) async {
    final file = File(p.join(temp.path, 'movie.mkv'))..writeAsStringSync('12345678');
    await mgr.startTransfer(
      items: [
        VfsNode(path: file.path, name: 'movie.mkv', size: 8, isDirectory: false, modified: DateTime(2026)),
      ],
      targetDirPath: 'share',
      targetVfs: target,
      sourceVfs: LocalVfs(),
      isMove: true,
    );
    final task = mgr.tasks.value.single;
    await waitFor(() => !task.isActive);
    return (file, task);
  }

  test('a move that arrived complete is not sent again when the server reports an error', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final target = _FakeUpload(server.port, arrives: 8, reportsError: true);
    final (_, task) = await moveToServer(target);
    expect(task.status, TransferStatus.completed);
    expect(target.uploads, 1);
  });

  test('a move that fails at the end is not sent again and keeps the original', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final target = _FakeUpload(server.port, arrives: 3, reportsError: true);
    final (file, task) = await moveToServer(target);
    expect(task.status, TransferStatus.failed);
    expect(task.errorMessage, contains('500 after saving'));
    expect(target.uploads, 1);
    expect(file.existsSync(), isTrue);
  });

  test('a move keeps the original when the copy is shorter', () async {
    final target = _FakeUpload(await closedPort(), arrives: 3);
    final (file, task) = await moveToServer(target);
    expect(task.status, TransferStatus.failed);
    expect(target.uploads, 1);
    expect(file.existsSync(), isTrue);
  });

  test('a download that stops early is not reported as complete', () async {
    final smb = _FakeSmb(await closedPort(), text: 'da');
    await download(smb, 'a.txt');
    await waitFor(() => !mgr.tasks.value.single.isActive);
    expect(mgr.tasks.value.single.status, TransferStatus.failed);
    expect(mgr.tasks.value.single.errorMessage, 'The copy is incomplete');
    expect(smb.downloads.length, 1);
  });

  test('cancelling ends background mode', () async {
    await download(_FakeSmb(await closedPort(), failures: 99), 'a.txt');
    await waitFor(() => calls.any((c) => c.arguments?['waiting'] == true));
    mgr.cancelAll();
    await waitFor(() => calls.last.method == 'stop');
    expect(mgr.hasNetworkError.value, isFalse);
  });
}

import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:aerofiles/models/vfs_node.dart';
import 'package:aerofiles/services/security/encrypted_folder_crypto.dart';
import 'package:aerofiles/services/security/encrypted_folder_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// A minimal drive backed by a real temp directory, standing in for an SMB/SFTP server.
class FakeDrive with NetworkTransfers implements VfsProvider {
  FakeDrive(this.base);
  final Directory base;

  @override
  String get providerId => 'fake';
  @override
  String get displayName => 'Fake';
  @override
  String get rootPath => '';

  String _abs(String path) => path.isEmpty ? base.path : p.join(base.path, path);

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    final dir = Directory(_abs(path));
    if (!dir.existsSync()) return [];
    return dir.listSync().map((e) {
      final st = e.statSync();
      return VfsNode(
        path: path.isEmpty ? p.basename(e.path) : p.join(path, p.basename(e.path)),
        name: p.basename(e.path),
        size: st.type == FileSystemEntityType.file ? st.size : 0,
        isDirectory: e is Directory,
        modified: st.modified,
        remoteStorageId: 'fake',
      );
    }).toList();
  }

  @override
  Future<VfsNode?> getMetadata(String path) async {
    final f = File(_abs(path));
    final d = Directory(_abs(path));
    if (f.existsSync()) {
      final st = f.statSync();
      return VfsNode(path: path, name: p.basename(path), size: st.size, isDirectory: false, modified: st.modified);
    }
    if (d.existsSync()) {
      return VfsNode(path: path, name: p.basename(path), size: 0, isDirectory: true, modified: d.statSync().modified);
    }
    return null;
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) async {
    Directory(p.join(_abs(parentPath), dirName)).createSync(recursive: true);
    return true;
  }

  @override
  Future<bool> rename(String path, String newName) async {
    final target = p.join(p.dirname(_abs(path)), newName);
    final f = File(_abs(path));
    if (f.existsSync()) {
      f.renameSync(target);
      return true;
    }
    final d = Directory(_abs(path));
    if (d.existsSync()) {
      d.renameSync(target);
      return true;
    }
    return false;
  }

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    final f = File(_abs(path));
    if (f.existsSync()) {
      f.deleteSync();
      return true;
    }
    final d = Directory(_abs(path));
    if (d.existsSync()) {
      d.deleteSync(recursive: true);
      return true;
    }
    return false;
  }

  @override
  Future<bool> copy(String s, String d, {void Function(double)? onProgress}) async {
    File(_abs(s)).copySync(_abs(d));
    return true;
  }

  @override
  Future<bool> move(String s, String d, {void Function(double)? onProgress}) async {
    File(_abs(s)).renameSync(_abs(d));
    return true;
  }

  @override
  Future<String> getPlaybackUri(String path) async => _abs(path);

  @override
  Future<int?> remoteFileSize(String path) async {
    final f = File(_abs(path));
    return f.existsSync() ? f.lengthSync() : null;
  }

  @override
  Future<bool> writeLocalFile(String remotePath, File localFile,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    final dest = File(_abs(remotePath));
    dest.parent.createSync(recursive: true);
    localFile.copySync(dest.path);
    return true;
  }

  @override
  Future<bool> readToLocalFile(String remotePath, File localFile,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    final src = File(_abs(remotePath));
    if (!src.existsSync()) return false;
    src.copySync(localFile.path);
    return true;
  }
}

/// A drive that accepts a write and reports success but persists one byte short,
/// standing in for a server that drops part of an upload (disk full, flaky share).
class TruncatingDrive extends FakeDrive {
  TruncatingDrive(super.base);

  @override
  Future<bool> writeLocalFile(String remotePath, File localFile,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    final dest = File(_abs(remotePath));
    dest.parent.createSync(recursive: true);
    final bytes = localFile.readAsBytesSync();
    dest.writeAsBytesSync(bytes.sublist(0, bytes.length - 1));
    return true;
  }
}

void main() {
  late Directory root; // the "server" storage
  late Directory work; // local scratch
  late EncryptedFolderVfs vfs;
  late FakeDrive drive;

  setUp(() async {
    root = Directory.systemTemp.createTempSync('encvfs_srv');
    work = Directory.systemTemp.createTempSync('encvfs_wrk');
    drive = FakeDrive(root);
    final folder = await EncryptedFolderCrypto.create('folder-pass');
    vfs = EncryptedFolderVfs(inner: drive, innerRoot: '', keys: folder.keys, label: 'Vault');
  });

  tearDown(() {
    root.deleteSync(recursive: true);
    work.deleteSync(recursive: true);
  });

  File localWith(String name, List<int> bytes) => File(p.join(work.path, name))..writeAsBytesSync(bytes);

  test('a file written through the vault is scrambled on the server but reads back plain', () async {
    final rnd = Random(3);
    final plain = Uint8List.fromList(List.generate(200000, (_) => rnd.nextInt(256)));
    final src = localWith('report.pdf', plain);

    expect(await vfs.writeLocalFile('/report.pdf', src), isTrue);

    // On the "server", the name and bytes are both scrambled.
    final serverEntries = root.listSync();
    expect(serverEntries.length, 1);
    final storedName = p.basename(serverEntries.first.path);
    expect(storedName, isNot(equals('report.pdf')));
    final storedBytes = File(serverEntries.first.path).readAsBytesSync();
    expect(storedBytes.length, plain.length + 48); // IV + MAC overhead
    expect(storedBytes.sublist(16, 36), isNot(equals(plain.sublist(0, 20))));

    // Through the vault, the listing shows the real name and plaintext size.
    final listing = await vfs.listDirectory('');
    expect(listing.map((n) => n.name), ['report.pdf']);
    expect(listing.first.size, plain.length);

    // And it reads back byte-for-byte.
    final out = File(p.join(work.path, 'out.pdf'));
    expect(await vfs.readToLocalFile('/report.pdf', out), isTrue);
    expect(out.readAsBytesSync(), equals(plain));
  });

  test('subfolders, rename and delete all work through the vault', () async {
    expect(await vfs.createDirectory('', 'docs'), isTrue);
    final src = localWith('a.txt', List.generate(1000, (i) => i % 256));
    expect(await vfs.writeLocalFile('/docs/a.txt', src), isTrue);

    var docs = await vfs.listDirectory('/docs');
    expect(docs.map((n) => n.name), ['a.txt']);

    // The subfolder's name on the server is scrambled too.
    final serverTop = root.listSync().map((e) => p.basename(e.path)).toList();
    expect(serverTop, isNot(contains('docs')));

    expect(await vfs.rename('/docs/a.txt', 'b.txt'), isTrue);
    docs = await vfs.listDirectory('/docs');
    expect(docs.map((n) => n.name), ['b.txt']);

    expect(await vfs.delete('/docs/b.txt'), isTrue);
    expect(await vfs.listDirectory('/docs'), isEmpty);
  });

  test('a wrong-key vault cannot read another vault’s files (listing hides them)', () async {
    final src = localWith('secret.txt', List.generate(500, (i) => i));
    await vfs.writeLocalFile('/secret.txt', src);

    final otherFolder = await EncryptedFolderCrypto.create('different');
    final otherVfs = EncryptedFolderVfs(inner: drive, innerRoot: '', keys: otherFolder.keys);
    expect(await otherVfs.listDirectory(''), isEmpty, reason: 'foreign names are not ours, so hidden');
    expect(otherVfs.lastForeignCount, 1, reason: 'but the hidden foreign file is counted for the UI');
  });

  test('encryptExistingFiles encrypts plaintext files already on the drive, in place', () async {
    // A plaintext file dropped straight onto the "server" (e.g. saved before encryption).
    final plain = Uint8List.fromList(List.generate(30000, (i) => (i * 13) % 256));
    File(p.join(root.path, 'clip.mp4')).writeAsBytesSync(plain);

    // It is foreign → hidden but counted.
    expect(await vfs.listDirectory(''), isEmpty);
    expect(vfs.lastForeignCount, 1);

    final n = await vfs.encryptExistingFiles();
    expect(n, 1);

    // Now it is a normal, decryptable entry; the plaintext name is gone from the drive.
    final listing = await vfs.listDirectory('');
    expect(listing.map((e) => e.name), ['clip.mp4']);
    expect(vfs.lastForeignCount, 0);
    expect(File(p.join(root.path, 'clip.mp4')).existsSync(), isFalse);

    // Reads back byte-for-byte.
    final out = File(p.join(work.path, 'clip_out.mp4'));
    expect(await vfs.readToLocalFile('/clip.mp4', out), isTrue);
    expect(out.readAsBytesSync(), equals(plain));
  });

  test('encryptExistingFiles keeps the plaintext original if the encrypted copy lands short', () async {
    final badDrive = TruncatingDrive(root);
    final folder = await EncryptedFolderCrypto.create('pass2');
    final badVfs = EncryptedFolderVfs(inner: badDrive, innerRoot: '', keys: folder.keys);

    final plain = Uint8List.fromList(List.generate(5000, (i) => (i * 7) % 256));
    File(p.join(root.path, 'important.mp4')).writeAsBytesSync(plain);

    final n = await badVfs.encryptExistingFiles();
    expect(n, 0, reason: 'a short write must not count as encrypted');
    // The original must still be on the drive, intact — not deleted after a bad write.
    expect(File(p.join(root.path, 'important.mp4')).existsSync(), isTrue);
    expect(File(p.join(root.path, 'important.mp4')).readAsBytesSync(), equals(plain));
  });

  test('getPlaybackUri returns a decrypted temp file', () async {
    final plain = List.generate(2048, (i) => (i * 7) % 256);
    await vfs.writeLocalFile('/clip.bin', localWith('clip.bin', plain));
    final uri = await vfs.getPlaybackUri('/clip.bin');
    expect(File(uri).readAsBytesSync(), equals(plain));
  });
}

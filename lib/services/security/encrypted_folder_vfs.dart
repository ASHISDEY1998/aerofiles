import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/vfs_node.dart';
import '../vfs/local_vfs.dart';
import '../vfs/remote_files.dart';
import '../vfs/vfs_provider.dart';
import 'encrypted_folder_crypto.dart';

/// Presents an encrypted folder as if it were a normal folder, wrapping the real drive it lives on
/// (SMB/SFTP/WebDAV/AeroLink/local). The browser, transfer queue and player see plain names and
/// plain files; everything is encrypted on its way to the server and decrypted on its way back, so
/// the server only ever stores scrambled data.
///
/// Cleartext paths are relative to the folder root (e.g. `/holiday/beach.jpg`). Each segment is
/// encrypted deterministically, so a path maps to its scrambled location on the server with no lookup.
class EncryptedFolderVfs with NetworkTransfers implements VfsProvider {
  EncryptedFolderVfs({
    required this.inner,
    required this.innerRoot,
    required this.keys,
    String? label,
    this.isDecoy = false,
  })  : _label = label ?? 'Encrypted',
        providerId = 'enc:${inner.providerId}:${innerRoot.hashCode.toUnsigned(32).toRadixString(16)}'
            '${isDecoy ? ':decoy' : ''}' {
    RemoteFiles.instance.register(this);
  }

  /// The real drive the encrypted folder sits on.
  final VfsProvider inner;

  /// The encrypted folder's path in [inner]'s own namespace.
  final String innerRoot;

  final EncryptedFolderKeys keys;
  final String _label;

  /// A decoy view, opened with the decoy password: an empty, separate space. It must never hint that
  /// real (foreign-to-it) files exist, so the foreign count is always reported as zero here.
  final bool isDecoy;

  /// Overhead each encrypted file adds on the server: 16-byte IV + 32-byte HMAC.
  static const _overhead = 16 + 32;

  /// Number of non-encrypted ("foreign") files in the folder listed most recently — files that were
  /// here before encryption, or written by something that bypassed the vault. They are hidden from
  /// the normal listing because they cannot be decrypted; this lets the UI tell the user they exist.
  int lastForeignCount = 0;

  @override
  final String providerId;
  @override
  String get displayName => _label;
  @override
  String get rootPath => '';

  // ---- path mapping ----

  /// Cleartext path (relative to the folder) → the scrambled path on the server.
  String _toInner(String cleartext) {
    var innerPath = innerRoot;
    for (final seg in cleartext.split('/')) {
      if (seg.isEmpty) continue;
      innerPath = _joinInner(innerPath, EncryptedFolderCrypto.encryptName(seg, keys));
    }
    return innerPath;
  }

  String _joinInner(String a, String b) {
    if (a.isEmpty) return b;
    return a.endsWith('/') ? '$a$b' : '$a/$b';
  }

  String _joinClear(String parent, String name) {
    if (parent.isEmpty || parent == '/') return '/$name';
    return parent.endsWith('/') ? '$parent$name' : '$parent/$name';
  }

  VfsNode _decryptNode(VfsNode e, String parentCleartext, String name) => VfsNode(
        path: _joinClear(parentCleartext, name),
        name: name,
        size: e.isDirectory ? 0 : (e.size > _overhead ? e.size - _overhead : 0),
        isDirectory: e.isDirectory,
        modified: e.modified,
        remoteStorageId: providerId,
      );

  // ---- directory operations ----

  @override
  Future<List<VfsNode>> listDirectory(String path) async {
    final entries = await inner.listDirectory(_toInner(path));
    final out = <VfsNode>[];
    var foreign = 0;
    for (final e in entries) {
      if (EncryptedFolderCrypto.isKeyfile(e.name)) continue;
      final name = EncryptedFolderCrypto.decryptName(e.name, keys);
      if (name == null) {
        if (!e.isDirectory) foreign++; // not one of ours (added before encryption, or from outside)
        continue;
      }
      out.add(_decryptNode(e, path, name));
    }
    lastForeignCount = isDecoy ? 0 : foreign; // a decoy must never reveal that real files exist
    return out;
  }

  @override
  Future<VfsNode?> getMetadata(String path) async {
    final e = await inner.getMetadata(_toInner(path));
    if (e == null) return null;
    final name = p.posix.basename(path);
    return _decryptNode(e, p.posix.dirname(path), name);
  }

  @override
  Future<bool> createDirectory(String parentPath, String dirName) =>
      inner.createDirectory(_toInner(parentPath), EncryptedFolderCrypto.encryptName(dirName, keys));

  @override
  Future<bool> rename(String path, String newName) =>
      inner.rename(_toInner(path), EncryptedFolderCrypto.encryptName(newName, keys));

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) =>
      inner.delete(_toInner(path), moveToTrash: moveToTrash);

  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) =>
      inner.copy(_toInner(sourcePath), _toInner(destPath), onProgress: onProgress);

  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) =>
      inner.move(_toInner(sourcePath), _toInner(destPath), onProgress: onProgress);

  // ---- bytes ----

  @override
  Future<int?> remoteFileSize(String path) async {
    final innerPath = _toInner(path);
    final size = inner is NetworkTransfers
        ? await (inner as NetworkTransfers).remoteFileSize(innerPath)
        : (await inner.getMetadata(innerPath))?.size;
    if (size == null) return null;
    return size > _overhead ? size - _overhead : 0;
  }

  /// The raw (still-encrypted) size of a file at its already-scrambled inner path,
  /// or null if the drive can't say. Used to verify a write before deleting an original.
  Future<int?> _rawInnerSize(String innerPath) async {
    try {
      return inner is NetworkTransfers
          ? await (inner as NetworkTransfers).remoteFileSize(innerPath)
          : (await inner.getMetadata(innerPath))?.size;
    } catch (_) {
      return null;
    }
  }

  /// Encrypts [localFile] to a temp file, then uploads the scrambled version.
  @override
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    final enc = await _temp('up');
    try {
      await EncryptedFolderCrypto.encryptFile(localFile, enc, keys);
      return await _innerWrite(_toInner(remotePath), enc, onProgress: onProgress, isCanceled: isCanceled);
    } catch (e) {
      lastTransferError = e;
      return false;
    } finally {
      _cleanup(enc);
    }
  }

  /// Downloads the scrambled version to a temp file, then decrypts it to [localFile].
  @override
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  }) async {
    final enc = await _temp('dn');
    try {
      final ok = await _innerRead(_toInner(remotePath), enc, onProgress: onProgress, isCanceled: isCanceled);
      if (!ok) return false;
      await EncryptedFolderCrypto.decryptFile(enc, localFile, keys);
      return true;
    } catch (e) {
      lastTransferError = e;
      return false;
    } finally {
      _cleanup(enc);
    }
  }

  /// Encrypts files already sitting in the folder that are not yet encrypted — plaintext added
  /// before the folder was encrypted, or written by something outside the vault. Each is read,
  /// rewritten encrypted under its own name, and the plaintext original removed. Top level only
  /// (system folders like `lost+found` are left alone). Returns how many were encrypted; skips any
  /// that fail. Best-effort and safe to run again.
  Future<int> encryptExistingFiles({void Function(int done, int total)? onProgress}) async {
    final entries = await inner.listDirectory(innerRoot);
    final foreign = entries
        .where((e) =>
            !e.isDirectory &&
            !EncryptedFolderCrypto.isKeyfile(e.name) &&
            EncryptedFolderCrypto.decryptName(e.name, keys) == null)
        .toList();
    var done = 0;
    for (final e in foreign) {
      final plain = await _temp('reenc');
      try {
        final rawInner = _joinInner(innerRoot, e.name);
        if (await _innerRead(rawInner, plain)) {
          if (await writeLocalFile('/${e.name}', plain)) {
            // Before permanently deleting the plaintext original, confirm the
            // encrypted copy actually landed at full size on the drive — the
            // same safety check a move makes. If the drive accepted the write
            // but did not persist it fully (disk full, a share that drops
            // writes), keep the original instead of losing the file.
            final expected = await plain.length() + _overhead;
            final actual = await _rawInnerSize(_toInner('/${e.name}'));
            if (actual == null || actual == expected) {
              await inner.delete(rawInner, moveToTrash: false);
              done++;
            }
          }
        }
      } catch (_) {
        // leave this file as it is and carry on
      } finally {
        _cleanup(plain);
      }
      onProgress?.call(done, foreign.length);
    }
    return done;
  }

  @override
  Future<String> getPlaybackUri(String path) async {
    // Encrypted media cannot be streamed in place; decrypt a temporary copy and play that.
    final plain = await _temp('play', keepName: p.posix.basename(path));
    final ok = await readToLocalFile(path, plain);
    if (!ok) throw const FileSystemException('Could not open the encrypted file');
    return plain.path;
  }

  // ---- inner byte helpers (remote vs local inner) ----

  Future<bool> _innerWrite(String innerPath, File enc,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    if (inner is NetworkTransfers) {
      final ok = await (inner as NetworkTransfers)
          .writeLocalFile(innerPath, enc, onProgress: onProgress, isCanceled: isCanceled);
      if (!ok) lastTransferError = (inner as NetworkTransfers).lastTransferError;
      return ok;
    }
    if (inner is LocalVfs) {
      await enc.copy(innerPath);
      return true;
    }
    return false;
  }

  Future<bool> _innerRead(String innerPath, File enc,
      {void Function(int, int)? onProgress, bool Function()? isCanceled}) async {
    if (inner is NetworkTransfers) {
      final ok = await (inner as NetworkTransfers)
          .readToLocalFile(innerPath, enc, onProgress: onProgress, isCanceled: isCanceled);
      if (!ok) lastTransferError = (inner as NetworkTransfers).lastTransferError;
      return ok;
    }
    if (inner is LocalVfs) {
      final src = File(innerPath);
      if (!src.existsSync()) return false;
      await src.copy(enc.path);
      return true;
    }
    return false;
  }

  Future<File> _temp(String tag, {String? keepName}) async {
    Directory base;
    try {
      base = await getTemporaryDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'enc_folder'))..createSync(recursive: true);
    final name = keepName != null
        ? '${DateTime.now().microsecondsSinceEpoch}_$keepName'
        : '$tag${DateTime.now().microsecondsSinceEpoch}.tmp';
    return File(p.join(dir.path, name));
  }

  void _cleanup(File f) {
    try {
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }
}

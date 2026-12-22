import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/vfs_node.dart';
import '../log_service.dart';
import '../vfs/local_vfs.dart';
import '../vfs/vfs_provider.dart';
import 'encrypted_folder_crypto.dart';
import 'encrypted_folder_vfs.dart';
import 'secret_store.dart';

enum UnlockOutcome { opened, wrongPassword, notEncrypted, unreachable, error }

class UnlockResult {
  const UnlockResult(this.outcome, [this.vfs]);
  final UnlockOutcome outcome;
  final EncryptedFolderVfs? vfs;
}

/// A folder the user has encrypted, as remembered for the manager screen.
class KnownEncryptedFolder {
  const KnownEncryptedFolder({required this.id, required this.label, required this.rememberedOnDevice});
  final String id;
  final String label;
  final bool rememberedOnDevice;
}

/// Creates, opens and remembers encrypted folders on any drive. The keys themselves live in
/// [EncryptedFolderCrypto]; this service handles the keyfile on the server, the in-session key cache,
/// and the optional "remember on this device" copy protected by the Android Keystore.
class EncryptedFolderService {
  static final EncryptedFolderService instance = EncryptedFolderService._();
  EncryptedFolderService._();

  static const _prefIndex = 'aerofiles_encrypted_folders';
  static const _prefKeyPrefix = 'aerofiles_encfolder_key::';

  SharedPreferences? _prefs;
  final Map<String, EncryptedFolderKeys> _session = {};

  Future<SharedPreferences> get _p async => _prefs ??= await SharedPreferences.getInstance();

  /// A stable id for a folder on a drive, independent of the live keys.
  String folderId(VfsProvider inner, String folderPath) => sha256
      .convert(utf8.encode('enc::${inner.providerId}::$folderPath'))
      .toString()
      .substring(0, 24);

  /// True if [entries] (a folder's listing) contains the vault marker — i.e. this folder is encrypted.
  bool listingIsEncrypted(List<VfsNode> entries) => entries.any((e) => EncryptedFolderCrypto.isKeyfile(e.name));

  // ---- create ----

  /// Writes a new keyfile into [folderPath] on [inner] and returns the recovery code plus an open vault.
  /// Caches the keys for this session.
  Future<({EncryptedFolderVfs vfs, String recoveryCode})?> create(
    VfsProvider inner,
    String folderPath,
    String password, {
    required String label,
  }) async {
    try {
      final folder = await EncryptedFolderCrypto.create(password);
      final ok = await _writeKeyfile(inner, folderPath, folder.keyfileJson);
      if (!ok) return null;
      final id = folderId(inner, folderPath);
      _session[id] = folder.keys;
      await _addToIndex(id, label);
      final vfs = EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: folder.keys, label: label);
      return (vfs: vfs, recoveryCode: folder.recoveryCode);
    } catch (e) {
      LogService.instance.error('ENCFOLDER', 'create failed: $e');
      return null;
    }
  }

  // ---- open ----

  /// Builds a vault from keys already cached this session, without any prompt. Null if not cached.
  EncryptedFolderVfs? openFromSession(VfsProvider inner, String folderPath, {required String label}) {
    final keys = _session[folderId(inner, folderPath)];
    if (keys == null) return null;
    return EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: keys, label: label);
  }

  /// Builds a vault from keys remembered on this device (Keystore). The caller should gate this with a
  /// fingerprint prompt. Null if nothing is remembered or the Keystore can no longer read it.
  Future<EncryptedFolderVfs?> openFromDevice(VfsProvider inner, String folderPath, {required String label}) async {
    final id = folderId(inner, folderPath);
    final prefs = await _p;
    final sealed = prefs.getString('$_prefKeyPrefix$id');
    if (sealed == null) return null;
    final b64 = await SecretStore.reveal(sealed);
    if (b64 == null) return null;
    final keys = EncryptedFolderKeys.fromFolderKey(base64Url.decode(b64));
    _session[id] = keys;
    return EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: keys, label: label);
  }

  bool get _hasPrefs => _prefs != null;

  /// True if this folder's key is stored on the device (so the UI can offer a fingerprint unlock).
  Future<bool> isRememberedOnDevice(VfsProvider inner, String folderPath) async {
    final prefs = await _p;
    return prefs.getString('$_prefKeyPrefix${folderId(inner, folderPath)}') != null;
  }

  Future<UnlockResult> unlockWithPassword(
    VfsProvider inner,
    String folderPath,
    String password, {
    required String label,
  }) async {
    final json = await _readKeyfile(inner, folderPath);
    if (json == null) return const UnlockResult(UnlockOutcome.notEncrypted);
    final opened = await EncryptedFolderCrypto.unlockAny(json, password);
    if (opened == null) return const UnlockResult(UnlockOutcome.wrongPassword);
    if (opened.isDecoy) {
      // Decoy: a separate empty space. Never cache it, never index it, never remember it — so it
      // leaves no trace and the real folder is untouched.
      return UnlockResult(
        UnlockOutcome.opened,
        EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: opened.keys, label: label, isDecoy: true),
      );
    }
    final id = folderId(inner, folderPath);
    _session[id] = opened.keys;
    await _addToIndex(id, label);
    return UnlockResult(
        UnlockOutcome.opened, EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: opened.keys, label: label));
  }

  /// Adds (or replaces) a decoy password for a folder that is open this session. Entering it later
  /// opens an empty, separate space instead of the real files.
  Future<bool> setDecoyPassword(VfsProvider inner, String folderPath, String decoyPassword) async {
    final keys = _session[folderId(inner, folderPath)];
    if (keys == null) return false; // must be unlocked with the real password first
    final json = await _readKeyfile(inner, folderPath);
    if (json == null) return false;
    final updated = await EncryptedFolderCrypto.setDecoyPassword(json, decoyPassword);
    return _writeKeyfile(inner, folderPath, updated);
  }

  /// True if a decoy password is configured (folder must be open this session to check meaningfully).
  Future<bool> hasDecoy(VfsProvider inner, String folderPath) async {
    final json = await _readKeyfile(inner, folderPath);
    return json != null && EncryptedFolderCrypto.hasDecoy(json);
  }

  Future<UnlockResult> unlockWithRecovery(
    VfsProvider inner,
    String folderPath,
    String code, {
    required String label,
  }) async {
    final json = await _readKeyfile(inner, folderPath);
    if (json == null) return const UnlockResult(UnlockOutcome.notEncrypted);
    final keys = EncryptedFolderCrypto.unlockWithRecovery(json, code);
    if (keys == null) return const UnlockResult(UnlockOutcome.wrongPassword);
    final id = folderId(inner, folderPath);
    _session[id] = keys;
    await _addToIndex(id, label);
    return UnlockResult(UnlockOutcome.opened, EncryptedFolderVfs(inner: inner, innerRoot: folderPath, keys: keys, label: label));
  }

  // ---- remember on device (Keystore) ----

  /// Stores the folder's key on this device, protected by the Android Keystore. Returns false if the
  /// Keystore is unavailable (e.g. not on Android). Requires the folder to be open this session.
  Future<bool> rememberOnDevice(VfsProvider inner, String folderPath) async {
    final id = folderId(inner, folderPath);
    final keys = _session[id];
    if (keys == null) return false;
    final sealed = await SecretStore.protect(base64UrlEncode(keys.folderKey));
    if (sealed == null) return false;
    final prefs = await _p;
    await prefs.setString('$_prefKeyPrefix$id', sealed);
    return true;
  }

  Future<void> forgetOnDevice(String id) async {
    final prefs = await _p;
    await prefs.remove('$_prefKeyPrefix$id');
    _session.remove(id);
  }

  /// Drops the in-memory keys (e.g. a manual re-lock). The device copy, if any, stays.
  void lockSession(VfsProvider inner, String folderPath) => _session.remove(folderId(inner, folderPath));

  // ---- change password ----

  /// Replaces the keyfile so [newPassword] opens the folder. The recovery code is unchanged. The
  /// folder must be open this session.
  Future<bool> changePassword(VfsProvider inner, String folderPath, String newPassword) async {
    final keys = _session[folderId(inner, folderPath)];
    if (keys == null) return false;
    final json = await _readKeyfile(inner, folderPath);
    if (json == null) return false;
    final updated = await EncryptedFolderCrypto.rewrapWithPassword(json, keys, newPassword);
    return _writeKeyfile(inner, folderPath, updated);
  }

  // ---- manager index ----

  Future<List<KnownEncryptedFolder>> knownFolders() async {
    final prefs = await _p;
    final raw = prefs.getStringList(_prefIndex) ?? const [];
    final out = <KnownEncryptedFolder>[];
    for (final line in raw) {
      try {
        final m = jsonDecode(line) as Map<String, dynamic>;
        final id = m['id'] as String;
        out.add(KnownEncryptedFolder(
          id: id,
          label: (m['label'] as String?) ?? 'Encrypted folder',
          rememberedOnDevice: prefs.getString('$_prefKeyPrefix$id') != null,
        ));
      } catch (_) {}
    }
    return out;
  }

  Future<void> removeFromIndex(String id) async {
    final prefs = await _p;
    final raw = prefs.getStringList(_prefIndex) ?? const [];
    final kept = raw.where((line) {
      try {
        return (jsonDecode(line) as Map<String, dynamic>)['id'] != id;
      } catch (_) {
        return false;
      }
    }).toList();
    await prefs.setStringList(_prefIndex, kept);
    await forgetOnDevice(id);
  }

  Future<void> _addToIndex(String id, String label) async {
    final prefs = await _p;
    final raw = List<String>.from(prefs.getStringList(_prefIndex) ?? const []);
    raw.removeWhere((line) {
      try {
        return (jsonDecode(line) as Map<String, dynamic>)['id'] == id;
      } catch (_) {
        return false;
      }
    });
    raw.add(jsonEncode({'id': id, 'label': label}));
    await prefs.setStringList(_prefIndex, raw);
  }

  // ---- keyfile I/O on the inner drive ----

  String _keyfilePath(String folderPath) {
    final name = EncryptedFolderCrypto.keyfileName;
    if (folderPath.isEmpty) return name;
    return folderPath.endsWith('/') ? '$folderPath$name' : '$folderPath/$name';
  }

  Future<bool> _writeKeyfile(VfsProvider inner, String folderPath, String json) async {
    final temp = await _temp();
    try {
      await temp.writeAsString(json, flush: true);
      final path = _keyfilePath(folderPath);
      if (inner is NetworkTransfers) {
        return await (inner as NetworkTransfers).writeLocalFile(path, temp);
      }
      if (inner is LocalVfs) {
        await temp.copy(path);
        return true;
      }
      return false;
    } catch (e) {
      LogService.instance.error('ENCFOLDER', 'write keyfile failed: $e');
      return false;
    } finally {
      _cleanup(temp);
    }
  }

  Future<String?> _readKeyfile(VfsProvider inner, String folderPath) async {
    final temp = await _temp();
    try {
      final path = _keyfilePath(folderPath);
      if (inner is NetworkTransfers) {
        final ok = await (inner as NetworkTransfers).readToLocalFile(path, temp);
        if (!ok) return null;
        return await temp.readAsString();
      }
      if (inner is LocalVfs) {
        final f = File(path);
        return f.existsSync() ? await f.readAsString() : null;
      }
      return null;
    } catch (e) {
      LogService.instance.warn('ENCFOLDER', 'read keyfile failed: $e');
      return null;
    } finally {
      _cleanup(temp);
    }
  }

  Future<File> _temp() async {
    Directory base;
    try {
      base = await getTemporaryDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'enc_folder'))..createSync(recursive: true);
    return File(p.join(dir.path, 'kf_${DateTime.now().microsecondsSinceEpoch}.json'));
  }

  void _cleanup(File f) {
    try {
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  @visibleForTesting
  void debugReset() {
    _session.clear();
    if (_hasPrefs) {
      // no-op guard so tests can check state without a platform prefs instance
    }
  }
}

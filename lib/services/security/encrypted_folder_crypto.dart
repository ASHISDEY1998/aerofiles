import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

import 'vault_crypto.dart';

/// Client-side encryption for a folder that lives on a remote drive (SMB/SFTP/WebDAV/AeroLink) or
/// anywhere else. Files and their names are encrypted on the phone before they are uploaded, so the
/// server only ever stores unreadable data. It mirrors the Safe Vault: AES-CTR + HMAC for file
/// contents, Argon2id for the password, and a recovery code to open the folder after a reinstall or
/// on a second phone.
///
/// Each folder carries a marker file ([keyfileName]) holding the folder key wrapped by the password
/// and by the recovery code. Nobody can read the folder without one of those — there is no backdoor.
class EncryptedFolderCrypto {
  const EncryptedFolderCrypto._();

  /// The marker file dropped in the root of an encrypted folder.
  static const keyfileName = '.aerofiles-vault.json';

  static const _keyfileVersion = 1;

  /// Proves a freshly unwrapped folder key is the right one.
  static final _canary = utf8.encode('aerofiles-encrypted-folder-v1');

  // ---- Creating and opening a folder ----

  /// Makes a new encrypted folder: a random key, wrapped by [password] and by a fresh recovery code.
  /// Returns the keyfile to upload, the recovery code to show the user once, and the live keys.
  static Future<NewEncryptedFolder> create(String password) async {
    final folderKey = randomBytes(32);
    final salt = randomBytes(16);
    final passwordKey = await _passwordKey(password, salt);
    final recoveryCode = RecoveryCode.generate();
    final keyfile = <String, dynamic>{
      'version': _keyfileVersion,
      'app': 'aerofiles-encrypted-folder',
      'salt': base64Encode(salt),
      'check': sealBytes(folderKey, _canary),
      'pwd': sealBytes(passwordKey, folderKey),
      'recovery': RecoveryCode.wrapKey(folderKey, recoveryCode),
    };
    return NewEncryptedFolder(
      keyfileJson: const JsonEncoder.withIndent('  ').convert(keyfile),
      recoveryCode: recoveryCode,
      keys: EncryptedFolderKeys._(folderKey),
    );
  }

  /// Opens the folder with [password]. Null if the password is wrong or the keyfile is damaged.
  static Future<EncryptedFolderKeys?> unlockWithPassword(String keyfileJson, String password) async {
    final json = _parse(keyfileJson);
    if (json == null) return null;
    final salt = _bytes(json['salt']);
    final wrapped = json['pwd'];
    if (salt == null || wrapped is! String) return null;
    final passwordKey = await _passwordKey(password, salt);
    final folderKey = openSealed(passwordKey, wrapped);
    return _verified(folderKey, json);
  }

  /// Opens the folder with the recovery [code]. Null if the code is wrong or the keyfile is damaged.
  static EncryptedFolderKeys? unlockWithRecovery(String keyfileJson, String code) {
    final json = _parse(keyfileJson);
    if (json == null) return null;
    final recovery = json['recovery'];
    if (recovery is! Map<String, dynamic>) return null;
    final folderKey = RecoveryCode.unwrapKey(recovery, code);
    return _verified(folderKey, json);
  }

  /// Adds a new [password] that opens an already-unlocked folder, returning the updated keyfile. The
  /// old password still works too, unless you drop it. Used for "change password".
  static Future<String> rewrapWithPassword(String keyfileJson, EncryptedFolderKeys keys, String password) async {
    final json = _parse(keyfileJson) ?? <String, dynamic>{'version': _keyfileVersion, 'app': 'aerofiles-encrypted-folder'};
    final salt = randomBytes(16);
    final passwordKey = await _passwordKey(password, salt);
    json['salt'] = base64Encode(salt);
    json['pwd'] = sealBytes(passwordKey, keys._folderKey);
    json['check'] = sealBytes(keys._folderKey, _canary);
    return const JsonEncoder.withIndent('  ').convert(json);
  }

  /// Adds (or replaces) a decoy password. Entering it later opens a *separate*, empty space in the
  /// same folder — the real files stay invisible and unmentioned, like the Safe Vault's hidden mode.
  /// The decoy has its own random key wrapped by [decoyPassword]; it never exposes the real key.
  static Future<String> setDecoyPassword(String keyfileJson, String decoyPassword) async {
    final json = _parse(keyfileJson) ?? <String, dynamic>{'version': _keyfileVersion, 'app': 'aerofiles-encrypted-folder'};
    final decoyKey = randomBytes(32);
    final salt = randomBytes(16);
    final pk = await _passwordKey(decoyPassword, salt);
    json['decoy'] = <String, dynamic>{
      'salt': base64Encode(salt),
      'pwd': sealBytes(pk, decoyKey),
      'check': sealBytes(decoyKey, _canary),
    };
    return const JsonEncoder.withIndent('  ').convert(json);
  }

  /// True if a decoy password has been configured for this folder.
  static bool hasDecoy(String keyfileJson) => _parse(keyfileJson)?['decoy'] is Map<String, dynamic>;

  /// Opens the folder with [password], trying the real password first and then the decoy. Returns the
  /// keys and whether the decoy was the match (so the caller can show an empty, separate space). Null
  /// if neither matches.
  static Future<({EncryptedFolderKeys keys, bool isDecoy})?> unlockAny(String keyfileJson, String password) async {
    final real = await unlockWithPassword(keyfileJson, password);
    if (real != null) return (keys: real, isDecoy: false);
    final json = _parse(keyfileJson);
    final decoy = json?['decoy'];
    if (decoy is Map<String, dynamic>) {
      final salt = _bytes(decoy['salt']);
      final wrapped = decoy['pwd'];
      if (salt != null && wrapped is String) {
        final pk = await _passwordKey(password, salt);
        final dk = openSealed(pk, wrapped);
        final check = decoy['check'];
        if (dk != null && check is String) {
          final opened = openSealed(dk, check);
          if (opened != null && _sameBytes(opened, _canary)) {
            return (keys: EncryptedFolderKeys._(dk), isDecoy: true);
          }
        }
      }
    }
    return null;
  }

  /// True if [name] is the folder's own marker file, which must stay hidden from the user.
  static bool isKeyfile(String name) => name == keyfileName;

  // ---- File contents ----

  static const _ivLen = 16;
  static const _macLen = 32;

  /// Encrypts [source] to [dest] as `[IV][ciphertext][HMAC]`, so the file verifies itself with no
  /// external bookkeeping. Returns the HMAC as hex (handy for an index) — decryption does not need it.
  static Future<String> encryptFile(File source, File dest, EncryptedFolderKeys keys) {
    final key = keys._contentKey;
    final macKey = deriveKeyFor(key, 'files');
    return Isolate.run(() => _encryptSync(source.path, dest.path, key, macKey));
  }

  /// Decrypts [source] to [dest]. Throws [FileSystemException] if the trailing HMAC does not match —
  /// the file was changed, truncated, or encrypted with a different key — and removes the partial output.
  static Future<void> decryptFile(File source, File dest, EncryptedFolderKeys keys) async {
    final key = keys._contentKey;
    final macKey = deriveKeyFor(key, 'files');
    try {
      await Isolate.run(() => _decryptSync(source.path, dest.path, key, macKey));
    } catch (_) {
      try {
        if (dest.existsSync()) dest.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  // ---- File names ----

  /// Encrypts a single [name] into a filesystem-safe string. Deterministic, so the same name always
  /// maps to the same stored name — which lets the app find a file again without listing the folder.
  static String encryptName(String name, EncryptedFolderKeys keys) {
    final data = Uint8List.fromList(utf8.encode(name));
    // A nonce derived from the name makes this deterministic yet still unique per distinct name.
    final nonce = Uint8List.fromList(Hmac(sha256, keys._nameNonceKey).convert(data).bytes.sublist(0, 12));
    final sealed = _gcm(true, keys._nameKey, nonce).process(data);
    return base64Url.encode([...nonce, ...sealed]).replaceAll('=', '');
  }

  /// Decrypts a stored name, or null if it is not one of ours (e.g. a file put there by another tool).
  static String? decryptName(String stored, EncryptedFolderKeys keys) {
    try {
      final bytes = base64Url.decode(base64.normalize(stored));
      if (bytes.length < 13) return null;
      final nonce = Uint8List.fromList(bytes.sublist(0, 12));
      final plain = _gcm(false, keys._nameKey, nonce).process(Uint8List.fromList(bytes.sublist(12)));
      return utf8.decode(plain);
    } catch (_) {
      return null;
    }
  }

  // ---- internals ----

  static EncryptedFolderKeys? _verified(Uint8List? folderKey, Map<String, dynamic> json) {
    if (folderKey == null) return null;
    final check = json['check'];
    if (check is! String) return null;
    final opened = openSealed(folderKey, check);
    if (opened == null || !_sameBytes(opened, _canary)) return null;
    return EncryptedFolderKeys._(folderKey);
  }

  static Map<String, dynamic>? _parse(String json) {
    try {
      final decoded = jsonDecode(json);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static Uint8List? _bytes(dynamic b64) {
    if (b64 is! String) return null;
    try {
      return base64Decode(b64);
    } catch (_) {
      return null;
    }
  }

  /// Slow and memory-hard on purpose (matches the Safe Vault), so guessing the password is costly.
  static Future<Uint8List> _passwordKey(String password, Uint8List salt) {
    final saltB64 = base64Encode(salt);
    return Isolate.run(() {
      final out = Uint8List(32);
      Argon2BytesGenerator()
        ..init(Argon2Parameters(
          Argon2Parameters.ARGON2_id,
          Uint8List.fromList(utf8.encode('aerofiles_folder_pwd::$saltB64')),
          desiredKeyLength: 32,
          iterations: 3,
          memory: 1 << 15, // 32 MB
          lanes: 1,
        ))
        ..deriveKey(Uint8List.fromList(utf8.encode(password)), 0, out, 0);
      return out;
    });
  }

  static GCMBlockCipher _gcm(bool encrypt, Uint8List key, Uint8List nonce) =>
      GCMBlockCipher(AESEngine())..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  /// Reads and writes in 1 MB parts so multi-GB files never fill memory. Writes IV, then AES-CTR
  /// ciphertext, then a 32-byte HMAC over IV + ciphertext. Returns the HMAC as hex.
  static String _encryptSync(String from, String to, Uint8List key, Uint8List macKey) {
    final input = File(from).openSync();
    try {
      final output = File(to).openSync(mode: FileMode.write);
      try {
        final iv = randomBytes(_ivLen);
        output.writeFromSync(iv);
        final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(macKey));
        mac.update(iv, 0, iv.length);
        final cipher = StreamCipher('AES/CTR')..init(true, ParametersWithIV(KeyParameter(key), iv));
        while (true) {
          final data = input.readSync(1024 * 1024);
          if (data.isEmpty) break;
          final out = cipher.process(data);
          mac.update(out, 0, out.length);
          output.writeFromSync(out);
        }
        final digest = Uint8List(mac.macSize);
        mac.doFinal(digest, 0);
        output.writeFromSync(digest);
        output.flushSync();
        return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
  }

  /// Verifies the trailing HMAC while decrypting. Throws if it does not match.
  static void _decryptSync(String from, String to, Uint8List key, Uint8List macKey) {
    final input = File(from).openSync();
    try {
      final total = input.lengthSync();
      if (total < _ivLen + _macLen) throw const FileSystemException('The encrypted file is damaged');
      final cipherLen = total - _ivLen - _macLen;
      final output = File(to).openSync(mode: FileMode.write);
      try {
        final iv = input.readSync(_ivLen);
        final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(macKey));
        mac.update(iv, 0, iv.length);
        final cipher = StreamCipher('AES/CTR')..init(false, ParametersWithIV(KeyParameter(key), iv));
        var remaining = cipherLen;
        while (remaining > 0) {
          final want = remaining < 1024 * 1024 ? remaining : 1024 * 1024;
          final data = input.readSync(want);
          if (data.isEmpty) break;
          mac.update(data, 0, data.length);
          output.writeFromSync(cipher.process(data));
          remaining -= data.length;
        }
        output.flushSync();
        final stored = input.readSync(_macLen);
        final digest = Uint8List(mac.macSize);
        mac.doFinal(digest, 0);
        if (!_sameBytes(stored, digest)) {
          throw const FileSystemException('The encrypted file was changed or is damaged');
        }
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
  }
}

/// The live keys for an unlocked encrypted folder. Holds the master folder key and the subkeys made
/// from it. Never written to disk in the clear.
class EncryptedFolderKeys {
  EncryptedFolderKeys._(this._folderKey)
      : _contentKey = deriveKeyFor(_folderKey, 'content'),
        _nameKey = deriveKeyFor(_folderKey, 'names'),
        _nameNonceKey = deriveKeyFor(_folderKey, 'name-nonce');

  final Uint8List _folderKey;
  final Uint8List _contentKey;
  final Uint8List _nameKey;
  final Uint8List _nameNonceKey;

  /// The master key, to wrap under a new password (e.g. when caching behind fingerprint). Keep it
  /// inside the security layer; never log or display it.
  Uint8List get folderKey => _folderKey;

  /// Rebuilds the live keys from a master folder key (e.g. one recalled from the Keystore).
  static EncryptedFolderKeys fromFolderKey(Uint8List folderKey) => EncryptedFolderKeys._(folderKey);
}

/// The result of creating a new encrypted folder.
class NewEncryptedFolder {
  const NewEncryptedFolder({required this.keyfileJson, required this.recoveryCode, required this.keys});

  /// The marker file to write into the folder root as [EncryptedFolderCrypto.keyfileName].
  final String keyfileJson;

  /// Shown to the user once. The only way back in if the password is forgotten.
  final String recoveryCode;

  final EncryptedFolderKeys keys;
}

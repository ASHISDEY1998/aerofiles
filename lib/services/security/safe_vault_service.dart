import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../models/vfs_node.dart';
import '../log_service.dart';
import '../safe_files.dart';
import '../vfs/local_vfs.dart';
import 'secret_store.dart';
import 'vault_crypto.dart';

class VaultItem {
  final String id;
  final String fileName;
  final String originalPath;
  final int size;
  final DateTime dateAdded;

  /// Identifies the key the file was encrypted with. Null for files added before this was stored.
  final String? keyId;

  /// [fileName] and [originalPath], encrypted. Only these are private enough to hide: the list is on
  /// shared storage, where other apps can read it.
  final String? sealedNames;

  /// HMAC of the encrypted file, inside [sealedNames], so a changed file is noticed. Null for
  /// files added before it was stored.
  final String? mac;

  VaultItem({
    required this.id,
    required this.fileName,
    required this.originalPath,
    required this.size,
    required this.dateAdded,
    this.keyId,
    this.sealedNames,
    this.mac,
  });

  /// True while the vault is locked, and for files of an earlier vault.
  bool get isLocked => fileName.isEmpty;

  String get displayName => isLocked ? 'Locked file' : fileName;

  static Uint8List _namesKey(Uint8List vaultKey) => deriveKeyFor(vaultKey, 'names');

  VaultItem _withNames(String fileName, String originalPath, String? sealedNames, {String? mac}) => VaultItem(
        id: id,
        fileName: fileName,
        originalPath: originalPath,
        size: size,
        dateAdded: dateAdded,
        keyId: keyId,
        sealedNames: sealedNames,
        mac: mac,
      );

  VaultItem sealed(Uint8List vaultKey) => sealedNames != null
      ? this
      : _withNames(
          fileName,
          originalPath,
          sealBytes(_namesKey(vaultKey), utf8.encode(jsonEncode([fileName, originalPath, ?mac]))),
          mac: mac,
        );

  VaultItem locked() => sealedNames == null ? this : _withNames('', '', sealedNames);

  /// Stays locked if [vaultKey] is not the right one.
  VaultItem opened(Uint8List vaultKey) {
    if (!isLocked || sealedNames == null) return this;
    final names = openSealed(_namesKey(vaultKey), sealedNames!);
    if (names == null) return this;
    final list = (jsonDecode(utf8.decode(names)) as List).cast<String>();
    return _withNames(list[0], list[1], sealedNames, mac: list.length > 2 ? list[2] : null);
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        if (sealedNames == null) ...{
          'fileName': fileName,
          'originalPath': originalPath,
        } else
          'names': sealedNames,
        'size': size,
        'dateAdded': dateAdded.toIso8601String(),
        'keyId': ?keyId,
      };

  factory VaultItem.fromJson(Map<String, dynamic> json) => VaultItem(
        id: json['id'] as String,
        fileName: json['fileName'] as String? ?? '',
        originalPath: json['originalPath'] as String? ?? '',
        size: json['size'] as int,
        dateAdded: DateTime.parse(json['dateAdded'] as String),
        keyId: json['keyId'] as String?,
        sealedNames: json['names'] as String?,
      );

  bool get isVideo => [
        'mp4',
        'mkv',
        'avi',
        'mov',
        'flv',
        'webm',
        'wmv',
        'm4v',
        'ts',
        '3gp'
      ].contains(p.extension(fileName).toLowerCase().replaceAll('.', ''));

  bool get isImage => [
        'jpg',
        'jpeg',
        'png',
        'gif',
        'webp',
        'bmp',
        'heic',
        'svg'
      ].contains(p.extension(fileName).toLowerCase().replaceAll('.', ''));

  bool get isAudio => [
        'mp3',
        'm4a',
        'aac',
        'wav',
        'flac',
        'ogg',
        'opus',
        'wma'
      ].contains(p.extension(fileName).toLowerCase().replaceAll('.', ''));

  bool get isDocument => [
        'pdf',
        'doc',
        'docx',
        'xls',
        'xlsx',
        'ppt',
        'pptx',
        'txt',
        'rtf',
        'csv'
      ].contains(p.extension(fileName).toLowerCase().replaceAll('.', ''));
}

/// What happened to each file of a restore. Everything not in [restored] is still in the vault.
class VaultRestoreResult {
  final List<VaultItem> restored = [];

  /// Encrypted with another key, so the current PIN cannot open them.
  final List<VaultItem> otherKey = [];

  /// Files from older app versions that do not look like a readable file. They may be encrypted
  /// with the key of an earlier PIN.
  final List<VaultItem> unverified = [];
  final List<VaultItem> failed = [];
}

enum VaultRecovery { opened, wrongCode, otherVault }

class SafeVaultService {
  static final SafeVaultService instance = SafeVaultService._();
  SafeVaultService._();

  static const String _keyVaultEnabled = 'vault_is_enabled';
  static const String _keyVaultPinHash = 'vault_pin_hash';
  static const String _keyVaultSalt = 'vault_salt';
  static const String _keyVaultBiometrics = 'vault_biometrics_enabled';
  /// The key as it is. Only until there is a recovery code: the Keystore can lose what it protects.
  static const String _keyVaultKeyBackup = 'vault_key_backup';

  /// The key, encrypted by the Android Keystore
  static const String _keyVaultKeySecret = 'vault_key_secret';
  static const String _keyVaultRecoveryId = 'vault_recovery_key_id';
  static const String _keyVaultRecoveryOffered = 'vault_recovery_offered';
  /// The key, encrypted with a key made from the PIN: opens the vault even if the Keystore loses
  /// its key, and is worthless without the PIN.
  static const String _keyVaultKeyPin = 'vault_key_pin';
  static const String _keyVaultPinLength = 'vault_pin_length';

  /// In [_keyVaultPinHash] once the PIN is checked by opening [_keyVaultKeyPin]
  static const String _pinCheckedByKey = 'argon2id';
  static const String _keyVaultWrongPins = 'vault_wrong_pins';
  static const String _keyVaultPinLockedUntil = 'vault_pin_locked_until';

  /// The same moment as [_keyVaultPinLockedUntil], on the clock the user cannot set, with the
  /// start of the phone it belongs to.
  static const String _keyVaultPinLockedUntilUptime = 'vault_pin_locked_until_uptime';

  /// A second PIN that opens a separate vault: salt, digits and a check of the key it makes.
  static const String _keyVaultDecoy = 'vault_decoy_pin';

  static const MethodChannel _storageChannel = MethodChannel('com.aerofiles.app/storage');

  final LocalAuthentication _auth = LocalAuthentication();
  SharedPreferences? _prefs;

  Uint8List? _unlockedKey;
  Directory? _vaultDir;
  JsonListFile? _index;
  final List<VaultItem> _items = [];

  bool get isUnlocked => _unlockedKey != null;

  /// The vault opened with the decoy PIN: its own list and key, never the real ones.
  bool _decoy = false;
  bool get isDecoy => _decoy;
  bool get hasDecoyPin => (_prefs?.getString(_keyVaultDecoy) ?? '').isNotEmpty;
  bool get isVaultEnabled => _prefs?.getBool(_keyVaultEnabled) ?? false;
  bool get hasPin => (_prefs?.getString(_keyVaultPinHash) ?? '').isNotEmpty;

  /// Digits of the current PIN. PINs set before 6 digits were asked for have 4.
  int get pinLength => _prefs?.getInt(_keyVaultPinLength) ?? 4;

  /// Digits of a new PIN.
  static const int newPinLength = 6;

  bool get _hasPinKey => (_prefs?.getString(_keyVaultKeyPin) ?? '').isNotEmpty;
  bool get isBiometricsEnabled => _prefs?.getBool(_keyVaultBiometrics) ?? true;
  List<VaultItem> get items => List.unmodifiable(_items);

  /// [directory] replaces the usual vault folder in tests.
  Future<void> init({@visibleForTesting Directory? directory}) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _readUptime();
    _vaultDir = directory ?? _vaultDir;
    await _ensureVaultDir();
    await _loadMetadata();
  }

  Future<void> _ensureVaultDir() async {
    try {
      final extStorage = LocalVfs().rootPath;
      if (_vaultDir != null) {
        // Already chosen
      } else if (extStorage.isNotEmpty && await Directory(extStorage).exists()) {
        _vaultDir = Directory(p.join(extStorage, '.aerofiles_vault'));
      } else {
        final appDir = await getApplicationDocumentsDirectory();
        _vaultDir = Directory(p.join(appDir.path, '.aerofiles_vault'));
      }

      if (!await _vaultDir!.exists()) {
        await _vaultDir!.create(recursive: true);
      }

      // The decoy vault keeps its own list until it is locked
      if (!_decoy) _index = JsonListFile(File(p.join(_vaultDir!.path, 'vault_index.json')));

      // Add .nomedia file so Android MediaScanner never indexes vault contents
      final nomedia = File(p.join(_vaultDir!.path, '.nomedia'));
      if (!await nomedia.exists()) {
        await nomedia.writeAsString('');
      }
    } catch (e) {
      LogService.instance.error('VAULT', 'Failed to ensure vault directory: $e');
    }
  }

  Future<void> _loadMetadata() async {
    final index = _index;
    if (index == null) return;
    try {
      final list = await index.read();
      // The other vault's list was opened meanwhile (decoy PIN)
      if (!identical(index, _index)) return;
      _items
        ..clear()
        ..addAll([for (final it in list) VaultItem.fromJson(Map<String, dynamic>.from(it as Map))]);
      if (_unlockedKey != null) _openNames(_unlockedKey!);
    } catch (e) {
      // Saving now would replace a list that could not be read
      if (identical(index, _index)) _index = null;
      LogService.instance.error('VAULT', 'Failed to load vault metadata: $e');
    }
  }

  /// Throws if the list could not be saved.
  Future<void> _saveMetadata() async {
    // The decoy list must never be written over the real one
    if (_index == null && _decoy) throw const FileSystemException('The vault list is not available');
    if (_index == null) await _ensureVaultDir().then((_) => _loadMetadata());
    final index = _index;
    if (index == null) throw const FileSystemException('The vault list is not available');
    await index.write([for (final item in _items) item.toJson()]);
  }

  Future<void> setVaultEnabled(bool enabled) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_keyVaultEnabled, enabled);
    if (!enabled) {
      lock();
    }
  }

  Future<void> setBiometricsEnabled(bool enabled) async {
    _prefs ??= await SharedPreferences.getInstance();
    await _prefs!.setBool(_keyVaultBiometrics, enabled);
  }

  void _openNames(Uint8List key) {
    _items.setAll(0, [for (final item in _items) item.opened(key)]);
  }

  /// How long no PIN is accepted, after too many wrong ones. Also counts while the app is closed.
  ({int boot, int elapsed})? _uptimeAtStart;
  final _sinceStart = Stopwatch();

  Future<void> _readUptime() async {
    if (_uptimeAtStart != null) return;
    try {
      final clock = await _storageChannel.invokeMapMethod<String, Object?>('clock');
      final boot = clock?['boot'] as int?;
      final elapsed = clock?['elapsed'] as int?;
      if (boot == null || boot < 0 || elapsed == null) return;
      _uptimeAtStart = (boot: boot, elapsed: elapsed);
      _sinceStart.start();
    } catch (_) {} // Not on Android: only the wall clock
  }

  /// Milliseconds since the phone started, with which start. Null if not known.
  ({int boot, int elapsed})? get _uptime {
    final start = _uptimeAtStart;
    return start == null ? null : (boot: start.boot, elapsed: start.elapsed + _sinceStart.elapsedMilliseconds);
  }

  Duration get pinWait {
    final until = _prefs?.getInt(_keyVaultPinLockedUntil);
    if (until == null) return Duration.zero;
    final uptime = _uptime;
    final saved = _prefs?.getString(_keyVaultPinLockedUntilUptime)?.split(':');
    if (uptime != null && saved != null && saved.length == 2 && int.tryParse(saved[0]) == uptime.boot) {
      // Since the same start of the phone: setting the clock changes nothing
      final left = Duration(milliseconds: (int.tryParse(saved[1]) ?? 0) - uptime.elapsed);
      if (left.isNegative) return Duration.zero;
      return left > _longestPinLock ? _longestPinLock : left;
    }
    final left = DateTime.fromMillisecondsSinceEpoch(until).difference(DateTime.now());
    if (left.isNegative) return Duration.zero;
    return left > _longestPinLock ? _longestPinLock : left; // The clock was set back
  }

  static const _longestPinLock = Duration(hours: 1);

  @visibleForTesting
  static Duration pinLock(int wrongPins) {
    if (wrongPins < 5) return Duration.zero;
    final lock = Duration(seconds: 30 << min(wrongPins - 5, 7));
    return lock > _longestPinLock ? _longestPinLock : lock;
  }

  Future<void> _countWrongPin() async {
    final wrong = (_prefs?.getInt(_keyVaultWrongPins) ?? 0) + 1;
    await _prefs?.setInt(_keyVaultWrongPins, wrong);
    final lock = pinLock(wrong);
    if (lock > Duration.zero) {
      await _prefs?.setInt(_keyVaultPinLockedUntil, DateTime.now().add(lock).millisecondsSinceEpoch);
      final uptime = _uptime;
      if (uptime != null) {
        await _prefs?.setString(_keyVaultPinLockedUntilUptime, '${uptime.boot}:${uptime.elapsed + lock.inMilliseconds}');
      }
    }
  }

  Future<void> _unlock(Uint8List key) async {
    _unlockedKey = key;
    await _prefs?.remove(_keyVaultWrongPins);
    await _prefs?.remove(_keyVaultPinLockedUntil);
    await _prefs?.remove(_keyVaultPinLockedUntilUptime);
    _openNames(key);
    // Names saved by versions that did not encrypt them
    if (_items.any((i) => i.sealedNames == null)) {
      _items.setAll(0, [for (final item in _items) item.sealed(key)]);
      try {
        await _saveMetadata();
      } catch (e) {
        LogService.instance.error('VAULT', 'Failed to encrypt the file names: ${_describe(e)}');
      }
    }
  }

  /// Without file names, which do not belong in a log that can be shared
  static String _describe(Object e) =>
      e is FileSystemException ? '${e.message} (${e.osError?.message ?? 'no details'})' : '$e';

  // --- Recovery code ---

  List<File> get _recoveryFiles {
    try {
      return [
        for (final f in _vaultDir!.listSync())
          if (f is File && RegExp(r'^recovery_[0-9a-f]+\.json$').hasMatch(p.basename(f.path))) f,
      ];
    } catch (_) {
      return []; // No vault, or no permission yet
    }
  }

  File _recoveryFile(String keyId) => File(p.join(_vaultDir!.path, 'recovery_$keyId.json'));

  bool get hasRecoveryCode {
    final id = _prefs?.getString(_keyVaultRecoveryId) ?? '';
    return id.isNotEmpty && _vaultDir != null && _recoveryFile(id).existsSync();
  }

  /// A vault with a recovery code from before the app was reinstalled.
  bool get hasEarlierVault => !hasPin && _recoveryFiles.isNotEmpty;

  /// Asked once, and again if the recovery file was deleted.
  bool get shouldOfferRecoveryCode =>
      !_decoy &&
      !hasRecoveryCode &&
      (!(_prefs?.getBool(_keyVaultRecoveryOffered) ?? false) ||
          (_prefs?.getString(_keyVaultRecoveryId) ?? '').isNotEmpty);

  Future<void> markRecoveryCodeOffered() async => _prefs?.setBool(_keyVaultRecoveryOffered, true);

  /// True if only the recovery code can open the vault: after a reinstall, or if the Keystore lost the key.
  Future<bool> needsRecovery() async {
    if (_recoveryFiles.isEmpty) return false;
    return !hasPin || (!_hasPinKey && _hasKeySecret && await _storedKey() == null);
  }

  /// Makes [code] the recovery code of the unlocked vault, instead of any earlier one.
  Future<bool> saveRecoveryCode(String code) async {
    final key = _unlockedKey;
    if (key == null || _vaultDir == null || _decoy) return false;
    try {
      final file = _recoveryFile(_keyIdOf(key));
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(jsonEncode(RecoveryCode.wrapKey(key, code)), flush: true);
      if (!listEquals(await _readRecoveryFile(temp, code), key)) throw Exception('The file is not readable');
      await temp.rename(file.path);
      await _prefs!.setString(_keyVaultRecoveryId, _keyIdOf(key));
      await _storeKey(key);
      return true;
    } catch (e) {
      LogService.instance.error('VAULT', 'Failed to save the recovery code: ${_describe(e)}');
      return false;
    }
  }

  Future<Uint8List?> _readRecoveryFile(File file, String code) async {
    try {
      return RecoveryCode.unwrapKey(jsonDecode(await file.readAsString()) as Map<String, dynamic>, code);
    } catch (_) {
      return null;
    }
  }

  /// Opens the vault with its recovery code. The PIN stays as it is.
  Future<VaultRecovery> recoverWithCode(String code) async {
    _prefs ??= await SharedPreferences.getInstance();
    for (final file in _recoveryFiles) {
      final key = await _readRecoveryFile(file, code);
      if (key == null) continue;
      if (hasPin) {
        // Taking over the key of another vault would lock out the files of this one
        final current = await _storedKey();
        final knownId = _prefs!.getString(_keyVaultRecoveryId) ?? '';
        if (current == null ? !(_hasKeySecret || _hasPinKey) : !listEquals(current, key)) return VaultRecovery.otherVault;
        if (current == null && knownId.isNotEmpty && knownId != _keyIdOf(key)) return VaultRecovery.otherVault;
      }
      await _prefs!.setString(_keyVaultRecoveryId, _keyIdOf(key));
      await _storeKey(key);
      await _prefs!.setBool(_keyVaultEnabled, true);
      await _unlock(key);
      LogService.instance.info('VAULT', 'Opened with the recovery code');
      return VaultRecovery.opened;
    }
    return VaultRecovery.wrongCode;
  }

  /// Gives up the key, so that the next PIN creates a new vault. Files of the old one stay locked.
  Future<void> startOver() async {
    lock();
    for (final name in [
      _keyVaultKeyBackup,
      _keyVaultKeySecret,
      _keyVaultPinHash,
      _keyVaultSalt,
      _keyVaultKeyPin,
      _keyVaultPinLength,
      _keyVaultRecoveryId,
      _keyVaultDecoy,
    ]) {
      await _prefs?.remove(name);
    }
  }

  String _generateSalt() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes);
  }

  Uint8List _deriveKey(String pin, String salt) {
    // Only for vaults whose key was not stored: older versions made it from PIN + salt
    final keyBytes = sha256.convert(utf8.encode('$pin::$salt::aerofiles_vault_v1')).bytes;
    return Uint8List.fromList(keyBytes);
  }

  String _keyIdOf(Uint8List key) =>
      sha256.convert([...utf8.encode('aerofiles_vault_key_id::'), ...key]).toString().substring(0, 16);

  /// The key all files are encrypted with. It never changes once it exists.
  Future<Uint8List?> _storedKey() async {
    final plain = _prefs?.getString(_keyVaultKeyBackup) ?? '';
    if (plain.isNotEmpty) return base64Url.decode(plain);
    if (!_hasKeySecret) return null;
    final revealed = await SecretStore.reveal(_prefs!.getString(_keyVaultKeySecret)!);
    return revealed == null ? null : base64Url.decode(revealed);
  }

  bool get _hasKeySecret => (_prefs?.getString(_keyVaultKeySecret) ?? '').isNotEmpty;

  /// Stores the key. With [pin], also encrypted with it, and then never in plain text: the Keystore
  /// copy is only needed to unlock with a fingerprint.
  Future<bool> _storeKey(Uint8List key, {String? pin}) async {
    if (_decoy) return false; // The decoy key replaces nothing
    final text = base64UrlEncode(key);
    if (pin != null) {
      final salt = _generateSalt();
      final sealed = sealBytes(await _pinKeyOf(pin, salt), key);
      if (!await _prefs!.setString(_keyVaultKeyPin, jsonEncode({'salt': salt, 'key': sealed}))) return false;
    }
    if (_hasPinKey) {
      final secret = await SecretStore.protect(text);
      if (secret != null) await _prefs!.setString(_keyVaultKeySecret, secret);
      await _prefs!.remove(_keyVaultKeyBackup);
      return true;
    }
    // Without a PIN copy the Keystore may only hold it if a recovery code can replace it
    final secret = hasRecoveryCode ? await SecretStore.protect(text) : null;
    if (secret != null && await _prefs!.setString(_keyVaultKeySecret, secret)) {
      await _prefs!.remove(_keyVaultKeyBackup);
      return true;
    }
    return _prefs!.setString(_keyVaultKeyBackup, text);
  }

  /// Slow on purpose, and needs much memory, so that guessing the PIN takes long even with special
  /// hardware.
  static Future<Uint8List> _pinKeyOf(String pin, String salt) => Isolate.run(() {
        final out = Uint8List(32);
        Argon2BytesGenerator()
          ..init(Argon2Parameters(
            Argon2Parameters.ARGON2_id,
            Uint8List.fromList(utf8.encode('aerofiles_vault_pin::$salt')),
            desiredKeyLength: 32,
            iterations: 3,
            memory: 1 << 15, // 32 MB
            lanes: 1,
          ))
          ..deriveKey(Uint8List.fromList(utf8.encode(pin)), 0, out, 0);
        return out;
      });

  /// The key, if [pin] is right.
  Future<Uint8List?> _openWithPin(String pin) async {
    try {
      final json = jsonDecode(_prefs!.getString(_keyVaultKeyPin)!) as Map<String, dynamic>;
      return openSealed(await _pinKeyOf(pin, json['salt'] as String), json['key'] as String);
    } catch (_) {
      return null;
    }
  }

  /// Sets the PIN that unlocks the vault. Changing it keeps the key, so files stay readable.
  Future<bool> setVaultPin(String pin) async {
    if (_decoy) return false;
    try {
      _prefs ??= await SharedPreferences.getInstance();
      // The decoy must differ from the real PIN, and have its length to be typed in
      final decoy = _prefs!.getString(_keyVaultDecoy) ?? '';
      if (decoy.isNotEmpty) {
        final digits = (jsonDecode(decoy) as Map<String, dynamic>)['digits'] as int?;
        if (digits != pin.length || await _openDecoy(pin) != null) await _prefs!.remove(_keyVaultDecoy);
      }
      var key = _unlockedKey ?? await _storedKey();
      // There is a key, it just cannot be read. A new one would lock out all files
      if (key == null && (_hasKeySecret || _hasPinKey)) return false;
      key ??= randomBytes(32);

      // The key first: if the app stops here, the vault still opens with this PIN
      if (!await _storeKey(key, pin: pin)) return false;
      await _prefs!.setString(_keyVaultPinHash, _pinCheckedByKey);
      await _prefs!.remove(_keyVaultSalt);
      await _prefs!.setInt(_keyVaultPinLength, pin.length);
      await _prefs!.setBool(_keyVaultEnabled, true);

      await _unlock(key);
      LogService.instance.info('VAULT', 'New Safe Vault PIN configured successfully');
      return true;
    } catch (e) {
      LogService.instance.error('VAULT', 'Failed to set Vault PIN: $e');
      return false;
    }
  }

  /// Unlocks the vault if [pin] is right. Always fails during [pinWait].
  Future<bool> verifyPin(String pin) async {
    if (pinWait > Duration.zero) return false;
    if (_decoy) lock(); // Asked again: start from the real vault
    if (_hasPinKey) {
      final key = await _openWithPin(pin);
      if (key == null) {
        if (await _tryDecoy(pin)) return true;
        await _countWrongPin();
        return false;
      }
      await _unlock(key);
      return true;
    }

    // PINs set by older versions: checked by a quick hash, which is now replaced
    final salt = _prefs?.getString(_keyVaultSalt) ?? '';
    final storedHash = _prefs?.getString(_keyVaultPinHash) ?? '';
    if (salt.isEmpty || storedHash.isEmpty) return false;

    final computed = sha256.convert(utf8.encode('$pin::$salt::hash_verifier')).toString();
    if (computed == storedHash) {
      final key = await _storedKey() ?? (_hasKeySecret ? null : _deriveKey(pin, salt));
      if (key == null) return false;
      await _unlock(key);
      try {
        if (await _storeKey(key, pin: pin)) {
          await _prefs!.setString(_keyVaultPinHash, _pinCheckedByKey);
          await _prefs!.remove(_keyVaultSalt);
          await _prefs!.setInt(_keyVaultPinLength, pin.length);
        }
      } catch (e) {
        LogService.instance.warn('VAULT', 'Could not protect the key with the PIN yet: $e');
      }
      return true;
    }
    if (await _tryDecoy(pin)) return true;
    await _countWrongPin();
    return false;
  }

  // --- Decoy PIN ---

  /// The decoy vault's key, if [pin] is the decoy PIN.
  Future<Uint8List?> _openDecoy(String pin) async {
    final raw = _prefs?.getString(_keyVaultDecoy) ?? '';
    if (raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      if (pin.length != (json['digits'] as int? ?? pin.length)) return null;
      final key = await _pinKeyOf(pin, json['salt'] as String);
      return sha256.convert(key).toString() == json['check'] ? key : null;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _tryDecoy(String pin) async {
    final key = await _openDecoy(pin);
    if (key == null || _vaultDir == null) return false;
    lock();
    _decoy = true;
    _index = JsonListFile(File(p.join(_vaultDir!.path, 'vault_index_2.json')));
    _items.clear();
    await _loadMetadata();
    if (_index == null) {
      lock();
      return false;
    }
    await _unlock(key);
    // The same words as for the real vault: logs may be shared
    LogService.instance.info('VAULT', 'Vault opened with PIN');
    return true;
  }

  /// Sets [pin] as the decoy PIN: it opens a separate vault. Only from the real, open vault, and
  /// never the same as the real PIN. Returns false if it could not be set.
  Future<bool> setDecoyPin(String pin) async {
    if (_unlockedKey == null || _decoy || pin.length != pinLength) return false;
    if (_hasPinKey && await _openWithPin(pin) != null) return false;
    if (!_hasPinKey) {
      final salt = _prefs?.getString(_keyVaultSalt) ?? '';
      if (salt.isNotEmpty &&
          sha256.convert(utf8.encode('$pin::$salt::hash_verifier')).toString() == _prefs?.getString(_keyVaultPinHash)) {
        return false;
      }
    }
    final salt = _generateSalt();
    final key = await _pinKeyOf(pin, salt);
    return await _prefs!.setString(
      _keyVaultDecoy,
      jsonEncode({'salt': salt, 'digits': pin.length, 'check': sha256.convert(key).toString()}),
    );
  }

  /// Removes the decoy PIN. Files in the decoy vault stay locked in the vault folder.
  Future<void> removeDecoyPin() async {
    if (_decoy) return;
    await _prefs?.remove(_keyVaultDecoy);
  }

  Future<bool> authenticateBiometrics() async {
    if (!isBiometricsEnabled) return false;
    if (_decoy) lock(); // The fingerprint opens the real vault
    try {
      final canAuth = await _auth.canCheckBiometrics || await _auth.isDeviceSupported();
      if (!canAuth) return false;

      final success = await _auth.authenticate(
        localizedReason: 'Authenticate with fingerprint to unlock Safe Vault',
        biometricOnly: false,
        persistAcrossBackgrounding: true,
      );

      if (success) {
        final key = await _storedKey();
        if (key != null) {
          await _unlock(key);
          return true;
        }
      }
      return false;
    } catch (e) {
      LogService.instance.warn('VAULT', 'Biometric auth failed: $e');
      return false;
    }
  }

  void lock() {
    _unlockedKey = null;
    _items.setAll(0, [for (final item in _items) item.locked()]);
    clearPreviewCache();
    if (_decoy) {
      // Back to the real vault's list
      _decoy = false;
      _items.clear();
      _index = _vaultDir == null ? null : JsonListFile(File(p.join(_vaultDir!.path, 'vault_index.json')));
      _loadMetadata();
    }
  }

  // --- Encryption / Decryption ---

  // In the background and in small parts: these can be videos of several GB
  /// Returns the HMAC of the encrypted file.
  static Future<String> _encryptFile(File source, File dest, Uint8List key) =>
      _crypt(source.path, dest.path, key, encrypt: true);

  /// Throws if the file is not the one that was encrypted, as far as [mac] tells.
  static Future<void> _decryptFile(File source, File dest, Uint8List key, {String? mac}) async {
    final actual = await _crypt(source.path, dest.path, key, encrypt: false);
    if (mac != null && actual != mac) throw const FileSystemException('The vault file was changed or is damaged');
  }

  static Future<String> _crypt(String from, String to, Uint8List key, {required bool encrypt}) {
    final macKey = deriveKeyFor(key, 'files');
    return Isolate.run(() => _cryptSync(from, to, key, macKey, encrypt));
  }

  /// The encrypted file starts with its random 16-byte IV.
  static String _cryptSync(String from, String to, Uint8List key, Uint8List macKey, bool encrypt) {
    final input = File(from).openSync();
    try {
      final output = File(to).openSync(mode: FileMode.write);
      try {
        final iv = encrypt ? randomBytes(16) : input.readSync(16);
        if (iv.length < 16) throw const FileSystemException('The encrypted file is damaged');
        if (encrypt) output.writeFromSync(iv);
        final mac = HMac(SHA256Digest(), 64)..init(KeyParameter(macKey));
        mac.update(iv, 0, iv.length);
        final cipher = StreamCipher('AES/CTR')..init(encrypt, ParametersWithIV(KeyParameter(key), iv));
        while (true) {
          final data = input.readSync(1024 * 1024);
          if (data.isEmpty) break;
          final out = cipher.process(data);
          final encrypted = encrypt ? out : data;
          mac.update(encrypted, 0, encrypted.length);
          output.writeFromSync(out);
        }
        output.flushSync();
        final digest = Uint8List(mac.macSize);
        mac.doFinal(digest, 0);
        return digest.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      } finally {
        output.closeSync();
      }
    } finally {
      input.closeSync();
    }
  }

  // --- Vault File Operations ---

  Future<bool> moveToVault(List<VfsNode> nodes) async {
    final key = _unlockedKey;
    if (key == null || _vaultDir == null) return false;
    if (_index == null) await init();

    bool allOk = true;
    for (final node in nodes) {
      if (node.isDirectory) continue; // files only
      final srcFile = File(node.path);
      if (!await srcFile.exists()) {
        allOk = false;
        continue;
      }

      final id = '${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(1 << 32)}';
      final encFile = File(p.join(_vaultDir!.path, '$id.aef'));
      try {
        final mac = await _encryptFile(srcFile, encFile, key);
        final size = await srcFile.length();
        if (await encFile.length() != size + 16) throw Exception('The encrypted copy is incomplete');

        _items.insert(
          0,
          VaultItem(
            id: id,
            fileName: node.name,
            originalPath: node.path,
            size: size,
            dateAdded: DateTime.now(),
            keyId: _keyIdOf(key),
            mac: mac,
          ).sealed(key),
        );
        // The original may only go once the vault can find its copy again
        await _saveMetadata();
        await srcFile.delete();
      } catch (e) {
        LogService.instance.error('VAULT', 'Error moving a file to the vault: ${_describe(e)}');
        allOk = false;
        if (await srcFile.exists()) {
          _items.removeWhere((i) => i.id == id);
          await _saveMetadata().catchError((_) {});
          await encFile.delete().catchError((_) => encFile);
        }
        continue;
      }

      await _scanFile(node.path);
    }

    return allOk;
  }

  /// Trigger MediaScanner so the gallery adds or removes the file immediately
  Future<void> _scanFile(String path) async {
    try {
      if (Platform.isAndroid) await _storageChannel.invokeMethod('scanFile', {'path': path});
    } catch (_) {}
  }

  /// Puts files back where they came from. The encrypted copy is only deleted if the file was
  /// decrypted with the right key.
  ///
  /// With [keepCopies], files that could not be verified are written anyway and also stay in the vault.
  Future<VaultRestoreResult> restoreFromVault(
    List<VaultItem> itemsToRestore, {
    bool keepCopies = false,
  }) async {
    final result = VaultRestoreResult();
    final key = _unlockedKey;
    if (key == null || _vaultDir == null) return result..failed.addAll(itemsToRestore);

    for (final item in itemsToRestore) {
      final encFile = File(p.join(_vaultDir!.path, '${item.id}.aef'));
      File? partial;
      try {
        if (!await encFile.exists()) throw Exception('The encrypted file is missing');
        if (item.isLocked || (item.keyId != null && item.keyId != _keyIdOf(key))) {
          result.otherKey.add(item);
          continue;
        }
        final verified = item.keyId != null || await _looksReadable(encFile, key);
        if (!verified && !keepCopies) {
          result.unverified.add(item);
          continue;
        }

        await Directory(p.dirname(item.originalPath)).create(recursive: true);
        final destFile = File(await freePath(item.originalPath));
        partial = destFile;
        await _decryptFile(encFile, destFile, key, mac: item.mac);
        if (await destFile.length() != await encFile.length() - 16) {
          throw Exception('The restored file is incomplete');
        }
        partial = null;
        await _scanFile(destFile.path);

        if (verified) {
          await encFile.delete();
          _items.removeWhere((e) => e.id == item.id);
          await _saveMetadata();
        }
        result.restored.add(item);
      } catch (e) {
        LogService.instance.error('VAULT', 'Error restoring ${item.id}: ${_describe(e)}');
        await partial?.delete().catchError((_) => encFile);
        result.failed.add(item);
      }
    }

    return result;
  }

  /// Decrypts the start of a file and checks that it is not just noise, which is what the wrong
  /// key produces.
  Future<bool> _looksReadable(File encFile, Uint8List key) async {
    final raf = await encFile.open();
    try {
      final data = await raf.read(16 + 4096);
      if (data.length < 16) return false;
      final cipher = StreamCipher('AES/CTR')
        ..init(false, ParametersWithIV(KeyParameter(key), data.sublist(0, 16)));
      return looksReadable(cipher.process(data.sublist(16)));
    } finally {
      await raf.close();
    }
  }

  @visibleForTesting
  static bool looksReadable(Uint8List start) {
    if (start.isEmpty) return true;
    bool has(List<int> magic, [int at = 0]) {
      if (start.length < at + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (start[at + i] != magic[i]) return false;
      }
      return true;
    }

    const signatures = [
      [0xFF, 0xD8, 0xFF], // JPEG
      [0x89, 0x50, 0x4E, 0x47], // PNG
      [0x47, 0x49, 0x46, 0x38], // GIF
      [0x52, 0x49, 0x46, 0x46], // WebP, AVI, WAV
      [0x1A, 0x45, 0xDF, 0xA3], // MKV, WebM
      [0x49, 0x44, 0x33], // MP3
      [0x4F, 0x67, 0x67, 0x53], // Ogg
      [0x66, 0x4C, 0x61, 0x43], // FLAC
      [0x25, 0x50, 0x44, 0x46], // PDF
      [0x50, 0x4B, 0x03, 0x04], // ZIP, DOCX, APK
      [0x52, 0x61, 0x72, 0x21], // RAR
      [0x37, 0x7A, 0xBC, 0xAF], // 7z
      [0x03, 0xD9, 0xA2, 0x9A], // KeePass
      [0xD0, 0xCF, 0x11, 0xE0], // old Office files
    ];
    if (signatures.any(has) || has([0x66, 0x74, 0x79, 0x70], 4)) return true; // "ftyp": MP4, HEIC

    // Text
    if (!start.any((b) => b < 9 || (b > 13 && b < 32))) {
      try {
        // A character may be cut off at the end
        utf8.decode(start.length > 8 ? start.sublist(0, _lastCharStart(start)) : start);
        return true;
      } on FormatException catch (_) {}
    }

    // Anything else has some pattern, while the wrong key spreads all byte values evenly
    if (start.length < 256) return false;
    final counts = List.filled(256, 0);
    for (final b in start) {
      counts[b]++;
    }
    final expected = start.length / 256;
    final spread = counts.fold<double>(0, (sum, n) => sum + (n - expected) * (n - expected) / expected);
    return spread > 400;
  }

  static int _lastCharStart(Uint8List bytes) {
    var i = bytes.length - 1;
    while (i > bytes.length - 4 && (bytes[i] & 0xC0) == 0x80) {
      i--;
    }
    return bytes[i] < 0x80 ? bytes.length : i;
  }

  /// Returns false if any of the files is still there.
  Future<bool> deletePermanently(List<VaultItem> itemsToDelete) async {
    if (_vaultDir == null) return false;

    bool allOk = true;
    for (final item in itemsToDelete) {
      try {
        final encFile = File(p.join(_vaultDir!.path, '${item.id}.aef'));
        if (await encFile.exists()) {
          await encFile.delete();
        }
        _items.removeWhere((e) => e.id == item.id);
      } catch (e) {
        LogService.instance.error('VAULT', 'Failed to delete ${item.id}: ${_describe(e)}');
        allOk = false;
      }
    }

    try {
      await _saveMetadata();
    } catch (e) {
      LogService.instance.error('VAULT', 'Failed to save vault metadata: $e');
    }
    return allOk;
  }

  Future<File?> getDecryptedPreviewFile(VaultItem item) async {
    if (!isUnlocked || _unlockedKey == null || _vaultDir == null) return null;

    final encFile = File(p.join(_vaultDir!.path, '${item.id}.aef'));
    if (!await encFile.exists()) return null;
    if (item.isLocked || (item.keyId != null && item.keyId != _keyIdOf(_unlockedKey!))) return null;

    try {
      final cacheDir = await getTemporaryDirectory();
      final previewDir = Directory(p.join(cacheDir.path, 'vault_preview'));
      if (!await previewDir.exists()) {
        await previewDir.create(recursive: true);
      }

      final destFile = File(p.join(previewDir.path, '${item.id}_${item.fileName}'));
      if (!await destFile.exists()) {
        // Under another name until it is complete, so a half one is never opened later
        final partial = File('${destFile.path}.part');
        await _decryptFile(encFile, partial, _unlockedKey!, mac: item.mac);
        await partial.rename(destFile.path);
      }
      return destFile;
    } catch (e) {
      LogService.instance.error('VAULT', 'Failed to decrypt preview file: ${_describe(e)}');
      return null;
    }
  }

  Future<void> clearPreviewCache() async {
    try {
      final cacheDir = await getTemporaryDirectory();
      final previewDir = Directory(p.join(cacheDir.path, 'vault_preview'));
      if (await previewDir.exists()) {
        await previewDir.delete(recursive: true);
      }
    } catch (_) {}
  }
}

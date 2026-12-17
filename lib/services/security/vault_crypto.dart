import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:pointycastle/export.dart';

/// AES-256-GCM: unlike the encryption of the vault files, it notices a wrong key.
String sealBytes(Uint8List key, List<int> data) {
  final nonce = randomBytes(12);
  return base64Encode([...nonce, ..._gcm(true, key, nonce).process(Uint8List.fromList(data))]);
}

/// Null if [key] is wrong or the text was changed.
Uint8List? openSealed(Uint8List key, String sealed) {
  try {
    final bytes = base64Decode(sealed);
    return _gcm(false, key, bytes.sublist(0, 12)).process(bytes.sublist(12));
  } catch (_) {
    return null;
  }
}

GCMBlockCipher _gcm(bool encrypt, Uint8List key, Uint8List nonce) =>
    GCMBlockCipher(AESEngine())..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, Uint8List(0)));

Uint8List randomBytes(int length) {
  final random = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => random.nextInt(256)));
}

/// A key for one [purpose], made from [key].
Uint8List deriveKeyFor(Uint8List key, String purpose) =>
    Uint8List.fromList(Hmac(sha256, key).convert(utf8.encode('aerofiles::$purpose')).bytes);

/// The code a user writes down to open the vault after a reinstall: 120 random bits. That cannot be
/// guessed, so the vault key encrypted with it may stay on shared storage.
class RecoveryCode {
  const RecoveryCode._();

  static const length = 24;

  // Without I, L, O and U, which are easily misread
  static const _alphabet = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  static String generate() {
    final chars = randomBytes(length).map((b) => _alphabet[b % 32]).join();
    return [for (var i = 0; i < length; i += 4) chars.substring(i, i + 4)].join('-');
  }

  /// Forgives lower case, missing dashes and misread letters.
  static String normalize(String input) => input
      .toUpperCase()
      .replaceAll(RegExp('[^0-9A-Z]'), '')
      .replaceAll('O', '0')
      .replaceAll(RegExp('[IL]'), '1');

  /// The vault key, encrypted with [code].
  static Map<String, dynamic> wrapKey(Uint8List vaultKey, String code) {
    final salt = randomBytes(16);
    return {'version': 1, 'salt': base64Encode(salt), 'key': sealBytes(_keyOf(code, salt), vaultKey)};
  }

  static Uint8List? unwrapKey(Map<String, dynamic> json, String code) {
    try {
      return openSealed(_keyOf(code, base64Decode(json['salt'] as String)), json['key'] as String);
    } catch (_) {
      return null;
    }
  }

  static Uint8List _keyOf(String code, List<int> salt) =>
      Uint8List.fromList(Hmac(sha256, salt).convert(utf8.encode(normalize(code))).bytes);
}

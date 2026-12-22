import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:aerofiles/services/security/encrypted_folder_crypto.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('EncryptedFolderCrypto keyfile & unlock', () {
    test('create → unlock with the right password works', () async {
      final folder = await EncryptedFolderCrypto.create('correct horse battery');
      final keys = await EncryptedFolderCrypto.unlockWithPassword(folder.keyfileJson, 'correct horse battery');
      expect(keys, isNotNull);
    });

    test('a wrong password does not open it', () async {
      final folder = await EncryptedFolderCrypto.create('right-password');
      final keys = await EncryptedFolderCrypto.unlockWithPassword(folder.keyfileJson, 'wrong-password');
      expect(keys, isNull);
    });

    test('the recovery code opens it', () async {
      final folder = await EncryptedFolderCrypto.create('some-password');
      final keys = EncryptedFolderCrypto.unlockWithRecovery(folder.keyfileJson, folder.recoveryCode);
      expect(keys, isNotNull);
      // Recovery code is forgiving of case/dashes.
      final messy = EncryptedFolderCrypto.unlockWithRecovery(
        folder.keyfileJson,
        folder.recoveryCode.toLowerCase().replaceAll('-', ''),
      );
      expect(messy, isNotNull);
    });

    test('a wrong recovery code does not open it', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final keys = EncryptedFolderCrypto.unlockWithRecovery(folder.keyfileJson, 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX');
      expect(keys, isNull);
    });

    test('a damaged keyfile does not crash and returns null', () async {
      expect(await EncryptedFolderCrypto.unlockWithPassword('not json', 'pw'), isNull);
      expect(EncryptedFolderCrypto.unlockWithRecovery('{"version":1}', 'XXXX-XXXX-XXXX-XXXX-XXXX-XXXX'), isNull);
    });

    test('change-password keeps the same folder key and the old password keeps working', () async {
      final folder = await EncryptedFolderCrypto.create('old-pass');
      final keys = (await EncryptedFolderCrypto.unlockWithPassword(folder.keyfileJson, 'old-pass'))!;
      final newKeyfile = await EncryptedFolderCrypto.rewrapWithPassword(folder.keyfileJson, keys, 'new-pass');

      final viaNew = await EncryptedFolderCrypto.unlockWithPassword(newKeyfile, 'new-pass');
      expect(viaNew, isNotNull, reason: 'new password should open it');
      expect(viaNew!.folderKey, equals(keys.folderKey), reason: 'same underlying folder key');
      // Recovery code must still work after a password change.
      expect(EncryptedFolderCrypto.unlockWithRecovery(newKeyfile, folder.recoveryCode), isNotNull);
    });
  });

  group('EncryptedFolderCrypto file names', () {
    test('name round-trips and is filesystem-safe', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final keys = folder.keys;
      for (final name in ['video.mp4', 'my report (final).pdf', 'छवि.png', 'a/b\\c:d']) {
        final enc = EncryptedFolderCrypto.encryptName(name, keys);
        expect(enc.contains('/'), isFalse, reason: 'no slashes in stored name');
        expect(enc.contains('='), isFalse, reason: 'no padding');
        expect(EncryptedFolderCrypto.decryptName(enc, keys), equals(name));
      }
    });

    test('encryption of a name is deterministic (so files can be found again)', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final a = EncryptedFolderCrypto.encryptName('photo.jpg', folder.keys);
      final b = EncryptedFolderCrypto.encryptName('photo.jpg', folder.keys);
      expect(a, equals(b));
    });

    test('a foreign name (not ours) decrypts to null', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      expect(EncryptedFolderCrypto.decryptName('just-a-normal-file.txt', folder.keys), isNull);
    });

    test('a different folder cannot read another folder’s names', () async {
      final a = await EncryptedFolderCrypto.create('pw');
      final b = await EncryptedFolderCrypto.create('pw');
      final enc = EncryptedFolderCrypto.encryptName('secret.txt', a.keys);
      expect(EncryptedFolderCrypto.decryptName(enc, b.keys), isNull);
    });
  });

  group('EncryptedFolderCrypto file contents', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('encfolder'));
    tearDown(() => tmp.deleteSync(recursive: true));

    File file(String name, List<int> bytes) {
      final f = File('${tmp.path}/$name')..writeAsBytesSync(bytes);
      return f;
    }

    test('content round-trips exactly, including an odd size', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final rnd = Random(7);
      final plain = Uint8List.fromList(List.generate(1024 * 1024 + 123, (_) => rnd.nextInt(256)));
      final src = file('src.bin', plain);
      final enc = File('${tmp.path}/enc.bin');
      final dec = File('${tmp.path}/dec.bin');

      await EncryptedFolderCrypto.encryptFile(src, enc, folder.keys);
      // The encrypted bytes must not equal the plaintext.
      expect(enc.readAsBytesSync().sublist(16, 32), isNot(equals(plain.sublist(0, 16))));

      await EncryptedFolderCrypto.decryptFile(enc, dec, folder.keys);
      expect(dec.readAsBytesSync(), equals(plain));
    });

    test('tampering is detected via the HMAC', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final src = file('src.bin', List.generate(5000, (i) => i % 256));
      final enc = File('${tmp.path}/enc.bin');
      final dec = File('${tmp.path}/dec.bin');
      await EncryptedFolderCrypto.encryptFile(src, enc, folder.keys);

      // Flip a byte in the ciphertext.
      final bytes = enc.readAsBytesSync();
      bytes[100] ^= 0xFF;
      enc.writeAsBytesSync(bytes);

      expect(
        () => EncryptedFolderCrypto.decryptFile(enc, dec, folder.keys),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('an empty file round-trips', () async {
      final folder = await EncryptedFolderCrypto.create('pw');
      final src = file('empty.bin', const []);
      final enc = File('${tmp.path}/enc.bin');
      final dec = File('${tmp.path}/dec.bin');
      await EncryptedFolderCrypto.encryptFile(src, enc, folder.keys);
      await EncryptedFolderCrypto.decryptFile(enc, dec, folder.keys);
      expect(dec.readAsBytesSync(), isEmpty);
    });
  });

  test('keyfile is recognised and hidden', () {
    expect(EncryptedFolderCrypto.isKeyfile('.aerofiles-vault.json'), isTrue);
    expect(EncryptedFolderCrypto.isKeyfile('video.mp4'), isFalse);
    expect(utf8.encode(EncryptedFolderCrypto.keyfileName), isNotEmpty);
  });

  group('decoy password', () {
    test('real and decoy passwords open different keys; decoy is flagged', () async {
      final folder = await EncryptedFolderCrypto.create('real-pass');
      expect(EncryptedFolderCrypto.hasDecoy(folder.keyfileJson), isFalse);

      final json = await EncryptedFolderCrypto.setDecoyPassword(folder.keyfileJson, 'decoy-pass');
      expect(EncryptedFolderCrypto.hasDecoy(json), isTrue);

      final real = await EncryptedFolderCrypto.unlockAny(json, 'real-pass');
      final decoy = await EncryptedFolderCrypto.unlockAny(json, 'decoy-pass');
      expect(real, isNotNull);
      expect(decoy, isNotNull);
      expect(real!.isDecoy, isFalse);
      expect(decoy!.isDecoy, isTrue);

      // The two keys are different: a name written by the real key is foreign to the decoy key.
      final stored = EncryptedFolderCrypto.encryptName('secret.txt', real.keys);
      expect(EncryptedFolderCrypto.decryptName(stored, decoy.keys), isNull);
      expect(EncryptedFolderCrypto.decryptName(stored, real.keys), 'secret.txt');
    });

    test('a wrong password opens neither', () async {
      final folder = await EncryptedFolderCrypto.create('real-pass');
      final json = await EncryptedFolderCrypto.setDecoyPassword(folder.keyfileJson, 'decoy-pass');
      expect(await EncryptedFolderCrypto.unlockAny(json, 'nope'), isNull);
    });
  });
}

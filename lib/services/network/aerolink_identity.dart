import 'dart:convert';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// The certificate this device's AeroLink server shows. Devices remember it when they pair, so
/// nobody else on the network can pretend to be this one or read what is sent.
class AeroLinkIdentity {
  const AeroLinkIdentity({required this.certificatePem, required this.privateKeyPem});

  final String certificatePem;
  final String privateKeyPem;

  /// A new identity, valid for 20 years. Takes a moment, so it runs in the background.
  static Future<AeroLinkIdentity> create() => compute((_) => _create(), null);

  static AeroLinkIdentity _create() {
    final pair = CryptoUtils.generateEcKeyPair();
    final privateKey = pair.privateKey as ECPrivateKey;
    final publicKey = pair.publicKey as ECPublicKey;
    final csr = X509Utils.generateEccCsrPem({'CN': 'AeroLink'}, privateKey, publicKey);
    return AeroLinkIdentity(
      certificatePem: X509Utils.generateSelfSignedCertificate(privateKey, csr, 7300),
      privateKeyPem: CryptoUtils.encodeEcPrivateKeyToPem(privateKey),
    );
  }

  SecurityContext get context => SecurityContext(withTrustedRoots: false)
    ..useCertificateChainBytes(certificatePem.codeUnits)
    ..usePrivateKeyBytes(privateKeyPem.codeUnits);

  Map<String, String> toJson() => {'certificate': certificatePem, 'key': privateKeyPem};

  static AeroLinkIdentity? fromJson(Map<String, dynamic> json) {
    final certificate = json['certificate'] as String? ?? '';
    final key = json['key'] as String? ?? '';
    if (certificate.isEmpty || key.isEmpty) return null;
    return AeroLinkIdentity(certificatePem: certificate, privateKeyPem: key);
  }

  /// SHA-256 of this certificate, as [fingerprintOf] gives it for the certificate a server shows.
  String get fingerprint =>
      sha256.convert(base64Decode(certificatePem.replaceAll(RegExp(r'-----[^-]+-----|\s'), ''))).toString();

  /// A client that only talks to the server showing the certificate [fingerprint].
  static HttpClient clientFor(String fingerprint) =>
      HttpClient(context: SecurityContext(withTrustedRoots: false))
        ..badCertificateCallback = (certificate, _, _) => fingerprintOf(certificate) == fingerprint;

  static String fingerprintOf(X509Certificate certificate) => sha256.convert(certificate.der).toString();
}

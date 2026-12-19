import 'dart:io';

import 'package:crypto/crypto.dart';

import '../settings_service.dart';

/// Lets the app use servers whose certificate Android cannot verify, which is the usual case for a
/// NAS at home. Only the exact certificates the user accepted for that server are allowed.
class TrustedCertificates extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..badCertificateCallback = _isTrusted;

  static bool _isTrusted(X509Certificate certificate, String host, int port) {
    final id = fingerprint(certificate);
    return SettingsService.instance.savedConnections.any(
      (c) =>
          (c.host.toLowerCase() == host.toLowerCase() || c.remoteHost.toLowerCase() == host.toLowerCase()) &&
          c.port == port &&
          c.trustedCertificates.contains(id),
    );
  }

  static String fingerprint(X509Certificate certificate) => sha256.convert(certificate.der).toString();

  /// The certificates of a server that Android does not trust, its own one last. Empty if all is
  /// well. Nothing is sent to the server. Throws if it has no secure connection.
  static Future<List<String>> untrusted(String host, int port) async {
    final found = <String>{};
    final socket = await SecureSocket.connect(
      host,
      port,
      timeout: const Duration(seconds: 6),
      onBadCertificate: (certificate) {
        found.add(fingerprint(certificate));
        return true; // To see all of them. The connection is closed right away
      },
    );
    final own = socket.peerCertificate;
    socket.destroy();
    if (found.isEmpty || own == null) return found.toList();
    final id = fingerprint(own);
    return [...found.where((f) => f != id), id];
  }
}

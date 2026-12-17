import 'package:flutter/services.dart';

import '../log_service.dart';

/// Encrypts short secrets with a key in the Android Keystore. The result can be stored anywhere,
/// but only be read by this installation of the app.
class SecretStore {
  const SecretStore._();

  static const _channel = MethodChannel('com.aerofiles.app/storage');

  /// Null if it is not possible here. Never returns something that cannot be read again.
  static Future<String?> protect(String text) async {
    final secret = await _call('protectSecret', text);
    return secret != null && await reveal(secret) == text ? secret : null;
  }

  /// Null if the secret cannot be read (any more).
  static Future<String?> reveal(String secret) => _call('revealSecret', secret);

  static Future<String?> _call(String method, String value) async {
    try {
      return await _channel.invokeMethod<String>(method, {'value': value});
    } on MissingPluginException {
      return null; // Not on Android
    } catch (e) {
      LogService.instance.warn('SECRETS', '$method failed: ${e is PlatformException ? e.message : e.runtimeType}');
      return null;
    }
  }
}

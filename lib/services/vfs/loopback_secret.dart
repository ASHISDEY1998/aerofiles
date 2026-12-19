import 'dart:io';
import 'dart:math';

/// Any app on the phone can reach a server on 127.0.0.1. Its addresses therefore start with a
/// random part that only the player is given.
class LoopbackSecret {
  LoopbackSecret() : value = _random();

  final String value;

  static String _random() {
    final random = Random.secure();
    return List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }

  /// True if [request] knows the secret. Otherwise it was already answered.
  Future<bool> admit(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.isNotEmpty && _same(segments.first, value)) return true;
    request.response.statusCode = HttpStatus.forbidden;
    await request.response.close().catchError((_) => request.response);
    return false;
  }

  static bool _same(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../models/network_connection.dart';
import '../log_service.dart';
import '../transfer_manager_service.dart';
import 'lan_scanner_service.dart';

/// Why a server could not be reached at home or away.
enum RouteProblem {
  /// Neither address answered, and Tailscale did not help.
  unreachable,

  /// The server is away from home, but Tailscale is not installed.
  noTailscale,
}

typedef RouteResult = ({NetworkConnection? connection, RouteProblem? problem});

/// Finds the way to a server: its home address on the same network, otherwise its remote
/// address through Tailscale, which is switched on for it and off again afterwards.
class ServerRoute {
  ServerRoute._();

  static const _channel = MethodChannel('com.aerofiles.app/storage');

  /// Milliseconds to reach host:port, or null. Replaced in tests.
  @visibleForTesting
  static Future<int?> Function(String host, int port) probe =
      (host, port) => LanScannerService.pingHost(host, port, timeoutMs: 1500);

  /// How long to wait for the server after Tailscale was asked to connect. The first time, the
  /// user may also have to allow Tailscale's VPN.
  @visibleForTesting
  static Duration tailscaleWait = const Duration(seconds: 30);

  @visibleForTesting
  static Duration retryEvery = const Duration(seconds: 1);

  /// True if this app switched Tailscale on, so it may also switch it off.
  static bool _startedTailscale = false;
  static bool get startedTailscale => _startedTailscale;

  static VoidCallback? _pendingRelease;
  static Timer? _releaseTimer;

  /// A transfer chosen just before the server was left may only start a moment later.
  @visibleForTesting
  static Duration releaseDelay = const Duration(seconds: 3);

  static void _cancelPendingRelease() {
    _releaseTimer?.cancel();
    _releaseTimer = null;
    final pending = _pendingRelease;
    if (pending == null) return;
    TransferManagerService.instance.tasks.removeListener(pending);
    _pendingRelease = null;
  }

  static Future<bool> isTailscaleInstalled() async {
    try {
      return await _channel.invokeMethod<bool>('tailscaleInstalled') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _send(String method) async {
    try {
      return await _channel.invokeMethod<bool>(method) ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Where [conn] answers. [onStatus] tells what is being tried, for the user.
  static Future<RouteResult> reach(NetworkConnection conn, {void Function(String status)? onStatus}) async {
    _cancelPendingRelease(); // A server is opened again: Tailscale stays on
    if (await probe(conn.host, conn.port) != null || !conn.hasRemote) {
      // Without a remote address there is nothing else to try: connecting says what is wrong
      return (connection: conn, problem: null);
    }
    final remote = conn.viaRemote;
    if (await probe(remote.host, remote.port) != null) return (connection: remote, problem: null);

    if (!await isTailscaleInstalled()) return (connection: null, problem: RouteProblem.noTailscale);
    onStatus?.call('Turning on Tailscale…');
    LogService.instance.info('ROUTE', 'Away from home: switching on Tailscale for ${conn.name}');
    if (!await _send('tailscaleConnect')) return (connection: null, problem: RouteProblem.unreachable);
    _startedTailscale = true;

    onStatus?.call('Connecting to ${conn.name} through Tailscale…');
    final watch = Stopwatch()..start();
    while (watch.elapsed < tailscaleWait) {
      if (await probe(remote.host, remote.port) != null) return (connection: remote, problem: null);
      await Future<void>.delayed(retryEvery);
    }
    return (connection: null, problem: RouteProblem.unreachable);
  }

  /// Switches Tailscale off again if this app switched it on, once no transfer needs it.
  static void release() {
    if (!_startedTailscale) return;
    _cancelPendingRelease();
    _releaseTimer = Timer(releaseDelay, _releaseNow);
  }

  static Future<void> _releaseNow() async {
    _releaseTimer = null;
    if (!_startedTailscale) return;
    final transfers = TransferManagerService.instance.tasks;
    if (transfers.value.any((t) => t.isActive)) {
      void whenDone() {
        if (transfers.value.any((t) => t.isActive)) return;
        _cancelPendingRelease();
        _releaseNow();
      }

      _pendingRelease = whenDone;
      transfers.addListener(whenDone);
      return;
    }
    _startedTailscale = false;
    LogService.instance.info('ROUTE', 'Switching Tailscale off again');
    await _send('tailscaleDisconnect');
  }
}

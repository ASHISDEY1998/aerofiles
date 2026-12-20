import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';

import '../../models/network_connection.dart';
import '../log_service.dart';
import '../media/media_player_service.dart';
import '../transfer_manager_service.dart';
import 'lan_scanner_service.dart';
import '../settings_service.dart';

/// Why a server could not be reached at home or away.
enum RouteProblem {
  /// Neither address answered, and Tailscale did not help.
  unreachable,

  /// The server is away from home, but Tailscale is not installed.
  noTailscale,
}

typedef RouteResult = ({NetworkConnection? connection, RouteProblem? problem});

/// Finds the way to a server: its home address on the same network, otherwise its remote
/// address through Tailscale, which is switched on for it. Tailscale stays on while AeroFiles is
/// open, and goes off a chosen time after leaving the app (Settings), once no transfer needs it.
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

  /// How long after leaving AeroFiles Tailscale is switched off again; null keeps it on.
  /// From Settings, replaced in tests.
  @visibleForTesting
  static Duration? Function() offDelay = () {
    final minutes = SettingsService.instance.tailscaleOffMinutes;
    return minutes < 0 ? null : Duration(minutes: minutes);
  };

  static _AppWatcher? _watcher;

  /// Follows the app going to the background and back. Called once at start.
  static void watchApp() {
    if (_watcher != null) return;
    _watcher = _AppWatcher();
    WidgetsBinding.instance.addObserver(_watcher!);
  }

  /// The app was left: Tailscale goes off after the chosen time, if AeroFiles switched it on.
  @visibleForTesting
  static void appLeft() {
    if (!_startedTailscale) return;
    final delay = offDelay();
    if (delay == null) return;
    _cancelPendingRelease();
    LogService.instance.info('ROUTE', 'App left: Tailscale goes off in ${delay.inMinutes} min');
    _releaseTimer = Timer(delay, _releaseNow);
  }

  /// Back in the app: Tailscale stays on.
  @visibleForTesting
  static void appReturned() => _cancelPendingRelease();

  /// The app is closing: switch off now, unless the user keeps it on or a transfer needs it.
  @visibleForTesting
  static void appClosing() {
    if (!_startedTailscale || offDelay() == null) return;
    _cancelPendingRelease();
    _releaseNow();
  }

  static void _cancelPendingRelease() {
    _releaseTimer?.cancel();
    _releaseTimer = null;
    final pending = _pendingRelease;
    if (pending == null) return;
    TransferManagerService.instance.tasks.removeListener(pending);
    MediaPlayerService.playingNow.removeListener(pending);
    _pendingRelease = null;
  }

  /// True if [host] answers on [port] now, without turning anything on.
  static Future<bool> answers(String host, int port) async => await probe(host, port) != null;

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

  /// A copy or move, or something playing (music from the server in the background).
  static bool _busy() =>
      TransferManagerService.instance.tasks.value.any((t) => t.isActive) || MediaPlayerService.playingNow.value > 0;

  static Future<void> _releaseNow() async {
    _releaseTimer = null;
    if (!_startedTailscale) return;
    if (_busy()) {
      // Wait until nothing needs the server any more
      void whenIdle() {
        if (_busy()) return;
        _cancelPendingRelease();
        _releaseNow();
      }

      _pendingRelease = whenIdle;
      TransferManagerService.instance.tasks.addListener(whenIdle);
      MediaPlayerService.playingNow.addListener(whenIdle);
      return;
    }
    _startedTailscale = false;
    LogService.instance.info('ROUTE', 'Switching Tailscale off again');
    await _send('tailscaleDisconnect');
  }
}

class _AppWatcher with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
        ServerRoute.appLeft();
      case AppLifecycleState.resumed:
        ServerRoute.appReturned();
      case AppLifecycleState.detached:
        ServerRoute.appClosing();
      default:
        break;
    }
  }
}

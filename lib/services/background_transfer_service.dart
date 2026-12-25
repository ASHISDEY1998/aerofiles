import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'log_service.dart';

/// Talks to the native foreground service (TransferService.kt) that keeps transfers alive and shows
/// their progress while the app is in the background or closed.
class BackgroundTransferService {
  static const MethodChannel channel = MethodChannel('com.aerofiles.app/transfers');

  @visibleForTesting
  static bool enabled = Platform.isAndroid;

  /// [onOpenTransfers]: the user tapped the notification.
  /// [onScreenClosed]: the app was closed but this isolate stays alive to finish the transfer.
  static void init({
    required void Function() onOpenTransfers,
    required void Function() onScreenClosed,
  }) {
    channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'openTransfers':
          onOpenTransfers();
        case 'screenClosed':
          onScreenClosed();
      }
    });
  }

  static Future<void> update({
    required String title,
    required String content,
    required int percent,
    bool waiting = false,
  }) =>
      _invoke('update', {
        'title': title,
        'content': content,
        'percent': percent,
        'waiting': waiting,
      });

  /// True while web downloads still need the service a finished transfer wants to stop.
  static bool Function()? stillBusy;

  /// Ends background mode. [title] and [content] are shown only if the app is not on screen.
  static Future<void> stop({String? title, String? content}) async {
    if (stillBusy?.call() ?? false) return;
    await _invoke('stop', {'title': title, 'content': content});
  }

  static const _askedBatteryKey = 'asked_battery_unrestricted';

  static Future<bool> isBatteryUnrestricted() async {
    if (!enabled) return true;
    try {
      return await Permission.ignoreBatteryOptimizations.isGranted;
    } catch (_) {
      return false;
    }
  }

  /// Shows Android's "let app always run in background" question.
  static Future<bool> requestBatteryUnrestricted() async {
    if (!enabled) return true;
    try {
      final granted = await Permission.ignoreBatteryOptimizations.request().isGranted;
      LogService.instance.info('TRANSFER', 'Unrestricted battery use allowed: $granted');
      return granted;
    } catch (e) {
      LogService.instance.warn('TRANSFER', 'Battery permission request failed: $e');
      return false;
    }
  }

  /// Asks on the first transfer only; a refusal is respected and can be changed in Settings.
  static Future<void> askBatteryUnrestrictedOnce() async {
    if (!enabled) return;
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_askedBatteryKey) ?? false) return;
    if (await isBatteryUnrestricted()) return;
    await prefs.setBool(_askedBatteryKey, true);
    await requestBatteryUnrestricted();
  }

  static Future<void> _invoke(String method, Map<String, dynamic> arguments) async {
    if (!enabled) return;
    try {
      await channel.invokeMethod(method, arguments);
    } catch (_) {}
  }
}

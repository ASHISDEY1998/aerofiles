import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import '../models/usb_drive_info.dart';
import 'log_service.dart';

class ExternalViewRequest {
  final String path;
  final String mimeType;
  const ExternalViewRequest({required this.path, required this.mimeType});
}

class UsbService {
  static final UsbService instance = UsbService._();
  UsbService._();

  // Dedicated channel prevents collision with MediaPlayerService audio/storage handlers
  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/usb');

  final ValueNotifier<List<UsbDriveInfo>> usbDrives = ValueNotifier<List<UsbDriveInfo>>([]);

  UsbDriveInfo? _pendingUsbDrive;
  HomeShortcut? _pendingShortcut;
  Function(HomeShortcut shortcut)? _onShortcutRequested;

  /// Taps on home screen widgets. One that came before the app was ready waits for this.
  set onShortcutRequested(Function(HomeShortcut shortcut)? callback) {
    _onShortcutRequested = callback;
    if (callback != null && _pendingShortcut != null) {
      final shortcut = _pendingShortcut!;
      _pendingShortcut = null;
      Future.microtask(() => callback(shortcut));
    }
  }

  String? _lastShortcut;
  DateTime _lastShortcutAt = DateTime(0);

  void _dispatchShortcut(HomeShortcut shortcut) {
    // The same tap can arrive twice while the app starts: the second would undo the first
    final key = '${shortcut.kind}|${shortcut.target}';
    final now = DateTime.now();
    if (key == _lastShortcut && now.difference(_lastShortcutAt) < const Duration(seconds: 3)) return;
    _lastShortcut = key;
    _lastShortcutAt = now;
    if (_onShortcutRequested != null) {
      _onShortcutRequested!(shortcut);
    } else {
      _pendingShortcut = shortcut;
    }
  }

  static HomeShortcut? _shortcutFrom(Map<dynamic, dynamic>? args) {
    final kind = args?['kind'] as String? ?? '';
    final target = args?['target'] as String? ?? '';
    return kind.isEmpty ? null : HomeShortcut(kind, target);
  }
  ExternalViewRequest? _pendingViewRequest;

  Function(UsbDriveInfo drive)? _onUsbDriveOpenRequested;
  Function(ExternalViewRequest req)? _onExternalViewRequested;

  set onUsbDriveOpenRequested(Function(UsbDriveInfo drive)? callback) {
    _onUsbDriveOpenRequested = callback;
    if (callback != null && _pendingUsbDrive != null) {
      final drive = _pendingUsbDrive!;
      _pendingUsbDrive = null;
      Future.microtask(() => callback(drive));
    }
  }

  Function(UsbDriveInfo drive)? get onUsbDriveOpenRequested => _onUsbDriveOpenRequested;

  set onExternalViewRequested(Function(ExternalViewRequest req)? callback) {
    _onExternalViewRequested = callback;
    if (callback != null && _pendingViewRequest != null) {
      final req = _pendingViewRequest!;
      _pendingViewRequest = null;
      Future.microtask(() => callback(req));
    }
  }

  Function(ExternalViewRequest req)? get onExternalViewRequested => _onExternalViewRequested;

  String? _pendingSharedText;
  Function(String text)? _onSharedText;

  /// Text another app shared with AeroFiles.
  set onSharedText(Function(String text)? callback) {
    _onSharedText = callback;
    final pending = _pendingSharedText;
    if (callback != null && pending != null) {
      _pendingSharedText = null;
      callback(pending);
    }
  }

  void _dispatchSharedText(String? text) {
    if (text == null || text.isEmpty) return;
    if (_onSharedText != null) {
      _onSharedText!(text);
    } else {
      _pendingSharedText = text;
    }
  }

  Future<void> init() async {
    _channel.setMethodCallHandler(_handleMethodCall);
    // A widget tap that started the screen again while the app kept running waits there
    WidgetsBinding.instance.addObserver(_ResumeWatcher(_checkPendingShortcut));
    await refresh();
    await _checkInitialIntents();
  }

  Future<void> _checkPendingShortcut() async {
    try {
      final shortcut = _shortcutFrom(await _channel.invokeMethod<Map<dynamic, dynamic>>('getInitialShortcut'));
      if (shortcut != null) _dispatchShortcut(shortcut);
    } catch (_) {}
  }

  Future<void> _checkInitialIntents() async {
    try {
      if (Platform.isAndroid) {
        final initialUsb = await _channel.invokeMethod<Map<dynamic, dynamic>>('getInitialUsbIntent');
        if (initialUsb != null && initialUsb['path'] != null) {
          final path = initialUsb['path'] as String;
          final name = (initialUsb['name'] as String?) ?? 'USB Drive';
          if (path.isNotEmpty) {
            final drive = _findOrCreateDrive(path, name);
            _dispatchUsbOpen(drive);
          }
        }

        _dispatchSharedText(await _channel.invokeMethod<String>('getInitialSharedText'));

        final initialShortcut = _shortcutFrom(await _channel.invokeMethod<Map<dynamic, dynamic>>('getInitialShortcut'));
        if (initialShortcut != null) _dispatchShortcut(initialShortcut);

        final initialView = await _channel.invokeMethod<Map<dynamic, dynamic>>('getInitialViewIntent');
        if (initialView != null && initialView['path'] != null) {
          final path = initialView['path'] as String;
          final type = (initialView['type'] as String?) ?? '';
          if (path.isNotEmpty) {
            _dispatchExternalView(ExternalViewRequest(path: path, mimeType: type));
          }
        }
      }
    } catch (e) {
      LogService.instance.warn('USB', 'Error checking initial USB/view intents: $e');
    }
  }

  UsbDriveInfo _findOrCreateDrive(String path, String name) {
    return usbDrives.value.firstWhere(
      (d) => d.path == path,
      orElse: () => UsbDriveInfo(
        path: path,
        name: name,
        uuid: 'usb',
        isRemovable: true,
        totalBytes: 0,
        freeBytes: 0,
        usedBytes: 0,
      ),
    );
  }

  void _dispatchUsbOpen(UsbDriveInfo drive) {
    if (_onUsbDriveOpenRequested != null) {
      _onUsbDriveOpenRequested!(drive);
    } else {
      _pendingUsbDrive = drive;
    }
  }

  void _dispatchExternalView(ExternalViewRequest req) {
    if (_onExternalViewRequested != null) {
      _onExternalViewRequested!(req);
    } else {
      _pendingViewRequest = req;
    }
  }

  Future<void> _handleMethodCall(MethodCall call) async {
    if (call.method == 'onUsbStateChanged') {
      await refresh();
    } else if (call.method == 'onUsbIntent') {
      final args = call.arguments as Map<dynamic, dynamic>?;
      if (args != null && args['path'] != null) {
        final path = args['path'] as String;
        final name = (args['name'] as String?) ?? 'USB Drive';
        if (path.isNotEmpty) {
          await refresh();
          _dispatchUsbOpen(_findOrCreateDrive(path, name));
        }
      }
    } else if (call.method == 'onShortcut') {
      final shortcut = _shortcutFrom(call.arguments as Map<dynamic, dynamic>?);
      if (shortcut != null) _dispatchShortcut(shortcut);
    } else if (call.method == 'onSharedText') {
      _dispatchSharedText(call.arguments as String?);
    } else if (call.method == 'onViewIntent') {
      final args = call.arguments as Map<dynamic, dynamic>?;
      if (args != null && args['path'] != null) {
        final path = args['path'] as String;
        final type = (args['type'] as String?) ?? '';
        if (path.isNotEmpty) {
          _dispatchExternalView(ExternalViewRequest(path: path, mimeType: type));
        }
      }
    }
  }

  Future<void> refresh() async {
    final List<UsbDriveInfo> list = [];

    // 1. Query native storage volumes over dedicated USB method channel
    try {
      if (Platform.isAndroid) {
        final res = await _channel.invokeMethod<List<dynamic>>('getUsbDrives');
        if (res != null) {
          for (final item in res) {
            if (item is Map) {
              list.add(UsbDriveInfo.fromMap(Map<String, dynamic>.from(item)));
            }
          }
        }
      }
    } catch (e) {
      LogService.instance.error('USB', 'Native getUsbDrives failed: $e');
    }

    // 2. Direct check on Android /storage directory for any mounted OTG block
    try {
      if (Platform.isAndroid) {
        final storageDir = Directory('/storage');
        if (await storageDir.exists()) {
          final entries = await storageDir.list().toList();
          for (final entity in entries) {
            if (entity is Directory) {
              final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
              if (name != 'emulated' && name != 'self' && name != 'knox') {
                if (!list.any((d) => d.path == entity.path)) {
                  list.add(UsbDriveInfo(
                    path: entity.path,
                    name: 'USB Drive ($name)',
                    uuid: name,
                    isRemovable: true,
                    totalBytes: 0,
                    freeBytes: 0,
                    usedBytes: 0,
                  ));
                }
              }
            }
          }
        }
      }
    } catch (_) {}

    usbDrives.value = list;
    LogService.instance.info('USB', 'Discovered ${list.length} external USB/OTG storage device(s)');
  }

  Future<void> checkAndNotify() async {
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod('checkUsbAndNotify');
      }
    } catch (_) {}
  }

  Future<void> dismissNotification() async {
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod('dismissUsbNotification');
      }
    } catch (_) {}
  }
}

/// A tap on a home screen widget: a favorite folder or server, or the recent files.
class HomeShortcut {
  /// folder, server or recent
  final String kind;
  final String target;

  const HomeShortcut(this.kind, this.target);
}

class _ResumeWatcher with WidgetsBindingObserver {
  final VoidCallback onResumed;
  _ResumeWatcher(this.onResumed);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) onResumed();
  }
}

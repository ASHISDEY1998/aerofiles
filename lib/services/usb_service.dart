import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/usb_drive_info.dart';
import 'log_service.dart';

class UsbService {
  static final UsbService instance = UsbService._();
  UsbService._();

  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/storage');

  final ValueNotifier<List<UsbDriveInfo>> usbDrives = ValueNotifier<List<UsbDriveInfo>>([]);
  
  Function(UsbDriveInfo drive)? onUsbDriveOpenRequested;

  Future<void> init() async {
    _channel.setMethodCallHandler(_handleMethodCall);
    await refresh();
    _checkInitialIntent();
  }

  Future<void> _checkInitialIntent() async {
    try {
      if (Platform.isAndroid) {
        final initial = await _channel.invokeMethod<Map<dynamic, dynamic>>('getInitialUsbIntent');
        if (initial != null && initial['path'] != null) {
          final path = initial['path'] as String;
          final name = (initial['name'] as String?) ?? 'USB Drive';
          final drive = UsbDriveInfo(
            path: path,
            name: name,
            uuid: 'usb',
            isRemovable: true,
            totalBytes: 0,
            freeBytes: 0,
            usedBytes: 0,
          );
          onUsbDriveOpenRequested?.call(drive);
        }
      }
    } catch (e) {
      LogService.instance.warn('USB', 'Error checking initial USB intent: $e');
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
        final drive = usbDrives.value.firstWhere(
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
        onUsbDriveOpenRequested?.call(drive);
      }
    }
  }

  Future<void> refresh() async {
    final List<UsbDriveInfo> list = [];

    // 1. Query native storage volumes over method channel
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

    // 2. Direct check on Linux / Android /storage directory for any mounted OTG block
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

  Future<void> dismissNotification() async {
    try {
      if (Platform.isAndroid) {
        await _channel.invokeMethod('dismissUsbNotification');
      }
    } catch (_) {}
  }
}

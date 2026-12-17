import 'dart:async';
import 'dart:io';
import 'package:network_info_plus/network_info_plus.dart';
import '../log_service.dart';

class DiscoveredDevice {
  final String ip;
  final String hostname;
  final int port;
  final String serviceType; // SMB, SFTP, WebDAV, FTP
  final int? pingMs;

  const DiscoveredDevice({
    required this.ip,
    required this.hostname,
    required this.port,
    required this.serviceType,
    this.pingMs,
  });
}

class LanScannerService {
  final _networkInfo = NetworkInfo();

  /// Gets the current Wi-Fi IP address.
  Future<String?> getLocalIp() async {
    try {
      return await _networkInfo.getWifiIP();
    } catch (_) {
      return null;
    }
  }

  /// Scans the local network for active file sharing and storage servers.
  Future<List<DiscoveredDevice>> scanLocalNetwork({
    void Function(double progress)? onProgress,
    int hostRange = 254,
  }) async {
    final List<DiscoveredDevice> discovered = [];

    String? localIp = await getLocalIp();
    if (localIp == null || localIp.isEmpty || localIp == '127.0.0.1') {
      LogService.instance.warn('LAN_SCAN', 'No valid Wi-Fi IP found for LAN scan');
      return discovered;
    }

    final subnet = localIp.substring(0, localIp.lastIndexOf('.'));
    LogService.instance.info('LAN_SCAN', 'Scanning subnet: $subnet.1-$hostRange (local: $localIp)');

    final totalHosts = hostRange;
    int completed = 0;

    // In batches, to protect Android socket descriptor limits (each host takes one socket per port)
    const batchSize = 32;
    for (int batchStart = 1; batchStart <= totalHosts; batchStart += batchSize) {
      final batchEnd = (batchStart + batchSize - 1).clamp(1, totalHosts);
      final batchFutures = <Future<void>>[];

      for (int i = batchStart; i <= batchEnd; i++) {
        final targetIp = '$subnet.$i';
        if (targetIp == localIp) {
          completed++;
          continue;
        }

        batchFutures.add(_probeHost(targetIp).then((device) {
          if (device != null) {
            discovered.add(device);
          }
          completed++;
          onProgress?.call(completed / totalHosts);
        }));
      }

      await Future.wait(batchFutures);
    }

    LogService.instance.info('LAN_SCAN', 'Scan complete. Found ${discovered.length} devices');
    return discovered;
  }

  /// Probes the storage services the app can open, all at once, and returns the first in this order.
  Future<DiscoveredDevice?> _probeHost(String ip) async {
    final found = await Future.wait([
      _testPort(ip, 445, 'SMB (Windows/NAS/Samba)', 'SMB'),
      _testPort(ip, 22, 'SFTP (Linux / SSH Storage)', 'SFTP'),
      _testPort(ip, 5000, 'Synology NAS / WebDAV', 'WebDAV'),
      _testPort(ip, 80, 'WebDAV / HTTP Server', 'WebDAV / HTTP'),
    ]);
    return found.nonNulls.firstOrNull;
  }

  Future<DiscoveredDevice?> _testPort(String ip, int port, String description, String serviceType) async {
    final sw = Stopwatch()..start();
    try {
      final socket = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 320),
      );
      socket.destroy();
      sw.stop();

      // Attempt reverse DNS lookup
      String resolvedHost = description;
      try {
        final hostLookup = await InternetAddress(ip).reverse().timeout(const Duration(milliseconds: 250));
        if (hostLookup.host.isNotEmpty && hostLookup.host != ip) {
          resolvedHost = '${hostLookup.host} ($serviceType)';
        }
      } catch (_) {}

      return DiscoveredDevice(
        ip: ip,
        hostname: resolvedHost,
        port: port,
        serviceType: serviceType,
        pingMs: sw.elapsedMilliseconds,
      );
    } catch (_) {
      return null;
    }
  }

  /// Quick ping check to see if a specific host and port are reachable.
  static Future<int?> pingHost(String host, int port, {int timeoutMs = 600}) async {
    final sw = Stopwatch()..start();
    try {
      final socket = await Socket.connect(
        host,
        port,
        timeout: Duration(milliseconds: timeoutMs),
      );
      socket.destroy();
      sw.stop();
      return sw.elapsedMilliseconds;
    } catch (_) {
      return null;
    }
  }
}

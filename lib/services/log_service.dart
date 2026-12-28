import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'recycle_bin_service.dart';

class LogEntry {
  final DateTime timestamp;
  final String level;
  final String tag;
  final String message;
  final String? error;

  LogEntry({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
    this.error,
  });

  @override
  String toString() {
    final timeStr = timestamp.toIso8601String().substring(0, 19).replaceAll('T', ' ');
    final errStr = error != null ? '\n  Error: $error' : '';
    return '[$timeStr] [$level] [$tag] $message$errStr';
  }
}

class LogService extends ChangeNotifier {
  static final LogService instance = LogService._();
  LogService._();

  static const String _prefKey = 'diagnostics_logging_enabled';
  bool _isLoggingEnabled = false;
  File? _logFile;

  static const String _copyKey = 'diagnostics_copy_to_downloads';
  bool _copyToDownloads = false;

  /// A copy of the log anyone can open from the Download folder, even when the app will not start.
  @visibleForTesting
  File downloadCopy = File('/storage/emulated/0/Download/AeroFiles-log.txt');

  bool get copiesToDownloads => _copyToDownloads;

  Future<void> setCopyToDownloads(bool on) async {
    _copyToDownloads = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_copyKey, on);
    if (on && !_isLoggingEnabled) {
      await setLoggingEnabled(true);
    } else {
      notifyListeners();
    }
    if (on) await _writeDownloadCopy();
  }

  /// Writes the whole log, with passwords hidden, so it also has what the Android side added.
  Future<void> _writeDownloadCopy() async {
    try {
      await downloadCopy.writeAsString(await getLogContent(), flush: true);
    } catch (e) {
      debugPrint('Could not copy the log to Download: $e');
    }
  }

  /// Notes in the log why Android closed the app, once for each time it happened.
  Future<void> _noteLastExit(SharedPreferences prefs) async {
    try {
      final exit = await _nativeChannel.invokeMapMethod<String, dynamic>('lastExit');
      if (exit == null || exit['time'] == prefs.getInt('diagnostics_last_exit')) return;
      await prefs.setInt('diagnostics_last_exit', exit['time'] as int);
      error('CRASH', exit['text'] as String);
    } catch (_) {}
  }
  final List<LogEntry> _recentEntries = [];
  int _entryCount = 0;
  final List<String> _pendingLines = [];
  Future<void>? _activeFlush;

  static const MethodChannel _nativeChannel = MethodChannel('com.aerofiles.app/storage');

  bool get isLoggingEnabled => _isLoggingEnabled;
  int get entryCount => _entryCount;
  List<LogEntry> get recentEntries => List.unmodifiable(_recentEntries);

  int get logSizeBytes {
    try {
      if (_logFile != null && _logFile!.existsSync()) {
        return _logFile!.lengthSync();
      }
    } catch (_) {}
    return 0;
  }

  String get logSizeText {
    final bytes = logSizeBytes;
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @visibleForTesting
  Future<void> configureForTesting(File logFile, {bool enabled = true}) async {
    await flush();
    _pendingLines.clear();
    _logFile = logFile;
    _isLoggingEnabled = enabled;
    _recentEntries.clear();
    _entryCount = 0;
  }

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _isLoggingEnabled = prefs.getBool(_prefKey) ?? false;
      _copyToDownloads = prefs.getBool(_copyKey) ?? false;

      final docsDir = await getApplicationDocumentsDirectory();
      _logFile = File(p.join(docsDir.path, 'aerofiles_debug.log'));

      // Keep the newer half of a log that has grown large
      if (_logFile!.existsSync() && _logFile!.lengthSync() > 2 << 20) {
        final bytes = await _logFile!.readAsBytes();
        await _logFile!.writeAsBytes(bytes.sublist(bytes.length - (1 << 20)));
      }

      if (_logFile!.existsSync()) {
        final lines = const LineSplitter()
            .convert(utf8.decode(await _logFile!.readAsBytes(), allowMalformed: true));
        _entryCount = lines.length;
      }

      if (_isLoggingEnabled) {
        info('APP', 'Logging service initialized (Session start)');
      }
      if (_isLoggingEnabled) await _noteLastExit(prefs);
      await _syncNativeDiagnostics();
      if (_isLoggingEnabled && _copyToDownloads) await _writeDownloadCopy();
    } catch (e) {
      debugPrint('LogService init error: $e');
    }
  }

  Future<void> setLoggingEnabled(bool enabled) async {
    _isLoggingEnabled = enabled;
    notifyListeners();

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefKey, enabled);

      if (enabled) {
        info('APP', 'Diagnostics logging ENABLED by user');
      } else {
        info('APP', 'Diagnostics logging DISABLED by user');
      }
      await _syncNativeDiagnostics();
    } catch (_) {}
  }

  /// Lets the Android side (main-thread watchdog, surface + lifecycle events) append to the same log file.
  Future<void> _syncNativeDiagnostics() async {
    if (!Platform.isAndroid) return;
    try {
      await flush();
      await _nativeChannel.invokeMethod('setNativeDiagnostics', {
        'logPath': _isLoggingEnabled ? _logFile?.path : null,
      });
    } catch (e) {
      debugPrint('Native diagnostics sync failed: $e');
    }
  }

  void info(String tag, String message) {
    log(tag, message, level: 'INFO');
  }

  void warn(String tag, String message) {
    log(tag, message, level: 'WARN');
  }

  void error(String tag, String message, [dynamic error, StackTrace? stackTrace]) {
    String? errDetails;
    if (error != null) {
      errDetails = error.toString();
      if (stackTrace != null) {
        errDetails += '\nStackTrace:\n$stackTrace';
      }
    }
    log(tag, message, level: 'ERROR', error: errDetails);
  }

  /// Hides passwords and access tokens in addresses.
  static String redact(String text) => text
      .replaceAllMapped(RegExp(r'(://)[^/\s@]+@'), (m) => '${m[1]}***@')
      .replaceAllMapped(RegExp(r'''([?&]auth=)[^&\s"']+'''), (m) => '${m[1]}***');

  void log(String tag, String message, {String level = 'INFO', String? error}) {
    if (!_isLoggingEnabled) return;

    final entry = LogEntry(
      timestamp: DateTime.now(),
      level: level,
      tag: tag,
      message: redact(message),
      error: error == null ? null : redact(error),
    );

    _recentEntries.add(entry);
    if (_recentEntries.length > 500) {
      _recentEntries.removeAt(0);
    }
    _entryCount++;
    notifyListeners();

    // Asynchronously write to file
    _appendToFile(entry.toString());
  }

  Future<void> _appendToFile(String line) {
    if (_logFile == null) return Future<void>.value();
    _pendingLines.add(line);
    return _scheduleFlush();
  }

  Future<void> _scheduleFlush() {
    if (_activeFlush != null) return _activeFlush!;
    _activeFlush = Future<void>.microtask(() async {
      try {
        while (_pendingLines.isNotEmpty) {
          final batch = '${_pendingLines.join('\n')}\n';
          _pendingLines.clear();
          final file = _logFile;
          if (file != null) {
            await file.writeAsString(batch, mode: FileMode.append, flush: false);
          }
          if (_copyToDownloads) {
            try {
              await downloadCopy.writeAsString(batch, mode: FileMode.append, flush: false);
            } catch (_) {}
          }
        }
      } catch (_) {
      } finally {
        _activeFlush = null;
      }
    });
    return _activeFlush!;
  }

  /// Waits until all queued log writes have been flushed to disk.
  Future<void> flush() async {
    while (_activeFlush != null || _pendingLines.isNotEmpty) {
      await (_activeFlush ?? _scheduleFlush());
    }
  }

  Future<String> getLogContent() async {
    await flush();
    final buffer = StringBuffer();
    buffer.writeln('==============================================');
    buffer.writeln('AeroFiles Diagnostic & System Log');
    buffer.writeln('Generated: ${DateTime.now().toIso8601String()}');
    buffer.writeln('Platform: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    buffer.writeln('Total Log Entries: $_entryCount');
    buffer.writeln('==============================================\n');

    try {
      if (_logFile != null && await _logFile!.exists()) {
        // A trimmed log may start in the middle of a letter
        final content = utf8.decode(await _logFile!.readAsBytes(), allowMalformed: true);
        buffer.write(redact(content)); // Also what the player or an older version wrote
      } else {
        for (final entry in _recentEntries) {
          buffer.writeln(entry.toString());
        }
      }
    } catch (e) {
      buffer.writeln('Error reading log file: $e');
    }

    return buffer.toString();
  }

  /// For a log anyone with the link can read: IP addresses only keep their first part, enough to
  /// tell a home network from another.
  static String hideAddresses(String text) => text.replaceAllMapped(
        RegExp(r'\b(\d{1,3})\.(\d{1,3})\.\d{1,3}\.\d{1,3}\b'),
        (m) => '${m[1]}.${m[2]}.x.x',
      );

  Future<String?> uploadLogCloud() async {
    final content = hideAddresses(await getLogContent());
    if (content.trim().isEmpty) return null;

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 15);
      final req = await client.postUrl(Uri.parse('https://dpaste.org/api/'));
      req.headers.contentType = ContentType('application', 'x-www-form-urlencoded');

      final body = 'content=${Uri.encodeQueryComponent(content)}'
          '&title=${Uri.encodeQueryComponent('AeroFiles Log - ${DateTime.now().toString().substring(0, 16)}')}'
          '&expiry_days=30';

      req.write(body);
      final res = await req.close();
      if (res.statusCode == 200) {
        final result = await res.transform(utf8.decoder).join();
        return result.replaceAll('"', '').trim();
      }
      return null;
    } catch (e) {
      debugPrint('Log upload failed: $e');
      return null;
    } finally {
      client?.close();
    }
  }

  Future<String?> saveLogToDownloads() async {
    try {
      final content = await getLogContent();
      const extDir = '/storage/emulated/0/Download';
      final downloadDir = Directory(extDir);

      if (!await downloadDir.exists()) {
        await downloadDir.create(recursive: true);
      }

      final dateStamp = DateTime.now().toIso8601String().replaceAll(':', '-').substring(0, 19);
      final targetFile = File('$extDir/aerofiles_debug_$dateStamp.txt');
      await targetFile.writeAsString(content, flush: true);

      // Notify Android MediaScanner so user sees it instantly
      await RecycleBinService.notifyMediaScanner(targetFile.path);
      return targetFile.path;
    } catch (e) {
      debugPrint('Failed to save log to downloads: $e');
      return null;
    }
  }

  Future<void> clearLogs() async {
    _pendingLines.clear();
    await (_activeFlush ?? Future<void>.value());
    try {
      if (_logFile != null) {
        if (await _logFile!.exists()) {
          await _logFile!.writeAsString('', flush: true);
          await _logFile!.delete();
        }
      }
      _recentEntries.clear();
      _entryCount = 0;
      try {
        if (await downloadCopy.exists()) await downloadCopy.delete();
      } catch (_) {}

      try {
        final cacheDir = await getTemporaryDirectory();
        if (await cacheDir.exists()) {
          final entities = cacheDir.listSync();
          for (final entity in entities) {
            if (entity is File && p.basename(entity.path).startsWith('aerofiles_')) {
              try {
                await entity.delete();
              } catch (_) {}
            }
          }
        }
      } catch (_) {}

      notifyListeners();
    } catch (_) {}
  }
}

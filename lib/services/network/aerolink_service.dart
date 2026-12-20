import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleListener;
import 'package:mime/mime.dart';
import 'package:network_info_plus/network_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../../models/aerolink_models.dart';
import '../log_service.dart';
import '../recycle_bin_service.dart';
import '../vfs/byte_range.dart';
import 'aerolink_identity.dart';

class AeroLinkService {
  static final AeroLinkService instance = AeroLinkService._();
  AeroLinkService._();

  static const int discoveryPort = 52830;
  static const int defaultServerPort = 52831;

  /// The encrypted server. The one on [defaultServerPort] only answers pings, so that devices can
  /// find each other and older versions are told to update.
  static const int securePort = 52832;

  late SharedPreferences _prefs;
  bool _isInitialized = false;

  String _deviceId = '';
  String _deviceName = '';
  String _pairingPin = '';
  final List<AeroLinkShare> _sharedFolders = [];
  final Map<String, String> _pairedClients = {}; // clientDeviceId -> token
  final Map<String, String> _remoteAuthTokens = {}; // remoteDeviceId -> token
  final Map<String, String> _remoteCertificates = {}; // remoteDeviceId -> certificate SHA-256

  AeroLinkIdentity? _identity;
  String _certificateFingerprint = '';

  /// SHA-256 of the certificate this device's server shows.
  String get certificateFingerprint => _certificateFingerprint;

  final ValueNotifier<bool> isSharingActive = ValueNotifier<bool>(false);
  final ValueNotifier<List<AeroLinkDevice>> nearbyDevices = ValueNotifier<List<AeroLinkDevice>>([]);
  final ValueNotifier<bool> isScanning = ValueNotifier<bool>(false);
  final ValueNotifier<int> scanSecondsRemaining = ValueNotifier<int>(0);

  HttpServer? _server;
  HttpServer? _plainServer;
  RawDatagramSocket? _discoverySocket;
  Timer? _beaconTimer;
  Timer? _watchdogTimer;
  Timer? _scanCountdownTimer;
  Timer? _scanPeriodicTimer;

  String get deviceId => _deviceId;
  String get deviceName => _deviceName;
  String get pairingPin => _pairingPin;
  List<AeroLinkShare> get sharedFolders => List.unmodifiable(_sharedFolders);

  Future<void> init() async {
    if (_isInitialized) return;
    _prefs = await SharedPreferences.getInstance();

    // 1. Device ID
    _deviceId = _prefs.getString('aerolink_device_id') ?? '';
    if (_deviceId.isEmpty) {
      _deviceId = _generateUuid();
      await _prefs.setString('aerolink_device_id', _deviceId);
    }

    // 2. Device Name
    _deviceName = _prefs.getString('aerolink_device_name') ?? '';
    if (_deviceName.isEmpty) {
      final host = Platform.localHostname;
      _deviceName = host.isNotEmpty && host != 'localhost' ? host : 'AeroFiles Device';
      await _prefs.setString('aerolink_device_name', _deviceName);
    }

    // 3. Pairing PIN
    _pairingPin = _prefs.getString('aerolink_pairing_pin') ?? '';
    if (_pairingPin.isEmpty) {
      _pairingPin = _generatePin();
      await _prefs.setString('aerolink_pairing_pin', _pairingPin);
    }

    // 4. Shared Folders
    final sharesJson = _prefs.getString('aerolink_shares_json') ?? '';
    if (sharesJson.isNotEmpty) {
      try {
        final list = (jsonDecode(sharesJson) as List<dynamic>?) ?? [];
        _sharedFolders.clear();
        for (final item in list) {
          _sharedFolders.add(AeroLinkShare.fromJson(item as Map<String, dynamic>));
        }
      } catch (_) {}
    }

    // Default shared folder, on the first start only: removing it must last
    if (sharesJson.isEmpty) {
      final commonPaths = ['/storage/emulated/0/Movies', '/storage/emulated/0/Download'];
      for (final cp in commonPaths) {
        if (Directory(cp).existsSync()) {
          _sharedFolders.add(
            AeroLinkShare(
              id: 'share_${DateTime.now().millisecondsSinceEpoch}',
              name: p.basename(cp),
              localPath: cp,
              addedAt: DateTime.now(),
            ),
          );
          break;
        }
      }
      _saveShares();
    }

    // 5. Auth Tokens
    final pairedJson = _prefs.getString('aerolink_paired_clients_json') ?? '';
    if (pairedJson.isNotEmpty) {
      try {
        final map = (jsonDecode(pairedJson) as Map<String, dynamic>?) ?? {};
        _pairedClients.addAll(map.map((k, v) => MapEntry(k, v.toString())));
      } catch (_) {}
    }

    final remoteTokensJson = _prefs.getString('aerolink_remote_tokens_json') ?? '';
    if (remoteTokensJson.isNotEmpty) {
      try {
        final map = (jsonDecode(remoteTokensJson) as Map<String, dynamic>?) ?? {};
        _remoteAuthTokens.addAll(map.map((k, v) => MapEntry(k, v.toString())));
      } catch (_) {}
    }

    final certsJson = _prefs.getString('aerolink_remote_certs_json') ?? '';
    if (certsJson.isNotEmpty) {
      try {
        final map = (jsonDecode(certsJson) as Map<String, dynamic>?) ?? {};
        _remoteCertificates.addAll(map.map((k, v) => MapEntry(k, v.toString())));
      } catch (_) {}
    }
    await _loadIdentity();
    await _dropUnencryptedPairings();

    // 6. Restore Known Devices (Persisted so they never disappear)
    final knownJson = _prefs.getString('aerolink_known_devices_json') ?? '';
    if (knownJson.isNotEmpty) {
      try {
        final list = (jsonDecode(knownJson) as List<dynamic>?) ?? [];
        final devices = list.map((item) {
          final dev = AeroLinkDevice.fromJson(item as Map<String, dynamic>);
          dev.isOnline = false; // Initially marked offline until ping/beacon verifies
          dev.authToken = _remoteAuthTokens[dev.deviceId];
          dev.certificate = _remoteCertificates[dev.deviceId];
          return dev;
        }).toList();
        nearbyDevices.value = devices;
      } catch (_) {}
    }

    _isInitialized = true;

    // Start background receiver for peer discovery
    await _startDiscoveryListener();
  }

  Future<void> _loadIdentity() async {
    try {
      final saved = _prefs.getString('aerolink_identity_json') ?? '';
      _identity = saved.isEmpty ? null : AeroLinkIdentity.fromJson(jsonDecode(saved) as Map<String, dynamic>);
      if (_identity == null) {
        _identity = await AeroLinkIdentity.create();
        await _prefs.setString('aerolink_identity_json', jsonEncode(_identity!.toJson()));
      }
      _certificateFingerprint = _identity!.fingerprint;
    } catch (e, st) {
      LogService.instance.error('AEROLINK', 'Could not create the AeroLink certificate: $e', e, st);
    }
  }

  /// Pairings made before AeroLink was encrypted: their tokens were sent openly, so they end.
  Future<void> _dropUnencryptedPairings() async {
    if (_prefs.getBool('aerolink_encrypted_pairings') == true) return;
    _pairedClients.clear();
    await _savePairedClients();
    _remoteAuthTokens.removeWhere((id, _) => !_remoteCertificates.containsKey(id));
    await _prefs.setString('aerolink_remote_tokens_json', jsonEncode(_remoteAuthTokens));
    await _prefs.setBool('aerolink_encrypted_pairings', true);
  }

  /// What a device sends instead of the PIN. It also names the certificate the device saw, so a
  /// device in between that shows its own certificate is noticed.
  static String pairProof(String pin, String certificate, String clientDeviceId) =>
      _hmac(pin, 'aerolink-pair|$certificate|$clientDeviceId');

  /// The answer that shows the device that was paired with also knows the PIN.
  static String pairConfirmation(String pin, String certificate, String token) =>
      _hmac(pin, 'aerolink-confirm|$certificate|$token');

  static String _hmac(String key, String message) =>
      Hmac(sha256, utf8.encode(key)).convert(utf8.encode(message)).toString();

  static bool _sameText(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  // --- Configuration ---

  Future<void> setDeviceName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    _deviceName = trimmed;
    await _prefs.setString('aerolink_device_name', _deviceName);
  }

  Future<void> regeneratePin() async {
    await _changePin(_generatePin());
  }

  /// Devices paired with the old PIN lose access and have to pair again.
  Future<void> _changePin(String pin) async {
    if (pin == _pairingPin) return;
    _pairingPin = pin;
    _wrongPins = 0;
    _pairingLockedUntil = null;
    _pairedClients.clear();
    await _prefs.setString('aerolink_pairing_pin', _pairingPin);
    await _savePairedClients();
  }

  Future<void> _savePairedClients() =>
      _prefs.setString('aerolink_paired_clients_json', jsonEncode(_pairedClients));

  // Wrong PINs since the last successful pairing, from any device: addresses are easy to change
  int _wrongPins = 0;
  DateTime? _pairingLockedUntil;

  /// How long pairing stays off after that many wrong PINs.
  @visibleForTesting
  static Duration pairingLock(int wrongPins) =>
      wrongPins < 5 ? Duration.zero : Duration(minutes: 1 << min(wrongPins - 5, 6));

  Future<bool> setPairingPin(String newPin) async {
    final clean = newPin.trim();
    if (clean.length == 6 && int.tryParse(clean) != null) {
      await _changePin(clean);
      return true;
    }
    return false;
  }

  Future<bool> addShare({required String name, required String localPath}) async {
    final isDir = Directory(localPath).existsSync();
    final isFile = File(localPath).existsSync();
    if (!isDir && !isFile) return false;

    _sharedFolders.removeWhere((s) => s.localPath == localPath);
    _sharedFolders.add(
      AeroLinkShare(
        id: 'share_${DateTime.now().millisecondsSinceEpoch}_${Random().nextInt(1000)}',
        name: name,
        localPath: localPath,
        addedAt: DateTime.now(),
        isFile: isFile,
      ),
    );
    await _saveShares();
    return true;
  }

  /// Lets paired devices change files in a shared folder, or stops it.
  Future<void> setShareWritable(String id, bool on) async {
    final i = _sharedFolders.indexWhere((s) => s.id == id);
    if (i < 0 || _sharedFolders[i].isFile) return;
    _sharedFolders[i] = _sharedFolders[i].withWritable(on);
    await _saveShares();
  }

  Future<void> removeShare(String id) async {
    _sharedFolders.removeWhere((s) => s.id == id);
    await _saveShares();
  }

  Future<void> _saveShares() async {
    final jsonList = _sharedFolders.map((s) => s.toJson()).toList();
    await _prefs.setString('aerolink_shares_json', jsonEncode(jsonList));
  }

  // --- Start / Stop Sharing Server ---

  Future<bool> startSharing() async {
    if (isSharingActive.value) return true;
    await init();

    try {
      final identity = _identity;
      if (identity == null) throw StateError('No AeroLink certificate');
      _plainServer = await HttpServer.bind(InternetAddress.anyIPv4, defaultServerPort);
      _plainServer!.listen(handlePlainRequest);
      _server = await HttpServer.bindSecure(InternetAddress.anyIPv4, securePort, identity.context);
      _server!.listen(handleHttpRequest);
      isSharingActive.value = true;

      // Start periodic UDP beacon
      _startBeaconBroadcaster();
      // Questions from devices that scan arrive as broadcasts too
      _holdMulticast(true);
      await _prefs.setBool(_keySharingOn, true);
      _keepAlive(true);
      LogService.instance.info('AEROLINK', 'AeroLink server running on port $defaultServerPort');
      return true;
    } catch (e, st) {
      LogService.instance.error('AEROLINK', 'Failed to start AeroLink server: $e', e, st);
      await _plainServer?.close(force: true);
      _plainServer = null;
      await _server?.close(force: true);
      _server = null;
      isSharingActive.value = false;
      return false;
    }
  }

  static const _keySharingOn = 'aerolink_sharing_on';

  /// Starts sharing again if it was on when the app last closed, so other devices find this one
  /// without opening AeroLink first.
  Future<void> resumeSharingIfOn() async {
    try {
      await init();
      if (_prefs.getBool(_keySharingOn) ?? false) await startSharing();
    } catch (e) {
      LogService.instance.warn('AEROLINK', 'Could not start sharing again: $e');
    }
  }

  Future<void> stopSharing() async {
    // Send farewell beacon before stopping
    _sendFarewellBeacon();
    if (isSharingActive.value) _holdMulticast(false);
    await _prefs.setBool(_keySharingOn, false);
    _keepAlive(false);

    _beaconTimer?.cancel();
    _beaconTimer = null;

    await _plainServer?.close(force: true);
    _plainServer = null;
    if (_server != null) {
      await _server!.close(force: true);
      _server = null;
    }
    isSharingActive.value = false;
    LogService.instance.info('AEROLINK', 'AeroLink sharing stopped');
  }

  // --- HTTP Request Handler ---

  static Future<List<Map<String, dynamic>>> _listFolder(String path, String sharePath) => Isolate.run(() {
        final items = <Map<String, dynamic>>[];
        for (final e in Directory(path).listSync(followLinks: false)) {
          final name = p.basename(e.path);
          if (name.startsWith('.')) continue; // exclude hidden
          try {
            final stat = e.statSync();
            items.add({
              'name': name,
              'path': p.relative(e.path, from: sharePath),
              'size': stat.size,
              'isDirectory': e is Directory,
              'modified': stat.modified.toIso8601String(),
            });
          } catch (_) {}
        }
        return items;
      });

  /// The shared file or folder at [relPath], or null if it does not exist, is hidden, or lies outside
  /// of what is shared, also by way of a link.
  static Future<String?> _resolveInShare(AeroLinkShare share, String relPath) async {
    try {
      final root = await File(share.localPath).resolveSymbolicLinks();
      if (share.isFile || await FileSystemEntity.isFile(root)) return root;
      final target = p.normalize(p.join(share.localPath, relPath));
      if (!p.equals(share.localPath, target)) {
        if (!p.isWithin(share.localPath, target)) return null;
        if (p.split(p.relative(target, from: share.localPath)).any((part) => part.startsWith('.'))) return null;
      }
      final real = await File(target).resolveSymbolicLinks();
      return p.equals(root, real) || p.isWithin(root, real) ? real : null;
    } on FileSystemException {
      return null;
    }
  }

  Map<String, Object> get _pingInfo => {
        'status': 'ok',
        'deviceId': _deviceId,
        'deviceName': _deviceName,
        'sharesCount': _sharedFolders.length,
        'version': '3.0.0',
        'securePort': securePort,
      };

  /// The unencrypted port: only for finding devices.
  @visibleForTesting
  Future<void> handlePlainRequest(HttpRequest request) async {
    final res = request.response;
    try {
      res.headers.contentType = ContentType.json;
      if (request.uri.path == '/aerolink/ping') {
        res.write(jsonEncode(_pingInfo));
      } else {
        res.statusCode = HttpStatus.upgradeRequired;
        res.write(jsonEncode({
          'success': false,
          'error': 'Update AeroFiles on this device. AeroLink now encrypts everything it sends.',
        }));
      }
      await res.close();
    } catch (_) {}
  }

  @visibleForTesting
  Future<void> handleHttpRequest(HttpRequest request) async {
    final path = request.uri.path;
    final res = request.response;
    res.headers.set('Access-Control-Allow-Origin', '*');
    res.headers.set('Access-Control-Allow-Headers', '*');
    res.headers.set('Access-Control-Allow-Methods', 'GET, POST, OPTIONS');

    if (request.method == 'OPTIONS') {
      res.statusCode = HttpStatus.ok;
      await res.close();
      return;
    }

    try {
      // 1. Ping endpoint
      if (path == '/aerolink/ping') {
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(_pingInfo));
        await res.close();
        return;
      }

      // 2. Pair endpoint (Protected by 6-digit PIN)
      if (path == '/aerolink/pair' && request.method == 'POST') {
        final bodyStr = await utf8.decodeStream(request);
        final data = jsonDecode(bodyStr) as Map<String, dynamic>;
        final proof = (data['proof'] as String?) ?? '';
        final clientDeviceId = (data['clientDeviceId'] as String?) ?? '';
        final clientDeviceName = (data['clientDeviceName'] as String?) ?? 'Remote Device';

        final wait = _pairingLockedUntil?.difference(DateTime.now()) ?? Duration.zero;
        if (wait > Duration.zero) {
          res.statusCode = HttpStatus.tooManyRequests;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'success': false, 'error': 'Too many wrong PINs', 'waitSeconds': wait.inSeconds + 1}));
          await res.close();
          return;
        }

        if (clientDeviceId.isNotEmpty &&
            _certificateFingerprint.isNotEmpty &&
            _sameText(proof, pairProof(_pairingPin, _certificateFingerprint, clientDeviceId))) {
          _wrongPins = 0;
          final token = _generateUuid();
          _pairedClients[clientDeviceId] = token;
          await _savePairedClients();
          LogService.instance.info('AEROLINK', 'Successfully paired client: $clientDeviceName ($clientDeviceId)');

          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({
            'success': true,
            'token': token,
            'confirm': pairConfirmation(_pairingPin, _certificateFingerprint, token),
          }));
          await res.close();
          return;
        } else {
          _wrongPins++;
          final lock = pairingLock(_wrongPins);
          if (lock > Duration.zero) {
            _pairingLockedUntil = DateTime.now().add(lock);
            LogService.instance.warn('AEROLINK', 'Pairing is off for ${lock.inMinutes} min after $_wrongPins wrong PINs');
          }
          res.statusCode = HttpStatus.unauthorized;
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({'success': false, 'error': 'Invalid Pairing PIN'}));
          await res.close();
          return;
        }
      }

      // 3. Security / Auth Verification for all resource endpoints
      // Only in a header: addresses end up in logs and players
      final authHeader = request.headers.value('X-Aero-Auth') ?? '';
      if (!_isAuthorizedToken(authHeader)) {
        res.statusCode = HttpStatus.forbidden;
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode({'error': 'Access Denied: AeroFiles Authorization Required'}));
        await res.close();
        return;
      }

      // 4. List Shared Folders & Files
      if (path == '/aerolink/shares') {
        final list = _sharedFolders.map((s) {
          final isFile = s.isFile || File(s.localPath).existsSync();
          int count = 0;
          int size = 0;
          if (isFile) {
            try {
              final f = File(s.localPath);
              if (f.existsSync()) size = f.lengthSync();
            } catch (_) {}
            count = 1;
          } else {
            try {
              final dir = Directory(s.localPath);
              if (dir.existsSync()) count = dir.listSync().length;
            } catch (_) {}
          }
          return {
            'id': s.id,
            'name': s.name,
            'itemCount': count,
            'isFile': isFile,
            'size': size,
            'writable': s.writable && !isFile,
          };
        }).toList();

        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(list));
        await res.close();
        return;
      }

      // 5. Browse inside a shared folder or inspect file
      if (path == '/aerolink/browse') {
        final shareId = request.uri.queryParameters['shareId'] ?? '';
        final subpath = request.uri.queryParameters['subpath'] ?? '';

        final share = _shareCalled(shareId);
        if (share == null) {
          res.statusCode = HttpStatus.notFound;
          await res.close();
          return;
        }

        final isFile = share.isFile || File(share.localPath).existsSync();
        if (isFile) {
          final file = File(share.localPath);
          final stat = file.statSync();
          final items = [
            {
              'name': share.name,
              'path': share.name,
              'size': stat.size,
              'isDirectory': false,
              'modified': stat.modified.toIso8601String(),
            }
          ];
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode(items));
          await res.close();
          return;
        }

        final realPath = await _resolveInShare(share, subpath);
        final targetDir = Directory(p.normalize(p.join(share.localPath, subpath)));
        if (realPath == null || !targetDir.existsSync()) {
          res.statusCode = HttpStatus.notFound;
          res.write(jsonEncode({'error': 'Directory not found'}));
          await res.close();
          return;
        }

        final items = await _listFolder(targetDir.path, share.localPath);

        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(items));
        await res.close();
        return;
      }

      // 6. Zero-Download Stream Endpoint (Full HTTP Byte-Range support for media_kit / libmpv)
      if (path == '/aerolink/stream') {
        final shareId = request.uri.queryParameters['shareId'] ?? '';
        final relPath = request.uri.queryParameters['path'] ?? '';

        final share = _shareCalled(shareId);
        if (share == null) {
          res.statusCode = HttpStatus.notFound;
          await res.close();
          return;
        }

        final realPath = await _resolveInShare(share, relPath);
        final targetFile = File(realPath ?? '');

        if (realPath == null || !targetFile.existsSync()) {
          res.statusCode = HttpStatus.notFound;
          await res.close();
          return;
        }

        final fileLength = await targetFile.length();
        final mimeType = lookupMimeType(targetFile.path) ?? 'application/octet-stream';
        final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);

        res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        res.headers.set(HttpHeaders.contentTypeHeader, mimeType);

        final range = ByteRange.parse(rangeHeader, fileLength);
        if (range != null && range.isUnsatisfiable) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$fileLength');
          await res.close();
          return;
        }
        if (range != null) {
          res.statusCode = HttpStatus.partialContent;
          res.headers.set(HttpHeaders.contentRangeHeader, 'bytes ${range.start}-${range.end}/$fileLength');
          res.headers.contentLength = range.length;

          final stream = targetFile.openRead(range.start, range.end + 1);
          await res.addStream(stream);
          await res.close();
        } else {
          res.statusCode = HttpStatus.ok;
          res.headers.contentLength = fileLength;
          final stream = targetFile.openRead();
          await res.addStream(stream);
          await res.close();
        }
        return;
      }

      // 8. Changes: only in folders the owner opened for changes
      if (request.method == 'POST' && _writeEndpoints.contains(path)) {
        await _handleWrite(path, request);
        return;
      }

      // 7. Download Endpoint
      if (path == '/aerolink/download') {
        final shareId = request.uri.queryParameters['shareId'] ?? '';
        final relPath = request.uri.queryParameters['path'] ?? '';

        final share = _shareCalled(shareId);
        if (share == null) {
          res.statusCode = HttpStatus.notFound;
          await res.close();
          return;
        }
        final realPath = await _resolveInShare(share, relPath);
        final targetFile = File(realPath ?? '');
        if (realPath == null || !targetFile.existsSync()) {
          res.statusCode = HttpStatus.notFound;
          await res.close();
          return;
        }

        final name = p.basename(targetFile.path);
        res.headers.set('Content-Disposition', contentDisposition(name));
        res.headers.contentLength = await targetFile.length();
        await res.addStream(targetFile.openRead());
        await res.close();
        return;
      }

      res.statusCode = HttpStatus.notFound;
      await res.close();
    } catch (e, st) {
      LogService.instance.error('AEROLINK', 'HTTP error on $path: $e', e, st);
      try {
        res.statusCode = HttpStatus.internalServerError;
        await res.close();
      } catch (_) {}
    }
  }

  static const _writeEndpoints = {
    '/aerolink/upload',
    '/aerolink/mkdir',
    '/aerolink/rename',
    '/aerolink/delete',
    '/aerolink/move',
  };

  /// A name sent by another device that stays one visible entry in its folder.
  static bool isValidName(String name) =>
      name.isNotEmpty &&
      name.length <= 255 &&
      !name.startsWith('.') &&
      !name.contains('/') &&
      !name.contains('\\') &&
      !name.contains('\x00') &&
      name.trim() == name;

  Future<void> _answer(HttpResponse res, int status, [String? error]) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(error == null ? {'success': true} : {'success': false, 'error': error}));
    await res.close();
  }

  /// The folder a new entry at [relPath] goes into, and its name, if both are allowed.
  static Future<(String, String)?> _newEntryIn(AeroLinkShare share, String relPath) async {
    final name = p.basename(relPath);
    if (!isValidName(name)) return null;
    final parent = p.dirname(relPath);
    final dir = await _resolveInShare(share, parent == '.' ? '' : parent);
    if (dir == null || !await FileSystemEntity.isDirectory(dir)) return null;
    return (dir, name);
  }

  Future<void> _handleWrite(String path, HttpRequest request) async {
    final res = request.response;
    final q = request.uri.queryParameters;
    final share = _shareCalled(q['shareId'] ?? '');
    if (share == null) return _answer(res, HttpStatus.notFound, 'This shared folder no longer exists');
    if (!share.writable || share.isFile) {
      return _answer(res, HttpStatus.forbidden, '$_deviceName only allows viewing "${share.name}"');
    }
    final rel = (q['path'] ?? '').replaceAll('\\', '/');
    switch (path) {
      case '/aerolink/upload':
        final target = await _newEntryIn(share, rel);
        if (target == null) return _answer(res, HttpStatus.badRequest, 'This name or folder is not allowed');
        final dest = File(p.join(target.$1, target.$2));
        if (await FileSystemEntity.type(dest.path) != FileSystemEntityType.notFound) {
          return _answer(res, HttpStatus.conflict, 'Something named "${target.$2}" is already there');
        }
        // Hidden until complete, so a broken upload never looks like a file
        final part = File(p.join(target.$1, '.${target.$2}.aerolink-part'));
        IOSink? sink;
        var received = 0;
        try {
          sink = part.openWrite();
          await for (final chunk in request) {
            received += chunk.length;
            sink.add(chunk);
          }
          await sink.close();
          sink = null;
          if (request.contentLength >= 0 && received != request.contentLength) {
            throw const FileSystemException('The upload stopped before the whole file arrived');
          }
          await part.rename(dest.path);
        } catch (e) {
          await sink?.close().catchError((_) {});
          if (await part.exists()) await part.delete().catchError((_) => part);
          LogService.instance.warn('AEROLINK', 'Upload into "${share.name}" failed: $e');
          return _answer(res, HttpStatus.internalServerError, 'The file could not be saved');
        }
        _scan(dest.path);
        LogService.instance.info('AEROLINK', 'Received a file into "${share.name}" ($received bytes)');
        return _answer(res, HttpStatus.ok);

      case '/aerolink/mkdir':
        final target = await _newEntryIn(share, rel);
        if (target == null) return _answer(res, HttpStatus.badRequest, 'This name or folder is not allowed');
        final dir = Directory(p.join(target.$1, target.$2));
        if (await FileSystemEntity.type(dir.path) != FileSystemEntityType.notFound) {
          return _answer(res, HttpStatus.conflict, 'Something named "${target.$2}" is already there');
        }
        await dir.create();
        return _answer(res, HttpStatus.ok);

      case '/aerolink/rename':
      case '/aerolink/delete':
      case '/aerolink/move':
        // The shared folder itself stays as the owner set it up
        if (rel.isEmpty || rel == '.' || rel == '/') {
          return _answer(res, HttpStatus.forbidden, 'The shared folder itself cannot be changed');
        }
        final real = await _resolveInShare(share, rel);
        if (real == null || await FileSystemEntity.type(real) == FileSystemEntityType.notFound) {
          return _answer(res, HttpStatus.notFound, 'This file no longer exists');
        }
        final isDir = await FileSystemEntity.isDirectory(real);
        if (path == '/aerolink/delete') {
          // Into the owner's Recycle Bin, where it can be restored
          final trashed = await RecycleBinService.instance.moveToTrash(real);
          if (!trashed) {
            if (isDir) {
              await Directory(real).delete(recursive: true);
            } else {
              await File(real).delete();
            }
          }
          _scan(real);
          return _answer(res, HttpStatus.ok);
        }

        String dest;
        if (path == '/aerolink/rename') {
          final newName = q['newName'] ?? '';
          if (!isValidName(newName)) return _answer(res, HttpStatus.badRequest, 'This name is not allowed');
          dest = p.join(p.dirname(real), newName);
        } else {
          final toShare = _shareCalled(q['toShareId'] ?? '');
          if (toShare == null || !toShare.writable || toShare.isFile) {
            return _answer(res, HttpStatus.forbidden, '$_deviceName does not allow changes there');
          }
          final target = await _newEntryIn(toShare, (q['toPath'] ?? '').replaceAll('\\', '/'));
          if (target == null) return _answer(res, HttpStatus.badRequest, 'This name or folder is not allowed');
          dest = p.join(target.$1, target.$2);
          if (isDir && (p.equals(real, dest) || p.isWithin(real, dest))) {
            return _answer(res, HttpStatus.badRequest, 'A folder cannot go into itself');
          }
        }
        if (await FileSystemEntity.type(dest) != FileSystemEntityType.notFound) {
          return _answer(res, HttpStatus.conflict, 'Something named "${p.basename(dest)}" is already there');
        }
        try {
          if (isDir) {
            await Directory(real).rename(dest);
          } else {
            await File(real).rename(dest);
          }
        } on FileSystemException {
          // Another storage (SD card): files are copied, then the original deleted
          if (isDir) return _answer(res, HttpStatus.internalServerError, 'This folder cannot be moved there');
          await File(real).copy(dest);
          await File(real).delete();
        }
        _scan(real);
        _scan(dest);
        return _answer(res, HttpStatus.ok);
    }
  }

  static void _scan(String path) => RecycleBinService.notifyMediaScanner(path);

  AeroLinkShare? _shareCalled(String idOrName) =>
      _sharedFolders.where((s) => s.id == idOrName).firstOrNull ??
      _sharedFolders.where((s) => s.name == idOrName).firstOrNull;

  /// Keeps names with quotes or letters outside of ASCII intact.
  @visibleForTesting
  static String contentDisposition(String name) {
    final plain = name.replaceAll(RegExp(r'[^\x20-\x7E]|["\\]'), '_');
    return 'attachment; filename="$plain"; filename*=UTF-8\'\'${Uri.encodeComponent(name)}';
  }

  bool _isAuthorizedToken(String token) {
    if (token.isEmpty) return false;
    return _pairedClients.values.any((t) => _sameText(t, token));
  }

  // --- UDP Discovery & Presence Engine ---

  Future<void> _startDiscoveryListener() async {
    try {
      _discoverySocket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _discoverySocket!.broadcastEnabled = true;

      final socket = _discoverySocket!;
      socket.listen(
        (event) {
          if (event == RawSocketEvent.read) {
            final datagram = socket.receive();
            if (datagram != null) {
              _processBeaconDatagram(datagram);
            }
          } else if (event == RawSocketEvent.closed) {
            _socketLost(socket);
          }
        },
        // Wi-Fi changes or sleep can close it: open a new one, or nothing is found anymore
        onError: (Object e) => _socketLost(socket),
        onDone: () => _socketLost(socket),
      );
      _lifecycle ??= AppLifecycleListener(onResume: _onAppResumed);

      // Watchdog timer checks offline status
      _watchdogTimer?.cancel();
      _watchdogTimer = Timer.periodic(const Duration(seconds: 3), (_) {
        _checkPeerPresence();
      });

      LogService.instance.info('AEROLINK', 'Discovery listener active on port $discoveryPort');
    } catch (e) {
      LogService.instance.warn('AEROLINK', 'Could not bind discovery socket: $e');
    }
  }

  AppLifecycleListener? _lifecycle;

  void _socketLost(RawDatagramSocket socket) {
    if (!identical(socket, _discoverySocket)) return;
    LogService.instance.warn('AEROLINK', 'Discovery socket closed, opening it again');
    _discoverySocket = null;
    Future<void>.delayed(const Duration(seconds: 2), _ensureDiscoverySocket);
  }

  Future<void> _ensureDiscoverySocket() async {
    if (_discoverySocket != null || !_isInitialized) return;
    await _startDiscoveryListener();
  }

  /// Back in the app: the network may have changed while it was away.
  Future<void> _onAppResumed() async {
    await _ensureDiscoverySocket();
    if (isSharingActive.value) _broadcastBeacon();
    _pingAllKnownDevices();
  }

  void _startBeaconBroadcaster() {
    _beaconTimer?.cancel();
    _broadcastBeacon(); // Immediate initial beacon
    _beaconTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      _broadcastBeacon();
    });
  }

  String? _getSubnetBroadcast(String ip) {
    final parts = ip.split('.');
    if (parts.length == 4) {
      return '${parts[0]}.${parts[1]}.${parts[2]}.255';
    }
    return null;
  }

  Future<void> _broadcastBeacon({bool isBye = false}) async {
    try {
      final ip = await _getLocalIp();
      final packet = jsonEncode({
        'proto': 'aerolink/1.0',
        'type': 'beacon',
        'deviceId': _deviceId,
        'deviceName': _deviceName,
        'ip': ip,
        'port': defaultServerPort,
        'securePort': securePort,
        'sharesCount': isBye ? 0 : _sharedFolders.length,
        'isOnline': !isBye,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });

      final bytes = utf8.encode(packet);
      // 1. Global broadcast
      _discoverySocket?.send(bytes, InternetAddress('255.255.255.255'), discoveryPort);

      // 2. Subnet targeted broadcast (e.g. 192.168.1.255)
      final subnet = _getSubnetBroadcast(ip);
      if (subnet != null && subnet != '255.255.255.255') {
        _discoverySocket?.send(bytes, InternetAddress(subnet), discoveryPort);
      }
    } catch (_) {}
  }

  void _sendFarewellBeacon() {
    _broadcastBeacon(isBye: true);
  }

  // --- Multicast Lock (Android Wi-Fi power-save bypass) ---
  static const MethodChannel _nativeChannel = MethodChannel('com.aerofiles.app/storage');

  /// Sharing and scanning each need broadcasts: the lock is held while either does.
  int _multicastUsers = 0;

  void _holdMulticast(bool on) {
    final before = _multicastUsers;
    _multicastUsers = max(0, _multicastUsers + (on ? 1 : -1));
    if (before == 0 && _multicastUsers > 0) _acquireMulticastLock();
    if (before > 0 && _multicastUsers == 0) _releaseMulticastLock();
  }

  /// A notification while sharing, so Android keeps the app reachable in the background.
  void _keepAlive(bool on) {
    if (!Platform.isAndroid) return;
    _nativeChannel
        .invokeMethod('aerolinkSharing', {'on': on, 'name': _deviceName})
        .catchError((_) => null);
  }

  Future<void> _acquireMulticastLock() async {
    try {
      if (Platform.isAndroid) {
        await _nativeChannel.invokeMethod('acquireMulticastLock');
      }
    } catch (_) {}
  }

  Future<void> _releaseMulticastLock() async {
    try {
      if (Platform.isAndroid) {
        await _nativeChannel.invokeMethod('releaseMulticastLock');
      }
    } catch (_) {}
  }

  void _saveKnownDevices() {
    try {
      final jsonList = nearbyDevices.value.map((d) => d.toJson()).toList();
      _prefs.setString('aerolink_known_devices_json', jsonEncode(jsonList));
    } catch (_) {}
  }

  // --- Active 30-Second Discovery Scan ---

  void startScan({int durationSeconds = 30}) {
    if (isScanning.value) return;
    isScanning.value = true;
    scanSecondsRemaining.value = durationSeconds;

    LogService.instance.info('AEROLINK', 'Starting active network scan for $durationSeconds seconds');

    // 1. Acquire Android MulticastLock so Wi-Fi driver does not filter packets
    _holdMulticast(true);
    _ensureDiscoverySocket();

    // 2. Direct ping known devices immediately to refresh status
    _pingAllKnownDevices();

    // 3. Broadcast discovery query immediately (UDP)
    broadcastDiscoveryQuery();

    // 4. Subnet TCP sweep for port 52831 (Bypasses all router AP/UDP isolation)
    _probeSubnetAeroLink();

    // Re-query every 3 seconds while active
    _scanPeriodicTimer?.cancel();
    _scanPeriodicTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      broadcastDiscoveryQuery();
    });

    // 1-second countdown timer
    _scanCountdownTimer?.cancel();
    _scanCountdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (scanSecondsRemaining.value <= 1) {
        stopScan();
      } else {
        scanSecondsRemaining.value--;
      }
    });
  }

  void stopScan() {
    _scanCountdownTimer?.cancel();
    _scanPeriodicTimer?.cancel();
    _scanCountdownTimer = null;
    _scanPeriodicTimer = null;
    final wasScanning = isScanning.value;
    isScanning.value = false;
    scanSecondsRemaining.value = 0;
    if (wasScanning) _holdMulticast(false);
    LogService.instance.info('AEROLINK', 'AeroLink network scan stopped');
  }

  /// Pings all known devices directly via HTTP GET /aerolink/ping
  Future<void> _pingAllKnownDevices() async {
    for (final dev in List<AeroLinkDevice>.from(nearbyDevices.value)) {
      pingDevice(dev);
    }
  }

  /// Directly tests if a device is online and updates its metadata
  Future<bool> pingDevice(AeroLinkDevice device) async {
    try {
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 2);
      final req = await client.getUrl(Uri.parse('http://${device.ip}:${device.port}/aerolink/ping'));
      final res = await req.close();
      if (res.statusCode == 200) {
        final body = await utf8.decodeStream(res);
        final json = jsonDecode(body) as Map<String, dynamic>;
        device.isOnline = true;
        device.lastSeen = DateTime.now();
        device.sharesCount = (json['sharesCount'] as int?) ?? device.sharesCount;
        device.securePort = json['securePort'] as int?;
        final devName = json['deviceName'] as String? ?? '';
        if (devName.isNotEmpty) device.deviceName = devName;
        nearbyDevices.value = List<AeroLinkDevice>.from(nearbyDevices.value);
        _saveKnownDevices();
        client.close();
        return true;
      }
      client.close();
    } catch (_) {}
    return false;
  }

  /// High-speed parallel TCP scan of the local subnet for port 52831
  Future<void> _probeSubnetAeroLink() async {
    try {
      final ip = await _getLocalIp();
      if (ip == '127.0.0.1' || ip.isEmpty) return;
      final parts = ip.split('.');
      if (parts.length != 4) return;
      final subnetPrefix = '${parts[0]}.${parts[1]}.${parts[2]}';
      final selfLast = int.tryParse(parts[3]) ?? -1;

      // Scan 1..254 in concurrent batches of 25 to respect socket limits
      for (int start = 1; start <= 254; start += 25) {
        if (!isScanning.value) break;
        final end = (start + 24).clamp(1, 254);
        final futures = <Future<void>>[];
        for (int i = start; i <= end; i++) {
          if (i == selfLast) continue;
          final hostIp = '$subnetPrefix.$i';
          futures.add(_testAndAddHost(hostIp));
        }
        await Future.wait(futures);
      }
    } catch (_) {}
  }

  Future<void> _testAndAddHost(String hostIp) async {
    try {
      final socket = await Socket.connect(hostIp, defaultServerPort, timeout: const Duration(milliseconds: 750));
      socket.destroy();

      // Port is open! Ping HTTP endpoint
      final client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 2);
      final req = await client.getUrl(Uri.parse('http://$hostIp:$defaultServerPort/aerolink/ping'));
      final res = await req.close();
      if (res.statusCode == 200) {
        final body = await utf8.decodeStream(res);
        final json = jsonDecode(body) as Map<String, dynamic>;
        if (json['status'] == 'ok') {
          final remoteId = json['deviceId'] as String? ?? '';
          final remoteName = json['deviceName'] as String? ?? 'AeroFiles Device';
          final count = (json['sharesCount'] as int?) ?? 0;
          _upsertDevice(
            deviceId: remoteId,
            deviceName: remoteName,
            ip: hostIp,
            port: defaultServerPort,
            securePort: json['securePort'] as int?,
            sharesCount: count,
            isOnline: true,
          );
        }
      }
      client.close();
    } catch (_) {}
  }

  void _upsertDevice({
    required String deviceId,
    required String deviceName,
    required String ip,
    required int port,
    int? securePort,
    required int sharesCount,
    required bool isOnline,
  }) {
    if (deviceId.isEmpty || deviceId == _deviceId) return;
    final currentList = List<AeroLinkDevice>.from(nearbyDevices.value);
    final index = currentList.indexWhere((d) => d.deviceId == deviceId);

    if (index != -1) {
      final existing = currentList[index];
      existing.deviceName = deviceName;
      existing.ip = ip;
      existing.port = port;
      existing.securePort = securePort ?? existing.securePort;
      existing.sharesCount = sharesCount;
      existing.lastSeen = DateTime.now();
      existing.isOnline = isOnline;
      existing.authToken = _remoteAuthTokens[deviceId];
      existing.certificate = _remoteCertificates[deviceId];
    } else {
      currentList.add(
        AeroLinkDevice(
          deviceId: deviceId,
          deviceName: deviceName,
          ip: ip,
          port: port,
          sharesCount: sharesCount,
          lastSeen: DateTime.now(),
          isOnline: isOnline,
          authToken: _remoteAuthTokens[deviceId],
          securePort: securePort,
          certificate: _remoteCertificates[deviceId],
        ),
      );
    }
    nearbyDevices.value = currentList;
    _saveKnownDevices();
  }

  Future<void> broadcastDiscoveryQuery() async {
    try {
      final ip = await _getLocalIp();
      final packet = jsonEncode({
        'proto': 'aerolink/1.0',
        'type': 'query',
        'fromDeviceId': _deviceId,
        'fromDeviceName': _deviceName,
        'ip': ip,
        'port': defaultServerPort,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });

      final bytes = utf8.encode(packet);
      // 1. Send query to 255.255.255.255
      _discoverySocket?.send(bytes, InternetAddress('255.255.255.255'), discoveryPort);

      // 2. Send query to local subnet broadcast
      final subnet = _getSubnetBroadcast(ip);
      if (subnet != null && subnet != '255.255.255.255') {
        _discoverySocket?.send(bytes, InternetAddress(subnet), discoveryPort);
      }
    } catch (_) {}
  }

  Future<void> _sendDirectBeacon(InternetAddress targetAddress, int targetPort) async {
    try {
      final ip = await _getLocalIp();
      final packet = jsonEncode({
        'proto': 'aerolink/1.0',
        'type': 'beacon',
        'deviceId': _deviceId,
        'deviceName': _deviceName,
        'ip': ip,
        'port': defaultServerPort,
        'securePort': securePort,
        'sharesCount': _sharedFolders.length,
        'isOnline': true,
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      });

      final bytes = utf8.encode(packet);
      _discoverySocket?.send(bytes, targetAddress, targetPort);
    } catch (_) {}
  }

  void _processBeaconDatagram(Datagram datagram) {
    try {
      final text = utf8.decode(datagram.data);
      final json = jsonDecode(text) as Map<String, dynamic>;

      if (json['proto'] != 'aerolink/1.0') return;

      final type = json['type'] as String? ?? 'beacon';
      if (type == 'query') {
        // Someone on the network is scanning! If we are sharing, reply immediately directly to them (unicast)
        final fromId = json['fromDeviceId'] as String? ?? '';
        if (fromId != _deviceId && isSharingActive.value) {
          _sendDirectBeacon(datagram.address, datagram.port);
        }
        return;
      }

      final remoteId = json['deviceId'] as String? ?? '';
      if (remoteId.isEmpty || remoteId == _deviceId) return; // Ignore own beacon

      final name = json['deviceName'] as String? ?? 'AeroFiles Device';
      // Where the packet came from: the address a device reports can be its VPN (Tailscale)
      final ip = datagram.address.address;
      final port = (json['port'] as int?) ?? defaultServerPort;
      final secure = json['securePort'] as int?;
      final sharesCount = (json['sharesCount'] as int?) ?? 0;
      final isOnline = (json['isOnline'] as bool?) ?? true;

      _upsertDevice(
        deviceId: remoteId,
        deviceName: name,
        ip: ip,
        port: port,
        securePort: secure,
        sharesCount: sharesCount,
        isOnline: isOnline,
      );
    } catch (_) {}
  }

  final Set<String> _checking = {};

  int _presenceTicks = 0;

  void _checkPeerPresence() {
    final now = DateTime.now();
    // Every 15 s, paired devices shown offline are asked directly too: they come back without a scan
    final askOffline = ++_presenceTicks % 5 == 0;
    for (final dev in List<AeroLinkDevice>.from(nearbyDevices.value)) {
      if (!dev.isOnline && askOffline && dev.authToken != null && _checking.add(dev.deviceId)) {
        pingDevice(dev).whenComplete(() => _checking.remove(dev.deviceId));
        continue;
      }
      // Keep devices marked online for 60 seconds of silence to prevent Wi-Fi power-save drops
      if (dev.isOnline && now.difference(dev.lastSeen).inSeconds > 60) {
        // Broadcasts get lost on some Wi-Fi; ask the device directly before calling it offline
        if (_checking.add(dev.deviceId)) {
          pingDevice(dev).then((alive) {
            _checking.remove(dev.deviceId);
            if (alive) return;
            dev.isOnline = false;
            nearbyDevices.value = List<AeroLinkDevice>.from(nearbyDevices.value);
            _saveKnownDevices();
          });
        }
      }
    }
  }

  // --- Client Pairing Action ---

  /// Returns null if it worked, otherwise what went wrong.
  Future<String?> pairWithDevice(AeroLinkDevice device, String pin) async {
    if (device.securePort == null) await pingDevice(device);
    final port = device.securePort;
    if (port == null) {
      return 'Update AeroFiles on ${device.deviceName}. AeroLink now encrypts everything it sends, and older '
          'versions do not.';
    }
    String? seen;
    final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
      ..connectionTimeout = const Duration(seconds: 4)
      // Any certificate here: the PIN proves which one belongs to the device
      ..badCertificateCallback = (certificate, _, _) {
        seen = AeroLinkIdentity.fingerprintOf(certificate);
        return true;
      };
    try {
      final req = await client.postUrl(Uri.parse('https://${device.ip}:$port/aerolink/pair'));
      final certificate = seen;
      if (certificate == null) throw const TlsException('No certificate');
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'proof': pairProof(pin.trim(), certificate, _deviceId),
        'clientDeviceId': _deviceId,
        'clientDeviceName': _deviceName,
      }));

      final res = await req.close();
      final body = await utf8.decodeStream(res);
      if (res.statusCode == 200) {
        final json = jsonDecode(body) as Map<String, dynamic>;
        final token = json['token'] as String? ?? '';
        final confirm = json['confirm'] as String? ?? '';
        if (token.isEmpty || !_sameText(confirm, pairConfirmation(pin.trim(), certificate, token))) {
          LogService.instance.warn('AEROLINK', 'Pairing refused: ${device.deviceName} could not prove it knows the PIN');
          return 'This is not the device it claims to be. Pairing was stopped.';
        }
        _remoteAuthTokens[device.deviceId] = token;
        _remoteCertificates[device.deviceId] = certificate;
        await _prefs.setString('aerolink_remote_tokens_json', jsonEncode(_remoteAuthTokens));
        await _prefs.setString('aerolink_remote_certs_json', jsonEncode(_remoteCertificates));
        device.authToken = token;
        device.certificate = certificate;
        nearbyDevices.value = List<AeroLinkDevice>.from(nearbyDevices.value);
        _saveKnownDevices();
        return null;
      }
      if (res.statusCode == HttpStatus.tooManyRequests) {
        final json = jsonDecode(body) as Map<String, dynamic>;
        final minutes = (((json['waitSeconds'] as num?) ?? 60) / 60).ceil();
        return 'Too many wrong PINs. Try again in $minutes min.';
      }
      return res.statusCode == HttpStatus.unauthorized ? 'Wrong PIN' : 'Pairing failed (error ${res.statusCode})';
    } catch (e) {
      LogService.instance.warn('AEROLINK', 'Pairing failed: $e');
      return 'Could not reach ${device.deviceName}. Check the Wi-Fi connection.';
    } finally {
      client.close(force: true);
    }
  }

  void _forgetRemote(String deviceId) {
    _remoteAuthTokens.remove(deviceId);
    _remoteCertificates.remove(deviceId);
    _prefs.setString('aerolink_remote_tokens_json', jsonEncode(_remoteAuthTokens));
    _prefs.setString('aerolink_remote_certs_json', jsonEncode(_remoteCertificates));
  }

  void unpairDevice(String deviceId) {
    _forgetRemote(deviceId);
    // And the other way round: it may no longer open what this phone shares
    if (_pairedClients.remove(deviceId) != null) _savePairedClients();
    final list = List<AeroLinkDevice>.from(nearbyDevices.value);
    final dev = list.where((d) => d.deviceId == deviceId).firstOrNull;
    if (dev != null) {
      dev.authToken = null;
      dev.certificate = null;
    }
    nearbyDevices.value = list;
    _saveKnownDevices();
  }

  void forgetDevice(String deviceId) {
    _forgetRemote(deviceId);
    // And the other way round: it may no longer open what this phone shares
    if (_pairedClients.remove(deviceId) != null) _savePairedClients();
    final list = List<AeroLinkDevice>.from(nearbyDevices.value);
    list.removeWhere((d) => d.deviceId == deviceId);
    nearbyDevices.value = list;
    _saveKnownDevices();
  }

  Future<String> getLocalIp() => _getLocalIp();

  // --- Utilities ---

  Future<String> _getLocalIp() async {
    try {
      final info = NetworkInfo();
      final wifi = await info.getWifiIP();
      if (wifi != null && wifi.isNotEmpty) return wifi;
    } catch (_) {}

    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
      final picked = pickLanAddress([
        for (final i in interfaces)
          for (final a in i.addresses) (i.name, a.address),
      ]);
      if (picked != null) return picked;
    } catch (_) {}
    return '127.0.0.1';
  }

  /// The Wi-Fi address among [addresses] (interface name, address): never a VPN such as Tailscale
  /// (100.64.0.0/10, tun), which other devices on the Wi-Fi cannot reach.
  @visibleForTesting
  static String? pickLanAddress(List<(String, String)> addresses) {
    bool isVpn((String, String) a) {
      final name = a.$1.toLowerCase();
      if (name.startsWith('tun') || name.startsWith('ppp') || name.contains('tailscale') || name.startsWith('ipsec')) {
        return true;
      }
      final parts = a.$2.split('.').map(int.tryParse).toList();
      return parts.length == 4 && parts[0] == 100 && (parts[1] ?? 0) >= 64 && (parts[1] ?? 0) < 128;
    }

    final lan = addresses.where((a) => !isVpn(a)).toList();
    for (final prefix in ['wlan', 'ap', 'swlan', 'eth']) {
      final match = lan.where((a) => a.$1.toLowerCase().startsWith(prefix));
      if (match.isNotEmpty) return match.first.$2;
    }
    return lan.isEmpty ? null : lan.first.$2;
  }

  String _generateUuid() {
    final rand = Random.secure();
    final bytes = List<int>.generate(16, (_) => rand.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  String _generatePin() {
    final rand = Random.secure();
    final pinNum = 100000 + rand.nextInt(900000);
    return pinNum.toString();
  }

  void dispose() {
    _scanCountdownTimer?.cancel();
    _scanPeriodicTimer?.cancel();
    _beaconTimer?.cancel();
    _watchdogTimer?.cancel();
    _discoverySocket?.close();
    _server?.close(force: true);
    _plainServer?.close(force: true);
  }
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/vfs_node.dart';
import '../archive_service.dart';
import '../background_transfer_service.dart';
import '../log_service.dart';
import '../security/encrypted_folder_vfs.dart';
import '../vfs/remote_files.dart';
import '../recycle_bin_service.dart';
import '../safe_files.dart';
import '../transfer_manager_service.dart';
import '../vfs/local_vfs.dart';
import '../vfs/vfs_provider.dart';
import 'dash.dart';
import 'hls.dart';
import 'web_links.dart';

enum DownloadStatus { queued, running, paused, failed, done, ready, sent }

class WebDownload {
  WebDownload({
    required this.id,
    required this.url,
    required this.name,
    required this.folder,
    this.referer,
    this.userAgent,
    this.hls = false,
    this.dash = false,
    this.forServer = false,
    this.serverId,
    this.serverFolder,
    this.estimate = -1,
    this.status = DownloadStatus.queued,
  });

  final String id;
  String url;
  String name;

  /// The folder on this phone it is written to (a private one for server downloads).
  final String folder;
  final String? referer;
  final String? userAgent;

  /// Headers the page's player sent for this video, sent again when it is fetched.
  Map<String, String> sent = const {};

  /// A stream that comes in pieces (HLS or DASH).
  final bool hls;

  /// The pieces are listed by a DASH manifest, not an HLS playlist.
  final bool dash;
  final bool forServer;

  /// The saved server the file goes to, and the folder on it.
  final String? serverId;
  final String? serverFolder;

  /// Roughly how big a stream will be, or -1. A stream does not say its size.
  final int estimate;
  DownloadStatus status;
  int received = 0;
  int total = -1;
  int segmentsDone = 0;
  int segments = 0;

  /// ETag or Last-Modified of the file, so a resume never joins two different files.
  String? validator;
  String? error;

  /// The pieces of a file fetched over several connections: [first byte, last byte, bytes done].
  /// While there are any, the length of the .part file says nothing about what has arrived.
  List<List<int>> parts = [];

  /// A stream fetched over several connections, each taking a stretch of its segments:
  /// [first segment, one past the last, segments done, bytes done].
  List<List<int>> lanes = [];

  /// The sound of a stream that keeps it apart from the picture, fetched after it and joined.
  String? audioUrl;

  /// How much of that sound is here: pieces, bytes, and how many pieces it has.
  int soundDone = 0;
  int soundBytes = 0;
  int soundCount = 0;

  /// The site refused the address it gave: a new one is needed from the page.
  bool expired = false;

  /// [url] was replaced by a new one for the same file, so what is there is kept.
  bool relinked = false;

  /// Written straight to the server, nothing kept on the phone.
  bool direct = false;

  /// The server would not serve pieces, so this one comes over a single connection.
  bool noSplit = false;

  /// Bytes per second, while running.
  double speed = 0;
  int _speedBytes = 0;
  DateTime _speedAt = DateTime.now();

  /// Being turned into an MP4: it cannot be stopped halfway.
  bool converting = false;

  /// Connections fetching this file right now.
  int openConnections = 0;

  /// The stretches of the file that have arrived, as fractions of the whole.
  List<(double, double)> get filled {
    if (parts.isNotEmpty && total > 0) {
      return [for (final part in parts) (part[0] / total, (part[0] + part[2]) / total)];
    }
    if (lanes.isNotEmpty && segments > 0) {
      return [for (final lane in lanes) (lane[0] / segments, (lane[0] + lane[2]) / segments)];
    }
    return [(0, progress ?? 0)];
  }

  String get path => p.join(folder, name);
  String get partPath => '$path.part';
  String lanePath(int i) => '$partPath.$i';
  bool get isActive => status == DownloadStatus.queued || status == DownloadStatus.running;

  double? get progress {
    if (hls) return segments == 0 ? null : segmentsDone / segments;
    return total > 0 ? (received / total).clamp(0.0, 1.0) : null;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'url': url,
    'name': name,
    'folder': folder,
    'referer': referer,
    'userAgent': userAgent,
    'sent': sent,
    'hls': hls,
    'dash': dash,
    'forServer': forServer,
    'serverId': serverId,
    'serverFolder': serverFolder,
    'lanes': lanes,
    'direct': direct,
    'audioUrl': audioUrl,
    'sound': [soundDone, soundBytes, soundCount],
    'expired': expired,
    'relinked': relinked,
    'estimate': estimate,
    'status': status.name,
    'received': received,
    'total': total,
    'segmentsDone': segmentsDone,
    'segments': segments,
    'validator': validator,
    'error': error,
    'parts': parts,
    'noSplit': noSplit,
  };

  static WebDownload fromJson(Map<String, dynamic> j) {
    var status = DownloadStatus.values.asNameMap()[j['status']] ?? DownloadStatus.paused;
    // The app was closed while it ran: it carries on by itself. One the user paused stays paused
    if (status == DownloadStatus.running) status = DownloadStatus.queued;
    return WebDownload(
        id: j['id'] as String,
        url: j['url'] as String,
        name: j['name'] as String,
        folder: j['folder'] as String,
        referer: j['referer'] as String?,
        userAgent: j['userAgent'] as String?,
        hls: j['hls'] == true,
        dash: j['dash'] == true,
        forServer: j['forServer'] == true,
        serverId: j['serverId'] as String?,
        serverFolder: j['serverFolder'] as String?,
        estimate: j['estimate'] as int? ?? -1,
        status: status,
      )
      ..received = j['received'] as int? ?? 0
      ..total = j['total'] as int? ?? -1
      ..segmentsDone = j['segmentsDone'] as int? ?? 0
      ..segments = j['segments'] as int? ?? 0
      ..validator = j['validator'] as String?
      ..error = j['error'] as String?
      ..parts = [for (final part in j['parts'] as List? ?? const []) List<int>.from(part as List)]
      ..sent = Map<String, String>.from(j['sent'] as Map? ?? const {})
      ..lanes = [for (final lane in j['lanes'] as List? ?? const []) List<int>.from(lane as List)]
      ..direct = j['direct'] == true
      ..audioUrl = j['audioUrl'] as String?
      ..soundDone = (j['sound'] as List?)?[0] as int? ?? 0
      ..soundBytes = (j['sound'] as List?)?[1] as int? ?? 0
      ..soundCount = (j['sound'] as List?)?[2] as int? ?? 0
      ..expired = j['expired'] == true
      ..relinked = j['relinked'] == true
      ..noSplit = j['noSplit'] == true;
  }
}

/// Where the bytes of a download are written: a file on this phone or on a server.
abstract class _Target {
  /// Size of what is there, or null if there is nothing.
  Future<int?> size();
  Future<WritableFile> open({required bool truncate});

  /// Bytes to collect before writing them; 0 writes each as it comes.
  int get block;
}

class _PhoneTarget implements _Target {
  _PhoneTarget(this.path);
  final String path;

  @override
  int get block => 0;

  @override
  Future<int?> size() async => await File(path).exists() ? File(path).length() : null;

  @override
  Future<WritableFile> open({required bool truncate}) async =>
      _PhoneFile(await File(path).open(mode: truncate ? FileMode.write : FileMode.append));
}

class _PhoneFile implements WritableFile {
  _PhoneFile(this._file);
  final RandomAccessFile _file;

  @override
  Future<void> write(List<int> bytes, int offset) async {
    await _file.setPosition(offset);
    await _file.writeFrom(bytes);
  }

  @override
  Future<void> close() => _file.close();
}

class _ServerTarget implements _Target {
  _ServerTarget(this.server, this.path);
  final VfsProvider server;
  final String path;

  /// One write is one round trip to the server, so they are made large.
  @override
  int get block => 1024 * 1024;

  @override
  Future<int?> size() => (server as NetworkTransfers).remoteFileSize(path);

  @override
  Future<WritableFile> open({required bool truncate}) =>
      (server as RandomWrites).openForWrite(path, truncate: truncate);
}

/// The server does not serve pieces after all.
class _NoSplit implements Exception {}

class _Failure implements Exception {
  _Failure(this.message) : expired = false;

  /// A refusal by status code: links that stop working answer with these.
  _Failure.refused(int code)
    : expired = const [401, 403, 404, 410].contains(code),
      message = 'The site refused the download ($code)';
  final String message;
  final bool expired;
}

/// One quality [DownloadService.findVideos] found. [size] is -1 if unknown, and a guess for a stream.
class VideoChoice {
  VideoChoice(this.url, {this.label = 'Video', this.hls = false, this.size = -1, this.seconds = 0, this.audio, this.dash = false, this.ending = ''});
  final String url;
  final String? audio;
  final bool dash;

  /// What the server said the file is, when the address does not say.
  final String ending;

  /// "1080p", or the kind of file when the quality is not known.
  final String label;
  final bool hls;
  final int size;
  final double seconds;
}

/// The file ending for what a server says it sends, or null if that is no video.
/// The pieces of a stream (MPEG and MP4 segments) do not count.
String? _endingOfVideo(String type) {
  if (type == 'video/mp2t' || type == 'video/iso.segment' || !type.startsWith('video/')) return null;
  return const {
        'video/webm': '.webm',
        'video/x-matroska': '.mkv',
        'video/quicktime': '.mov',
        'video/3gpp': '.3gp',
        'video/x-msvideo': '.avi',
      }[type] ??
      '.mp4';
}

/// "720p" from an address such as .../film_720p.mp4, or null.
String? _qualityIn(String url) {
  final found = RegExp(r'(?<![0-9])(2160|1440|1080|720|480|360|240|144)[pP]?(?![0-9a-zA-Z])').firstMatch(url);
  return found == null ? null : '${found.group(1)}p';
}

/// Downloads from the web: a few at once, with pause, resume and retry.
class DownloadService extends ChangeNotifier {
  DownloadService._();
  static final DownloadService instance = DownloadService._();

  static const _key = 'web_downloads';
  static const maxRunning = 3;
  static const _keepFree = 100 * 1024 * 1024;

  /// Connections per download (1 turns splitting off).
  int connections = 4;

  /// Smaller files are not worth splitting.
  @visibleForTesting
  int splitAbove = 8 * 1024 * 1024;

  /// Drops in a row, with nothing received, before giving up (about five minutes).
  static const maxFailures = 15;

  @visibleForTesting
  Duration retryStep = const Duration(seconds: 3);

  /// Turns downloaded streams into an MP4; false if this phone cannot. Set at app start.
  Future<bool> Function(List<String> inputs, String output)? toMp4;

  /// True when the network may cost money. Set at app start.
  Future<bool> Function()? isMetered;

  /// Downloads wait while on mobile data.
  bool wifiOnly = false;

  /// How long an address without an ending gets to say what it is.
  @visibleForTesting
  Duration probeTimeout = const Duration(seconds: 8);

  @visibleForTesting
  Duration wifiCheck = const Duration(seconds: 10);
  DateTime _lastWifiCheck = DateTime(0);
  String? _justFinished;
  Future<void> _converting = Future.value();

  /// The browser's cookies for an address; set at app start.
  Future<String?> Function(String url)? cookiesFor;

  final List<WebDownload> items = [];
  final Map<String, HttpClient> _clients = {};
  final Map<String, VfsProvider> _servers = {}; // The open drive, while the app lives
  DateTime _lastNotify = DateTime(0);
  DateTime _lastSave = DateTime(0);
  Future<void>? _loading;
  bool _holding = false;

  Future<void> load() => _loading ??= _load();

  Future<void> _load() async {
    BackgroundTransferService.stillBusy = () => items.any((d) => d.status == DownloadStatus.running);
    final saved = (await SharedPreferences.getInstance()).getString(_key);
    if (saved == null) return;
    try {
      for (final j in jsonDecode(saved) as List) {
        final d = WebDownload.fromJson(j as Map<String, dynamic>);
        // The transfer queue does not outlive the app: a copy still here was never sent
        if (d.status == DownloadStatus.sent && await File(d.path).exists()) d.status = DownloadStatus.ready;
        items.add(d);
      }
    } catch (e) {
      LogService.instance.warn('DOWNLOAD', 'Could not read the download list: $e');
    }
    notifyListeners();
    _pump();
  }

  Future<void> _save() async {
    _lastSave = DateTime.now();
    await (await SharedPreferences.getInstance()).setString(_key, jsonEncode([for (final d in items) d.toJson()]));
  }

  /// Adds a download. With [server] or a saved [serverId] it is fetched to the phone first and
  /// then moved to [serverFolder] through the normal transfer queue.
  Future<WebDownload> add({
    required String url,
    required String name,
    required String folder,
    String? referer,
    String? userAgent,
    bool hls = false,
    bool dash = false,
    int estimate = -1,
    String? audioUrl,
    VfsProvider? server,
    String? serverId,
    String? serverFolder,
    Map<String, String> sent = const {},
  }) async {
    await load();
    final id = '${DateTime.now().microsecondsSinceEpoch}';
    final toServer = server != null || serverId != null;
    final dir = !toServer ? folder : p.join((await getApplicationSupportDirectory()).path, 'web', id);
    await Directory(dir).create(recursive: true);
    final free = await freePath(
      p.join(dir, name),
      isTaken: (path) =>
          File('$path.part').existsSync() || items.any((d) => d.status != DownloadStatus.done && d.path == path),
    );
    final d = WebDownload(
      id: id,
      url: url,
      name: p.basename(free),
      folder: dir,
      referer: referer,
      userAgent: userAgent,
      hls: hls || dash,
      dash: dash,
      forServer: toServer,
      // An encrypted folder is only kept open in memory: saved by id it would get the plain file
      serverId: server == null || server is EncryptedFolderVfs ? serverId : server.providerId,
      serverFolder: serverFolder,
      estimate: estimate,
    )..sent = sent..audioUrl = audioUrl;
    if (server != null) _servers[id] = server;
    items.insert(0, d);
    _changed();
    _pump();
    unawaited(BackgroundTransferService.askBatteryUnrestrictedOnce().catchError((_) {}));
    return d;
  }

  void pause(WebDownload d) {
    if (!d.isActive || d.converting) return;
    d.status = DownloadStatus.paused;
    _clients.remove(d.id)?.close(force: true);
    _changed();
    _pump();
  }

  /// Carries on a download whose address stopped working, from the new one.
  void relink(WebDownload d, String url, {String? audioUrl}) {
    d.url = url;
    d.audioUrl = audioUrl;
    d.validator = null;
    d.expired = false;
    d.relinked = true;
    if (d.status == DownloadStatus.failed || d.status == DownloadStatus.paused) {
      resume(d);
    } else {
      _changed();
    }
  }

  /// Stops everything that is waiting or running, for when the browser is switched off.
  void pauseAll() {
    // Waiting ones first, so that stopping one does not start the next
    for (final d in [...items.where((d) => d.status == DownloadStatus.queued), ...items]) {
      pause(d);
    }
  }

  void resume(WebDownload d) {
    if (d.status != DownloadStatus.paused && d.status != DownloadStatus.failed) return;
    d.status = DownloadStatus.queued;
    d.error = null;
    // Tapping resume is a new try at the MP4; only retries made by the app are limited
    try {
      final tries = File('${d.partPath}.tries');
      if (tries.existsSync()) tries.deleteSync();
    } catch (_) {}
    _changed();
    _pump();
  }

  /// Takes it off the list. A finished file on the phone stays; unfinished data is deleted.
  Future<void> remove(WebDownload d) async {
    final unfinishedOnServer = d.direct && d.status != DownloadStatus.sent;
    d.status = DownloadStatus.paused;
    _clients.remove(d.id)?.close(force: true);
    items.remove(d);
    final server = _servers.remove(d.id);
    if (unfinishedOnServer) unawaited(_removeFromServer(d, server));
    _changed();
    try {
      for (final path in [d.partPath, '${d.partPath}.audio', '${d.partPath}.mp4', '${d.partPath}.tries', for (var i = 0; i < d.lanes.length; i++) d.lanePath(i)]) {
        final part = File(path);
        if (await part.exists()) await part.delete();
      }
      // A private copy that was never handed over to the transfer queue
      if (d.forServer && await File(d.path).exists() && !_queuedForServer(d.path)) await File(d.path).delete();
    } catch (_) {}
    _pump();
  }

  /// Where an unfinished direct download sits on the server.
  static String _serverPart(WebDownload d) => p.posix.join(d.serverFolder!, '${d.name}.${d.id}.part');

  Future<void> _removeFromServer(WebDownload d, VfsProvider? server) async {
    try {
      server ??= await RemoteFiles.instance.vfsFor(d.serverId);
      await server?.delete(_serverPart(d), moveToTrash: false);
    } catch (e) {
      LogService.instance.warn('DOWNLOAD', 'Could not remove the unfinished ${d.name} from the server: $e');
    }
  }

  /// The server itself if it can be written to directly, else this phone (and from there
  /// through the transfer queue).
  Future<_Target> _target(WebDownload d) async {
    final phone = _PhoneTarget(d.partPath);
    final folder = d.serverFolder;
    if (!d.forServer || folder == null || d.audioUrl != null) return phone;
    // One that started on the phone stays there
    if (!d.direct && (d.received > 0 || await File(d.partPath).exists() || d.lanes.isNotEmpty)) return phone;
    try {
      final server = _servers[d.id] ?? await RemoteFiles.instance.vfsFor(d.serverId);
      if (server != null && server is RandomWrites && server is NetworkTransfers) {
        await server.listDirectory(folder); // Also reconnects after a drop
        // A read-only login is found out now, not after the download
        final test = await (server as RandomWrites).openForWrite(_serverPart(d), truncate: false);
        await test.close();
        _servers[d.id] = server;
        d.direct = true;
        return _ServerTarget(server, _serverPart(d));
      }
    } catch (e) {
      if (d.direct) rethrow;
      LogService.instance.warn('DOWNLOAD', 'Cannot write ${d.name} straight to the server: $e');
    }
    if (d.direct) throw const SocketException('The server cannot be reached');
    return phone;
  }

  /// Forgets every finished download. No file is touched, on the phone or on a server.
  void clearFinished() {
    items.removeWhere((d) => d.status == DownloadStatus.done || d.status == DownloadStatus.sent);
    _changed();
  }

  bool _queuedForServer(String path) => TransferManagerService.instance.tasks.value.any(
    (t) => t.sourcePath == path && t.status != TransferStatus.completed,
  );

  /// Sends a fetched file to [folder] on [server], under a name that is free there.
  /// Sends to the folder chosen when it was added. False if there is none or it is not there.
  Future<bool> sendToChosenServer(WebDownload d) async {
    final folder = d.serverFolder;
    if (folder == null) return false;
    VfsProvider? server = _servers[d.id];
    try {
      server ??= await RemoteFiles.instance.vfsFor(d.serverId);
    } catch (e) {
      LogService.instance.warn('DOWNLOAD', 'Could not connect for ${d.name}: $e');
    }
    if (server == null) return false;
    await sendToServer(d, server, folder);
    return d.status == DownloadStatus.sent;
  }

  Future<void> sendToServer(WebDownload d, VfsProvider server, String folder) async {
    try {
      final taken = {for (final e in await server.listDirectory(folder)) e.name.toLowerCase()};
      var name = d.name;
      for (var i = 1; taken.contains(name.toLowerCase()); i++) {
        name = numberedName(d.name, i);
      }
      if (name != d.name) {
        await File(d.path).rename(p.join(d.folder, name));
        d.name = name;
      }
      final stat = await File(d.path).stat();
      await TransferManagerService.instance.startTransfer(
        items: [VfsNode(path: d.path, name: d.name, size: stat.size, isDirectory: false, modified: stat.modified)],
        targetDirPath: folder,
        targetVfs: server,
        sourceVfs: LocalVfs(),
        isMove: true,
      );
      d.status = DownloadStatus.sent;
      d.error = null;
    } catch (e) {
      d.status = DownloadStatus.ready;
      d.error = 'Could not reach the server folder';
      LogService.instance.warn('DOWNLOAD', 'Could not send ${d.name}: $e');
    }
    _changed();
  }

  @visibleForTesting
  void reset() {
    for (final c in _clients.values) {
      c.close(force: true);
    }
    _clients.clear();
    _servers.clear();
    items.clear();
    _loading = null;
  }

  void _pump() {
    var running = items.where((d) => d.status == DownloadStatus.running).length;
    for (final d in items.reversed.toList()) {
      if (running >= maxRunning) break;
      if (d.status != DownloadStatus.queued) continue;
      d.status = DownloadStatus.running;
      running++;
      unawaited(_run(d));
    }
    _updateNotification();
  }

  Future<void> _run(WebDownload d) async {
    _changed();
    // A new client for every start, so that pause can cut it without touching the next one
    final client = HttpClient()..autoUncompress = false;
    client.connectionTimeout = const Duration(seconds: 20);
    _clients[d.id] = client;
    bool current() => identical(_clients[d.id], client) && d.status == DownloadStatus.running;
    await _waitForWifi(d, current);
    d._speedBytes = d.received;
    d._speedAt = DateTime.now();
    d.speed = 0;

    var failures = 0;
    var reached = d.received + d.soundBytes;
    while (current()) {
      try {
        final target = await _target(d);
        if (!current()) return;
        if (d.hls) {
          d.direct
              ? await _fetchStreamInOrder(d, client, current, target)
              : await _fetchStream(d, client, current);
          if (current() && d.audioUrl != null) {
            d.error = 'Getting the sound';
            notifyListeners();
            await _fetchSound(d, client, current);
            d.error = null;
          }
        } else if (d.parts.isNotEmpty) {
          await _fetchParts(d, client, current, target);
        } else {
          await _fetchFile(d, client, current, target);
        }
        if (!current()) return;
        await _finish(d);
        break;
      } on _NoSplit {
        if (!current()) return;
        // Start again on one connection
        d.noSplit = true;
        d.relinked = false;
        d.parts = [];
        d.received = 0;
        d.validator = null;
      } on _Failure catch (e) {
        if (current()) {
          d.expired = e.expired;
          _fail(d, e.expired ? 'The link has expired. Open the page and tap download again' : e.message);
        }
      } on HlsError catch (e) {
        if (current()) _fail(d, e.message);
      } on FileSystemException catch (e) {
        if (current()) _fail(d, 'Could not write the file: ${e.osError?.message ?? e.message}');
      } catch (e) {
        if (!current()) return;
        // A long download on mobile data drops many times; only drops without progress add up
        if (d.received + d.soundBytes > reached) failures = 0;
        reached = d.received + d.soundBytes;
        failures++;
        LogService.instance.warn('DOWNLOAD', '${d.name}, failure $failures: $e');
        if (failures >= maxFailures) {
          _fail(d, 'The connection was lost. Tap resume to try again');
        } else {
          d.error = 'Reconnecting';
          d.speed = 0;
          notifyListeners();
          await Future<void>.delayed(retryStep * (failures > 10 ? 10 : failures));
          if (current()) d.error = null;
        }
      }
    }
    if (identical(_clients[d.id], client)) _clients.remove(d.id);
    client.close(force: true);
    _changed();
    _pump();
  }

  /// Holds a download while the user wants Wi-Fi only and there is none.
  Future<void> _waitForWifi(WebDownload d, bool Function() current) async {
    while (current() && wifiOnly && (await isMetered?.call() ?? false)) {
      d.error = 'Waiting for Wi-Fi';
      d.speed = 0;
      notifyListeners();
      await Future<void>.delayed(wifiCheck);
    }
    if (current()) d.error = null;
  }

  /// Wi-Fi went away while running: start over in the queue, which waits.
  Future<void> _leaveMobileData() async {
    if (!wifiOnly || !(await isMetered?.call() ?? false)) return;
    for (final d in items.where((d) => d.status == DownloadStatus.running && !d.converting)) {
      d.status = DownloadStatus.queued;
      _clients.remove(d.id)?.close(force: true);
    }
    _changed();
    _pump();
  }

  void _fail(WebDownload d, String message) {
    d.status = DownloadStatus.failed;
    d.error = message;
  }

  /// GET with redirects followed by hand, so each address only gets its own cookies.
  Future<HttpClientResponse> _open(HttpClient client, WebDownload d, String url, [Map<String, String>? extra]) async {
    var uri = Uri.parse(url);
    for (var hop = 0; hop < 8; hop++) {
      // Checked here so that no redirect, playlist or manifest can lead there
      if (isBlockedForDownload(uri.toString())) throw _Failure('Downloading from this site is not allowed');
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (d.userAgent != null) request.headers.set(HttpHeaders.userAgentHeader, d.userAgent!);
      if (d.referer != null) request.headers.set(HttpHeaders.refererHeader, d.referer!);
      final cookies = await cookiesFor?.call(uri.toString());
      if (cookies != null && cookies.isNotEmpty) request.headers.set(HttpHeaders.cookieHeader, cookies);
      d.sent.forEach(request.headers.set);
      extra?.forEach(request.headers.set);
      final response = await request.close().timeout(const Duration(seconds: 30));
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (!response.isRedirect || location == null) return response;
      await response.drain<void>();
      uri = uri.resolve(location);
    }
    throw _Failure('The link redirects too many times');
  }

  Future<void> _fetchFile(WebDownload d, HttpClient client, bool Function() current, _Target target) async {
    var have = await target.size() ?? 0;
    // On a server, blocks can be there that were never counted
    if (d.direct) have = have >= d.received ? d.received : 0;
    // Without something to compare, what is there is only kept for a replaced address
    if (d.validator == null && !d.relinked) have = 0;
    final response = await _open(client, d, d.url, {
      if (have > 0) HttpHeaders.rangeHeader: 'bytes=$have-',
      if (have > 0 && d.validator != null) HttpHeaders.ifRangeHeader: d.validator!,
    });
    final code = response.statusCode;
    if (code == HttpStatus.requestedRangeNotSatisfiable && have > 0 && have == d.total) return;
    if (code == HttpStatus.partialContent) {
      final range = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      if (!range.startsWith('bytes $have-')) throw _Failure('The server cannot resume this file');
      if (d.relinked && !range.endsWith('/${d.total}')) throw _NoSplit(); // Not the same file
    } else if (code == HttpStatus.ok) {
      have = 0; // No resume, or the file changed: start over
    } else if (code >= 500) {
      throw HttpException('Server error $code');
    } else {
      throw _Failure.refused(code);
    }
    final type = response.headers.contentType?.mimeType;
    if (type == 'text/html' && !RegExp(r'\.x?html?$', caseSensitive: false).hasMatch(d.name)) {
      throw _Failure('The site sent a web page instead of the file');
    }
    final etag = response.headers.value(HttpHeaders.etagHeader);
    d.validator = etag != null && !etag.startsWith('W/')
        ? etag
        : response.headers.value(HttpHeaders.lastModifiedHeader);
    d.total = response.contentLength >= 0 ? have + response.contentLength : -1;
    final free = d.direct ? null : await ArchiveService.freeBytes(d.folder);
    if (d.total > 0 && free != null && d.total - have > free - _keepFree) {
      throw _Failure('Not enough free space on this phone');
    }
    d.received = have;
    // A large file on a server that takes ranges is fetched in pieces at once
    if (have == 0 &&
        !d.noSplit &&
        connections > 1 &&
        d.total >= splitAbove &&
        response.headers.value(HttpHeaders.acceptRangesHeader) != 'none') {
      response.listen(null).cancel().ignore();
      final size = d.total ~/ connections;
      d.parts = [
        for (var i = 0; i < connections; i++) [i * size, i == connections - 1 ? d.total - 1 : (i + 1) * size - 1, 0],
      ];
      // Saved before anything is written: the file alone could not say what is missing
      await _save();
      if (!current()) return;
      return _fetchParts(d, client, current, target);
    }
    final out = await target.open(truncate: have == 0);
    final pending = BytesBuilder();
    Future<void> flush() async {
      if (pending.isEmpty) return;
      final bytes = pending.takeBytes();
      await out.write(bytes, d.received);
      d.received += bytes.length;
      _tick(d);
    }

    try {
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        if (!current()) return;
        pending.add(chunk);
        if (pending.length >= target.block) await flush();
      }
      await flush();
    } finally {
      await out.close();
    }
    if (d.total >= 0 && d.received != d.total) throw const HttpException('The download was cut off');
  }

  /// Fetches the unfinished pieces at once and writes each at its own place in the file.
  Future<void> _fetchParts(WebDownload d, HttpClient client, bool Function() current, _Target target) async {
    final there = await target.size() ?? 0;
    for (final piece in d.parts) {
      if (there < piece[0] + piece[2]) piece[2] = 0;
    }
    d.received = d.parts.fold(0, (sum, piece) => sum + piece[2]);
    // Emptied only when nothing of it counts
    final out = await target.open(truncate: d.received == 0);
    var writing = Future<void>.value();
    Object? failure;

    Future<void> fetch(List<int> piece) async {
      final from = piece[0] + piece[2];
      if (from > piece[1]) return;
      final response = await _open(client, d, d.url, {
        HttpHeaders.rangeHeader: 'bytes=$from-${piece[1]}',
        if (d.validator != null) HttpHeaders.ifRangeHeader: d.validator!,
      });
      final range = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      // The total must match too, so two different files are never joined
      if (response.statusCode != HttpStatus.partialContent ||
          !range.startsWith('bytes $from-') ||
          !range.endsWith('/${d.total}')) {
        response.listen(null).cancel().ignore();
        if (response.statusCode >= 500) throw HttpException('Server error ${response.statusCode}');
        final refused = _Failure.refused(response.statusCode);
        // With some of the file here, a refusal means the link ran out, not that parts are unwanted
        if (refused.expired && d.received > 0) throw refused;
        throw _NoSplit();
      }
      final pending = BytesBuilder();
      Future<void> flush() async {
        if (pending.isEmpty) return;
        final bytes = pending.takeBytes();
        final at = piece[0] + piece[2];
        // One file handle, so one write at a time
        writing = writing.then((_) => out.write(bytes, at));
        await writing;
        piece[2] += bytes.length;
        d.received += bytes.length;
        _tick(d);
      }

      d.openConnections++;
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        if (!current() || failure != null) return;
        final left = piece[1] - piece[0] + 1 - piece[2] - pending.length;
        pending.add(chunk.length > left ? chunk.sublist(0, left) : chunk);
        if (pending.length >= target.block) await flush();
      }
      await flush();
      if (piece[0] + piece[2] <= piece[1] && current() && failure == null) {
        throw const HttpException('The download was cut off');
      }
    }

    d.openConnections = 0;
    try {
      await Future.wait([
        for (final piece in d.parts)
          fetch(piece).catchError((Object e) {
            // The first reason is the one that counts; the others stop at their next chunk
            if (failure == null || e is _NoSplit) failure = e;
          }),
      ]);
    } finally {
      d.openConnections = 0;
      await writing.catchError((_) {});
      await out.close();
    }
    if (failure != null) throw failure!;
  }

  /// Every quality of the page's video, best first, out of everything the page asked for.
  /// [labels] are qualities the page itself names for an address.
  Future<List<VideoChoice>> findVideos(
    List<String> urls, {
    String? referer,
    String? userAgent,
    Map<String, String> labels = const {},
    Map<String, String> sent = const {},
  }) async {
    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 10);
    final probe = WebDownload(id: '', url: '', name: '', folder: '', referer: referer, userAgent: userAgent)
      ..sent = sent;
    final masters = <String, List<HlsVariant>>{};
    final playlists = <String, String>{};
    final children = <String>{}; // Listed by a master, so not a video of their own
    HlsError? refused;

    Future<String> read(String url) async => playlists[url] ??= await _text(client, probe, url);
    Future<void> look(String url) async {
      try {
        final text = await read(url);
        final variants = hlsVariants(text, url);
        if (variants.isEmpty) return;
        masters[url] = variants;
        children.addAll(variants.map((v) => v.url));
        for (final m in RegExp(r'#EXT-X-MEDIA:.*URI="([^"]+)"').allMatches(text)) {
          children.add(Uri.parse(url).resolve(m.group(1)!).toString());
        }
      } catch (_) {}
    }

    /// Length of a stream that can be saved, or null.
    Future<double?> length(String url) async {
      try {
        final text = await read(url);
        hlsMedia(text, url);
        return RegExp(
          r'#EXTINF:([\d.]+)',
        ).allMatches(text).fold<double>(0, (sum, m) => sum + (double.tryParse(m.group(1)!) ?? 0));
      } on HlsError catch (e) {
        refused = e;
      } catch (_) {}
      return null;
    }

    /// What the server says an address holds, or null if it does not answer in time.
    Future<({String type, int size})?> ask(String url) async {
      Future<({String type, int size})?> request(Map<String, String>? headers) async {
        final response = await _open(client, probe, url, headers);
        final code = response.statusCode;
        final range = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
        final size = code == HttpStatus.partialContent
            ? int.tryParse(range.split('/').last) ?? -1
            : response.contentLength;
        final type = response.headers.contentType?.mimeType.toLowerCase() ?? '';
        response.listen(null).cancel().ignore();
        if (code != HttpStatus.ok && code != HttpStatus.partialContent) return null;
        return (type: type, size: size);
      }

      try {
        return await () async {
          // Some servers refuse a range but answer without one
          return await request({HttpHeaders.rangeHeader: 'bytes=0-0'}) ?? await request(null);
        }().timeout(probeTimeout);
      } catch (_) {
        return null;
      }
    }

    VideoChoice fileChoice(String url, int size, [String ending = '']) {
      final kind = ending.isNotEmpty ? ending : p.extension(Uri.parse(url).path);
      final label = labels[url] ?? _qualityIn(url) ?? kind.replaceFirst('.', '').toUpperCase();
      return VideoChoice(url, size: size, label: label, ending: ending);
    }

    Future<VideoChoice?> file(String url) async {
      final answer = await ask(url);
      if (answer == null || answer.type == 'text/html') return null;
      return fileChoice(url, answer.size);
    }

    try {
      final allowed = urls.where((u) => isWebAddress(u)).toList();
      final hlsUrls = allowed.where(isHlsUrl).toList();
      final dashUrls = allowed.where(isDashUrl).toList();
      final fileUrls = allowed.where((u) => isVideoUrl(u) && !isHlsUrl(u) && !isDashUrl(u)).toList();
      // Addresses without an ending: the server is asked what they are, a few at a time
      final unknown = allowed.where((u) => !isVideoUrl(u)).take(20).toList();
      final probed = <VideoChoice>[];
      var next = 0;
      Future<void> worker() async {
        while (next < unknown.length) {
          final url = unknown[next++];
          final answer = await ask(url);
          if (answer == null) continue;
          final ending = _endingOfVideo(answer.type);
          if (answer.type == 'application/vnd.apple.mpegurl' || answer.type == 'application/x-mpegurl') {
            hlsUrls.add(url);
          } else if (answer.type == 'application/dash+xml') {
            dashUrls.add(url);
          } else if (ending != null) {
            probed.add(fileChoice(url, answer.size, ending));
          }
        }
      }

      await Future.wait([for (var i = 0; i < 4; i++) worker()]);

      await Future.wait(hlsUrls.map(look));
      // The longest master is the video; shorter ones are ads and previews
      var streams = <VideoChoice>[];
      for (final variants in masters.values) {
        // The same quality with its sound inside is preferred
        final usable = [...variants.where((v) => !v.separateAudio), ...variants.where((v) => v.separateAudio)];
        final seconds = await length(usable.first.url);
        if (seconds == null || (streams.isNotEmpty && seconds <= streams.first.seconds)) continue;
        streams = [
          for (final v in usable)
            VideoChoice(
              v.url,
              label: v.label,
              hls: true,
              audio: v.audioUrl,
              size: v.bandwidth > 0 ? (v.bandwidth / 8 * seconds).round() : -1,
              seconds: seconds,
            ),
        ];
      }
      for (final url in dashUrls) {
        try {
          final variants = dashVariants(await read(url), url);
          final seconds = variants.first.seconds;
          if (streams.isNotEmpty && seconds <= streams.first.seconds) continue;
          streams = [
            for (final v in variants)
              VideoChoice(
                v.url,
                label: v.label,
                hls: true,
                dash: true,
                audio: v.audioUrl,
                size: v.bandwidth > 0 && seconds > 0 ? (v.bandwidth / 8 * seconds).round() : -1,
                seconds: seconds,
              ),
          ];
        } on HlsError catch (e) {
          refused = e;
        } catch (_) {}
      }
      if (streams.isEmpty) {
        for (final url in hlsUrls.where((u) => !masters.containsKey(u) && !children.contains(u))) {
          final seconds = await length(url);
          if (seconds == null) continue;
          streams.add(
            VideoChoice(url, hls: true, seconds: seconds, label: labels[url] ?? _qualityIn(url) ?? 'Stream'),
          );
        }
        streams.sort((a, b) => b.seconds.compareTo(a.seconds));
      }
      // One row per quality: some sites offer each at several bit rates, which crowds out the rest.
      // The first is kept: sound inside before apart, then the higher bit rate
      if (masters.isNotEmpty || streams.any((s) => s.dash)) {
        final shown = <String>{};
        streams.retainWhere((s) => shown.add(s.label));
      }
      final files = [...(await Future.wait(fileUrls.map(file))).nonNulls, ...probed];
      // Previews and ads are tiny beside the video
      if (files.any((f) => f.size > 2 * 1024 * 1024)) {
        files.removeWhere((f) => f.size >= 0 && f.size <= 2 * 1024 * 1024);
      }
      files.sort((a, b) => b.size.compareTo(a.size));
      // With the stream's own list of qualities, only files big enough to matter are added
      if (masters.isNotEmpty || streams.any((s) => s.dash)) files.removeWhere((f) => f.size <= 20 * 1024 * 1024);
      final seen = <String>{};
      final all = [...streams, ...files].where((v) => seen.add('${v.label} ${v.size}')).toList();
      all.sort((a, b) {
        final quality = (int.tryParse(b.label.replaceAll('p', '')) ?? 0).compareTo(
          int.tryParse(a.label.replaceAll('p', '')) ?? 0,
        );
        return quality != 0 ? quality : b.size.compareTo(a.size);
      });
      if (all.isEmpty && refused != null) throw refused!;
      return all.take(9).toList();
    } finally {
      client.close(force: true);
    }
  }

  Future<String> _text(HttpClient client, WebDownload d, String url) async {
    final response = await _open(client, d, url);
    if (response.statusCode != HttpStatus.ok) {
      throw _Failure.refused(response.statusCode);
    }
    return response.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
  }

  /// A DASH track that is one large file is fetched in stretches of this size.
  static const _stretch = 4 * 1024 * 1024;

  /// The pieces of the stream at [url], from its playlist or manifest.
  Future<HlsMedia> _media(HttpClient client, WebDownload d, String url) async {
    final text = await _text(client, d, url);
    if (!d.dash) return hlsMedia(text, url);
    final media = dashMedia(text, url);
    if (media.segments.length > 1 || media.ranges.single != null) return media;
    // One file: in one piece it would have to fit in memory
    final file = media.segments.single;
    final response = await _open(client, d, file, {HttpHeaders.rangeHeader: 'bytes=0-0'});
    response.listen(null).cancel().ignore();
    if (response.statusCode >= 400) throw _Failure.refused(response.statusCode);
    final total = int.tryParse((response.headers.value(HttpHeaders.contentRangeHeader) ?? '').split('/').last);
    if (response.statusCode != HttpStatus.partialContent || total == null) {
      throw _Failure('This site will not send this video in pieces');
    }
    final ranges = [
      for (var at = 0; at < total; at += _stretch) (at, (at + _stretch < total ? at + _stretch : total) - 1),
    ];
    return HlsMedia(List.filled(ranges.length, file), isMp4: true, ranges: ranges);
  }

  /// One piece of a stream, whole, checked to be the bytes that were asked for.
  Future<Uint8List> _piece(HttpClient client, WebDownload d, HlsMedia media, int i) async {
    final range = media.ranges[i];
    final response = await _open(client, d, media.segments[i], {
      if (range != null) HttpHeaders.rangeHeader: 'bytes=${range.$1}-${range.$2}',
    });
    final code = response.statusCode;
    final length = range == null ? null : range.$2 - range.$1 + 1;
    final fits = range == null
        ? code == HttpStatus.ok
        : code == HttpStatus.partialContent
        ? (response.headers.value(HttpHeaders.contentRangeHeader) ?? '').startsWith('bytes ${range.$1}-${range.$2}/')
        // The whole file, when that is exactly the stretch asked for
        : code == HttpStatus.ok && range.$1 == 0 && response.contentLength == length;
    if (!fits) {
      response.listen(null).cancel().ignore();
      if (code >= 500) throw HttpException('Server error $code');
      if (code >= 400) throw _Failure.refused(code);
      throw _Failure('The site would not send a part of the video');
    }
    final bytes = BytesBuilder();
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      bytes.add(chunk);
    }
    if (length != null && bytes.length != length) throw const HttpException('The download was cut off');
    return bytes.takeBytes();
  }

  /// Saves a stream. Each connection takes its own stretch of the segments and writes its
  /// own file; the files are joined at the end.
  Future<void> _fetchStream(WebDownload d, HttpClient client, bool Function() current) async {
    final media = await _media(client, d, d.url);
    if (media.isMp4 && d.name.endsWith('.ts')) d.name = '${p.basenameWithoutExtension(d.name)}.mp4';
    // Without a converter an MPEG stream keeps its own ending
    if (!media.isMp4 && toMp4 == null && d.name.endsWith('.mp4')) {
      d.name = '${p.basenameWithoutExtension(d.name)}.ts';
    }
    final count = media.segments.length;
    // Continue only with the same list of pieces
    if (d.lanes.isEmpty || d.segments != count) {
      final lanes = connections.clamp(1, count);
      d.segments = count;
      d.lanes = [
        for (var i = 0; i < lanes; i++) [count * i ~/ lanes, count * (i + 1) ~/ lanes, 0, 0],
      ];
      d.received = 0;
      d.segmentsDone = 0;
      for (var i = 0; i < lanes; i++) {
        final old = File(d.lanePath(i));
        if (await old.exists()) await old.delete();
      }
      await _save();
    }
    bool complete(List<int> lane) => lane[2] == lane[1] - lane[0];

    if (!d.lanes.every(complete)) {
      for (var i = 0; i < d.lanes.length; i++) {
        final lane = d.lanes[i];
        final file = File(d.lanePath(i));
        if (lane[3] > 0 && (!await file.exists() || await file.length() < lane[3])) {
          lane[2] = 0;
          lane[3] = 0;
        }
      }
      d.received = d.lanes.fold(0, (sum, lane) => sum + lane[3]);
      d.segmentsDone = d.lanes.fold(0, (sum, lane) => sum + lane[2]);
      Object? failure;

      Future<void> fetch(int i) async {
        final lane = d.lanes[i];
        if (complete(lane)) return;
        final out = await File(d.lanePath(i)).open(mode: FileMode.append);
        d.openConnections++;
        try {
          await out.truncate(lane[3]);
          await out.setPosition(lane[3]);
          while (!complete(lane) && current() && failure == null) {
            final bytes = await _piece(client, d, media, lane[0] + lane[2]);
            if (!current() || failure != null) return;
            final free = await ArchiveService.freeBytes(d.folder);
            if (free != null && bytes.length > free - _keepFree) throw _Failure('Not enough free space on this phone');
            await out.writeFrom(bytes);
            lane[2]++;
            lane[3] += bytes.length;
            d.segmentsDone++;
            d.received += bytes.length;
            _tick(d);
          }
        } finally {
          d.openConnections--;
          await out.close();
        }
      }

      d.openConnections = 0;
      await Future.wait([
        for (var i = 0; i < d.lanes.length; i++)
          fetch(i).catchError((Object e) {
            failure ??= e;
          }),
      ]);
      if (failure != null) throw failure!;
    }
    if (!current()) return;

    // Joining needs room for one more part: each is deleted once it has been added
    var largest = 0;
    for (var i = 1; i < d.lanes.length; i++) {
      if (d.lanes[i][3] > largest && await File(d.lanePath(i)).exists()) largest = d.lanes[i][3];
    }
    if (largest > 0) await _needSpace(d, largest);

    // Join them. Each step can be repeated, in case the app closes halfway
    final joined = File(d.partPath);
    var offset = 0;
    for (var i = 0; i < d.lanes.length; i++) {
      final file = File(d.lanePath(i));
      final length = d.lanes[i][3];
      if (await file.exists()) {
        if (i == 0) {
          await file.rename(d.partPath);
        } else {
          final out = await joined.open(mode: FileMode.append);
          try {
            await out.truncate(offset);
            await out.setPosition(offset);
            await for (final chunk in file.openRead()) {
              await out.writeFrom(chunk);
            }
          } finally {
            await out.close();
          }
          await file.delete();
        }
      } else if (!await joined.exists() || await joined.length() < offset + length) {
        d.lanes = [];
        throw const HttpException('A part of the download was lost');
      }
      offset += length;
    }
  }

  /// The sound of a stream, into its own file beside the picture. It carries on where it was.
  Future<void> _fetchSound(WebDownload d, HttpClient client, bool Function() current) async {
    final media = await _media(client, d, d.audioUrl!);
    final file = File('${d.partPath}.audio');
    final count = media.segments.length;
    if (d.soundCount != count || !await file.exists() || await file.length() < d.soundBytes) {
      d.soundCount = count;
      d.soundDone = 0;
      d.soundBytes = 0;
    }
    final out = await file.open(mode: FileMode.append);
    final running = <Future<List<int>>>[];
    var next = d.soundDone;

    try {
      await out.truncate(d.soundBytes);
      await out.setPosition(d.soundBytes);
      while (d.soundDone < count) {
        while (running.length < connections && next < count) {
          running.add(_piece(client, d, media, next++)..ignore());
        }
        final bytes = await running.removeAt(0);
        if (!current()) return;
        await out.writeFrom(bytes);
        d.soundDone++;
        d.soundBytes += bytes.length;
        _tick(d);
      }
    } finally {
      await out.close();
    }
  }

  /// Fails while what has arrived is still intact, so that resume can finish once there is room.
  Future<void> _needSpace(WebDownload d, int bytes) async {
    final free = await ArchiveService.freeBytes(d.folder);
    if (free == null || bytes <= free - _keepFree) return;
    final short = ((bytes - (free - _keepFree)) / 1048576).ceil();
    throw _Failure('Not enough space to finish. Free about $short MB, then tap resume');
  }

  /// Makes the MP4 out of the downloaded stream (and its sound). Returns the file to keep.
  Future<String> _convert(WebDownload d) async {
    final convert = toMp4;
    final sound = File('${d.partPath}.audio');
    final apart = d.audioUrl != null;
    if (!d.hls || (!apart && !await _isMpegStream(d.partPath))) return d.partPath;
    final output = '${d.partPath}.mp4';
    var made = false;
    // How often this conversion started and never came back. A crash inside Android's
    // converter must not repeat every time the app opens and picks the download up again
    final tries = File('${d.partPath}.tries');
    final before = await tries.exists() ? int.tryParse(await tries.readAsString()) ?? 0 : 0;
    if (convert != null && before < 2) {
      // The MP4 is a second copy beside what it is made from
      await _needSpace(d, await File(d.partPath).length() + (apart ? await sound.length() : 0));
      d.error = apart ? 'Joining sound and picture' : 'Making an MP4';
      d.converting = true;
      notifyListeners();
      // The phone converts one at a time
      final turn = _converting.then((_) async {
        await tries.writeAsString('${before + 1}', flush: true);
        LogService.instance.info('DOWNLOAD', 'Making an MP4: ${d.name}');
        try {
          made = await convert([d.partPath, if (apart) sound.path], output);
        } finally {
          if (await tries.exists()) await tries.delete();
        }
        LogService.instance.info('DOWNLOAD', 'MP4 ${made ? 'made' : 'not made'}: ${d.name}');
      });
      _converting = turn.catchError((_) {});
      try {
        await turn;
      } finally {
        d.converting = false;
      }
      // Removed while it was being made: nothing of it may stay behind
      if (!items.contains(d)) {
        for (final path in [output, d.partPath, sound.path]) {
          if (await File(path).exists()) await File(path).delete();
        }
        throw _Failure('Removed');
      }
      d.error = null;
    }
    if (await tries.exists()) await tries.delete();
    if (made && await File(output).exists()) {
      await File(d.partPath).delete();
      if (apart) await sound.delete();
      if (!d.name.endsWith('.mp4')) d.name = '${p.basenameWithoutExtension(d.name)}.mp4';
      d.received = await File(output).length();
      return output;
    }
    if (apart) throw _Failure('This phone could not join the sound and the picture');
    // The picture plays as it is, under its own ending
    d.name = '${p.basenameWithoutExtension(d.name)}.ts';
    return d.partPath;
  }

  /// MPEG transport streams start with the byte 0x47.
  static Future<bool> _isMpegStream(String path) async {
    final file = await File(path).open();
    try {
      return await file.length() > 0 && await file.readByte() == 0x47;
    } finally {
      await file.close();
    }
  }

  /// A stream written from the start to the end: a server cannot join separate files.
  Future<void> _fetchStreamInOrder(WebDownload d, HttpClient client, bool Function() current, _Target target) async {
    final media = await _media(client, d, d.url);
    // A server cannot convert, so the name says what the stream is
    final ending = media.isMp4 ? '.mp4' : '.ts';
    if (!d.name.endsWith(ending) && d.received == 0) {
      await _removeFromServer(d, _servers[d.id]); // The empty file made under the old name
      d.name = '${p.basenameWithoutExtension(d.name)}$ending';
      target = await _target(d);
    }
    final resume = d.segments == media.segments.length && (await target.size() ?? 0) >= d.received;
    if (!resume) {
      d.segmentsDone = 0;
      d.received = 0;
    }
    d.segments = media.segments.length;
    final out = await target.open(truncate: d.received == 0);
    final running = <Future<List<int>>>[];
    var next = d.segmentsDone;
    final pending = BytesBuilder();
    var waiting = 0; // Segments collected and not yet written

    try {
      while (d.segmentsDone + waiting < d.segments) {
        // Several on the way at once
        while (running.length < connections && next < d.segments) {
          running.add(_piece(client, d, media, next++)..ignore());
        }
        d.openConnections = running.length;
        final bytes = await running.removeAt(0);
        if (!current()) return;
        pending.add(bytes);
        waiting++;
        if (pending.length >= target.block || d.segmentsDone + waiting == d.segments) {
          final block = pending.takeBytes();
          await out.write(block, d.received);
          d.received += block.length;
          d.segmentsDone += waiting;
          waiting = 0;
          _tick(d);
        }
      }
    } finally {
      d.openConnections = 0;
      await out.close();
    }
  }

  /// Gives a finished direct download its name, after checking that all of it arrived.
  Future<void> _finishOnServer(WebDownload d) async {
    final server = _servers[d.id]!;
    final part = _serverPart(d);
    if (await (server as NetworkTransfers).remoteFileSize(part) != d.received) {
      d.parts = [];
      d.segments = 0;
      d.received = 0;
      throw const HttpException('The file on the server is not complete');
    }
    final taken = {for (final e in await server.listDirectory(d.serverFolder!)) e.name.toLowerCase()};
    var name = d.name;
    for (var i = 1; taken.contains(name.toLowerCase()); i++) {
      name = numberedName(d.name, i);
    }
    if (!await server.rename(part, name)) throw const HttpException('Could not name the file on the server');
    d.name = name;
    d.total = d.received;
    d.status = DownloadStatus.sent;
    d.error = null;
    _justFinished = d.name;
  }

  Future<void> _finish(WebDownload d) async {
    if (d.direct) return _finishOnServer(d);
    final ready = await _convert(d);
    final target = await freePath(d.path);
    await File(ready).rename(target);
    d.name = p.basename(target);
    d.total = d.received;
    if (!d.forServer) {
      d.status = DownloadStatus.done;
      _justFinished = d.name;
      await RecycleBinService.notifyMediaScanner(target);
      return;
    }
    d.status = DownloadStatus.ready;
    if (!await sendToChosenServer(d)) d.error ??= 'Could not reach the server. Tap the cloud to choose a folder';
  }

  void _tick(WebDownload d) {
    final now = DateTime.now();
    final ms = now.difference(d._speedAt).inMilliseconds;
    if (ms >= 1000) {
      d.speed = (d.received - d._speedBytes) * 1000 / ms;
      d._speedBytes = d.received;
      d._speedAt = now;
    }
    // So that pieces already fetched survive the app being closed
    if (now.difference(_lastSave) > const Duration(seconds: 3)) unawaited(_save());
    if (wifiOnly && now.difference(_lastWifiCheck) > const Duration(seconds: 5)) {
      _lastWifiCheck = now;
      unawaited(_leaveMobileData());
    }
    if (now.difference(_lastNotify) < const Duration(milliseconds: 500)) return;
    _lastNotify = now;
    notifyListeners();
    _updateNotification();
  }

  void _changed() {
    notifyListeners();
    unawaited(_save());
    _updateNotification();
  }

  /// Keeps the app alive in the background while downloading. A running file transfer owns the
  /// notification; downloads use it only when there is none.
  void _updateNotification() {
    if (TransferManagerService.instance.isTransferring.value) return;
    final running = items.where((d) => d.status == DownloadStatus.running).toList();
    if (running.isEmpty) {
      if (_holding) {
        _holding = false;
        // Shown only if the app is not on screen
        final finished = _justFinished;
        _justFinished = null;
        BackgroundTransferService.stop(
          title: finished == null ? null : 'Download finished',
          content: finished,
        );
      }
      return;
    }
    _holding = true;
    final percent = ((running.first.progress ?? 0) * 100).round();
    BackgroundTransferService.update(
      title: running.length == 1 ? 'Downloading' : 'Downloading ${running.length} files',
      content: running.first.name,
      percent: percent,
    );
  }
}

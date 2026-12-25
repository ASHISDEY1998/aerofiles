import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../models/vfs_node.dart';
import '../archive_service.dart';
import '../background_transfer_service.dart';
import '../log_service.dart';
import '../recycle_bin_service.dart';
import '../safe_files.dart';
import '../transfer_manager_service.dart';
import '../vfs/local_vfs.dart';
import '../vfs/vfs_provider.dart';
import 'hls.dart';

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
    this.forServer = false,
    this.status = DownloadStatus.queued,
  });

  final String id;
  final String url;
  String name;

  /// The folder on this phone it is written to (a private one for server downloads).
  final String folder;
  final String? referer;
  final String? userAgent;
  final bool hls;
  final bool forServer;
  DownloadStatus status;
  int received = 0;
  int total = -1;
  int segmentsDone = 0;
  int segments = 0;

  /// ETag or Last-Modified of the file, so a resume never joins two different files.
  String? validator;
  String? error;

  String get path => p.join(folder, name);
  String get partPath => '$path.part';
  bool get isActive => status == DownloadStatus.queued || status == DownloadStatus.running;

  double? get progress {
    if (hls) return segments == 0 ? null : segmentsDone / segments;
    return total > 0 ? (received / total).clamp(0.0, 1.0) : null;
  }

  Map<String, dynamic> toJson() => {
        'id': id, 'url': url, 'name': name, 'folder': folder, 'referer': referer, 'userAgent': userAgent,
        'hls': hls, 'forServer': forServer, 'status': status.name, 'received': received, 'total': total,
        'segmentsDone': segmentsDone, 'segments': segments, 'validator': validator, 'error': error,
      };

  static WebDownload fromJson(Map<String, dynamic> j) {
    var status = DownloadStatus.values.asNameMap()[j['status']] ?? DownloadStatus.paused;
    // The app was closed while it ran: it waits for a tap
    if (status == DownloadStatus.running || status == DownloadStatus.queued) status = DownloadStatus.paused;
    return WebDownload(
      id: j['id'] as String,
      url: j['url'] as String,
      name: j['name'] as String,
      folder: j['folder'] as String,
      referer: j['referer'] as String?,
      userAgent: j['userAgent'] as String?,
      hls: j['hls'] == true,
      forServer: j['forServer'] == true,
      status: status,
    )
      ..received = j['received'] as int? ?? 0
      ..total = j['total'] as int? ?? -1
      ..segmentsDone = j['segmentsDone'] as int? ?? 0
      ..segments = j['segments'] as int? ?? 0
      ..validator = j['validator'] as String?
      ..error = j['error'] as String?;
  }
}

class _Failure implements Exception {
  _Failure(this.message);
  final String message;
}

/// Downloads from the web: a few at once, with pause, resume and retry.
class DownloadService extends ChangeNotifier {
  DownloadService._();
  static final DownloadService instance = DownloadService._();

  static const _key = 'web_downloads';
  static const maxRunning = 3;
  static const _keepFree = 100 * 1024 * 1024;

  /// The browser's cookies for an address; set at app start.
  Future<String?> Function(String url)? cookiesFor;

  final List<WebDownload> items = [];
  final Map<String, HttpClient> _clients = {};
  final Map<String, (VfsProvider, String)> _servers = {};
  DateTime _lastNotify = DateTime(0);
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
  }

  Future<void> _save() async => (await SharedPreferences.getInstance())
      .setString(_key, jsonEncode([for (final d in items) d.toJson()]));

  /// Adds a download. With [server] it is fetched to the phone first and then moved to
  /// [serverFolder] through the normal transfer queue.
  Future<WebDownload> add({
    required String url,
    required String name,
    required String folder,
    String? referer,
    String? userAgent,
    bool hls = false,
    VfsProvider? server,
    String? serverFolder,
  }) async {
    await load();
    final id = '${DateTime.now().microsecondsSinceEpoch}';
    final dir = server == null ? folder : p.join((await getApplicationSupportDirectory()).path, 'web', id);
    await Directory(dir).create(recursive: true);
    final free = await freePath(
      p.join(dir, name),
      isTaken: (path) => File('$path.part').existsSync() || items.any((d) => d.status != DownloadStatus.done && d.path == path),
    );
    final d = WebDownload(
      id: id,
      url: url,
      name: p.basename(free),
      folder: dir,
      referer: referer,
      userAgent: userAgent,
      hls: hls,
      forServer: server != null,
    );
    if (server != null) _servers[id] = (server, serverFolder!);
    items.insert(0, d);
    _changed();
    _pump();
    return d;
  }

  void pause(WebDownload d) {
    if (!d.isActive) return;
    d.status = DownloadStatus.paused;
    _clients.remove(d.id)?.close(force: true);
    _changed();
    _pump();
  }

  void resume(WebDownload d) {
    if (d.status != DownloadStatus.paused && d.status != DownloadStatus.failed) return;
    d.status = DownloadStatus.queued;
    d.error = null;
    _changed();
    _pump();
  }

  /// Takes it off the list. A finished file on the phone stays; unfinished data is deleted.
  Future<void> remove(WebDownload d) async {
    d.status = DownloadStatus.paused;
    _clients.remove(d.id)?.close(force: true);
    items.remove(d);
    _servers.remove(d.id);
    _changed();
    try {
      final part = File(d.partPath);
      if (await part.exists()) await part.delete();
      // A private copy that was never handed over to the transfer queue
      if (d.forServer && await File(d.path).exists() && !_queuedForServer(d.path)) await File(d.path).delete();
    } catch (_) {}
    _pump();
  }

  bool _queuedForServer(String path) => TransferManagerService.instance.tasks.value
      .any((t) => t.sourcePath == path && t.status != TransferStatus.completed);

  /// Sends a fetched file to [folder] on [server], under a name that is free there.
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

    for (var attempt = 1; current(); attempt++) {
      try {
        d.hls ? await _fetchStream(d, client, current) : await _fetchFile(d, client, current);
        if (!current()) return;
        await _finish(d);
        break;
      } on _Failure catch (e) {
        if (current()) _fail(d, e.message);
      } on HlsError catch (e) {
        if (current()) _fail(d, e.message);
      } on FileSystemException catch (e) {
        if (current()) _fail(d, 'Could not write the file: ${e.osError?.message ?? e.message}');
      } catch (e) {
        if (!current()) return;
        LogService.instance.warn('DOWNLOAD', '${d.name}, attempt $attempt: $e');
        if (attempt >= 4) {
          _fail(d, 'The connection was lost. Tap resume to try again');
        } else {
          await Future<void>.delayed(Duration(seconds: attempt * 2));
        }
      }
    }
    if (identical(_clients[d.id], client)) _clients.remove(d.id);
    client.close(force: true);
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
      final request = await client.getUrl(uri);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      if (d.userAgent != null) request.headers.set(HttpHeaders.userAgentHeader, d.userAgent!);
      if (d.referer != null) request.headers.set(HttpHeaders.refererHeader, d.referer!);
      final cookies = await cookiesFor?.call(uri.toString());
      if (cookies != null && cookies.isNotEmpty) request.headers.set(HttpHeaders.cookieHeader, cookies);
      extra?.forEach(request.headers.set);
      final response = await request.close().timeout(const Duration(seconds: 30));
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (!response.isRedirect || location == null) return response;
      await response.drain<void>();
      uri = uri.resolve(location);
    }
    throw _Failure('The link redirects too many times');
  }

  Future<void> _fetchFile(WebDownload d, HttpClient client, bool Function() current) async {
    final part = File(d.partPath);
    var have = await part.exists() ? await part.length() : 0;
    if (d.validator == null) have = 0;
    final response = await _open(client, d, d.url, {
      if (have > 0) HttpHeaders.rangeHeader: 'bytes=$have-',
      if (have > 0) HttpHeaders.ifRangeHeader: d.validator!,
    });
    final code = response.statusCode;
    if (code == HttpStatus.requestedRangeNotSatisfiable && have > 0 && have == d.total) return;
    if (code == HttpStatus.partialContent) {
      final range = response.headers.value(HttpHeaders.contentRangeHeader) ?? '';
      if (!range.startsWith('bytes $have-')) throw _Failure('The server cannot resume this file');
    } else if (code == HttpStatus.ok) {
      have = 0; // No resume, or the file changed: start over
    } else if (code >= 500) {
      throw HttpException('Server error $code');
    } else {
      throw _Failure('The site refused the download ($code). The link may have expired');
    }
    final type = response.headers.contentType?.mimeType;
    if (type == 'text/html' && !RegExp(r'\.x?html?$', caseSensitive: false).hasMatch(d.name)) {
      throw _Failure('The site sent a web page instead of the file');
    }
    final etag = response.headers.value(HttpHeaders.etagHeader);
    d.validator = etag != null && !etag.startsWith('W/') ? etag : response.headers.value(HttpHeaders.lastModifiedHeader);
    d.total = response.contentLength >= 0 ? have + response.contentLength : -1;
    final free = await ArchiveService.freeBytes(d.folder);
    if (d.total > 0 && free != null && d.total - have > free - _keepFree) {
      throw _Failure('Not enough free space on this phone');
    }
    d.received = have;
    final out = await part.open(mode: have > 0 ? FileMode.append : FileMode.write);
    try {
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        if (!current()) return;
        await out.writeFrom(chunk);
        d.received += chunk.length;
        _tick();
      }
    } finally {
      await out.close();
    }
    if (d.total >= 0 && d.received != d.total) throw const HttpException('The download was cut off');
  }

  Future<String> _text(HttpClient client, WebDownload d, String url) async {
    final response = await _open(client, d, url);
    if (response.statusCode != HttpStatus.ok) {
      throw _Failure('The site refused the download (${response.statusCode})');
    }
    return response.transform(utf8.decoder).join().timeout(const Duration(seconds: 30));
  }

  /// Saves an HLS stream piece by piece into one file.
  Future<void> _fetchStream(WebDownload d, HttpClient client, bool Function() current) async {
    final media = hlsMedia(await _text(client, d, d.url), d.url);
    if (media.isMp4 && d.name.endsWith('.ts')) d.name = '${p.basenameWithoutExtension(d.name)}.mp4';
    final part = File(d.partPath);
    // Continue only with the same list of pieces, cut back to the last whole one
    final resume = d.segments == media.segments.length && await part.exists() && await part.length() >= d.received;
    if (!resume) {
      d.segmentsDone = 0;
      d.received = 0;
    }
    d.segments = media.segments.length;
    final out = await part.open(mode: resume ? FileMode.append : FileMode.write);
    try {
      await out.truncate(d.received);
      await out.setPosition(d.received);
      while (d.segmentsDone < d.segments) {
        final response = await _open(client, d, media.segments[d.segmentsDone]);
        if (response.statusCode != HttpStatus.ok) {
          throw _Failure('A part of the video is missing (${response.statusCode})');
        }
        final bytes = <int>[];
        await for (final chunk in response.timeout(const Duration(seconds: 60))) {
          bytes.addAll(chunk);
        }
        if (!current()) return;
        final free = await ArchiveService.freeBytes(d.folder);
        if (free != null && bytes.length > free - _keepFree) throw _Failure('Not enough free space on this phone');
        await out.writeFrom(bytes);
        d.received += bytes.length;
        d.segmentsDone++;
        _tick();
      }
    } finally {
      await out.close();
    }
  }

  Future<void> _finish(WebDownload d) async {
    final target = await freePath(d.path);
    await File(d.partPath).rename(target);
    d.name = p.basename(target);
    d.total = d.received;
    if (!d.forServer) {
      d.status = DownloadStatus.done;
      await RecycleBinService.notifyMediaScanner(target);
      return;
    }
    d.status = DownloadStatus.ready;
    final server = _servers[d.id];
    if (server != null) await sendToServer(d, server.$1, server.$2);
  }

  void _tick() {
    final now = DateTime.now();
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
        BackgroundTransferService.stop();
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

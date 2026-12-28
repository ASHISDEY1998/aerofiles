import 'dart:io';

import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/vfs/vfs_provider.dart';
import 'package:flutter/services.dart';

import 'package:aerofiles/services/settings_service.dart';
import 'package:aerofiles/services/web/ad_block.dart';
import 'package:aerofiles/services/web/dash.dart';
import 'package:aerofiles/services/web/download_service.dart';
import 'package:aerofiles/services/web/hls.dart';
import 'package:aerofiles/services/web/web_links.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A "server" that is really a folder of this computer.
class _FakeServer extends LocalVfs with NetworkTransfers, RandomWrites {
  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    await File(path).delete();
    return true;
  }

  @override
  Future<int?> remoteFileSize(String path) async => await File(path).exists() ? File(path).length() : null;

  @override
  Future<WritableFile> openForWrite(String path, {required bool truncate}) async =>
      _FakeFile(await File(path).open(mode: truncate ? FileMode.write : FileMode.append));

  @override
  Future<bool> rename(String path, String newName) async {
    await File(path).rename('${File(path).parent.path}/$newName');
    return true;
  }

  @override
  Future<bool> readToLocalFile(String remotePath, File localFile,
          {void Function(int, int)? onProgress, bool Function()? isCanceled}) =>
      throw UnimplementedError();

  @override
  Future<bool> writeLocalFile(String remotePath, File localFile,
          {void Function(int, int)? onProgress, bool Function()? isCanceled}) =>
      throw UnimplementedError();
}

class _FakeFile implements WritableFile {
  _FakeFile(this.file);
  final RandomAccessFile file;

  @override
  Future<void> write(List<int> bytes, int offset) async {
    await file.setPosition(offset);
    await file.writeFrom(bytes);
  }

  @override
  Future<void> close() => file.close();
}

/// The sound pieces the test server was asked for.
final asked = <String>[];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('addresses and names', () {
    test('the address bar opens sites and searches for the rest', () {
      expect(addressFor('https://example.com/a'), 'https://example.com/a');
      expect(addressFor('example.com'), 'https://example.com');
      expect(addressFor('funny cats'), 'https://search.brave.com/search?q=funny+cats');
      expect(addressFor('cats', engine: 'DuckDuckGo'), 'https://duckduckgo.com/?q=cats');
      expect(addressFor('file:///sdcard/x'), startsWith('https://search.brave.com/search'));
      expect(linkIn('Look: https://a.io/v.mp4 nice'), 'https://a.io/v.mp4');
    });

    test('file names cannot leave their folder', () {
      expect(fileNameFor('https://a.io/x', disposition: 'attachment; filename="../../etc/pass"'), '_.._etc_pass');
      expect(fileNameFor('https://a.io/My%20Film.mp4?sig=1'), 'My Film.mp4');
      expect(fileNameFor('https://a.io/get', mimeType: 'application/pdf'), 'get.pdf');
    });

    test('videos are recognised and YouTube is refused', () {
      expect(isVideoUrl('https://a.io/v/master.m3u8?t=1'), isTrue);
      expect(isVideoUrl('https://a.io/v/seg1.ts'), isFalse);
      expect(isBlockedForDownload('https://m.youtube.com/watch?v=1'), isTrue);
      expect(isBlockedForDownload('https://notyoutube.com/a.mp4'), isFalse);
    });
  });

  test('ad sites are blocked, look-alikes and ordinary sites are not', () {
    expect(isAdUrl('https://securepubads.g.doubleclick.net/tag.js'), isTrue);
    expect(isAdUrl('https://popads.net/x'), isTrue);
    expect(isAdUrl('https://notdoubleclick.net/x'), isFalse);
    expect(isAdUrl('https://example.com/?u=doubleclick.net'), isFalse);
  });

  group('streams', () {
    test('qualities are listed best first, and split sound is marked', () {
      final v = hlsVariants(
          '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",URI="a.m3u8"\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=100,RESOLUTION=640x360\nlow.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=1920x1080,AUDIO="a"\nhigh.m3u8\n',
          'https://a.io/v/master.m3u8');
      expect(v.map((e) => e.label), ['1080p', '360p']);
      expect(v.first.separateAudio, isTrue);
      expect(v.last.url, 'https://a.io/v/low.m3u8');
    });

    test('encrypted and live streams are refused', () {
      expect(() => hlsMedia('#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="k"\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST', 'https://a.io/p'),
          throwsA(isA<HlsError>()));
      expect(() => hlsMedia('#EXTM3U\n#EXTINF:1,\na.ts', 'https://a.io/p'), throwsA(isA<HlsError>()));
      expect(hlsMedia('#EXTM3U\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST', 'https://a.io/v/p').segments,
          ['https://a.io/v/a.ts']);
    });
  });

  test('extension-less addresses are told apart and get a safe name', () {
    expect(isDashUrl('https://a.io/v/Manifest.MPD?t=1'), isTrue);
    expect(isVideoUrl('https://a.io/v/manifest.mpd'), isTrue);
    expect(isVideoCandidateUrl('https://a.io/get?type=video&id=1'), isTrue);
    expect(isVideoCandidateUrl('https://a.io/stream/abc'), isTrue);
    for (final no in ['https://a.io/video.js', 'https://a.io/v/seg1.m4s', 'https://a.io/about', 'blob:https://a.io/1',
        'https://r1.googlevideo.com/videoplayback?id=1']) {
      expect(isVideoCandidateUrl(no), isFalse, reason: no);
    }
    expect(isBlockedForDownload('https://youtu.be/1'), isTrue);
    expect(isBlockedForDownload('https://vimeo.com/1'), isFalse);
    expect(videoName('My page', 'https://a.io/watch'), 'My page.mp4');
    expect(videoName('', 'https://a.io/watch'), 'watch.mp4');
    expect(videoName('', 'https://a.io/get.php?v=1', ending: '.webm'), 'get.webm');
    expect(videoName('', 'https://a.io/index.m3u8', stream: true), 'index.mp4');
  });

  test('byte ranges are read, with and without a start', () {
    final m = hlsMedia(
      '#EXTM3U\n#EXT-X-MAP:URI="all.mp4",BYTERANGE="10@0"\n'
      '#EXTINF:1,\n#EXT-X-BYTERANGE:100@10\nall.mp4\n'
      '#EXTINF:1,\n#EXT-X-BYTERANGE:50\nall.mp4\n#EXT-X-ENDLIST',
      'https://a.io/v/p.m3u8',
    );
    expect(m.isMp4, isTrue);
    expect(m.ranges, [(0, 9), (10, 109), (110, 159)]);
    // Nothing to carry on from
    expect(() => hlsMedia('#EXTM3U\n#EXT-X-BYTERANGE:50\na.ts\n#EXT-X-ENDLIST', 'https://a.io/p'),
        throwsA(isA<HlsError>()));
    expect(() => hlsMedia('#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES\n#EXT-X-BYTERANGE:5@0\na.ts\n#EXT-X-ENDLIST',
        'https://a.io/p'), throwsA(isA<HlsError>()));
  });

  group('DASH manifests', () {
    String mpd(String inside, {String attributes = 'mediaPresentationDuration="PT4S"'}) =>
        '<MPD $attributes><Period>$inside</Period></MPD>';
    String set(String type, String inside) => '<AdaptationSet mimeType="$type">$inside</AdaptationSet>';
    const url = 'https://a.io/v/m.mpd';

    test('qualities come best first with their sound, and pieces are numbered', () {
      final text = mpd(
        set('video/mp4',
                r'<SegmentTemplate initialization="$RepresentationID$/i.mp4" media="$RepresentationID$/$Number%03d$.m4s" duration="2"/>'
                '<Representation id="low" height="360" bandwidth="100"/><Representation id="high" height="720" bandwidth="900"/>') +
            set('audio/mp4',
                r'<SegmentTemplate media="s/$Time$.m4s" timescale="10"><SegmentTimeline><S t="0" d="20" r="1"/></SegmentTimeline></SegmentTemplate>'
                '<Representation id="en" bandwidth="64"/>'),
      );
      final v = dashVariants(text, url);
      expect(v.map((e) => e.label), ['720p', '360p']);
      expect(v.first.bandwidth, 964);
      expect(dashMedia(text, v.first.url).segments,
          ['https://a.io/v/high/i.mp4', 'https://a.io/v/high/001.m4s', 'https://a.io/v/high/002.m4s']);
      expect(dashMedia(text, v.first.audioUrl!).segments, ['https://a.io/v/s/0.m4s', 'https://a.io/v/s/20.m4s']);
    });

    test('lists of pieces and single files are read', () {
      final listed = mpd(set('video/mp4',
          '<Representation id="a"><BaseURL>all.mp4</BaseURL><SegmentList><Initialization range="0-9"/>'
          '<SegmentURL mediaRange="10-19"/></SegmentList></Representation>'));
      final m = dashMedia(listed, dashVariants(listed, url).single.url);
      expect(m.segments, ['https://a.io/v/all.mp4', 'https://a.io/v/all.mp4']);
      expect(m.ranges, [(0, 9), (10, 19)]);
      final whole = mpd(set('video/mp4', '<Representation id="a"><BaseURL>w.mp4</BaseURL><SegmentBase/></Representation>'));
      expect(dashMedia(whole, '$url#rep=a').segments, ['https://a.io/v/w.mp4']);
    });

    test('live, protected and non-MP4 manifests are refused', () {
      for (final text in [
        mpd('', attributes: 'type="dynamic"'),
        mpd(set('video/mp4', '<ContentProtection schemeIdUri="x"/><Representation id="a"/>')),
        mpd(set('video/webm', '<Representation id="a"/>')),
        'not xml',
      ]) {
        expect(() => dashVariants(text, url), throwsA(isA<DashError>()), reason: text);
      }
    });
  });

  test('the browser stays off until it is turned on', () async {
    SharedPreferences.setMockInitialValues({});
    expect(SettingsService.instance.browserEnabled, isFalse);
  });

  group('downloading', () {
    late HttpServer server;
    late Directory dir;
    final data = List<int>.generate(200000, (i) => i % 251);
    final ranges = <String>[];

    setUp(() async {
      HttpOverrides.global = null; // Real requests to the test server
      SharedPreferences.setMockInitialValues({});
      DownloadService.instance.reset();
      DownloadService.instance.splitAbove = 8 * 1024 * 1024;
      ranges.clear();
      dir = Directory.systemTemp.createTempSync('web_dl');
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        final response = request.response;
        final path = request.uri.path;
        if (path == '/watch/file') {
          response.headers.contentType = ContentType('video', 'mp4');
          response.add([1, 2, 3]);
        } else if (path == '/watch/hls') {
          response.headers.contentType = ContentType('application', 'vnd.apple.mpegurl');
          response.write('#EXTM3U\n#EXTINF:1,\na.ts\n#EXT-X-ENDLIST\n');
        } else if (path == '/watch/dash' || path == '/film.mpd') {
          response.headers.contentType = ContentType('application', 'dash+xml');
          response.write(
            '<MPD mediaPresentationDuration="PT2S"><Period>'
            '<AdaptationSet mimeType="video/mp4"><Representation id="v" height="480" bandwidth="800">'
            '<SegmentList><Initialization sourceURL="a.ts"/><SegmentURL media="b.ts"/></SegmentList>'
            '</Representation></AdaptationSet>'
            '<AdaptationSet mimeType="audio/mp4"><Representation id="s" bandwidth="80">'
            '<BaseURL>sound.bin</BaseURL></Representation></AdaptationSet></Period></MPD>',
          );
        } else if (path == '/watch/page') {
          response.headers.contentType = ContentType.html;
          response.write('<html></html>');
        } else if (path == '/ranged.m3u8') {
          response.write(
            '#EXTM3U\n#EXT-X-MAP:URI="f",BYTERANGE="100@0"\n#EXTINF:1,\n#EXT-X-BYTERANGE:200@100\nf\n'
            '#EXTINF:1,\n#EXT-X-BYTERANGE:300\nf\n#EXT-X-ENDLIST\n',
          );
        } else if (path == '/page.mp4') {
          response.headers.contentType = ContentType.html;
          response.write('<html>expired</html>');
        } else if (path == '/master.m3u8') {
          response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=500000\nlow.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=1000000\nhigh.m3u8\n',
          );
        } else if (path == '/many.m3u8') {
          response.write(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=900,RESOLUTION=1280x720\nlow.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=2000,RESOLUTION=1280x720\nhigh.m3u8\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=500,RESOLUTION=640x360\nsmall.m3u8\n',
          );
        } else if (path == '/apart.m3u8') {
          response.write(
            '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",DEFAULT=YES,URI="sound.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720,AUDIO="a"\nhigh.m3u8\n',
          );
        } else if (path == '/flaky.m3u8') {
          response.write(
            '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",DEFAULT=YES,URI="flakysound.m3u8"\n'
            '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=1280x720,AUDIO="a"\nhigh.m3u8\n',
          );
        } else if (path == '/flakysound.m3u8') {
          response.write('#EXTM3U\n#EXTINF:1,\nfirst.sound\n#EXTINF:1,\nsecond.sound\n#EXT-X-ENDLIST\n');
        } else if (path.endsWith('.sound')) {
          asked.add(path);
          // The second piece is refused once, as when the connection drops
          if (path == '/second.sound' && asked.where((p) => p == path).length == 1) {
            response.statusCode = HttpStatus.serviceUnavailable;
          } else {
            response.add([path == '/first.sound' ? 7 : 8]);
          }
        } else if (path == '/gone') {
          response.statusCode = HttpStatus.forbidden;
        } else if (path.endsWith('.m3u8')) {
          response.write('#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n');
        } else if (path.endsWith('.ts')) {
          response.add(path.endsWith('a.ts') ? [1, 2] : [3]);
        } else {
          response.headers.set(HttpHeaders.etagHeader, '"v1"');
          if (path == '/noranges') response.headers.set(HttpHeaders.acceptRangesHeader, 'none');
          if (path != '/noranges' && path != '/quiet') response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          var to = data.length - 1;
          final range = request.headers.value(HttpHeaders.rangeHeader);
          var from = 0;
          if (range != null) {
            ranges.add(range);
            final match = RegExp(r'(\d+)-(\d*)').firstMatch(range)!;
            from = int.parse(match.group(1)!);
            if (match.group(2)!.isNotEmpty) to = int.parse(match.group(2)!);
            if (path != '/refuses') {
              response.statusCode = HttpStatus.partialContent;
              response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-$to/${data.length}');
            } else {
              from = 0;
              to = data.length - 1;
            }
          }
          response.contentLength = to - from + 1;
          response.add(data.sublist(from, to + 1));
        }
        await response.close();
      });
    });

    tearDown(() async {
      DownloadService.instance.reset();
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    });

    Future<void> settle(WebDownload d) async {
      for (var i = 0; i < 500 && d.isActive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    Future<WebDownload> add(String path, {bool hls = false, String name = 'f.bin'}) => DownloadService.instance
        .add(url: 'http://127.0.0.1:${server.port}$path', name: name, folder: dir.path, hls: hls);

    test('a file arrives whole and never replaces one with the same name', () async {
      File('${dir.path}/f.bin').writeAsStringSync('mine');
      final d = await add('/f');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(File(d.path).readAsBytesSync(), data);
      expect(File('${dir.path}/f.bin').readAsStringSync(), 'mine');
    });

    test('a resume asks only for what is missing', () async {
      final d = await add('/f');
      DownloadService.instance.pause(d);
      File(d.partPath).writeAsBytesSync(data.sublist(0, 1000));
      d.validator = '"v1"';
      DownloadService.instance.resume(d);
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges, ['bytes=1000-']);
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('a large file is fetched in pieces and put together exactly', () async {
      DownloadService.instance.splitAbove = 1000;
      final d = await add('/f');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges.toSet(), {'bytes=0-49999', 'bytes=50000-99999', 'bytes=100000-149999', 'bytes=150000-199999'});
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('a server that takes ranges without saying so is still split', () async {
      DownloadService.instance.splitAbove = 1000;
      final d = await add('/quiet');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges.toSet().length, 4);
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('a resumed split download keeps what it has and fetches the rest', () async {
      DownloadService.instance.splitAbove = 1000;
      final d = await add('/f');
      DownloadService.instance.pause(d);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      ranges.clear();
      d
        ..validator = '"v1"'
        ..total = data.length
        ..parts = [
          [0, 99999, 100000],
          [100000, 199999, 500],
        ];
      File(d.partPath).writeAsBytesSync(data.sublist(0, 100500));
      DownloadService.instance.resume(d);
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges, ['bytes=100500-199999']);
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('a server that will not give pieces is downloaded in one go', () async {
      DownloadService.instance.splitAbove = 1000;
      final d = await add('/refuses');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('a stream is fetched over several connections and joined in order', () async {
      DownloadService.instance.connections = 2;
      final d = await add('/v.m3u8', name: 'v.ts', hls: true);
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(d.lanes.length, 2);
      expect(File(d.path).readAsBytesSync(), [1, 2, 3]);
      expect(File(d.lanePath(1)).existsSync(), isFalse);
      DownloadService.instance.connections = 4;
    });

    group('straight to a server', () {
      late Directory remote;
      setUp(() {
        remote = Directory('${dir.path}/remote')..createSync();
        // The private folder a server download is prepared in
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (call) async => dir.path,
        );
      });

      Future<WebDownload> toServer(String path, {bool hls = false, String name = 'f.bin'}) =>
          DownloadService.instance.add(
            url: 'http://127.0.0.1:${server.port}$path',
            name: name,
            folder: dir.path,
            hls: hls,
            server: _FakeServer(),
            serverFolder: remote.path,
          );

      List<String> onServer() => remote.listSync().map((e) => e.path.split('/').last).toList();

      test('a large file is written in parts directly, nothing on the phone', () async {
        DownloadService.instance.splitAbove = 1000;
        File('${remote.path}/f.bin').writeAsStringSync('someone else');
        final d = await toServer('/f');
        await settle(d);
        expect(d.status, DownloadStatus.sent, reason: d.error);
        expect(d.direct, isTrue);
        expect(d.parts.length, 4);
        expect(File('${remote.path}/${d.name}').readAsBytesSync(), data);
        expect(File('${remote.path}/f.bin').readAsStringSync(), 'someone else');
        expect(onServer().where((n) => n.endsWith('.part')), isEmpty);
        expect(File(d.path).existsSync(), isFalse);
        expect(File(d.partPath).existsSync(), isFalse);
      });

      test('after a stop it sends only what the server does not have yet', () async {
        DownloadService.instance.splitAbove = 1000;
        final d = await toServer('/f');
        DownloadService.instance.pause(d);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        ranges.clear();
        d
          ..direct = true
          ..validator = '"v1"'
          ..total = data.length
          ..received = 100500
          ..parts = [
            [0, 99999, 100000],
            [100000, 199999, 500],
          ];
        File('${remote.path}/${d.name}.${d.id}.part').writeAsBytesSync(data.sublist(0, 100500));
        DownloadService.instance.resume(d);
        await settle(d);
        expect(d.status, DownloadStatus.sent, reason: d.error);
        expect(ranges, ['bytes=100500-199999']);
        expect(File('${remote.path}/${d.name}').readAsBytesSync(), data);
      });

      test('a small file and a stream arrive whole', () async {
        final file = await toServer('/f');
        final stream = await toServer('/v.m3u8', hls: true, name: 'v.ts');
        await settle(file);
        await settle(stream);
        expect(File('${remote.path}/f.bin').readAsBytesSync(), data);
        expect(File('${remote.path}/v.ts').readAsBytesSync(), [1, 2, 3]);
      });

      test('a stream keeps its own ending on the server and leaves nothing behind', () async {
        final d = await toServer('/v.m3u8', hls: true, name: 'film.mp4');
        await settle(d);
        expect(d.status, DownloadStatus.sent, reason: d.error);
        expect(onServer(), ['film.ts']);
      });
    });

    test('clearing the records keeps the downloaded files and anything unfinished', () async {
      final done = await add('/f');
      await settle(done);
      final paused = await add('/f', name: 'other.bin');
      DownloadService.instance.pause(paused);
      DownloadService.instance.clearFinished();
      expect(DownloadService.instance.items, [paused]);
      expect(File(done.path).readAsBytesSync(), data);
    });

    test('a stream with its sound apart is listed, fetched and joined', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final video = (await DownloadService.instance.findVideos(['$base/apart.m3u8'])).single;
      expect(video.label, '720p');
      expect(video.audio, '$base/sound.m3u8');
      var given = <List<int>>[];
      DownloadService.instance.toMp4 = (inputs, output) async {
        // The attempt is noted on disk first, so a crash in here can't repeat for ever
        expect(File('${inputs.first}.tries').readAsStringSync(), '1');
        given = [for (final path in inputs) File(path).readAsBytesSync()];
        File(output).writeAsBytesSync([9]);
        return true;
      };
      final d = await DownloadService.instance.add(
        url: video.url,
        name: 'film.mp4',
        folder: dir.path,
        hls: true,
        audioUrl: video.audio,
      );
      await settle(d);
      DownloadService.instance.toMp4 = null;
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(given, [
        [1, 2, 3],
        [1, 2, 3],
      ]);
      expect(File(d.path).readAsBytesSync(), [9]);
      expect(dir.listSync().where((e) => e.path.contains('.part')), isEmpty);
    });

    test('sound that drops carries on where it was, and pausing all stops every download', () async {
      asked.clear();
      final base = 'http://127.0.0.1:${server.port}';
      final video = (await DownloadService.instance.findVideos(['$base/flaky.m3u8'])).single;
      var sound = <int>[];
      DownloadService.instance.toMp4 = (inputs, output) async {
        sound = File(inputs.last).readAsBytesSync();
        File(output).writeAsBytesSync([9]);
        return true;
      };
      final d = await DownloadService.instance
          .add(url: video.url, name: 'film.mp4', folder: dir.path, hls: true, audioUrl: video.audio);
      await settle(d);
      DownloadService.instance.toMp4 = null;
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(sound, [7, 8]);
      expect(asked.where((p) => p == '/first.sound'), hasLength(1));

      final more = [for (var i = 0; i < 5; i++) await add('/quiet', name: 'f$i.bin')];
      DownloadService.instance.pauseAll();
      expect(more.where((d) => d.isActive), isEmpty);
    });

    test('an expired link is replaced and the download carries on', () async {
      DownloadService.instance.splitAbove = 1000;
      final d = await add('/gone');
      await settle(d);
      expect(d.status, DownloadStatus.failed);
      expect(d.expired, isTrue);
      d
        ..total = data.length
        ..parts = [
          [0, 99999, 100000],
          [100000, 199999, 500],
        ];
      File(d.partPath).writeAsBytesSync(data.sublist(0, 100500));
      ranges.clear();
      DownloadService.instance.relink(d, 'http://127.0.0.1:${server.port}/f');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges, ['bytes=100500-199999']);
      expect(File(d.path).readAsBytesSync(), data);
    });

    test('on mobile data a Wi-Fi only download waits', () async {
      var metered = true;
      DownloadService.instance
        ..wifiOnly = true
        ..wifiCheck = const Duration(milliseconds: 20)
        ..isMetered = () async => metered;
      final d = await add('/f');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(d.received, 0);
      expect(d.error, 'Waiting for Wi-Fi');
      metered = false;
      await settle(d);
      DownloadService.instance
        ..wifiOnly = false
        ..isMetered = null;
      expect(d.status, DownloadStatus.done, reason: d.error);
    });

    test('addresses without an ending are asked what they are', () async {
      final base = 'http://127.0.0.1:${server.port}/watch';
      final files = await DownloadService.instance.findVideos(['$base/file', '$base/page']);
      expect(files.single.url, '$base/file');
      expect(files.single.ending, '.mp4');
      expect((await DownloadService.instance.findVideos(['$base/hls'])).single.hls, isTrue);
      final dashed = (await DownloadService.instance.findVideos(['$base/dash'])).single;
      expect((dashed.dash, dashed.label, dashed.size), (true, '480p', 880 ~/ 8 * 2));
    });

    test('pieces that are stretches of one file arrive exactly', () async {
      final d = await add('/ranged.m3u8', hls: true, name: 'film.mp4');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(ranges..sort(), ['bytes=0-99', 'bytes=100-299', 'bytes=300-599']);
      expect(File(d.path).readAsBytesSync(), data.sublist(0, 600));
    });

    test('a DASH video and its sound are fetched and joined', () async {
      final video = (await DownloadService.instance.findVideos(['http://127.0.0.1:${server.port}/film.mpd'])).single;
      var given = <List<int>>[];
      DownloadService.instance.toMp4 = (inputs, output) async {
        given = [for (final path in inputs) File(path).readAsBytesSync()];
        File(output).writeAsBytesSync([9]);
        return true;
      };
      final d = await DownloadService.instance.add(
        url: video.url,
        name: 'film.mp4',
        folder: dir.path,
        dash: true,
        audioUrl: video.audio,
      );
      await settle(d);
      DownloadService.instance.toMp4 = null;
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(given.first, [1, 2, 3]);
      // The one-file sound was fetched in stretches, all of it
      expect(given.last, data);
      expect(File(d.path).readAsBytesSync(), [9]);
      expect(WebDownload.fromJson(d.toJson()).dash, isTrue);
      expect(dir.listSync().where((e) => e.path.contains('.part')), isEmpty);
    });

    test('a download being turned into an MP4 cannot be paused halfway', () async {
      final video = (await DownloadService.instance.findVideos(['http://127.0.0.1:${server.port}/film.mpd'])).single;
      late WebDownload d;
      DownloadService.instance.toMp4 = (inputs, output) async {
        DownloadService.instance.pause(d);
        File(output).writeAsBytesSync([9]);
        return true;
      };
      d = await DownloadService.instance
          .add(url: video.url, name: 'film.mp4', folder: dir.path, dash: true, audioUrl: video.audio);
      await settle(d);
      DownloadService.instance.toMp4 = null;
      expect(d.status, DownloadStatus.done, reason: d.error);
    });

    test('a quality offered at several bit rates is listed once', () async {
      final videos = await DownloadService.instance.findVideos(['http://127.0.0.1:${server.port}/many.m3u8']);
      expect(videos.map((v) => v.label), ['720p', '360p']);
      expect(videos.first.url, endsWith('/high.m3u8'));
    });

    test('every quality of the video is listed with its size, best first', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final videos = await DownloadService.instance.findVideos([
        '$base/low.m3u8',
        '$base/master.m3u8',
        '$base/high.m3u8',
      ]);
      expect(videos.map((v) => v.url), ['$base/high.m3u8', '$base/low.m3u8']);
      // bitrate over two seconds
      expect(videos.map((v) => v.size), [1000000 ~/ 8 * 2, 500000 ~/ 8 * 2]);
    });

    test('plain files are listed by the quality in their address, pages are left out', () async {
      final base = 'http://127.0.0.1:${server.port}';
      final videos = await DownloadService.instance.findVideos(['$base/page.mp4', '$base/film_720p.mp4']);
      expect(videos.single.label, '720p');
      expect(videos.single.size, data.length);
    });

    test('a download cut off by the app closing carries on; a paused one stays paused', () {
      Map<String, dynamic> saved(String status) => {
        'id': '1',
        'url': 'https://a.io/v.mp4',
        'name': 'v.mp4',
        'folder': '/x',
        'status': status,
      };
      expect(WebDownload.fromJson(saved('running')).status, DownloadStatus.queued);
      expect(WebDownload.fromJson(saved('paused')).status, DownloadStatus.paused);
    });

    test('a web page sent instead of the video is not saved as the video', () async {
      final d = await add('/page.mp4', name: 'film.mp4');
      await settle(d);
      expect(d.status, DownloadStatus.failed);
      expect(File(d.path).existsSync(), isFalse);
    });

    test('the pieces of a stream are joined in order', () async {
      final d = await add('/s.m3u8', hls: true, name: 'film.ts');
      await settle(d);
      expect(d.status, DownloadStatus.done, reason: d.error);
      expect(File(d.path).readAsBytesSync(), [1, 2, 3]);
    });
  });
}

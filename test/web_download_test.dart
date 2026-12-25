import 'dart:io';

import 'package:aerofiles/services/web/download_service.dart';
import 'package:aerofiles/services/web/hls.dart';
import 'package:aerofiles/services/web/web_links.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('addresses and names', () {
    test('the address bar opens sites and searches for the rest', () {
      expect(addressFor('https://example.com/a'), 'https://example.com/a');
      expect(addressFor('example.com'), 'https://example.com');
      expect(addressFor('funny cats'), 'https://duckduckgo.com/?q=funny+cats');
      expect(addressFor('file:///sdcard/x'), startsWith('https://duckduckgo.com/'));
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

  group('downloading', () {
    late HttpServer server;
    late Directory dir;
    final data = List<int>.generate(200000, (i) => i % 251);
    final ranges = <String>[];

    setUp(() async {
      HttpOverrides.global = null; // Real requests to the test server
      SharedPreferences.setMockInitialValues({});
      DownloadService.instance.reset();
      ranges.clear();
      dir = Directory.systemTemp.createTempSync('web_dl');
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) async {
        final response = request.response;
        final path = request.uri.path;
        if (path == '/page.mp4') {
          response.headers.contentType = ContentType.html;
          response.write('<html>expired</html>');
        } else if (path.endsWith('.m3u8')) {
          response.write('#EXTM3U\n#EXTINF:1,\na.ts\n#EXTINF:1,\nb.ts\n#EXT-X-ENDLIST\n');
        } else if (path.endsWith('.ts')) {
          response.add(path.endsWith('a.ts') ? [1, 2] : [3]);
        } else {
          response.headers.set(HttpHeaders.etagHeader, '"v1"');
          final range = request.headers.value(HttpHeaders.rangeHeader);
          var from = 0;
          if (range != null) {
            ranges.add(range);
            from = int.parse(RegExp(r'\d+').firstMatch(range)!.group(0)!);
            response.statusCode = HttpStatus.partialContent;
            response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $from-${data.length - 1}/${data.length}');
          }
          response.contentLength = data.length - from;
          response.add(data.sublist(from));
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

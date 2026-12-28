import 'dart:io';

import 'package:aerofiles/services/web/download_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('a server that answers only to the player is asked the way the player asked', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    final server = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) {
      final response = request.response;
      if (request.headers.value('referer') != 'https://player.example/' ||
          request.headers.value('origin') != 'https://player.example') {
        response.statusCode = HttpStatus.forbidden;
      } else {
        response.headers.contentType = ContentType('video', 'mp4');
        response.add([1, 2, 3]);
      }
      response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/film.mp4';
    const page = 'https://site.example/watch';

    expect(await DownloadService.instance.findVideos([url], referer: page), isEmpty);
    final found = await DownloadService.instance.findVideos(
      [url],
      referer: page,
      sent: {'Referer': 'https://player.example/', 'Origin': 'https://player.example'},
    );
    expect(found.single.url, url);
  });
}

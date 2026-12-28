import 'dart:io';

import 'package:aerofiles/services/log_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the copy in Download has the whole log and no passwords', () async {
    SharedPreferences.setMockInitialValues({});
    final dir = await Directory.systemTemp.createTemp('log_copy');
    addTearDown(() => dir.delete(recursive: true));
    final log = LogService.instance;
    await log.configureForTesting(File('${dir.path}/private.log'));
    log.downloadCopy = File('${dir.path}/copy.txt');

    log.info('A', 'before the switch');
    await log.setCopyToDownloads(true);
    log.info('B', 'smb://me:secret@nas/film');
    await log.flush();

    final copy = await log.downloadCopy.readAsString();
    expect(copy, contains('before the switch'));
    expect(copy, contains('smb://***@nas/film'));
    expect(copy, isNot(contains('secret')));

    await log.setCopyToDownloads(false);
    await log.configureForTesting(File('${dir.path}/private.log'), enabled: false);
  });
}

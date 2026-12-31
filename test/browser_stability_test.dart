import 'dart:convert';
import 'dart:io';

import 'package:aerofiles/screens/local/directory_browser_screen.dart';
import 'package:aerofiles/services/vfs/local_vfs.dart';
import 'package:aerofiles/services/web/ad_block.dart';
import 'package:aerofiles/services/web/browser_store.dart';
import 'package:aerofiles/services/web/page_files.dart';
import 'package:aerofiles/services/web/web_links.dart';
import 'package:aerofiles/widgets/active_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('pop-ups open only on the same site or from the tapped link', () {
    const page = 'https://www.example.co.uk/watch';
    expect(popupAllowed(page, 'https://cdn.example.co.uk/next', null), isTrue);
    expect(popupAllowed(page, 'https://other.co.uk/', null), isFalse);
    expect(popupAllowed(page, 'https://news.site.org/a', 'https://news.site.org/a'), isTrue);
    expect(popupAllowed(page, 'https://casino.bet/', 'https://news.site.org/a'), isFalse);
  });

  test('sign-in and payment windows open from any site', () {
    const page = 'https://shop.example/cart';
    expect(popupAllowed(page, 'https://accounts.google.com/o/oauth2/auth', null), isTrue);
    expect(popupAllowed(page, 'https://www.paypal.com/checkout', null), isTrue);
    expect(popupAllowed(page, 'https://paypal.com.evil.test/', null), isFalse);
  });

  test('sign-in and payment steps are told apart from other pop-ups', () {
    expect(isSignInOrPayment('https://bank.example/oauth2/authorize?x=1'), isTrue);
    expect(isSignInOrPayment('https://id.example/go?client_id=a&redirect_uri=b'), isTrue);
    expect(isSignInOrPayment('https://api.razorpay.com/v1/checkout'), isTrue);
    expect(isSignInOrPayment('https://casino.bet/promo?ref=12'), isFalse);
    expect(isSignInOrPayment('https://popads.net/login'), isFalse);
  });

  test('a file a page built is saved under a free name', () async {
    expect(dataUrlBytes('data:text/plain;base64,aGVsbG8='), utf8.encode('hello'));
    expect(dataUrlBytes('https://example.com/x'), isNull);
    final dir = Directory.systemTemp.createTempSync('aero_page');
    addTearDown(() => dir.deleteSync(recursive: true));
    final bytes = dataUrlBytes('data:text/plain,hi')!;
    expect(await savePageFile(bytes, dir.path, '../note.txt'), isNot(contains('/')));
    final second = await savePageFile(bytes, dir.path, '../note.txt');
    expect(dir.listSync(), hasLength(2));
    expect(File('${dir.path}/$second').readAsStringSync(), 'hi');
  });

  test('play position and tracking in an address do not make it a new page', () {
    const page = 'https://v.example/watch?id=5';
    expect(sameVideoPage(page, '$page&t=90&utm_source=x'), isTrue);
    expect(sameVideoPage(page, '$page#comments'), isTrue);
    expect(sameVideoPage(page, 'https://v.example/watch?id=6'), isFalse);
    expect(sameVideoPage('https://v.example/#/film/1', 'https://v.example/#/film/2'), isFalse);
  });

  test('ad addresses are recognised, ordinary ones are not', () {
    expect(isAdUrl('https://static.ads-twitter.com/uwt.js'), isTrue);
    expect(isAdUrl('https://www.googletagmanager.com/gtm.js'), isTrue);
    expect(isAdUrl('https://example.com/ads.js'), isFalse);
    expect(isAdUrl('https://yandex.ru/search'), isFalse);
  });

  test('a page that was loading when the app died is remembered, and the pages before it', () async {
    SharedPreferences.setMockInitialValues({});
    await BrowserStore.setOpening('https://heavy.example');
    expect(await BrowserStore.opening(), 'https://heavy.example');
    await BrowserStore.setOpening(null);
    expect(await BrowserStore.opening(), isNull);
    await BrowserStore.saveTabPasts([
      ['https://a.example', 'https://b.example'],
      [],
    ]);
    expect(await BrowserStore.tabPasts(), [
      ['https://a.example', 'https://b.example'],
      <String>[],
    ]);
  });

  testWidgets('back on another page never closes the screen through a hidden folder page', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('aero_back');
    addTearDown(() => dir.deleteSync(recursive: true));
    var handled = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: IndexedStack(
            index: 1,
            children: [
              ActivePage(
                active: false,
                child: DirectoryBrowserScreen(vfs: LocalVfs(), initialPath: dir.path, title: 'Internal Storage'),
              ),
              // Stands in for the browser with a page open: it keeps the screen and handles back itself
              PopScope(
                canPop: false,
                onPopInvokedWithResult: (_, _) => handled++,
                child: const Text('web page'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 1));
    expect(handled, 1);
    expect(find.text('web page'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
  });
}

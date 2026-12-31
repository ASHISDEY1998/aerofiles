/// Stops requests to well-known ad, pop-under and tracker sites, hides the usual ad boxes and
/// holds back pop-ups. A built-in list: it catches the common networks, not every ad, and not
/// ads a site serves from its own address.
library;

const _adSites = {
  'doubleclick.net', 'googlesyndication.com', 'googleadservices.com', 'adservice.google.com',
  'google-analytics.com', 'googletagservices.com', 'adnxs.com', 'adsrvr.org', 'amazon-adsystem.com',
  'taboola.com', 'outbrain.com', 'criteo.com', 'criteo.net', 'pubmatic.com', 'rubiconproject.com',
  'openx.net', 'casalemedia.com', 'smartadserver.com', 'adform.net', 'media.net', 'moatads.com',
  'scorecardresearch.com', 'quantserve.com', 'hotjar.com', 'mgid.com', 'revcontent.com',
  'popads.net', 'popcash.net', 'popmyads.com', 'propellerads.com', 'propellerclick.com',
  'onclickads.net', 'onclkds.com', 'adsterra.com', 'adsterratools.com', 'exoclick.com',
  'exosrv.com', 'trafficjunky.net', 'juicyads.com', 'hilltopads.net', 'clickadu.com',
  'adcash.com', 'ad-maven.com', 'highperformanceformat.com', 'profitablecpmrate.com',
  'effectivegatecpm.com', 'monetag.com', 'yllix.com', 'bidvertiser.com', 'revenuehits.com',
  'zedo.com', 'yieldmo.com', 'sharethrough.com', 'teads.tv', 'bidswitch.net', '3lift.com',
  'inmobi.com', 'applovin.com', 'adcolony.com', 'vungle.com',
  // Exchanges and ad servers
  'adsafeprotected.com', 'advertising.com', 'adtechus.com', 'serving-sys.com', 'sizmek.com',
  'flashtalking.com', 'indexww.com', 'lijit.com', 'sovrn.com', 'gumgum.com', 'kargo.com',
  '33across.com', 'triplelift.com', 'spotxchange.com', 'spotx.tv', 'springserve.com',
  'stickyadstv.com', 'smaato.net', 'adition.com', 'yieldlab.net', 'improvedigital.com',
  'contextweb.com', 'emxdgt.com', 'onetag-sys.com', 'seedtag.com', 'undertone.com',
  'conversantmedia.com', 'adroll.com', 'mathtag.com', 'bluekai.com', 'exelator.com',
  'crwdcntrl.net', 'demdex.net', 'agkn.com', 'rlcdn.com', 'tapad.com', 'adgrx.com',
  'ads-twitter.com', 'googletagmanager.com', 'mediavine.com', 'adthrive.com', 'ezoic.net',
  'ezojs.com', 'vidazoo.com', 'vidoomy.com', 'primis.tech', 'aniview.com', 'connatix.com',
  // Pop-unders, redirects and push-notification spam
  'popunder.net', 'poptm.com', 'popwin.net', 'adexchangeclear.com', 'admaven.com',
  'adnium.com', 'ad-center.com', 'adspyglass.com', 'adoperator.com', 'clickaine.com',
  'clickosmos.com', 'coinzilla.com', 'a-ads.com', 'evadav.com', 'galaksion.com',
  'richpush.co', 'richads.com', 'pushground.com', 'pushhouse.com', 'pushnami.com',
  'onclickmax.com', 'onclickperformance.com', 'alwingulla.com', 'highcpmgate.com',
  'highrevenuegate.com', 'topcreativeformat.com', 'displaycontentnetwork.com',
  'al5sm.com', 'dolohen.com', 'nereserv.com', 'exdynsrv.com', 'tsyndicate.com',
  'trafficstars.com', 'traffichunt.com', 'plugrush.com', 'tubecorporate.com', 'twinrdsrv.com',
  'ero-advertising.com', 'realsrv.com', 'magsrv.com', 'pemsrv.com', 'syndication.exosrv.com',
  'histats.com', 'statcounter.com', 'mc.yandex.ru', 'an.yandex.ru',
};

/// Hides the boxes ad networks fill, which would otherwise stay as blank space or show
/// an ad served from the page's own address.
const hideAdsScript = r"""
(function () {
  var style = document.createElement('style');
  style.textContent = [
    'ins.adsbygoogle', '.adsbygoogle', '[id^="google_ads_"]', '[id^="div-gpt-ad"]',
    '[data-ad-client]', '[data-ad-slot]', 'iframe[src*="doubleclick.net"]',
    'iframe[src*="googlesyndication.com"]', 'iframe[id^="aswift_"]', '[id^="taboola-"]',
    '.trc_related_container', '.OUTBRAIN', '[data-widget-id^="AR_"]', '[id^="mgid"]',
    '[class^="mgbox"]', '.ad-banner', '.ad-slot', '.ad-unit', '.adunit',
    '.advertisement', '[aria-label="Advertisement"]'
  ].join(',') + '{display:none !important}';
  (document.head || document.documentElement).appendChild(style);
})();
""";

/// The part of a host that names its owner: `news.bbc.co.uk` and `bbc.co.uk` are one site.
String _site(String url) {
  final labels = (Uri.tryParse(url)?.host.toLowerCase() ?? '').split('.');
  if (labels.length < 3) return labels.join('.');
  final shortSecond = labels[labels.length - 2].length <= 3 && labels.last.length == 2;
  return labels.sublist(labels.length - (shortSecond ? 3 : 2)).join('.');
}

/// Sign-in and payment pages, which sites open in a window of their own.
const _signInHosts = [
  'accounts.google.com', 'appleid.apple.com', 'login.microsoftonline.com', 'login.live.com',
  'facebook.com', 'github.com', 'paypal.com', 'stripe.com', 'razorpay.com', 'paytm.in', 'paytm.com',
  'phonepe.com', 'billdesk.com', 'payu.in', 'cashfree.com', 'ccavenue.com', 'adyen.com',
  'braintreegateway.com', 'twitter.com', 'x.com', 'linkedin.com', 'discord.com',
];

/// Whether an address looks like a sign-in or payment step, which a site cannot do without
/// its own window.
bool isSignInOrPayment(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || isAdUrl(url)) return false;
  final host = uri.host.toLowerCase();
  if (_signInHosts.any((known) => host == known || host.endsWith('.$known'))) return true;
  if (const ['accounts', 'auth', 'login', 'sso', 'pay', 'payments', 'checkout'].contains(host.split('.').first)) {
    return true;
  }
  const steps = ['oauth', 'oauth2', 'authorize', 'signin', 'sign-in', 'login', 'sso', 'checkout', 'payment', 'payments', '3ds'];
  if (uri.pathSegments.any((part) => steps.contains(part.toLowerCase()))) return true;
  final asked = uri.query.isEmpty ? const <String>{} : uri.queryParameters.keys.toSet();
  return asked.contains('client_id') && (asked.contains('redirect_uri') || asked.contains('response_type'));
}

/// Whether a tap may open [target] straight away: the same site as the page, the address of
/// the link that was tapped, or a sign-in or payment step. Anything else is how pop-under
/// ads arrive.
bool popupAllowed(String page, String target, String? tappedLink) =>
    _site(target) == _site(page) ||
    (tappedLink != null && _site(target) == _site(tappedLink)) ||
    isSignInOrPayment(target);

/// For the part of the browser that stops requests itself.
List<String> get adHosts => _adSites.toList();

bool isAdUrl(String url) {
  var host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  // The host itself, then each parent domain
  while (host.contains('.')) {
    if (_adSites.contains(host)) return true;
    host = host.substring(host.indexOf('.') + 1);
  }
  return false;
}

/// Stops requests to well-known ad, pop-under and tracker sites. A short built-in list: it
/// catches the common networks, not every ad, and not ads a site serves from its own address.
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
};

bool isAdUrl(String url) {
  var host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  // The host itself, then each parent domain
  while (host.contains('.')) {
    if (_adSites.contains(host)) return true;
    host = host.substring(host.indexOf('.') + 1);
  }
  return false;
}

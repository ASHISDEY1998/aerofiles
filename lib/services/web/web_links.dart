/// Plain helpers for the browser and downloader: addresses, file names, what can be downloaded.
library;

/// The search engines the address bar can use: name and address the words are added to.
const searchEngines = {
  'Brave': 'https://search.brave.com/search?q=',
  'Google': 'https://www.google.com/search?q=',
  'DuckDuckGo': 'https://duckduckgo.com/?q=',
  'Bing': 'https://www.bing.com/search?q=',
};

/// What the address bar opens: a web address as it is, anything else as a search.
String addressFor(String input, {String engine = 'Brave'}) {
  final text = input.trim();
  final uri = Uri.tryParse(text);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https') && uri.host.isNotEmpty) return text;
  final looksLikeHost =
      !text.contains(' ') &&
      RegExp(
        r'^([a-z0-9-]+\.)+[a-z]{2,}(:\d+)?([/?#].*)?$|^\d{1,3}(\.\d{1,3}){3}(:\d+)?([/?#].*)?$',
        caseSensitive: false,
      ).hasMatch(text);
  if (looksLikeHost) return 'https://$text';
  return '${searchEngines[engine] ?? searchEngines['Brave']}${Uri.encodeQueryComponent(text)}';
}

bool isWebAddress(String url) => url.startsWith('http://') || url.startsWith('https://');

/// The first web address in a text another app shared, or null.
String? linkIn(String text) => RegExp(r'https?://[^\s<>"]+').firstMatch(text)?.group(0);

const _videoEndings = ['.mp4', '.m4v', '.webm', '.mkv', '.mov', '.avi', '.3gp', '.flv', '.ogv', '.mpg', '.mpeg', '.wmv', '.m3u8', '.mpd'];

/// A request that is a video file or an HLS playlist (not one of its small pieces).
bool isVideoUrl(String url) {
  if (!isWebAddress(url)) return false;
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  return _videoEndings.any(path.endsWith);
}

bool isHlsUrl(String url) => (Uri.tryParse(url)?.path.toLowerCase() ?? '').endsWith('.m3u8');

bool isDashUrl(String url) => (Uri.tryParse(url)?.path.toLowerCase() ?? '').endsWith('.mpd');

/// Endings that are never a video worth asking the server about.
final _notVideo = RegExp(
  r'\.(m?js|css|map|png|jpe?g|gif|webp|avif|svg|ico|woff2?|ttf|otf|eot|json|html?|xml|txt|ts|m4s|m4f|vtt|srt|key)$',
);
final _videoHint = RegExp(r'video|stream|media|play|manifest|master|hls|dash|mp4|m3u8|mpd');

/// An address without a video ending that still looks like it might deliver one.
bool isVideoCandidateUrl(String url) {
  if (!isWebAddress(url) || isVideoUrl(url) || isBlockedForDownload(url)) return false;
  final uri = Uri.tryParse(url);
  if (uri == null) return false;
  final path = uri.path.toLowerCase();
  return !_notVideo.hasMatch(path) && _videoHint.hasMatch('$path?${uri.query.toLowerCase()}');
}

/// The name offered for a video: the page's title, else the address. [ending] is what the
/// server said the file is, for an address that does not say.
String videoName(String title, String url, {bool stream = false, String ending = ''}) {
  final fromUrl = fileNameFor(url);
  final dot = fromUrl.lastIndexOf('.');
  final end = stream
      ? '.mp4' // A stream is turned into an MP4 once it has arrived
      : ending.isNotEmpty
      ? ending
      : dot > 0
      ? fromUrl.substring(dot)
      : '.mp4';
  if (title.trim().isNotEmpty) return '${safeFileName(title)}$end';
  return '${dot > 0 ? fromUrl.substring(0, dot) : fromUrl}$end';
}

/// Sites whose rules forbid downloading.
bool isBlockedForDownload(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  return const [
    'youtube.com',
    'youtu.be',
    'googlevideo.com',
    'youtube-nocookie.com',
  ].any((site) => host == site || host.endsWith('.$site'));
}

/// A name that is safe as one file in a folder.
String safeFileName(String name) {
  var clean = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_').trim();
  while (clean.startsWith('.')) {
    clean = clean.substring(1);
  }
  if (clean.length > 120) {
    final dot = clean.lastIndexOf('.');
    final ending = dot > 0 && clean.length - dot <= 10 ? clean.substring(dot) : '';
    clean = clean.substring(0, 120 - ending.length) + ending;
  }
  return clean.isEmpty ? 'download' : clean;
}

const _endingForType = {
  'video/mp4': '.mp4',
  'video/webm': '.webm',
  'video/x-matroska': '.mkv',
  'audio/mpeg': '.mp3',
  'audio/mp4': '.m4a',
  'application/pdf': '.pdf',
  'application/zip': '.zip',
  'application/vnd.android.package-archive': '.apk',
  'image/jpeg': '.jpg',
  'image/png': '.png',
};

/// The file name for a download, from what the server said or else from the address.
String fileNameFor(String url, {String? disposition, String? mimeType}) {
  String? name;
  if (disposition != null) {
    final encoded = RegExp(r"filename\*\s*=\s*[^']*'[^']*'([^;]+)", caseSensitive: false).firstMatch(disposition);
    if (encoded != null) name = _decode(encoded.group(1)!.trim());
    name ??= RegExp(
      r'filename\s*=\s*"([^"]*)"|filename\s*=\s*([^;]+)',
      caseSensitive: false,
    ).firstMatch(disposition)?.groups([1, 2]).whereType<String>().firstOrNull?.trim();
  }
  if (name == null || name.isEmpty) {
    final segments = Uri.tryParse(url)?.path.split('/').where((s) => s.isNotEmpty).toList() ?? const [];
    name = segments.isEmpty ? 'download' : _decode(segments.last);
  }
  name = safeFileName(name);
  if (!name.contains('.')) name += _endingForType[mimeType?.split(';').first.trim().toLowerCase()] ?? '';
  return name;
}

String _decode(String s) {
  try {
    return Uri.decodeComponent(s);
  } catch (_) {
    return s;
  }
}

/// Whether two addresses show the same video: pages add the play position and tracking to the
/// address while the video runs, which is not a new page.
bool sameVideoPage(String a, String b) {
  String key(String address) {
    final uri = Uri.tryParse(address);
    if (uri == null) return address;
    final query = [
      for (final e in uri.queryParametersAll.entries)
        if (!const ['t', 'time', 'start', 'si', 'ref', 'feature', 'autoplay'].contains(e.key) &&
            !e.key.startsWith('utm_'))
          '${e.key}=${e.value.join(',')}',
    ]..sort();
    // A fragment that is a path is how some sites name their pages
    final page = uri.fragment.startsWith('/') || uri.fragment.startsWith('!') ? uri.fragment : '';
    return '${uri.host}${uri.path}?${query.join('&')}#$page';
  }

  return key(a) == key(b);
}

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

const _videoEndings = ['.mp4', '.m4v', '.webm', '.mkv', '.mov', '.avi', '.3gp', '.m3u8'];

/// A request that is a video file or an HLS playlist (not one of its small pieces).
bool isVideoUrl(String url) {
  if (!isWebAddress(url)) return false;
  final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
  return _videoEndings.any(path.endsWith);
}

bool isHlsUrl(String url) => (Uri.tryParse(url)?.path.toLowerCase() ?? '').endsWith('.m3u8');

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

/// Reads HLS playlists. Only plain, finished, unencrypted streams can be saved.
library;

class HlsVariant {
  HlsVariant(this.url, {required this.label, required this.bandwidth, required this.separateAudio, this.audioUrl});
  final String url;
  final String label;
  final int bandwidth;

  /// The sound is a stream of its own, which would give a silent file.
  final bool separateAudio;

  /// The playlist of that sound.
  final String? audioUrl;
}

/// First and last byte of a piece that is part of a larger file.
typedef ByteRange = (int, int);

class HlsMedia {
  HlsMedia(this.segments, {required this.isMp4, List<ByteRange?>? ranges})
    : ranges = ranges ?? List.filled(segments.length, null);

  /// One for each of [segments]; null is the whole file.
  final List<ByteRange?> ranges;

  /// In order; for an MP4 stream the header comes first.
  final List<String> segments;
  final bool isMp4;
}

class HlsError implements Exception {
  HlsError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The qualities of a master playlist, best first. Empty if [text] is a media playlist.
List<HlsVariant> hlsVariants(String text, String baseUrl) {
  final lines = text.split('\n').map((l) => l.trim()).toList();
  // Sound that comes as its own stream, by group: the default one, else the first
  final audioGroups = <String, String>{};
  for (final l in lines) {
    if (!l.startsWith('#EXT-X-MEDIA:') || !l.contains('TYPE=AUDIO')) continue;
    final group = _attribute(l, 'GROUP-ID');
    final uri = _attribute(l, 'URI');
    if (group == null || uri == null) continue;
    if (!audioGroups.containsKey(group) || _attribute(l, 'DEFAULT') == 'YES') {
      audioGroups[group] = Uri.parse(baseUrl).resolve(uri).toString();
    }
  }
  final variants = <HlsVariant>[];
  for (var i = 0; i < lines.length; i++) {
    if (!lines[i].startsWith('#EXT-X-STREAM-INF:')) continue;
    final uri = lines.skip(i + 1).firstWhere((l) => l.isNotEmpty && !l.startsWith('#'), orElse: () => '');
    if (uri.isEmpty) continue;
    final bandwidth = int.tryParse(_attribute(lines[i], 'BANDWIDTH') ?? '') ?? 0;
    final size = _attribute(lines[i], 'RESOLUTION');
    final audio = _attribute(lines[i], 'AUDIO');
    variants.add(
      HlsVariant(
        Uri.parse(baseUrl).resolve(uri).toString(),
        label: size != null ? '${size.split('x').last}p' : '${(bandwidth / 1000).round()} kbps',
        bandwidth: bandwidth,
        separateAudio: audioGroups.containsKey(audio),
        audioUrl: audioGroups[audio],
      ),
    );
  }
  return variants..sort((a, b) => b.bandwidth.compareTo(a.bandwidth));
}

HlsMedia hlsMedia(String text, String baseUrl) {
  final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
  if (lines.isEmpty || lines.first != '#EXTM3U') throw HlsError('This is not a video stream');
  final base = Uri.parse(baseUrl);
  final segments = <String>[];
  final ranges = <ByteRange?>[];
  final ends = <String, int>{}; // Where the last piece of each file stopped
  String? wanted; // The range of the piece on the next line
  var isMp4 = false;

  /// "<length>[@<start>]"; without a start it carries on where [after] says.
  ByteRange range(String text, int? after) {
    final parts = text.split('@');
    final length = int.tryParse(parts.first) ?? 0;
    final start = parts.length > 1 ? int.tryParse(parts[1]) : after;
    if (length <= 0 || start == null || start < 0) throw HlsError('This kind of stream is not supported yet');
    return (start, start + length - 1);
  }

  for (final line in lines) {
    if (line.startsWith('#EXT-X-KEY:') && _attribute(line, 'METHOD') != 'NONE') {
      throw HlsError('This video is encrypted (protected), so it cannot be saved');
    }
    if (line.startsWith('#EXT-X-DISCONTINUITY') && isMp4) {
      throw HlsError('This kind of stream is not supported yet');
    }
    if (line.startsWith('#EXT-X-BYTERANGE:')) {
      wanted = line.substring('#EXT-X-BYTERANGE:'.length);
    } else if (line.startsWith('#EXT-X-MAP:')) {
      final uri = _attribute(line, 'URI');
      if (uri == null || isMp4) throw HlsError('This kind of stream is not supported yet');
      isMp4 = true;
      final part = _attribute(line, 'BYTERANGE');
      segments.insert(0, base.resolve(uri).toString());
      ranges.insert(0, part == null ? null : range(part, 0));
    } else if (!line.startsWith('#')) {
      final url = base.resolve(line).toString();
      final part = wanted == null ? null : range(wanted, ends[url]);
      wanted = null;
      if (part != null) ends[url] = part.$2 + 1;
      segments.add(url);
      ranges.add(part);
    }
  }
  if (!lines.contains('#EXT-X-ENDLIST')) throw HlsError('Live streams cannot be saved');
  if (segments.isEmpty) throw HlsError('This stream has no video in it');
  return HlsMedia(segments, isMp4: isMp4, ranges: ranges);
}

String? _attribute(String line, String name) {
  final match = RegExp('[:,]$name=("([^"]*)"|[^,]*)').firstMatch(line);
  return match?.group(2) ?? match?.group(1);
}

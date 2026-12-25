/// Reads DASH manifests (.mpd). Only plain, finished, unencrypted videos can be saved.
/// Each track comes out as the same list of pieces an HLS playlist gives.
library;

import 'package:xml/xml.dart';

import 'hls.dart';

class DashError extends HlsError {
  DashError(super.message);
}

class DashVariant {
  DashVariant(this.url, {required this.label, required this.bandwidth, required this.seconds, this.audioUrl});

  /// The manifest's address with the track named after the #.
  final String url;
  final String? audioUrl;
  final String label;

  /// Picture and sound together, in bits per second.
  final int bandwidth;
  final double seconds;
}

/// A manifest asking for more pieces than any film has.
const _maxPieces = 20000;

class _Track {
  _Track(this.key, this.set, this.element, this.video);
  final String key;
  final XmlElement set;
  final XmlElement element;
  final bool video;
  int get bandwidth => int.tryParse(element.getAttribute('bandwidth') ?? '') ?? 0;
  int get height => int.tryParse(element.getAttribute('height') ?? set.getAttribute('height') ?? '') ?? 0;
}

class _Manifest {
  _Manifest(String text, this.url) {
    final XmlElement root;
    try {
      root = XmlDocument.parse(text).rootElement;
    } on XmlException {
      throw DashError('This is not a video stream');
    }
    if (root.name.local != 'MPD') throw DashError('This is not a video stream');
    if (root.getAttribute('type') == 'dynamic') throw DashError('Live streams cannot be saved');
    if (root.descendantElements.any((e) => e.name.local == 'ContentProtection')) {
      throw DashError('This video is encrypted (protected), so it cannot be saved');
    }
    final periods = _children(root, 'Period').toList();
    if (periods.length != 1) throw DashError('This kind of stream is not supported yet');
    mpd = root;
    period = periods.single;
    seconds = _duration(root.getAttribute('mediaPresentationDuration') ?? period.getAttribute('duration'));
    var a = 0;
    for (final set in _children(period, 'AdaptationSet')) {
      var r = 0;
      for (final rep in _children(set, 'Representation')) {
        final type = rep.getAttribute('mimeType') ?? set.getAttribute('mimeType') ?? '';
        // Only MP4 tracks can be put into an MP4 file
        if (type == 'video/mp4' || type == 'audio/mp4') {
          tracks.add(_Track(rep.getAttribute('id') ?? '$a-$r', set, rep, type == 'video/mp4'));
        }
        r++;
      }
      a++;
    }
  }

  final String url;
  late final XmlElement mpd;
  late final XmlElement period;
  late final double seconds;
  final tracks = <_Track>[];

  String addressOf(_Track t) => Uri.parse(url).replace(fragment: 'rep=${Uri.encodeComponent(t.key)}').toString();

  HlsMedia media(_Track t) {
    var base = Uri.parse(url).removeFragment();
    var own = false; // The track names a file of its own
    for (final level in [mpd, period, t.set, t.element]) {
      final named = _children(level, 'BaseURL').firstOrNull?.innerText.trim();
      if (named == null || named.isEmpty) continue;
      base = base.resolve(named);
      own = level == t.element || level == t.set;
    }
    final levels = [t.element, t.set, period];
    final segments = <String>[];
    final ranges = <ByteRange?>[];
    void add(String? address, String? range) {
      if (segments.length >= _maxPieces) throw DashError('This stream is too long to save');
      segments.add(address == null ? base.toString() : base.resolve(address).toString());
      ranges.add(_range(range));
    }

    List<XmlElement> found(String name) => [for (final level in levels) ..._children(level, name).take(1)];

    final templates = found('SegmentTemplate');
    final lists = found('SegmentList');
    if (templates.isNotEmpty) {
      // What the track does not say is taken from the set, then the period
      String? value(String name) => templates.map((e) => e.getAttribute(name)).nonNulls.firstOrNull;
      final media = value('media');
      if (media == null) throw DashError('This kind of stream is not supported yet');
      final scale = int.tryParse(value('timescale') ?? '') ?? 1;
      var number = int.tryParse(value('startNumber') ?? '') ?? 1;
      String fill(String pattern, int time) => pattern.replaceAllMapped(
        RegExp(r'\$(RepresentationID|Number|Time|Bandwidth|)(%0(\d+)d)?\$'),
        (m) {
          final width = int.tryParse(m.group(3) ?? '') ?? 1;
          return switch (m.group(1)) {
            'RepresentationID' => t.key,
            'Number' => '$number'.padLeft(width, '0'),
            'Time' => '$time'.padLeft(width, '0'),
            'Bandwidth' => '${t.bandwidth}'.padLeft(width, '0'),
            _ => r'$',
          };
        },
      );
      final first = value('initialization');
      if (first != null) add(fill(first, 0), null);
      final timeline = templates.expand((e) => _children(e, 'SegmentTimeline')).firstOrNull;
      if (timeline != null) {
        final steps = _children(timeline, 'S').toList();
        var time = 0;
        for (var i = 0; i < steps.length; i++) {
          time = int.tryParse(steps[i].getAttribute('t') ?? '') ?? time;
          final length = int.tryParse(steps[i].getAttribute('d') ?? '') ?? 0;
          if (length <= 0) throw DashError('This kind of stream is not supported yet');
          var repeat = int.tryParse(steps[i].getAttribute('r') ?? '') ?? 0;
          if (repeat < 0) {
            // Until the next step, or the end of the video
            final next = i + 1 < steps.length ? int.tryParse(steps[i + 1].getAttribute('t') ?? '') : null;
            repeat = (((next ?? (seconds * scale).round()) - time) / length).ceil() - 1;
          }
          for (var k = 0; k <= repeat; k++) {
            add(fill(media, time), null);
            time += length;
            number++;
          }
        }
      } else {
        final length = int.tryParse(value('duration') ?? '') ?? 0;
        if (length <= 0 || seconds <= 0) throw DashError('This kind of stream is not supported yet');
        final count = (seconds * scale / length).ceil();
        for (var k = 0; k < count; k++) {
          add(fill(media, k * length), null);
          number++;
        }
      }
    } else if (lists.isNotEmpty) {
      final first = lists.expand((e) => _children(e, 'Initialization')).firstOrNull;
      if (first != null) add(first.getAttribute('sourceURL'), first.getAttribute('range'));
      final list = lists.where((e) => _children(e, 'SegmentURL').isNotEmpty).firstOrNull;
      for (final s in list == null ? const <XmlElement>[] : _children(list, 'SegmentURL')) {
        add(s.getAttribute('media'), s.getAttribute('mediaRange'));
      }
    } else if (own) {
      add(null, null); // One file holds the whole track
    }
    if (segments.isEmpty) throw DashError('This stream has no video in it');
    return HlsMedia(segments, isMp4: true, ranges: ranges);
  }
}

Iterable<XmlElement> _children(XmlElement of, String name) => of.childElements.where((e) => e.name.local == name);

ByteRange? _range(String? text) {
  final m = RegExp(r'^(\d+)-(\d+)$').firstMatch(text ?? '');
  return m == null ? null : (int.parse(m.group(1)!), int.parse(m.group(2)!));
}

/// "PT1H2M3.5S" in seconds, or 0.
double _duration(String? text) {
  final m = RegExp(r'^P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:([\d.]+)S)?)?$').firstMatch(text ?? '');
  if (m == null) return 0;
  double part(int i) => double.tryParse(m.group(i) ?? '') ?? 0;
  return part(1) * 86400 + part(2) * 3600 + part(3) * 60 + part(4);
}

/// The qualities of a manifest, best first, each with the sound that goes with it.
List<DashVariant> dashVariants(String text, String url) {
  final manifest = _Manifest(text, url);
  final sounds = manifest.tracks.where((t) => !t.video).toList();
  // The main sound where the manifest says which it is, at its best quality
  bool main(_Track t) => _children(t.set, 'Role').any((r) => r.getAttribute('value') == 'main');
  sounds.sort((a, b) => main(a) == main(b) ? b.bandwidth.compareTo(a.bandwidth) : (main(a) ? -1 : 1));
  final sound = sounds.firstOrNull;
  final videos = manifest.tracks.where((t) => t.video).toList()
    ..sort((a, b) => a.height == b.height ? b.bandwidth.compareTo(a.bandwidth) : b.height.compareTo(a.height));
  if (videos.isEmpty) throw DashError('This kind of stream is not supported yet');
  manifest.media(videos.first); // Found out now if its pieces cannot be read
  return [
    for (final v in videos)
      DashVariant(
        manifest.addressOf(v),
        audioUrl: sound == null ? null : manifest.addressOf(sound),
        label: v.height > 0 ? '${v.height}p' : '${(v.bandwidth / 1000).round()} kbps',
        bandwidth: v.bandwidth + (sound?.bandwidth ?? 0),
        seconds: manifest.seconds,
      ),
  ];
}

/// The pieces of the track named after the # in [url].
HlsMedia dashMedia(String text, String url) {
  final manifest = _Manifest(text, url);
  final fragment = Uri.parse(url).fragment;
  final key = fragment.startsWith('rep=') ? Uri.decodeComponent(fragment.substring(4)) : '';
  final track = manifest.tracks.where((t) => t.key == key).firstOrNull;
  if (track == null) throw DashError('This quality is no longer offered. Tap download on the page again');
  return manifest.media(track);
}

import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import '../log_service.dart';
import 'mpeg_ts_repair_proxy.dart';

/// VLC/MX-style decoder modes for Android LibVLC playback:
/// - [hwPlus]: VLC Hardware+ (`MediaCodec` auto with seamless SW fallback — default)
/// - [hw]: Strict zero-copy MediaCodec hardware acceleration
/// - [sw]: Multi-threaded pure FFmpeg/LibVLC CPU software decoding
enum VideoDecoderMode {
  hwPlus,
  hw,
  sw,
}

extension VideoDecoderModeInfo on VideoDecoderMode {
  String get shortLabel {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'HW+';
      case VideoDecoderMode.hw:
        return 'HW';
      case VideoDecoderMode.sw:
        return 'SW';
    }
  }

  String get title {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'VLC HW+ (Hybrid Auto)';
      case VideoDecoderMode.hw:
        return 'VLC HW (MediaCodec)';
      case VideoDecoderMode.sw:
        return 'VLC SW (Software)';
    }
  }

  String get subtitle {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'Hardware MediaCodec with seamless VLC software fallback';
      case VideoDecoderMode.hw:
        return 'Strict hardware video decoding for maximum battery efficiency';
      case VideoDecoderMode.sw:
        return 'Pure CPU LibVLC decode for 10-bit, Hi10p, AVI/WMV & rare codecs';
    }
  }

  String get nativeMode {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'hwPlus';
      case VideoDecoderMode.hw:
        return 'hw';
      case VideoDecoderMode.sw:
        return 'sw';
    }
  }
}

class AeroMediaTrack {
  final String id;
  final String? title;
  final String? language;

  const AeroMediaTrack({
    required this.id,
    this.title,
    this.language,
  });
}

class AeroVideoTrack extends AeroMediaTrack {
  final String? codec;

  const AeroVideoTrack({
    required super.id,
    super.title,
    super.language,
    this.codec,
  });

  factory AeroVideoTrack.auto() => const AeroVideoTrack(id: 'auto');
  factory AeroVideoTrack.no() => const AeroVideoTrack(id: 'no');
}

class AeroAudioTrack extends AeroMediaTrack {
  final String? channels;
  final int? channelscount;
  final String? codec;

  const AeroAudioTrack({
    required super.id,
    super.title,
    super.language,
    this.channels,
    this.channelscount,
    this.codec,
  });

  factory AeroAudioTrack.auto() => const AeroAudioTrack(id: 'auto');
  factory AeroAudioTrack.no() => const AeroAudioTrack(id: 'no');
}

class AeroSubtitleTrack extends AeroMediaTrack {
  final String? uri;

  const AeroSubtitleTrack({
    required super.id,
    super.title,
    super.language,
    this.uri,
  });

  factory AeroSubtitleTrack.auto() => const AeroSubtitleTrack(id: 'auto');
  factory AeroSubtitleTrack.no() => const AeroSubtitleTrack(id: 'no');
  factory AeroSubtitleTrack.uri(String path, {String? title}) => AeroSubtitleTrack(
        id: 'uri:$path',
        title: title,
        uri: path,
      );
}

class AeroTracks {
  final List<AeroVideoTrack> video;
  final List<AeroAudioTrack> audio;
  final List<AeroSubtitleTrack> subtitle;

  const AeroTracks({
    this.video = const [],
    this.audio = const [],
    this.subtitle = const [],
  });
}

class AeroActiveTrack {
  final AeroVideoTrack video;
  final AeroAudioTrack audio;
  final AeroSubtitleTrack subtitle;

  const AeroActiveTrack({
    this.video = const AeroVideoTrack(id: 'auto'),
    this.audio = const AeroAudioTrack(id: 'auto'),
    this.subtitle = const AeroSubtitleTrack(id: 'auto'),
  });
}

class AeroVideoParams {
  final int? w;
  final int? h;
  final String? codec;

  const AeroVideoParams({this.w, this.h, this.codec});
}

class AeroPlayerState {
  final bool playing;
  final bool buffering;
  final bool completed;
  final Duration position;
  final Duration duration;
  final int? width;
  final int? height;
  final double volume;
  final double rate;
  final AeroTracks tracks;
  final AeroActiveTrack track;

  const AeroPlayerState({
    this.playing = false,
    this.buffering = false,
    this.completed = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.width,
    this.height,
    this.volume = 100.0,
    this.rate = 1.0,
    this.tracks = const AeroTracks(),
    this.track = const AeroActiveTrack(),
  });

  AeroPlayerState copyWith({
    bool? playing,
    bool? buffering,
    bool? completed,
    Duration? position,
    Duration? duration,
    int? width,
    int? height,
    double? volume,
    double? rate,
    AeroTracks? tracks,
    AeroActiveTrack? track,
  }) {
    return AeroPlayerState(
      playing: playing ?? this.playing,
      buffering: buffering ?? this.buffering,
      completed: completed ?? this.completed,
      position: position ?? this.position,
      duration: duration ?? this.duration,
      width: width ?? this.width,
      height: height ?? this.height,
      volume: volume ?? this.volume,
      rate: rate ?? this.rate,
      tracks: tracks ?? this.tracks,
      track: track ?? this.track,
    );
  }
}

class AeroPlayerStreams {
  final _playingCtrl = StreamController<bool>.broadcast();
  final _bufferingCtrl = StreamController<bool>.broadcast();
  final _completedCtrl = StreamController<bool>.broadcast();
  final _positionCtrl = StreamController<Duration>.broadcast();
  final _durationCtrl = StreamController<Duration>.broadcast();
  final _widthCtrl = StreamController<int?>.broadcast();
  final _heightCtrl = StreamController<int?>.broadcast();
  final _videoParamsCtrl = StreamController<AeroVideoParams>.broadcast();
  final _tracksCtrl = StreamController<AeroTracks>.broadcast();
  final _trackCtrl = StreamController<AeroActiveTrack>.broadcast();
  final _errorCtrl = StreamController<String>.broadcast();
  final _logCtrl = StreamController<String>.broadcast();

  Stream<bool> get playing => _playingCtrl.stream;
  Stream<bool> get buffering => _bufferingCtrl.stream;
  Stream<bool> get completed => _completedCtrl.stream;
  Stream<Duration> get position => _positionCtrl.stream;
  Stream<Duration> get duration => _durationCtrl.stream;
  Stream<int?> get width => _widthCtrl.stream;
  Stream<int?> get height => _heightCtrl.stream;
  Stream<AeroVideoParams> get videoParams => _videoParamsCtrl.stream;
  Stream<AeroTracks> get tracks => _tracksCtrl.stream;
  Stream<AeroActiveTrack> get track => _trackCtrl.stream;
  Stream<String> get error => _errorCtrl.stream;
  Stream<String> get log => _logCtrl.stream;

  void close() {
    _playingCtrl.close();
    _bufferingCtrl.close();
    _completedCtrl.close();
    _positionCtrl.close();
    _durationCtrl.close();
    _widthCtrl.close();
    _heightCtrl.close();
    _videoParamsCtrl.close();
    _tracksCtrl.close();
    _trackCtrl.close();
    _errorCtrl.close();
    _logCtrl.close();
  }
}

/// Native LibVLC-backed controller instance shared by video player, audio player,
/// trim screen, and long-press preview modal.
class AeroMediaPlayer {
  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/vlc_player');
  static const EventChannel _eventChannel = EventChannel('com.aerofiles.app/vlc_player_events');

  static int _nextPlayerId = 1;
  static final Map<int, AeroMediaPlayer> _instances = {};
  static StreamSubscription<dynamic>? _sharedEventSub;

  static void _ensureEventRouter() {
    if (!Platform.isAndroid || _sharedEventSub != null) return;
    _sharedEventSub = _eventChannel.receiveBroadcastStream().listen((raw) {
      if (raw is! Map) return;
      final playerId = (raw['playerId'] as num?)?.toInt();
      if (playerId == null) return;
      _instances[playerId]?._handleNativeEvent(raw);
    });
  }

  final int playerId;
  final bool audioOnly;
  final AeroPlayerStreams stream = AeroPlayerStreams();
  final ValueNotifier<bool> surfaceAttached = ValueNotifier<bool>(false);

  AeroPlayerState _state = const AeroPlayerState();
  AeroPlayerState get state => _state;

  Future<void>? _initFuture;
  bool _disposed = false;
  String _decoderMode = 'hwPlus';
  bool _looping = false;

  AeroMediaPlayer({
    this.audioOnly = false,
    VideoDecoderMode initialMode = VideoDecoderMode.hwPlus,
    bool verboseLog = false,
  }) : playerId = _nextPlayerId++ {
    _decoderMode = initialMode.nativeMode;
    _instances[playerId] = this;
    _ensureEventRouter();
    _initFuture = _createNative(verboseLog: verboseLog);
  }

  Future<void> _createNative({bool verboseLog = false}) async {
    if (!Platform.isAndroid || _disposed) return;
    try {
      await _channel.invokeMethod('createPlayer', {
        'playerId': playerId,
        'decoderMode': _decoderMode,
        'audioOnly': audioOnly,
        'verboseLog': verboseLog,
      });
    } catch (e) {
      stream._errorCtrl.add(e.toString());
    }
  }

  void _handleNativeEvent(Map<dynamic, dynamic> raw) {
    if (_disposed) return;
    final type = raw['type']?.toString() ?? '';

    switch (type) {
      case 'surface':
        surfaceAttached.value = raw['attached'] == true;
        break;
      case 'state':
        final prevPlaying = _state.playing;
        final prevBuffering = _state.buffering;
        final prevCompleted = _state.completed;
        final nextPlaying = (raw['playing'] as bool?) ?? prevPlaying;
        final nextBuffering = (raw['buffering'] as bool?) ?? prevBuffering;
        final nextCompleted = (raw['completed'] as bool?) ?? prevCompleted;
        _state = _state.copyWith(
          playing: nextPlaying,
          buffering: nextBuffering,
          completed: nextCompleted,
        );
        if (raw.containsKey('playing') && nextPlaying != prevPlaying) {
          stream._playingCtrl.add(nextPlaying);
        }
        if (raw.containsKey('buffering') && nextBuffering != prevBuffering) {
          stream._bufferingCtrl.add(nextBuffering);
        }
        if (raw.containsKey('completed') && nextCompleted != prevCompleted) {
          stream._completedCtrl.add(nextCompleted);
        }
        break;
      case 'position':
        final ms = (raw['positionMs'] as num?)?.toInt() ?? 0;
        final pos = Duration(milliseconds: ms);
        _state = _state.copyWith(position: pos);
        stream._positionCtrl.add(pos);
        break;
      case 'duration':
        final ms = (raw['durationMs'] as num?)?.toInt() ?? 0;
        final dur = Duration(milliseconds: ms);
        _state = _state.copyWith(duration: dur);
        stream._durationCtrl.add(dur);
        break;
      case 'videoSize':
        final w = (raw['width'] as num?)?.toInt();
        final h = (raw['height'] as num?)?.toInt();
        final codec = raw['codec']?.toString();
        _state = _state.copyWith(
          width: w,
          height: h,
          tracks: AeroTracks(
            video: [
              if ((w ?? 0) > 0 && (h ?? 0) > 0)
                AeroVideoTrack(id: '1', title: '${w}x$h', codec: codec),
            ],
            audio: _state.tracks.audio,
            subtitle: _state.tracks.subtitle,
          ),
          track: AeroActiveTrack(
            video: AeroVideoTrack(id: '1', title: '${w}x$h', codec: codec),
            audio: _state.track.audio,
            subtitle: _state.track.subtitle,
          ),
        );
        stream._widthCtrl.add(w);
        stream._heightCtrl.add(h);
        stream._videoParamsCtrl.add(AeroVideoParams(w: w, h: h, codec: codec));
        stream._tracksCtrl.add(_state.tracks);
        stream._trackCtrl.add(_state.track);
        break;
      case 'tracks':
        final rawAudio = (raw['audioTracks'] as List?) ?? const [];
        final rawSpu = (raw['spuTracks'] as List?) ?? const [];
        final vCodec = raw['videoCodec']?.toString();
        final curAudioId = (raw['audioTrack'] as num?)?.toInt() ?? -1;
        final curSpuId = (raw['spuTrack'] as num?)?.toInt() ?? -1;

        final audioTracks = <AeroAudioTrack>[];
        AeroAudioTrack activeAudio = AeroAudioTrack.auto();
        for (final item in rawAudio) {
          if (item is! Map) continue;
          final tid = (item['id'] as num?)?.toInt() ?? -1;
          final name = item['name']?.toString() ?? 'Audio $tid';
          if (tid == -1 || name.toLowerCase() == 'disable') continue;
          final tr = AeroAudioTrack(id: '$tid', title: name);
          audioTracks.add(tr);
          if (tid == curAudioId) activeAudio = tr;
        }

        final subTracks = <AeroSubtitleTrack>[];
        AeroSubtitleTrack activeSub = curSpuId == -1
            ? AeroSubtitleTrack.no()
            : AeroSubtitleTrack.auto();
        for (final item in rawSpu) {
          if (item is! Map) continue;
          final tid = (item['id'] as num?)?.toInt() ?? -1;
          final name = item['name']?.toString() ?? 'Subtitle $tid';
          if (tid == -1 || name.toLowerCase() == 'disable') continue;
          final tr = AeroSubtitleTrack(id: '$tid', title: name);
          subTracks.add(tr);
          if (tid == curSpuId) activeSub = tr;
        }

        final updatedTracks = AeroTracks(
          video: _state.tracks.video,
          audio: audioTracks,
          subtitle: subTracks,
        );
        final activeTrack = AeroActiveTrack(
          video: AeroVideoTrack(
            id: _state.track.video.id,
            title: _state.track.video.title,
            codec: (vCodec != null && vCodec.isNotEmpty) ? vCodec : _state.track.video.codec,
          ),
          audio: activeAudio,
          subtitle: activeSub,
        );
        _state = _state.copyWith(tracks: updatedTracks, track: activeTrack);
        stream._tracksCtrl.add(updatedTracks);
        stream._trackCtrl.add(activeTrack);
        break;
      case 'error':
        final msg = raw['message']?.toString() ?? 'VLC playback error';
        stream._errorCtrl.add(msg);
        break;
      case 'log':
        final msg = raw['message']?.toString() ?? '';
        if (msg.isNotEmpty) stream._logCtrl.add(msg);
        break;
    }
  }

  Future<void> open(String uri, {bool play = true, String? decoderMode}) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    if (decoderMode != null) _decoderMode = decoderMode;
    _state = _state.copyWith(
      completed: false,
      buffering: true,
      position: Duration.zero,
    );
    await _channel.invokeMethod('open', {
      'playerId': playerId,
      'uri': uri,
      'autoPlay': play,
      'decoderMode': _decoderMode,
      'looping': _looping,
    });
  }

  Future<void> play() async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('play', {'playerId': playerId});
  }

  Future<void> pause() async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('pause', {'playerId': playerId});
  }

  Future<void> stop() async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('stop', {'playerId': playerId});
  }

  Future<void> playOrPause() async {
    if (_state.playing) {
      await pause();
    } else {
      await play();
    }
  }

  Future<void> seek(Duration position) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    final ms = position.inMilliseconds < 0 ? 0 : position.inMilliseconds;
    _state = _state.copyWith(position: Duration(milliseconds: ms));
    stream._positionCtrl.add(_state.position);
    await _channel.invokeMethod('seek', {
      'playerId': playerId,
      'positionMs': ms,
    });
  }

  Future<void> setRate(double rate) async {
    await _initFuture;
    final clamped = rate.clamp(0.25, 4.0);
    _state = _state.copyWith(rate: clamped);
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('setRate', {
      'playerId': playerId,
      'rate': clamped,
    });
  }

  Future<void> setVolume(double volume) async {
    await _initFuture;
    final clamped = volume.clamp(0.0, 200.0);
    _state = _state.copyWith(volume: clamped);
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('setVolume', {
      'playerId': playerId,
      'volume': clamped.round(),
    });
  }

  Future<void> setLooping(bool looping) async {
    _looping = looping;
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('setLooping', {
      'playerId': playerId,
      'looping': looping,
    });
  }

  Future<void> setAspectFitMode(BoxFit fit) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    final mode = fit == BoxFit.cover
        ? 'cover'
        : (fit == BoxFit.fill ? 'fill' : 'contain');
    await _channel.invokeMethod('setAspectFitMode', {
      'playerId': playerId,
      'mode': mode,
    });
  }

  Future<void> setZoomTransform(double scale, Offset pan) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('setZoomTransform', {
      'playerId': playerId,
      'scale': scale,
      'panX': pan.dx,
      'panY': pan.dy,
    });
  }

  Future<void> setDecoderMode(VideoDecoderMode mode) async {
    _decoderMode = mode.nativeMode;
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    await _channel.invokeMethod('setDecoderMode', {
      'playerId': playerId,
      'decoderMode': _decoderMode,
    });
  }

  Future<void> setAudioTrack(AeroAudioTrack track) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    int tid = -1;
    if (track.id == 'auto' && _state.tracks.audio.isNotEmpty) {
      tid = int.tryParse(_state.tracks.audio.first.id) ?? -1;
    } else {
      tid = int.tryParse(track.id) ?? -1;
    }
    if (tid >= 0) {
      await _channel.invokeMethod('setAudioTrack', {
        'playerId': playerId,
        'trackId': tid,
      });
    }
  }

  Future<void> setSubtitleTrack(AeroSubtitleTrack track) async {
    await _initFuture;
    if (!Platform.isAndroid || _disposed) return;
    if (track.uri != null && track.uri!.isNotEmpty) {
      await _channel.invokeMethod('addSubtitleSlave', {
        'playerId': playerId,
        'path': track.uri!,
      });
      return;
    }
    int tid = -1;
    if (track.id == 'auto') {
      tid = _state.tracks.subtitle.isNotEmpty
          ? (int.tryParse(_state.tracks.subtitle.first.id) ?? -1)
          : -1;
    } else if (track.id == 'no') {
      tid = -1;
    } else {
      tid = int.tryParse(track.id) ?? -1;
    }
    await _channel.invokeMethod('setSubtitleTrack', {
      'playerId': playerId,
      'trackId': tid,
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _instances.remove(playerId);
    surfaceAttached.dispose();
    stream.close();
    if (Platform.isAndroid) {
      try {
        await _channel.invokeMethod('disposePlayer', {'playerId': playerId});
      } catch (_) {}
    }
  }
}

/// Native VLC Android Video surface widget.
/// - Uses true Hybrid Composition (`initExpensiveAndroidView` + `AndroidViewSurface`)
///   so LibVLC's `SurfaceView` renders hardware video reliably with zero Flutter texture blackouts.
/// - Passes all touch events through (`IgnorePointer` + `PlatformViewHitTestBehavior.transparent`)
///   so AeroFiles' `PlayerGestureLayer` & controls always respond cleanly.
class AeroVideoView extends StatelessWidget {
  final AeroMediaPlayer player;
  final bool useTextureView;

  const AeroVideoView({
    super.key,
    required this.player,
    this.useTextureView = false,
  });

  @override
  Widget build(BuildContext context) {
    if (!Platform.isAndroid) {
      return const SizedBox.expand(child: ColoredBox(color: Color(0xFF000000)));
    }

    final creationParams = <String, dynamic>{
      'playerId': player.playerId,
      'useTextureView': useTextureView,
    };

    return IgnorePointer(
      child: useTextureView
          ? AndroidView(
              key: ValueKey('vlc_tex_${player.playerId}'),
              viewType: 'com.aerofiles.app/vlc_video_view',
              creationParams: creationParams,
              creationParamsCodec: const StandardMessageCodec(),
              hitTestBehavior: PlatformViewHitTestBehavior.transparent,
              gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
            )
          : PlatformViewLink(
              key: ValueKey('vlc_hc_${player.playerId}'),
              viewType: 'com.aerofiles.app/vlc_video_view',
              surfaceFactory: (context, controller) {
                return AndroidViewSurface(
                  controller: controller as AndroidViewController,
                  gestureRecognizers: const <Factory<OneSequenceGestureRecognizer>>{},
                  hitTestBehavior: PlatformViewHitTestBehavior.transparent,
                );
              },
              onCreatePlatformView: (params) {
                return PlatformViewsService.initExpensiveAndroidView(
                  id: params.id,
                  viewType: 'com.aerofiles.app/vlc_video_view',
                  layoutDirection: TextDirection.ltr,
                  creationParams: creationParams,
                  creationParamsCodec: const StandardMessageCodec(),
                  onFocus: () => params.onFocusChanged(true),
                )
                  ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
                  ..create();
              },
            ),
    );
  }
}

class MediaPlayerService {
  static const MethodChannel _audioChannel = MethodChannel('com.aerofiles.app/storage');

  static void ensureInitialized() {}

  /// Returns `true` only for fatal video/demuxer/codec errors where switching
  /// video decoders or showing the error card makes sense. Transient audio-frame
  /// glitches and probe warnings are ignored.
  static bool isFatalVideoPlaybackError(String error) {
    final lower = error.toLowerCase();
    if (lower.contains('error decoding audio') ||
        lower.contains('audio device underrun') ||
        lower.contains('error running command') ||
        lower.contains('property not found') ||
        lower.contains('failed to create file cache') ||
        lower.contains('http-header-fields') ||
        lower.contains('cannot copy surface of this format')) {
      return false;
    }
    return true;
  }

  /// Selects the next untried decoder fallback in priority order (`HW -> HW+ -> SW`).
  static VideoDecoderMode? nextFallbackDecoder(
    VideoDecoderMode current,
    Set<VideoDecoderMode> alreadyTried,
  ) {
    const order = [
      VideoDecoderMode.hw,
      VideoDecoderMode.hwPlus,
      VideoDecoderMode.sw,
    ];
    final startIdx = order.indexOf(current);
    for (int i = startIdx + 1; i < order.length; i++) {
      if (!alreadyTried.contains(order[i])) return order[i];
    }
    for (final candidate in order) {
      if (candidate != current && !alreadyTried.contains(candidate)) {
        return candidate;
      }
    }
    return null;
  }

  late final AeroMediaPlayer player;
  final ValueNotifier<VideoDecoderMode> decoderMode =
      ValueNotifier<VideoDecoderMode>(VideoDecoderMode.hwPlus);

  MpegTsRepairProxy? _tsProxy;
  MpegTsInspectionResult? _lastInspection;
  bool sawMpegTsProbeFailure = false;
  bool usedTsRepairProxy = false;
  bool userSelectedDecoder = false;

  final List<StreamSubscription> _subs = [];
  bool _isDisposed = false;
  void Function()? onAudioFocusInterrupted;
  void Function()? onMediaPlayPause;
  void Function()? onMediaNext;
  void Function()? onMediaPrevious;

  void _recordTrace(String message, {String level = 'INFO'}) {
    if (level == 'WARN') {
      LogService.instance.warn('PLAYER', message);
    } else if (level == 'ERROR') {
      LogService.instance.error('PLAYER', message);
    } else {
      LogService.instance.info('PLAYER', message);
    }
  }

  MediaPlayerService({
    VideoDecoderMode initialMode = VideoDecoderMode.hwPlus,
    bool audioOnly = false,
  }) {
    decoderMode.value = initialMode;
    player = AeroMediaPlayer(
      audioOnly: audioOnly,
      initialMode: initialMode,
      verboseLog: LogService.instance.isLoggingEnabled,
    );
    _recordTrace('VLC Engine created with initialMode=${initialMode.shortLabel}');

    _subs.add(player.stream.log.listen((line) {
      _recordTrace(line);
    }));

    _subs.add(player.stream.playing.listen((isPlaying) {
      if (Platform.isAndroid) {
        _audioChannel.invokeMethod('updatePlaybackState', {'isPlaying': isPlaying}).catchError((_) {});
      }
    }));

    _subs.add(player.stream.error.listen((err) {
      if (err.trim().isNotEmpty) {
        _recordTrace('VLC error: $err', level: 'ERROR');
      }
    }));

    _audioChannel.setMethodCallHandler((call) async {
      if (_isDisposed) return;
      switch (call.method) {
        case 'onAudioBecomingNoisy':
          if (player.state.playing) {
            await pause();
            onAudioFocusInterrupted?.call();
          }
          break;
        case 'onMediaPlayPause':
          if (onMediaPlayPause != null) {
            onMediaPlayPause?.call();
          } else {
            await playOrPause();
          }
          break;
        case 'onMediaPlay':
          await play();
          break;
        case 'onMediaPause':
          await pause();
          break;
        case 'onMediaNext':
          onMediaNext?.call();
          break;
        case 'onMediaPrevious':
          onMediaPrevious?.call();
          break;
      }
    });
  }

  Future<void> setDecoderMode(VideoDecoderMode mode, {bool byUser = false}) async {
    if (_isDisposed) return;
    if (byUser) userSelectedDecoder = true;
    decoderMode.value = mode;
    await player.setDecoderMode(mode);
    _recordTrace('Decoder switched to VLC ${mode.shortLabel} byUser=$byUser');
  }

  Future<void> requestAudioFocus() async {
    try {
      if (Platform.isAndroid) {
        await _audioChannel.invokeMethod('requestAudioFocus');
      }
    } catch (_) {}
  }

  Future<void> abandonAudioFocus() async {
    try {
      if (Platform.isAndroid) {
        await _audioChannel.invokeMethod('abandonAudioFocus');
      }
    } catch (_) {}
  }

  /// Reads current Android display brightness (`0.0..1.0`).
  Future<double> getSystemBrightness() async {
    try {
      if (Platform.isAndroid) {
        final v = await _audioChannel.invokeMethod<double>('getScreenBrightness');
        if (v != null) return v.clamp(0.0, 1.0);
      }
    } catch (_) {}
    return 0.8;
  }

  /// Sets Android window brightness (`0.0..1.0`) or restores OS automatic mode with `-1.0`.
  Future<void> setSystemBrightness(double value) async {
    try {
      if (Platform.isAndroid) {
        await _audioChannel.invokeMethod('setScreenBrightness', {
          'value': value < 0 ? -1.0 : value.clamp(0.01, 1.0),
        });
      }
    } catch (_) {}
  }

  /// Reads current Android media stream volume (`0.0..100.0`).
  Future<double> getSystemMediaVolume() async {
    try {
      if (Platform.isAndroid) {
        final v = await _audioChannel.invokeMethod<double>('getMediaVolume');
        if (v != null) return v.clamp(0.0, 100.0);
      }
    } catch (_) {}
    return player.state.volume.clamp(0.0, 100.0);
  }

  String? _resolveLocalFilePath(String uri) {
    if (uri.startsWith('/')) return uri;
    if (uri.startsWith('file://')) {
      try {
        return Uri.parse(uri).toFilePath();
      } catch (_) {}
    }
    return null;
  }

  bool get canRetryWithForcedTsRepair =>
      !usedTsRepairProxy &&
      (_lastInspection?.isMpegTs == true || sawMpegTsProbeFailure);

  Future<void> openMedia(
    String uri, {
    bool autoPlay = true,
    bool forceTsRepair = false,
    bool allowAutoSw = true,
  }) async {
    try {
      sawMpegTsProbeFailure = false;
      usedTsRepairProxy = false;
      await _tsProxy?.stop();
      _tsProxy = null;

      String effectiveUri = uri;
      final localPath = _resolveLocalFilePath(uri);
      if (localPath != null) {
        final inspection = await MpegTsContainerInspector.inspectFile(
          localPath,
          forceRepair: forceTsRepair,
        );
        _lastInspection = inspection;
        _recordTrace('ContainerProbe: ${inspection.summaryLine}');

        if (inspection.isMpegTs &&
            (inspection.needsRepair || forceTsRepair) &&
            inspection.detectedStreams.isNotEmpty) {
          final proxy = MpegTsRepairProxy();
          effectiveUri = await proxy.start(localPath, inspection);
          _tsProxy = proxy;
          usedTsRepairProxy = true;
          _recordTrace(
            'Engaged MpegTsRepairProxy ($effectiveUri, reason=${inspection.repairReason})',
          );
        }
      } else {
        _lastInspection = null;
      }

      _recordTrace('LibVLC opening (${decoderMode.value.shortLabel}) uri: $effectiveUri');
      if (autoPlay) {
        await requestAudioFocus();
      }
      await player.open(
        effectiveUri,
        play: autoPlay,
        decoderMode: decoderMode.value.nativeMode,
      );
    } catch (e, st) {
      _recordTrace('Error opening media "$uri": $e', level: 'ERROR');
      LogService.instance.error('PLAYER', 'Error opening media "$uri": $e', e, st);
    }
  }

  Future<void> logPlaybackHealthSnapshot(String tag) async {
    final st = player.state;
    _recordTrace(
      'Health[$tag]: engine=LibVLC mode=${decoderMode.value.shortLabel} '
      'pos=${st.position.inMilliseconds}ms playing=${st.playing} '
      'dims=${st.width}x${st.height} surface=${player.surfaceAttached.value}',
    );
  }

  Future<void> play() async {
    await requestAudioFocus();
    return player.play();
  }

  Future<void> pause() => player.pause();
  Future<void> stop() => player.stop();

  Future<void> playOrPause() async {
    if (!player.state.playing) {
      await requestAudioFocus();
    }
    return player.playOrPause();
  }

  Future<void> seek(Duration duration) => player.seek(duration);

  /// Sets volume (`0.0..100.0` hardware OS stream, plus `100.0..200.0` VLC software boost).
  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 200.0);
    if (Platform.isAndroid) {
      try {
        await _audioChannel.invokeMethod('setMediaVolume', {
          'percent': clamped.clamp(0.0, 100.0),
        });
      } catch (_) {}
      final vlcVol = clamped <= 0.0
          ? 0.0
          : (clamped <= 100.0 ? 100.0 : clamped);
      return player.setVolume(vlcVol);
    }
    return player.setVolume(clamped);
  }

  Future<void> setRate(double rate) => player.setRate(rate);
  Future<void> setAspectFitMode(BoxFit fit) => player.setAspectFitMode(fit);
  Future<void> setZoomTransform(double scale, Offset pan) =>
      player.setZoomTransform(scale, pan);

  Future<void> setAudioTrack(AeroAudioTrack track) => player.setAudioTrack(track);
  Future<void> setSubtitleTrack(AeroSubtitleTrack track) =>
      player.setSubtitleTrack(track);

  void dispose() {
    if (!_isDisposed) {
      _isDisposed = true;
      _recordTrace('VLC session closed (${decoderMode.value.shortLabel})');
      for (final s in _subs) {
        s.cancel();
      }
      _subs.clear();
      decoderMode.dispose();
      abandonAudioFocus();
      _tsProxy?.stop();
      _tsProxy = null;
      player.dispose();
    }
  }
}

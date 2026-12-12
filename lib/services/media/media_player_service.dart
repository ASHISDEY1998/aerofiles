import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../log_service.dart';
import 'mpeg_ts_repair_proxy.dart';

/// MX-style decoder modes for Android video playback:
/// - [hwPlus]: Hybrid `mediacodec-copy` video + FFmpeg SW demux/audio/gain (default)
/// - [hw]: Direct zero-copy `mediacodec` surface acceleration
/// - [sw]: Multi-threaded pure FFmpeg software decoding (maximum codec compatibility)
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
        return 'HW+ Decoder (Hybrid)';
      case VideoDecoderMode.hw:
        return 'HW Decoder (Hardware)';
      case VideoDecoderMode.sw:
        return 'SW Decoder (Software)';
    }
  }

  String get subtitle {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'Best balance: Hardware video + FFmpeg audio/boost & subtitles';
      case VideoDecoderMode.hw:
        return 'Zero-copy hardware surface for maximum battery efficiency';
      case VideoDecoderMode.sw:
        return 'Pure CPU FFmpeg decode for 10-bit, Hi10p, AVI/WMV & rare codecs';
    }
  }

  String get mpvHwdec {
    switch (this) {
      case VideoDecoderMode.hwPlus:
        return 'mediacodec-copy';
      case VideoDecoderMode.hw:
        return 'mediacodec';
      case VideoDecoderMode.sw:
        return 'no';
    }
  }
}

class MediaPlayerService {
  static bool _initialized = false;
  static const MethodChannel _audioChannel = MethodChannel('com.aerofiles.app/storage');

  static void ensureInitialized() {
    if (!_initialized) {
      MediaKit.ensureInitialized();
      _initialized = true;
    }
  }

  /// Returns `true` only for fatal video/demuxer/codec errors where switching
  /// video decoders or showing the error card makes sense. Transient audio-frame
  /// glitches, seek queue rejections, and probe warnings are handled in-stream.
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

  late final Player player;
  late final VideoController controller;
  final ValueNotifier<VideoDecoderMode> decoderMode = ValueNotifier<VideoDecoderMode>(VideoDecoderMode.hwPlus);
  final List<String> playerSessionLogs = [];
  late final Future<void> _configFuture;

  MpegTsRepairProxy? _tsProxy;
  MpegTsInspectionResult? _lastInspection;
  bool sawMpegTsProbeFailure = false;
  bool usedTsRepairProxy = false;
  bool userSelectedDecoder = false;

  final List<StreamSubscription> _subs = [];
  VoidCallback? _controllerNotifierListener;
  dynamic _attachedPlatformController;
  VoidCallback? _texIdListener;
  VoidCallback? _rectListener;
  VoidCallback? _widListener;

  bool _isDisposed = false;
  void Function()? onAudioFocusInterrupted;
  void Function()? onMediaPlayPause;
  void Function()? onMediaNext;
  void Function()? onMediaPrevious;

  void _recordTrace(String message, {String level = 'INFO'}) {
    final ts = DateTime.now().toIso8601String().substring(11, 23);
    final line = '[$ts] [$level] $message';
    playerSessionLogs.add(line);
    if (playerSessionLogs.length > 600) {
      playerSessionLogs.removeAt(0);
    }
    LogService.instance.recordPlaybackTrace(message);
    if (level == 'ERROR') {
      LogService.instance.error('PLAYER', message);
    } else if (level == 'WARN') {
      LogService.instance.warn('PLAYER', message);
    } else {
      LogService.instance.info('PLAYER', message);
    }
  }

  MediaPlayerService({VideoDecoderMode initialMode = VideoDecoderMode.hwPlus}) {
    decoderMode.value = initialMode;
    ensureInitialized();
    player = Player(
      configuration: const PlayerConfiguration(
        title: 'AeroFiles Universal Player',
        logLevel: MPVLogLevel.v,
        bufferSize: 64 * 1024 * 1024, // 64MB buffer for smooth local & network playback
        protocolWhitelist: [
          '*',
          'file',
          'tcp',
          'tls',
          'http',
          'https',
          'crypto',
          'data',
          'smb',
          'sftp',
          'rtmp',
          'rtsp',
          'hls',
          'udp',
          'pipe',
          'fd',
          '*',
        ],
      ),
    );
    controller = VideoController(
      player,
      configuration: VideoControllerConfiguration(
        hwdec: initialMode.mpvHwdec,
        enableHardwareAcceleration: initialMode != VideoDecoderMode.sw,
      ),
    );

    _recordTrace('Engine created with initialMode=${initialMode.shortLabel} (${initialMode.mpvHwdec})');
    _attachTelemetryListeners();
    _configFuture = _configureEngineProperties();

    _audioChannel.setMethodCallHandler((call) async {
      if (call.method == 'onAudioFocusLost' || call.method == 'onAudioBecomingNoisy') {
        LogService.instance.info('PLAYER', 'Audio focus lost or becoming noisy (${call.method}) -> Pausing video');
        await pause();
        onAudioFocusInterrupted?.call();
      } else if (call.method == 'onMediaPlayPause') {
        LogService.instance.info('PLAYER', 'Headset / Media Play-Pause event received');
        await playOrPause();
        onMediaPlayPause?.call();
      } else if (call.method == 'onMediaPlay') {
        LogService.instance.info('PLAYER', 'Headset / Media Play event received');
        await play();
      } else if (call.method == 'onMediaPause') {
        LogService.instance.info('PLAYER', 'Headset / Media Pause event received');
        await pause();
      } else if (call.method == 'onMediaNext') {
        LogService.instance.info('PLAYER', 'Headset / Media Next event received');
        onMediaNext?.call();
      } else if (call.method == 'onMediaPrevious') {
        LogService.instance.info('PLAYER', 'Headset / Media Previous event received');
        onMediaPrevious?.call();
      }
    });

    _subs.add(player.stream.playing.listen((isPlaying) {
      if (Platform.isAndroid) {
        _audioChannel.invokeMethod('updatePlaybackState', {'isPlaying': isPlaying});
      }
    }));

    _subs.add(player.stream.error.listen((error) {
      if (error.trim().isNotEmpty) {
        _recordTrace('MPV_ERROR: $error', level: 'ERROR');
      }
    }));
  }

  void _attachTelemetryListeners() {
    _subs.add(player.stream.log.listen((log) {
      final txt = log.text.trim();
      if (txt.isEmpty) return;
      final prefix = log.prefix;
      final lvl = log.level.toUpperCase();
      // Filter noisy per-packet timing lines while keeping all decoder/vo/surface/ffmpeg logs
      if (lvl == 'TRACE' || txt.contains('A-V:') || txt.contains('status line')) return;
      if (txt.contains('probed stream') && txt.contains('failed') ||
          txt.contains('Could not find codec parameters')) {
        sawMpegTsProbeFailure = true;
      }
      _recordTrace('MPV[$prefix/$lvl] $txt');
    }));

    _subs.add(player.stream.tracks.listen((tracks) {
      final vTracks = tracks.video
          .where((v) => v.id != 'auto' && v.id != 'no')
          .map((v) => 'id=${v.id} codec=${v.codec} dec=${v.decoder} ${v.w}x${v.h}@${v.fps}fps')
          .join('; ');
      final aTracks = tracks.audio
          .where((a) => a.id != 'auto' && a.id != 'no')
          .map((a) => 'id=${a.id} codec=${a.codec} ch=${a.channels} rate=${a.samplerate}')
          .join('; ');
      _recordTrace('Tracks: video=[$vTracks] audio=[$aTracks]');
    }));

    _subs.add(player.stream.videoParams.listen((p) {
      _recordTrace(
        'VideoParams: w=${p.w} h=${p.h} dw=${p.dw} dh=${p.dh} '
        'pixfmt=${p.pixelformat} hwPixfmt=${p.hwPixelformat} '
        'matrix=${p.colormatrix} primaries=${p.primaries} gamma=${p.gamma} rot=${p.rotate}',
      );
    }));

    _controllerNotifierListener = () {
      final plat = controller.notifier.value;
      if (plat == null || identical(plat, _attachedPlatformController)) return;
      _attachedPlatformController = plat;
      _recordTrace('PlatformVideoController attached: ${plat.runtimeType}');

      _texIdListener = () => _recordTrace('Surface texture id -> ${plat.id.value}');
      _rectListener = () => _recordTrace('Surface rect -> ${plat.rect.value}');
      plat.id.addListener(_texIdListener!);
      plat.rect.addListener(_rectListener!);

      try {
        final dynamic dynPlat = plat;
        final widNotifier = dynPlat.wid;
        if (widNotifier is ValueNotifier<int?>) {
          _widListener = () => _recordTrace('Android Surface wid -> ${widNotifier.value}');
          widNotifier.addListener(_widListener!);
          _recordTrace('Initial Surface wid=${widNotifier.value} id=${plat.id.value} rect=${plat.rect.value}');
        }
      } catch (_) {}
    };
    controller.notifier.addListener(_controllerNotifierListener!);
    if (controller.notifier.value != null) {
      _controllerNotifierListener!();
    }
  }

  Future<String> _safeGetProp(String key) async {
    try {
      final dynamic native = player.platform;
      if (native == null) return '<no-platform>';
      final val = await native.getProperty(key, waitForInitialization: false);
      return val?.toString() ?? '<null>';
    } catch (e) {
      return '<err: $e>';
    }
  }

  /// Generates a complete diagnostic snapshot + libmpv trace for troubleshooting.
  Future<String> buildDiagnosticReport({
    required String title,
    required String uri,
  }) async {
    final buf = StringBuffer();
    buf.writeln('=== AeroFiles Video Playback Diagnostic Report ===');
    buf.writeln('Generated: ${DateTime.now().toIso8601String()}');
    buf.writeln('OS: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}');
    buf.writeln('Title: $title');
    buf.writeln('URI: $uri');
    if (uri.startsWith('/')) {
      try {
        final f = File(uri);
        buf.writeln('LocalFile: exists=${f.existsSync()} size=${f.existsSync() ? f.lengthSync() : -1}');
      } catch (e) {
        buf.writeln('LocalFile check err: $e');
      }
    }

    final st = player.state;
    buf.writeln('DecoderMode: ${decoderMode.value.shortLabel} (${decoderMode.value.mpvHwdec})');
    buf.writeln('PlayerState: playing=${st.playing} buffering=${st.buffering} completed=${st.completed}');
    buf.writeln('Position: ${st.position} / ${st.duration}');
    buf.writeln('StateDims: ${st.width}x${st.height} volume=${st.volume} rate=${st.rate}');
    buf.writeln('SelectedTracks: video=${st.track.video.id}(${st.track.video.codec}) audio=${st.track.audio.id}(${st.track.audio.codec})');
    buf.writeln('Surface: id=${controller.id.value} rect=${controller.rect.value} platform=${controller.notifier.value?.runtimeType} completed=${controller.platform.isCompleted}');
    if (_lastInspection != null) {
      buf.writeln('ContainerProbe: ${_lastInspection!.summaryLine}');
    }
    buf.writeln('TsRepairProxy: active=${_tsProxy?.url != null} usedForCurrent=$usedTsRepairProxy sawProbeFail=$sawMpegTsProbeFailure');

    const propKeys = [
      'vo',
      'vo-configured',
      'vid',
      'hwdec',
      'hwdec-current',
      'video-codec',
      'video-format',
      'video-out-params',
      'audio-codec-name',
      'ao-current',
      'estimated-vf-fps',
      'decoder-frame-drop-count',
      'frame-drop-count',
      'wid',
      'android-surface-size',
      'gpu-context',
      'opengl-es',
      'fbo-format',
      'vd-lavc-dr',
      'vf',
    ];
    buf.writeln('\n--- Live libmpv Properties ---');
    for (final k in propKeys) {
      buf.writeln('$k = ${await _safeGetProp(k)}');
    }

    buf.writeln('\n--- Playback Session Trace (${playerSessionLogs.length} lines) ---');
    for (final line in playerSessionLogs) {
      buf.writeln(line);
    }
    final persisted = LogService.instance.playbackTrace;
    if (persisted.isNotEmpty) {
      final tail = persisted.length > 150
          ? persisted.sublist(persisted.length - 150)
          : persisted;
      buf.writeln('\n--- Persisted App Playback Trace (${tail.length}/${persisted.length} lines) ---');
      for (final line in tail) {
        buf.writeln(line);
      }
    }
    return buf.toString();
  }

  Future<void> _configureEngineProperties() async {
    try {
      final dynamic native = player.platform;
      if (native == null) return;
      await native.waitForPlayerInitialization;
      await native.waitForVideoControllerInitializationIfAttached;

      final mode = decoderMode.value;
      final props = <String, String>{
        'hwdec': mode.mpvHwdec,
        'hwdec-codecs': 'all',
        'vd-lavc-threads': mode == VideoDecoderMode.sw ? '6' : '4',
        // Direct rendering into OpenGL ES PBOs breaks video output (black frames) on Android vo=gpu
        'vd-lavc-dr': 'no',
        'fbo-format': 'rgba8',
        'vf': mode == VideoDecoderMode.sw ? 'format=yuv420p' : '',
        'vid': 'auto',
        'volume-max': '200',
        if (Platform.isAndroid) 'ao': 'audiotrack,opensles',
        'audio-channels': 'stereo',
        'demuxer-lavf-analyzeduration': '8.0',
        'demuxer-lavf-probesize': '16777216',
        'demuxer-lavf-buffersize': '8388608',
        'demuxer-lavf-o': 'scan_all_pmts=1,correct_ts_overflow=1',
        'force-seekable': 'yes',
        'hr-seek': 'default',
        'sub-auto': 'fuzzy',
        'subs-fallback': 'yes',
      };

      for (final entry in props.entries) {
        await native.setProperty(entry.key, entry.value, waitForInitialization: false);
      }
      _recordTrace('Configured mpv props: hwdec=${mode.mpvHwdec}, fbo=rgba8, dr=no, vf=${props['vf']}');
    } catch (e) {
      _recordTrace('Could not apply all mpv properties: $e', level: 'WARN');
    }
  }

  /// Dynamically switches between `HW+`, `HW`, and `SW` decoder modes.
  Future<void> setDecoderMode(VideoDecoderMode mode, {bool byUser = false}) async {
    if (byUser) userSelectedDecoder = true;
    decoderMode.value = mode;
    try {
      await _configFuture;
      final dynamic native = player.platform;
      if (native != null) {
        // Clear/apply vf BEFORE changing hwdec so format=yuv420p never breaks mediacodec surface init
        await native.setProperty(
          'vf',
          mode == VideoDecoderMode.sw ? 'format=yuv420p' : '',
          waitForInitialization: false,
        );
        await native.setProperty(
          'vd-lavc-threads',
          mode == VideoDecoderMode.sw ? '6' : '4',
          waitForInitialization: false,
        );
        await native.setProperty('hwdec', mode.mpvHwdec, waitForInitialization: false);
        await native.setProperty('vid', 'auto', waitForInitialization: false);
      }
      _recordTrace('Decoder switched to ${mode.shortLabel} (${mode.mpvHwdec}) byUser=$byUser');
    } catch (e) {
      LogService.instance.warn('PLAYER', 'Error switching decoder mode: $e');
    }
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
      await _configFuture;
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
          // Disguised/broken-PMT HLS TS files often stall h264_mediacodec after ~2s;
          // proactively use multi-threaded FFmpeg SW decode unless explicitly overridden.
          if (allowAutoSw && !userSelectedDecoder && decoderMode.value != VideoDecoderMode.sw) {
            _recordTrace('Auto-selecting SW decoder for repaired downloader MPEG-TS stream');
            await setDecoderMode(VideoDecoderMode.sw);
          }
        } else if (uri.startsWith('/') &&
            (uri.contains('#') || uri.contains('?'))) {
          effectiveUri = Uri.file(uri).toString();
        }
      } else {
        _lastInspection = null;
      }

      _recordTrace('media_kit opening (${decoderMode.value.shortLabel}) uri: $effectiveUri');
      if (autoPlay) {
        await requestAudioFocus();
      }
      await player.open(
        Media(effectiveUri),
        play: autoPlay,
      );
    } catch (e, st) {
      _recordTrace('Error opening media "$uri": $e', level: 'ERROR');
      LogService.instance.error('PLAYER', 'Error opening media "$uri": $e', e, st);
    }
  }

  Future<void> logPlaybackHealthSnapshot(String tag) async {
    try {
      final st = player.state;
      final fps = await _safeGetProp('estimated-vf-fps');
      final decDrops = await _safeGetProp('decoder-frame-drop-count');
      final voDrops = await _safeGetProp('frame-drop-count');
      final hw = await _safeGetProp('hwdec-current');
      _recordTrace(
        'Health[$tag]: mode=${decoderMode.value.shortLabel} hw=$hw '
        'pos=${st.position.inMilliseconds}ms playing=${st.playing} '
        'dims=${st.width}x${st.height} fps=$fps decDrops=$decDrops voDrops=$voDrops',
      );
    } catch (_) {}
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

  /// Sets volume (`0.0..100.0` hardware OS stream, plus `100.0..200.0` software boost).
  Future<void> setVolume(double volume) async {
    final clamped = volume.clamp(0.0, 200.0);
    if (Platform.isAndroid) {
      try {
        await _audioChannel.invokeMethod('setMediaVolume', {
          'percent': clamped.clamp(0.0, 100.0),
        });
      } catch (_) {}
      final mpvVol = clamped <= 0.0
          ? 0.0
          : (clamped <= 100.0 ? 100.0 : clamped);
      return player.setVolume(mpvVol);
    }
    return player.setVolume(clamped);
  }

  Future<void> setRate(double rate) {
    return player.setRate(rate.clamp(0.25, 3.0));
  }

  Future<void> setAudioTrack(AudioTrack track) {
    return player.setAudioTrack(track);
  }

  Future<void> setSubtitleTrack(SubtitleTrack track) {
    return player.setSubtitleTrack(track);
  }

  void dispose() {
    if (!_isDisposed) {
      _isDisposed = true;
      for (final s in _subs) {
        s.cancel();
      }
      _subs.clear();
      if (_controllerNotifierListener != null) {
        controller.notifier.removeListener(_controllerNotifierListener!);
      }
      if (_attachedPlatformController != null) {
        if (_texIdListener != null) {
          _attachedPlatformController.id.removeListener(_texIdListener!);
        }
        if (_rectListener != null) {
          _attachedPlatformController.rect.removeListener(_rectListener!);
        }
        try {
          if (_widListener != null && _attachedPlatformController.wid is ValueNotifier<int?>) {
            (_attachedPlatformController.wid as ValueNotifier<int?>).removeListener(_widListener!);
          }
        } catch (_) {}
      }
      decoderMode.dispose();
      abandonAudioFocus();
      _tsProxy?.stop();
      _tsProxy = null;
      player.dispose();
    }
  }
}

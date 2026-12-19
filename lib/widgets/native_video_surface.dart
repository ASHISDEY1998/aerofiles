import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../services/log_service.dart';
import '../services/media/media_player_service.dart';
import '../services/settings_service.dart';

/// MX Player style video output: libmpv renders into a native Android `SurfaceView` placed behind
/// the (transparent) FlutterView by the vendored media_kit_video `NativeVideoLayer`. This widget
/// paints nothing; it only tells the native layer where the video rectangle is (fit / zoom / pan).
///
/// Bypasses Flutter's external-texture compositing completely, which blacked out the whole player
/// on the Adreno 650 / HyperOS tablet.
class NativeVideoSurface extends StatefulWidget {
  const NativeVideoSurface({
    super.key,
    required this.controller,
    required this.fit,
    required this.scale,
    required this.pan,
    this.keepAttached,
  });

  /// True when the video moves on to another surface widget (the mini player): no detach.
  final bool Function()? keepAttached;

  final VideoController controller;
  final BoxFit fit;
  final double scale;
  final Offset pan;

  @override
  State<NativeVideoSurface> createState() => _NativeVideoSurfaceState();
}

class _NativeVideoSurfaceState extends State<NativeVideoSurface> with WidgetsBindingObserver {
  static const _channel = MethodChannel('com.alexmercerind/media_kit_video');

  StreamSubscription<VideoParams>? _paramsSub;
  int _videoW = 0;
  int _videoH = 0;
  int? _handle;
  bool _attached = false;
  bool _disposed = false;
  List<int>? _lastRect;

  Player get _player => widget.controller.player;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _readParams(_player.state.videoParams);
    _paramsSub = _player.stream.videoParams.listen((p) {
      if (_readParams(p) && mounted) setState(() {});
    });
    _playingSub = _player.stream.playing.listen(_followPlaying);
    if (_player.state.playing) _followPlaying(true);
    _attach();
  }

  bool _readParams(VideoParams p) {
    final rotated = p.rotate == 90 || p.rotate == 270;
    final w = (rotated ? p.dh : p.dw) ?? 0;
    final h = (rotated ? p.dw : p.dh) ?? 0;
    if (w <= 0 || h <= 0 || (w == _videoW && h == _videoH)) return false;
    _videoW = w;
    _videoH = h;
    return true;
  }

  Future<void> _attach() async {
    try {
      // VideoOutput for this player handle exists once the platform controller is created.
      if (widget.controller.notifier.value == null) {
        final ready = Completer<void>();
        void listener() {
          if (widget.controller.notifier.value != null && !ready.isCompleted) ready.complete();
        }

        widget.controller.notifier.addListener(listener);
        await ready.future.timeout(const Duration(seconds: 10), onTimeout: () {});
        widget.controller.notifier.removeListener(listener);
      }
      final handle = await _player.handle;
      if (_disposed) return;
      _handle = handle;
      final ok = await _channel.invokeMethod<bool>('NativeVideoLayer.Attach', {'handle': handle.toString()});
      _attached = ok == true;
      LogService.instance.info('PLAYER', 'Native video layer attach handle=$handle ok=$_attached');
      _lastRect = null;
      if (mounted) setState(() {});
    } catch (e, st) {
      LogService.instance.error('PLAYER', 'Native video layer attach failed', e, st);
    }
  }

  static const _storage = MethodChannel('com.aerofiles.app/storage');

  /// The player whose sound plays on in the background, with its video off.
  static Player? _inBackground;

  /// The playback service runs. Android only lets it start while the app is in front, so it
  /// starts when a video plays with Background Play on, not when the app leaves.
  static bool _serviceOn = false;
  StreamSubscription<bool>? _playingSub;

  void _followPlaying(bool playing) {
    final front = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (playing && SettingsService.instance.backgroundPlay && front) {
      _setService(true);
    } else if (!playing && _inBackground == null) {
      _setService(false);
    }
  }

  void _setService(bool on) {
    if (on == _serviceOn) return;
    _serviceOn = on;
    _storage
        .invokeMethod('backgroundPlay', {'on': on, if (on) 'title': _title})
        .catchError((_) => null);
  }

  /// Background Play: on, and not the PiP window just closed by the user.
  static bool get _keepPlaying {
    if (!SettingsService.instance.backgroundPlay || MediaPlayerService.inPip.value) return false;
    final closed = MediaPlayerService.pipClosedAt;
    return closed == null || DateTime.now().difference(closed) > const Duration(seconds: 2);
  }

  Future<void> _setVideo(bool on) async {
    try {
      final dynamic native = _player.platform;
      await native?.setProperty('vid', on ? 'auto' : 'no', waitForInitialization: false);
    } catch (_) {}
  }

  String get _title {
    final uri = _player.state.playlist.medias.isEmpty ? '' : _player.state.playlist.medias.first.uri;
    try {
      return Uri.decodeComponent(uri.split('/').last.split('?').first);
    } catch (_) {
      return 'AeroFiles';
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && _player.state.playing) {
      if (_keepPlaying) {
        if (_inBackground == null) {
          _inBackground = _player;
          LogService.instance.info('PLAYER', 'App backgrounded -> Background Play, sound only');
          _setVideo(false);
          _setService(true); // Started already while playing; a late start may be refused
        }
        return;
      }
      LogService.instance.info('PLAYER', 'App backgrounded -> pausing playback');
      _player.pause();
      _setService(false);
    } else if (state == AppLifecycleState.resumed && identical(_inBackground, _player)) {
      _endBackground();
      // The picture again, at the point the sound reached
      _setVideo(true).then((_) => _player.seek(_player.state.position)).catchError((_) {});
    }
  }

  void _endBackground() {
    _inBackground = null;
    if (!_player.state.playing || !SettingsService.instance.backgroundPlay) _setService(false);
  }

  void _pushRect() {
    if (!_attached || _disposed || !mounted) return;
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final size = box.size;
    // Until both the layout and the video size are known the native layer centers the video itself.
    if (size.width <= 0 || size.height <= 0 || _videoW <= 0 || _videoH <= 0) return;
    final origin = box.localToGlobal(Offset.zero);
    final dpr = View.of(context).devicePixelRatio;

    final vw = _videoW.toDouble();
    final vh = _videoH.toDouble();
    double w;
    double h;
    switch (widget.fit) {
      case BoxFit.cover:
        final s = math.max(size.width / vw, size.height / vh);
        w = vw * s;
        h = vh * s;
      case BoxFit.fill:
        w = size.width;
        h = size.height;
      default:
        final s = math.min(size.width / vw, size.height / vh);
        w = vw * s;
        h = vh * s;
    }
    // Same math as Transform(alignment: center, translate(pan)..scale(scale)).
    final center = Offset(size.width / 2, size.height / 2);
    final left = center.dx + widget.pan.dx - (w / 2) * widget.scale;
    final top = center.dy + widget.pan.dy - (h / 2) * widget.scale;
    final raw = [
      (origin.dx + left) * dpr,
      (origin.dy + top) * dpr,
      w * widget.scale * dpr,
      h * widget.scale * dpr,
    ];
    if (raw.any((v) => !v.isFinite)) {
      LogService.instance.warn('PLAYER', 'Native video rect skipped (non-finite): $raw size=$size video=${_videoW}x$_videoH');
      return;
    }
    final rect = raw.map((v) => v.round()).toList();
    if (_lastRect != null &&
        _lastRect![0] == rect[0] &&
        _lastRect![1] == rect[1] &&
        _lastRect![2] == rect[2] &&
        _lastRect![3] == rect[3]) {
      return;
    }
    _lastRect = rect;
    _channel.invokeMethod('NativeVideoLayer.SetRect', {
      'left': rect[0],
      'top': rect[1],
      'width': rect[2],
      'height': rect[3],
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _pushRect());
        return const SizedBox.expand();
      },
    );
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _paramsSub?.cancel();
    _playingSub?.cancel();
    if (widget.keepAttached?.call() != true) {
      if (identical(_inBackground, _player)) _inBackground = null;
      _setService(false);
    }
    if (_handle != null && widget.keepAttached?.call() != true) {
      _channel.invokeMethod('NativeVideoLayer.Detach', {'handle': _handle.toString()});
      LogService.instance.info('PLAYER', 'Native video layer detached handle=$_handle');
    }
    super.dispose();
  }
}

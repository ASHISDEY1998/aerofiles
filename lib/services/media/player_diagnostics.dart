import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../log_service.dart';
import 'media_player_service.dart';

/// Player-screen diagnostics written into the unified LogService file (tag `PLAYERDIAG`).
///
/// Every second a heartbeat line shows whether Dart is alive (the line itself), how many frames
/// Flutter rasterized since the previous heartbeat, worst build/raster time, the controls state and
/// the player state. If touches arrive or the controls state changes but no frame is rasterized, a
/// `RENDER STALL` warning is logged — that separates "Flutter stopped drawing" from "Flutter drew
/// but the screen shows black" from "taps are not reaching the player".
class PlayerDiagnostics with WidgetsBindingObserver {
  PlayerDiagnostics({
    required this.service,
    required this.uiState,
  });

  final MediaPlayerService service;

  /// Returns a short description of the player screen's UI state (controls, gestures, etc.).
  final String Function() uiState;

  static const _tag = 'PLAYERDIAG';

  Timer? _heartbeat;
  int _tick = 0;
  int _framesSinceBeat = 0;
  int _totalFrames = 0;
  int _maxBuildUs = 0;
  int _maxRasterUs = 0;
  DateTime? _lastFrameAt;
  int _pointerDownsSinceFrame = 0;
  int _totalPointerDowns = 0;
  String? _lastUiState;
  bool _uiChangedSinceFrame = false;
  int _stalledBeats = 0;
  bool _snapshotInFlight = false;
  final List<StreamSubscription> _subs = [];

  void start(String title, String uri) {
    if (!LogService.instance.isLoggingEnabled) return;
    WidgetsBinding.instance.addObserver(this);
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    _logSessionHeader(title, uri);

    final player = service.player;
    _subs.addAll([
      player.stream.playing.listen((v) => _log('stream.playing=$v')),
      player.stream.buffering.listen((v) => _log('stream.buffering=$v')),
      player.stream.completed.listen((v) => _log('stream.completed=$v')),
      player.stream.width.listen((v) => _log('stream.width=$v')),
      player.stream.height.listen((v) => _log('stream.height=$v')),
      player.stream.duration.listen((v) => _log('stream.duration=${v.inMilliseconds}ms')),
    ]);

    _heartbeat = Timer.periodic(const Duration(seconds: 1), (_) => _beat());
  }

  Future<void> _logSessionHeader(String title, String uri) async {
    try {
      final info = await PackageInfo.fromPlatform();
      final view = ui.PlatformDispatcher.instance.implicitView;
      String fileInfo = '';
      if (uri.startsWith('/')) {
        final f = File(uri);
        final exists = f.existsSync();
        fileInfo = ' exists=$exists size=${exists ? f.lengthSync() : -1}B';
      }
      _log(
        'SESSION app=${info.version}+${info.buildNumber} os="${Platform.operatingSystemVersion}" '
        'view=${_size(view?.physicalSize)} dpr=${view?.devicePixelRatio} '
        'mode=${service.decoderMode.value.shortLabel} title="$title" uri=$uri$fileInfo',
      );
    } catch (e) {
      _log('SESSION header failed: $e', level: 'WARN');
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    for (final t in timings) {
      _framesSinceBeat++;
      _totalFrames++;
      final build = t.buildDuration.inMicroseconds;
      final raster = t.rasterDuration.inMicroseconds;
      if (build > _maxBuildUs) _maxBuildUs = build;
      if (raster > _maxRasterUs) _maxRasterUs = raster;
    }
    if (timings.isNotEmpty) {
      _lastFrameAt = DateTime.now();
      _pointerDownsSinceFrame = 0;
      _uiChangedSinceFrame = false;
    }
  }

  /// Call from a root `Listener.onPointerDown` on the player screen.
  void onPointerDown(PointerDownEvent e) {
    if (_heartbeat == null) return;
    _totalPointerDowns++;
    _pointerDownsSinceFrame++;
    _log('touch#$_totalPointerDowns down ptr=${e.pointer} at=(${e.position.dx.toStringAsFixed(0)},'
        '${e.position.dy.toStringAsFixed(0)}) kind=${e.kind.name} ui[${uiState()}]');
  }

  /// Call from a root `Listener.onPointerUp` on the player screen.
  void onPointerUp(PointerUpEvent e) {
    if (_heartbeat == null) return;
    _log('touch up ptr=${e.pointer} ui[${uiState()}]');
  }

  void _beat() {
    _tick++;
    final st = service.player.state;
    final ui = uiState();
    if (_lastUiState != null && ui != _lastUiState) {
      _uiChangedSinceFrame = true;
    }
    _lastUiState = ui;

    final sinceFrameMs =
        _lastFrameAt == null ? -1 : DateTime.now().difference(_lastFrameAt!).inMilliseconds;
    _log(
      'HB#$_tick frames=$_framesSinceBeat total=$_totalFrames '
      'maxBuild=${(_maxBuildUs / 1000).toStringAsFixed(1)}ms maxRaster=${(_maxRasterUs / 1000).toStringAsFixed(1)}ms '
      'sinceLastFrame=${sinceFrameMs}ms | playing=${st.playing} buffering=${st.buffering} '
      'pos=${st.position.inMilliseconds}ms dur=${st.duration.inMilliseconds}ms dims=${st.width}x${st.height} '
      'tex=${service.controller.id.value} | ui[$ui]',
    );

    final pendingInput = _pointerDownsSinceFrame > 0 || _uiChangedSinceFrame;
    if (_framesSinceBeat == 0 && pendingInput) {
      _stalledBeats++;
      if (_stalledBeats >= 2) {
        _log(
          'RENDER STALL: no Flutter frame for ${sinceFrameMs}ms although '
          '$_pointerDownsSinceFrame touch(es) / UI change are waiting to be drawn',
          level: 'ERROR',
        );
        _snapshot('stall');
      }
    } else {
      _stalledBeats = 0;
    }

    _framesSinceBeat = 0;
    _maxBuildUs = 0;
    _maxRasterUs = 0;

    if (_tick == 2 || _tick % 5 == 0) {
      _snapshot('t${_tick}s');
    }
  }

  Future<void> _snapshot(String label) async {
    if (_snapshotInFlight) return;
    _snapshotInFlight = true;
    try {
      final snap = await service.engineDiagnosticsSnapshot();
      _log('MPV[$label] $snap');
    } catch (e) {
      _log('MPV[$label] snapshot failed: $e', level: 'WARN');
    } finally {
      _snapshotInFlight = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _log('lifecycle=$state');
  }

  @override
  void didChangeMetrics() {
    final view = ui.PlatformDispatcher.instance.implicitView;
    _log('metrics changed: size=${_size(view?.physicalSize)} padTop=${view?.padding.top} padBottom=${view?.padding.bottom}');
  }

  static String _size(ui.Size? s) => s == null ? 'null' : '${s.width.toStringAsFixed(0)}x${s.height.toStringAsFixed(0)}';

  void stop(String reason) {
    if (_heartbeat == null) return;
    _log('END ($reason) totalFrames=$_totalFrames touches=$_totalPointerDowns');
    _heartbeat?.cancel();
    _heartbeat = null;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    SchedulerBinding.instance.removeTimingsCallback(_onTimings);
    WidgetsBinding.instance.removeObserver(this);
  }

  void _log(String message, {String level = 'INFO'}) {
    LogService.instance.log(_tag, message, level: level);
  }
}

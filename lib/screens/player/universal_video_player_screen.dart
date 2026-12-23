import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as p;
import '../../models/vfs_node.dart';
import '../../services/feedback_service.dart';
import '../../services/file_operation_service.dart';
import '../../services/log_service.dart';
import '../../services/media/media_player_service.dart';
import '../../services/settings_service.dart';
import 'mini_player.dart';
import '../../services/media/playback_history_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/remote_files.dart';
import '../common/save_to_server.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/player_gesture_layer.dart';
import '../../widgets/native_video_surface.dart';
import '../../widgets/delayed_spinner.dart';
import '../../services/media/swipe_seek_controller.dart';
import '../../services/media/player_diagnostics.dart';
import '../../widgets/file_prompts.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_selection_bar.dart';
import 'video_trim_screen.dart';
import '../../widgets/favorite_button.dart';

class UniversalVideoPlayerScreen extends StatefulWidget {
  final String title;
  final String playbackUri;
  final List<VfsNode>? playlist;
  final int initialIndex;
  final VfsProvider? vfs;

  /// The engine of a video coming back from the mini player: it plays on where it was.
  final MediaPlayerService? resumeService;

  const UniversalVideoPlayerScreen({
    super.key,
    required this.title,
    required this.playbackUri,
    this.playlist,
    this.initialIndex = 0,
    this.vfs,
    this.resumeService,
  });

  @override
  State<UniversalVideoPlayerScreen> createState() => _UniversalVideoPlayerScreenState();
}

enum _PlayerGestureMode {
  none,
  pinchZoom,
  panZoomed,
  seeking,
  brightness,
  volume,
}

class _UniversalVideoPlayerScreenState extends State<UniversalVideoPlayerScreen> {
  late final MediaPlayerService _mediaService;
  late final PlayerDiagnostics _diagnostics;
  late List<VfsNode> _playlist;
  late int _currentIndex;
  late String _currentTitle;
  late String _currentPlaybackUri;
  StreamSubscription? _completedSubscription;
  StreamSubscription? _positionSubscription;
  StreamSubscription? _videoParamsSubscription;
  StreamSubscription? _errorSubscription;
  StreamSubscription? _playingSubscription;
  bool _isSwitchingVideo = false;
  String? _playbackError;
  bool _hasDeletedAny = false;
  bool _hasModifiedAny = false;

  bool _showControls = true;

  /// The A-B repeat and frame step bar, opened from the More menu.
  bool _showPracticeBar = false;
  Timer? _hideTimer;
  double _playbackSpeed = 1.0;
  bool _isLandscape = true;

  // Video aspect ratio / fit mode (Fit, Fill/Zoom, Stretch)
  BoxFit _videoFit = BoxFit.contain;
  String _fitLabel = 'Fit to Screen';
  bool _showFitHudIndicator = false;
  Timer? _fitHudTimer;

  // Pinch-to-zoom & pan gestures
  double _scale = 1.0;
  double _baseScale = 1.0;
  Offset _panOffset = Offset.zero;
  Offset _startFocalPoint = Offset.zero;
  Offset _accumulatedDelta = Offset.zero;
  bool _showZoomHud = false;
  Timer? _zoomHudTimer;
  _PlayerGestureMode _gestureMode = _PlayerGestureMode.none;

  // Horizontal seek gestures (Smooth seeking without flooding mpv per drag frame)
  Duration _dragStartPosition = Duration.zero;
  // Notifier so a swipe repaints only the time pill and progress bar, not the whole screen
  final ValueNotifier<Duration> _swipeTarget = ValueNotifier(Duration.zero);
  late final SwipeSeekController _swipeSeek;
  final Stopwatch _swipeClock = Stopwatch();
  double _swipeSpeed = 0.0; // smoothed, in screen widths per second
  double? _scrubSeekMs;

  // Vertical swipe gestures (MX Player style: Left = Brightness, Right = Volume)
  double _brightness = 0.8; // 0.0 to 1.0 (real Android window brightness)
  double _volume = 100.0; // 0.0 to 200.0 (0..100 HW stream, 100..200 SW boost)
  double _volumeGestureStart = 100.0;
  bool _isAdjustingBrightness = false;
  bool _isAdjustingVolume = false;
  Timer? _hideVerticalHudTimer;

  // MX-style Decoder Modes & Auto-Fallback (HW+ -> SW)
  final Set<VideoDecoderMode> _triedModesForVideo = {};
  Timer? _decodeWatchdogTimer;
  bool _isFallbackSwitching = false;
  bool _hasRetriedTsRepair = false;

  // Playback Resume
  int _savedResumeSeconds = 0;
  bool _showResumeBanner = false;
  Timer? _resumeBannerTimer;
  Offset _resumeDragOffset = Offset.zero;

  // Quick Double-Tap Seek (±10s)
  bool _showLeftSeekRipple = false;
  bool _showRightSeekRipple = false;
  Timer? _seekRippleTimer;

  @override
  void initState() {
    super.initState();
    final resuming = widget.resumeService != null;
    // Another video, or music, replaces the one in the mini player
    if (!resuming) MiniPlayer.close();
    _mediaService = widget.resumeService ?? MediaPlayerService();
    _playlist = widget.playlist != null ? List<VfsNode>.from(widget.playlist!) : [];
    _currentIndex = widget.initialIndex;
    _currentTitle = widget.title;
    _currentPlaybackUri = widget.playbackUri;
    _swipeSeek = SwipeSeekController(
      previewSeek: _mediaService.previewSeek,
      commitSeek: _mediaService.seek,
      isSeeking: _mediaService.isSeeking,
      isPlaying: () => _mediaService.player.state.playing,
      pause: _mediaService.pause,
      play: () async {
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (!mounted || lifecycle == AppLifecycleState.paused || lifecycle == AppLifecycleState.hidden) {
          return;
        }
        await _mediaService.player.play();
      },
    );
    _diagnostics = PlayerDiagnostics(service: _mediaService, uiState: _describeUiState);
    _diagnostics.start(_currentTitle, _currentPlaybackUri);

    LogService.instance.info('PLAYER', 'Opening initial video: "$_currentTitle" uri: $_currentPlaybackUri (index: $_currentIndex)');
    _triedModesForVideo.clear();
    _initDeviceSliders();
    _startHideTimer();
    if (resuming) {
      // Already playing: only the screen is new
      final params = _mediaService.player.state.videoParams;
      final w = params.dw ?? params.w ?? 0;
      final h = params.dh ?? params.h ?? 0;
      _frameShown = true;
      if (w > 0 && h > 0) {
        _videoWidth = w;
        _videoHeight = h;
        _orientationSetFor = _currentIndex;
        if (w != h) WidgetsBinding.instance.addPostFrameCallback((_) => _lockOrientation(landscape: w > h));
      }
    } else {
      _checkSavedPlaybackPosition();
    }
    // Wait until the Video widget and Android SurfaceProducer mount before opening stream
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted || resuming) return;
      if (_showMissing(_playlist.isEmpty ? null : _playlist[_currentIndex], _currentPlaybackUri)) return;
      await _mediaService.openMedia(_currentPlaybackUri);
      if (mounted) {
        _startDecodeWatchdog();
      }
    });

    _errorSubscription = _mediaService.player.stream.error.listen((err) {
      if (!mounted || err.trim().isEmpty) return;
      if (!MediaPlayerService.isFatalVideoPlaybackError(err)) {
        LogService.instance.warn('PLAYER', 'Non-fatal stream warning for "$_currentTitle": $err');
        return;
      }
      LogService.instance.error('PLAYER', 'Playback error for "$_currentTitle": $err');
      if (!_attemptDecoderFallback(reason: err)) {
        setState(() {
          _playbackError = err;
          _showControls = true;
        });
      }
    });

    // Auto-pause when Bluetooth audio disconnects or call arrives (AudioFocus loss / Noisy)
    _mediaService.onAudioFocusInterrupted = () {
      _swipeSeek.dropResume();
      if (mounted) {
        setState(() {
          _showControls = true;
        });
        _showPlayerToast(
          'Playback paused (Call / Audio redirected)',
          tone: AeroToastTone.warning,
          icon: CupertinoIcons.phone_down_fill,
        );
      }
    };

    // Enable immersive sticky fullscreen
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);

    // Natural orientation - allow free sensor rotation without forced landscape default
    SystemChrome.setPreferredOrientations([]);

    // Adapt orientation automatically based on actual video aspect ratio
    _videoParamsSubscription = _mediaService.player.stream.videoParams.listen((params) {
      if (!mounted) return;
      final w = params.dw ?? params.w;
      final h = params.dh ?? params.h;
      if (w == null || h == null || w <= 0 || h <= 0) return;
      _videoWidth = w;
      _videoHeight = h;
      if (!_frameShown) setState(() => _frameShown = true);
      _updateAutoPip();
      // Each new video opens the way it was filmed, until the user turns the screen
      if (_orientationSetFor == _currentIndex) return;
      _orientationSetFor = _currentIndex;
      if (w == h) return; // Square: whichever way the phone is held
      _lockOrientation(landscape: w > h);
    });

    MediaPlayerService.inPip.addListener(_pipChanged);
    SettingsService.instance.addListener(_settingsChanged);

    // Support headphone & Bluetooth media next/prev buttons
    _mediaService.onMediaNext = () {
      if (mounted) {
        if (_hasNext) {
          _playVideoAtIndex(_currentIndex + 1);
        } else {
          final current = _mediaService.player.state.position;
          final total = _mediaService.player.state.duration;
          final target = current + const Duration(seconds: 10);
          _mediaService.seek(target < total ? target : total);
        }
      }
    };
    _mediaService.onMediaPrevious = () {
      if (mounted) {
        final current = _mediaService.player.state.position;
        if (current.inSeconds > 3) {
          _mediaService.seek(Duration.zero);
        } else if (_hasPrevious) {
          _playVideoAtIndex(_currentIndex - 1);
        } else {
          _mediaService.seek(Duration.zero);
        }
      }
    };

    // Initialize volume from player
    _volume = _mediaService.player.state.volume;

    // Periodically save playback position every 5s
    _positionSubscription = _mediaService.player.stream.position.listen((pos) {
      final total = _mediaService.player.state.duration;
      if (_gestureMode == _PlayerGestureMode.seeking) return;
      if (total.inSeconds > 0 && pos.inSeconds > 0 && pos.inSeconds % 5 == 0) {
        PlaybackHistoryService.instance.savePosition(_currentPlaybackUri, pos, total);
      }
    });

    // Auto-advance to next video when playback finishes
    _completedSubscription = _mediaService.player.stream.completed.listen((completed) {
      if (completed) {
        PlaybackHistoryService.instance.clearPosition(_currentPlaybackUri);
      }
      if (completed && mounted) _videoEnded();
    });

    // Keep controls visible while paused; auto-hide only while actively playing
    _playingSubscription = _mediaService.player.stream.playing.listen((isPlaying) {
      if (!mounted) return;
      _updateAutoPip();
      if (isPlaying) _cancelUpNext();
      if (isPlaying) {
        _startHideTimer();
      } else {
        _hideTimer?.cancel();
      }
    });
  }

  void _toggleVideoFit() {
    setState(() {
      _scale = 1.0;
      _panOffset = Offset.zero;
      if (_videoFit == BoxFit.contain) {
        _videoFit = BoxFit.cover;
        _fitLabel = 'Crop to Fill';
      } else if (_videoFit == BoxFit.cover) {
        _videoFit = BoxFit.fill;
        _fitLabel = 'Stretch';
      } else {
        _videoFit = BoxFit.contain;
        _fitLabel = 'Fit to Screen';
      }
      _showFitHudIndicator = true;
    });

    _fitHudTimer?.cancel();
    _fitHudTimer = Timer(const Duration(milliseconds: 1400), () {
      if (mounted) setState(() => _showFitHudIndicator = false);
    });
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    if (!_mediaService.player.state.playing || _playbackError != null) {
      return;
    }
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted &&
          _mediaService.player.state.playing &&
          _playbackError == null &&
          !_isAdjustingBrightness &&
          !_isAdjustingVolume) {
        if (_showControls) {
          LogService.instance.info('PLAYER', 'Controls auto-hidden at ${_mediaService.player.state.position.inMilliseconds}ms');
          setState(() => _showControls = false);
        }
      }
    });
  }

  String _describeUiState() =>
      'controls=$_showControls gesture=${_gestureMode.name} scale=${_scale.toStringAsFixed(2)} '
      'switching=$_isSwitchingVideo error=${_playbackError != null} landscape=$_isLandscape '
      'hideTimer=${_hideTimer?.isActive ?? false} mounted=$mounted';

  // Root-level tap safety net: a tap anywhere always brings hidden controls back, even if the
  // gesture layer below missed it (device log showed taps reaching the screen but never the layer).
  Offset? _rootDownPos;
  DateTime? _rootDownAt;
  int _tapsHandled = 0;
  int _tapsHandledAtDown = 0;

  void _onRootPointerDown(PointerDownEvent e) {
    _diagnostics.onPointerDown(e);
    _rootDownPos = e.position;
    _rootDownAt = DateTime.now();
    _tapsHandledAtDown = _tapsHandled;
  }

  void _onRootPointerUp(PointerUpEvent e) {
    _diagnostics.onPointerUp(e);
    final downPos = _rootDownPos;
    final downAt = _rootDownAt;
    _rootDownPos = null;
    if (downPos == null || downAt == null) return;
    final isTap = (e.position - downPos).distance < 24 &&
        DateTime.now().difference(downAt).inMilliseconds < 500;
    if (!isTap) return;
    // Runs after the gesture layer's microtask / tap recognizer for this same pointer-up.
    Timer(const Duration(milliseconds: 30), () {
      if (!mounted || _showControls || _tapsHandled != _tapsHandledAtDown) return;
      setState(() => _showControls = true);
      LogService.instance.info('PLAYER', 'Controls shown (root tap fallback)');
      _startHideTimer();
    });
  }

  void _toggleControls() {
    _tapsHandled++;
    setState(() {
      _showControls = !_showControls;
    });
    LogService.instance.info('PLAYER', 'Controls ${_showControls ? 'shown' : 'hidden'} (tap)');
    if (_showControls) {
      _startHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  /// False until this video reports its picture: until then the native surface may still
  /// hold the last frame of the video played before, so it is covered.
  bool _frameShown = false;

  /// The file is not there (moved or deleted): nothing to retry or decode.
  bool _missingFile = false;

  /// Shows "not found" for a file on this phone that is gone. True if it is.
  bool _showMissing(VfsNode? node, String uri) {
    final onPhone = !uri.contains('://') && (node == null || !node.isRemote);
    if (!onPhone || File(uri).existsSync()) return false;
    LogService.instance.warn('PLAYER', 'Video not found: $uri');
    _decodeWatchdogTimer?.cancel();
    _mediaService.stop();
    setState(() {
      _missingFile = true;
      _playbackError = 'This video is no longer here. It may have been moved or deleted.';
      _showControls = true;
    });
    return true;
  }

  /// Back keeps a playing video going in the small player above the app, as on YouTube.
  bool _minimized = false;

  bool get _canMinimize =>
      SettingsService.instance.miniPlayer &&
      !_missingFile &&
      _playbackError == null &&
      !_isSwitchingVideo &&
      _mediaService.player.state.playing &&
      _playlist.isNotEmpty;

  void _minimize() {
    _minimized = true;
    final session = MiniPlayerSession(
      service: _mediaService,
      playlist: List.of(_playlist),
      index: _currentIndex,
      vfs: widget.vfs,
      title: _currentTitle,
      uri: _currentPlaybackUri,
    );
    Navigator.pop(context, _hasDeletedAny || _hasModifiedAny);
    // Once the full screen player has gone, so the two never place the video at once
    Future<void>.delayed(const Duration(milliseconds: 380), () => MiniPlayer.show(session));
  }

  /// The video's size, for the PiP window's shape.
  int _videoWidth = 16;
  int _videoHeight = 9;

  /// The video the screen was last turned for automatically.
  int _orientationSetFor = -1;

  void _toggleOrientation() {
    // Go by how the screen is now, not by the video: the phone may be held either way
    final nowLandscape = MediaQuery.orientationOf(context) == Orientation.landscape;
    _lockOrientation(landscape: !nowLandscape);
  }

  void _lockOrientation({required bool landscape}) {
    setState(() => _isLandscape = landscape);
    if (_isLandscape) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
      ]);
    }
  }

  bool get _autoPlayNext => SettingsService.instance.autoPlayNext;

  void _settingsChanged() {
    if (!mounted) return;
    _updateAutoPip();
    setState(() {});
  }

  /// While a video plays and auto PiP is on, leaving the app shrinks it into PiP.
  bool _autoPipSent = false;

  void _updateAutoPip() {
    final on = SettingsService.instance.autoPip && _mediaService.player.state.playing && _playbackError == null;
    if (!on && !_autoPipSent) return;
    _autoPipSent = on;
    _storageChannel.invokeMethod('setAutoPip', {'enabled': on, 'width': _videoWidth, 'height': _videoHeight}).catchError((_) => null);
  }

  static const _storageChannel = MethodChannel('com.aerofiles.app/storage');

  void _pipChanged() {
    if (!mounted) return;
    if (MediaPlayerService.inPip.value) {
      _hideTimer?.cancel();
      setState(() => _showControls = false);
    } else {
      setState(() {});
    }
  }

  // --- Up next ---
  Timer? _upNextTimer;
  int _upNextSeconds = 0;
  bool get _showUpNext => _upNextSeconds > 0;
  static const _upNextCountdown = 5;

  void _videoEnded() {
    if (!_hasNext || !_autoPlayNext) return;
    // In PiP nobody can tap Cancel: go straight on, as YouTube does
    if (MediaPlayerService.inPip.value) {
      _playVideoAtIndex(_currentIndex + 1);
      return;
    }
    _upNextTimer?.cancel();
    setState(() => _upNextSeconds = _upNextCountdown);
    _upNextTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      if (!mounted) return t.cancel();
      if (_upNextSeconds <= 1) {
        t.cancel();
        setState(() => _upNextSeconds = 0);
        _playVideoAtIndex(_currentIndex + 1);
      } else {
        setState(() => _upNextSeconds--);
      }
    });
  }

  void _cancelUpNext() {
    _upNextTimer?.cancel();
    if (_upNextSeconds != 0) setState(() => _upNextSeconds = 0);
  }

  void _toggleAutoPlayNext() {
    final on = !_autoPlayNext;
    SettingsService.instance.setAutoPlayNext(on);
    if (!on) _cancelUpNext();
    _showPlayerToast(on ? 'Autoplay is on: the next video plays after this one' : 'Autoplay is off');
  }

  /// A small card in the bottom right corner, just above the progress bar, as on YouTube.
  static String _clock(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    final tenth = (d.inMilliseconds % 1000) ~/ 100;
    return '$m:${s.toString().padLeft(2, '0')}.$tenth';
  }

  Widget _buildPracticeBar() {
    final bottom = MediaQuery.paddingOf(context).bottom + 104 + (_showUpNext && _hasNext ? 112 : 0);
    Widget button({required Key key, required IconData icon, required String tooltip, required VoidCallback onTap}) =>
        IconButton(
          key: key,
          tooltip: tooltip,
          visualDensity: VisualDensity.compact,
          icon: Icon(icon, color: Colors.white, size: 22),
          onPressed: () {
            AppFeedback.vibrateSelect();
            onTap();
          },
        );
    return Positioned(
      left: 0,
      right: 0,
      bottom: bottom,
      child: Center(
        child: Container(
          key: const ValueKey('practice_bar'),
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
          decoration: BoxDecoration(
            color: const Color(0xEB1C1C1E),
            borderRadius: BorderRadius.circular(24),
            border: Border.all(color: Colors.white12, width: 0.5),
            boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 12)],
          ),
          child: ValueListenableBuilder<({Duration? a, Duration? b})>(
            valueListenable: _mediaService.abLoop,
            builder: (context, loop, _) {
              final label = loop.a == null
                  ? 'Set A'
                  : loop.b == null
                      ? 'A ${_clock(loop.a!)} · Set B'
                      : 'A–B ${_clock(loop.a!)}–${_clock(loop.b!)}';
              final looping = loop.a != null && loop.b != null;
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  button(
                    key: const ValueKey('frame_back'),
                    icon: CupertinoIcons.backward_end_alt,
                    tooltip: 'Previous Frame',
                    onTap: () => _mediaService.frameStep(back: true),
                  ),
                  TextButton(
                    key: const ValueKey('ab_loop'),
                    onPressed: () {
                      AppFeedback.vibrateSelect();
                      _mediaService.stepAbLoop();
                    },
                    style: TextButton.styleFrom(
                      foregroundColor: looping ? AppleColors.systemBlue : Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.repeat, size: 18, color: looping ? AppleColors.systemBlue : Colors.white),
                        const SizedBox(width: 6),
                        Text(
                          looping ? '$label  ✕' : label,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, decoration: TextDecoration.none),
                        ),
                      ],
                    ),
                  ),
                  button(
                    key: const ValueKey('frame_forward'),
                    icon: CupertinoIcons.forward_end_alt,
                    tooltip: 'Next Frame',
                    onTap: () => _mediaService.frameStep(),
                  ),
                  button(
                    key: const ValueKey('practice_close'),
                    icon: CupertinoIcons.xmark,
                    tooltip: 'Close',
                    onTap: () {
                      _mediaService.clearAbLoop();
                      setState(() => _showPracticeBar = false);
                    },
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildUpNext() {
    final next = _playlist[_currentIndex + 1];
    return Positioned(
      right: 16,
      bottom: MediaQuery.paddingOf(context).bottom + 104,
      child: Container(
        key: const ValueKey('up_next'),
        width: 248,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
        decoration: BoxDecoration(
          color: const Color(0xEB1C1C1E),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white12, width: 0.5),
          boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 12)],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Up next in $_upNextSeconds',
              style: const TextStyle(color: Colors.white60, fontSize: 12, decoration: TextDecoration.none),
            ),
            const SizedBox(height: 4),
            Text(
              next.name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 14,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.none,
              ),
            ),
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: 1 - (_upNextSeconds - 1) / _upNextCountdown,
                minHeight: 3,
                backgroundColor: Colors.white12,
                color: AppleColors.systemBlue,
              ),
            ),
            const SizedBox(height: 6),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
                  onPressed: _cancelUpNext,
                  child: const Text('Cancel', style: TextStyle(color: Colors.white70, fontSize: 13)),
                ),
                const SizedBox(width: 4),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppleColors.systemBlue,
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () {
                    _cancelUpNext();
                    _playVideoAtIndex(_currentIndex + 1);
                  },
                  icon: const Icon(CupertinoIcons.play_fill, size: 14),
                  label: const Text('Play now', style: TextStyle(fontSize: 13)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  bool get _hasNext =>
      _playlist.isNotEmpty && _currentIndex < _playlist.length - 1;

  bool get _hasPrevious =>
      _playlist.isNotEmpty && _currentIndex > 0;

  Future<void> _playVideoAtIndex(int index) async {
    if (_playlist.isEmpty || index < 0 || index >= _playlist.length) return;

    // Save position of current video before switching
    PlaybackHistoryService.instance.savePosition(
      _currentPlaybackUri,
      _mediaService.player.state.position,
      _mediaService.player.state.duration,
    );

    _swipeSeek.cancel();
    _upNextTimer?.cancel();
    _upNextSeconds = 0;
    final node = _playlist[index];
    setState(() {
      _currentIndex = index;
      _currentTitle = node.name;
      _isSwitchingVideo = true;
      _playbackError = null;
      _missingFile = false;
      _frameShown = false;
      _showResumeBanner = false;
      _triedModesForVideo.clear();
      _hasRetriedTsRepair = false;
      _scrubSeekMs = null;
      _mediaService.userSelectedDecoder = false;
      _scale = 1.0;
      _panOffset = Offset.zero;
    });

    try {
      String uri = node.path;
      if (widget.vfs != null) {
        uri = await widget.vfs!.getPlaybackUri(node.path);
      }
      _currentPlaybackUri = uri;
      LogService.instance.info('PLAYER', 'Switching video index $index: "${node.name}" uri: $uri');
      if (_showMissing(node, uri)) return;
      await _mediaService.openMedia(uri);
      _startDecodeWatchdog();
      _checkSavedPlaybackPosition();
    } catch (e, st) {
      LogService.instance.error('PLAYER', 'Error playing video at index $index: $e', e, st);
      debugPrint('Error playing video at index $index: $e');
    } finally {
      if (mounted) {
        setState(() {
          _isSwitchingVideo = false;
        });
        _startHideTimer();
      }
    }
  }

  // Unified gestures: Pinch-to-zoom (2 fingers), Pan when zoomed, Horizontal seek, Left vertical brightness, Right vertical volume
  void _onScaleStart(ScaleStartDetails details) {
    _hideTimer?.cancel();
    _zoomHudTimer?.cancel();
    _hideVerticalHudTimer?.cancel();

    _startFocalPoint = details.localFocalPoint;
    _accumulatedDelta = Offset.zero;
    _baseScale = _scale;
    _dragStartPosition = _mediaService.player.state.position;
    _volumeGestureStart = _volume;

    if (details.pointerCount >= 2) {
      _gestureMode = _PlayerGestureMode.pinchZoom;
      _isAdjustingBrightness = false;
      _isAdjustingVolume = false;
      _showZoomHud = true;
      setState(() {});
    } else {
      _gestureMode = _PlayerGestureMode.none;
    }
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    if (details.pointerCount >= 2) {
      // Two fingers: Pinch-to-zoom
      _gestureMode = _PlayerGestureMode.pinchZoom;
      _isAdjustingBrightness = false;
      _isAdjustingVolume = false;

      final targetScale = (_baseScale * details.scale).clamp(1.0, 5.0);
      final size = MediaQuery.of(context).size;
      final maxPanX = (size.width * (targetScale - 1.0)) / 2;
      final maxPanY = (size.height * (targetScale - 1.0)) / 2;

      Offset newPan = _panOffset + details.focalPointDelta;
      if (targetScale <= 1.0) {
        newPan = Offset.zero;
      } else {
        newPan = Offset(
          newPan.dx.clamp(-maxPanX, maxPanX),
          newPan.dy.clamp(-maxPanY, maxPanY),
        );
      }

      setState(() {
        _scale = targetScale;
        _panOffset = newPan;
        _showZoomHud = true;
      });
      return;
    }

    // Single finger:
    if (_scale > 1.05) {
      // When zoomed in, 1 finger pans around video frame
      _gestureMode = _PlayerGestureMode.panZoomed;
      final size = MediaQuery.of(context).size;
      final maxPanX = (size.width * (_scale - 1.0)) / 2;
      final maxPanY = (size.height * (_scale - 1.0)) / 2;
      final newPan = _panOffset + details.focalPointDelta;

      setState(() {
        _panOffset = Offset(
          newPan.dx.clamp(-maxPanX, maxPanX),
          newPan.dy.clamp(-maxPanY, maxPanY),
        );
      });
      return;
    }

    // Normal scale (<= 1.05): single-finger gestures (Seek, Brightness, Volume)
    if (_gestureMode == _PlayerGestureMode.none) {
      _accumulatedDelta += details.focalPointDelta;
      // 22px activation threshold prevents tablet finger-pad jitter from stealing screen taps
      if (_accumulatedDelta.distance < 22.0) return;

      if (_accumulatedDelta.dx.abs() > _accumulatedDelta.dy.abs()) {
        _gestureMode = _PlayerGestureMode.seeking;
        // A swipe right after another continues from its target, not from a half-finished seek
        _dragStartPosition = _scrubSeekMs != null
            ? Duration(milliseconds: _scrubSeekMs!.round())
            : _mediaService.player.state.position;
        _swipeTarget.value = _dragStartPosition;
        _swipeSpeed = 0.0;
        _swipeClock
          ..reset()
          ..start();
        _swipeSeek.begin(livePreview: _mediaService.supportsLivePreview);
        setState(() => _scrubSeekMs = null);
      } else {
        final screenWidth = MediaQuery.of(context).size.width;
        if (_startFocalPoint.dx < screenWidth * 0.5) {
          _gestureMode = _PlayerGestureMode.brightness;
          _isAdjustingBrightness = true;
          _isAdjustingVolume = false;
        } else {
          _gestureMode = _PlayerGestureMode.volume;
          _volumeGestureStart = _volume;
          _isAdjustingVolume = true;
          _isAdjustingBrightness = false;
        }
        setState(() {});
      }
    }

    if (_gestureMode == _PlayerGestureMode.seeking) {
      final width = MediaQuery.of(context).size.width;
      final dx = details.focalPointDelta.dx;
      final elapsedSec = _swipeClock.elapsedMicroseconds / 1e6;
      _swipeClock.reset();
      if (elapsedSec > 0.001 && width > 0) {
        _swipeSpeed = _swipeSpeed * 0.7 + (dx.abs() / width / elapsedSec) * 0.3;
      }
      final total = _mediaService.player.state.duration;
      // Unknown length (live stream): nothing to seek within
      if (total <= Duration.zero) return;
      _swipeTarget.value = SwipeSeekController.clampTarget(
        _swipeTarget.value +
            SwipeSeekController.offsetFor(dx: dx, width: width, speed: _swipeSpeed, total: total),
        total,
      );
      _swipeSeek.update(_swipeTarget.value);
    } else if (_gestureMode == _PlayerGestureMode.brightness) {
      final screenHeight = MediaQuery.of(context).size.height;
      // 42% of vertical screen height sweeps full 0..100% cleanly on phones & tablets
      final deltaFraction = -details.focalPointDelta.dy / (screenHeight * 0.42);
      final newBrightness = (_brightness + deltaFraction).clamp(0.0, 1.0);
      setState(() {
        _brightness = newBrightness;
      });
      _mediaService.setSystemBrightness(newBrightness);
    } else if (_gestureMode == _PlayerGestureMode.volume) {
      final screenHeight = MediaQuery.of(context).size.height;
      final deltaFraction = -details.focalPointDelta.dy / (screenHeight * 0.42);
      final canBoost = _mediaService.decoderMode.value != VideoDecoderMode.hw;
      // Stop cleanly at 100% on upward swipes from <99%; start a new upward drag from >=99% for 200% boost
      final maxCap = (canBoost && _volumeGestureStart >= 99.0) ? 200.0 : 100.0;
      final newVolume = (_volume + (deltaFraction * 100.0)).clamp(0.0, maxCap);
      setState(() {
        _volume = newVolume;
      });
      _mediaService.setVolume(newVolume);
    }
  }

  Future<void> _finishSwipeSeek() async {
    final targetMs = _swipeTarget.value.inMilliseconds.toDouble();
    // Hold the progress bar on the target until the accurate seek lands
    setState(() => _scrubSeekMs = targetMs);
    final settled = await _swipeSeek.end(_swipeTarget.value);
    if (settled && mounted && _scrubSeekMs == targetMs) {
      setState(() => _scrubSeekMs = null);
    }
  }

  String _formatSwipeDelta(Duration delta) =>
      '[${delta.isNegative ? '-' : '+'}${_formatDuration(delta.abs())}]';

  bool _onScaleEnd(ScaleEndDetails details) {
    final mode = _gestureMode;
    _gestureMode = _PlayerGestureMode.none;

    if (_scale <= 1.05) {
      setState(() {
        _scale = 1.0;
        _panOffset = Offset.zero;
      });
    }

    // The zoom HUD is shown the moment two fingers touch down. If the gesture
    // ends in any other mode (e.g. a finger was lifted into a pan/seek, or no
    // real pinch happened), always arm its auto-hide so it can never get stuck.
    if (_showZoomHud) {
      _zoomHudTimer?.cancel();
      _zoomHudTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) setState(() => _showZoomHud = false);
      });
    }

    if (mode == _PlayerGestureMode.pinchZoom) {
      _startHideTimer();
      return true;
    } else if (mode == _PlayerGestureMode.panZoomed) {
      _startHideTimer();
      return true;
    } else if (mode == _PlayerGestureMode.seeking) {
      _finishSwipeSeek();
      _startHideTimer();
      return true;
    } else if (mode == _PlayerGestureMode.brightness || mode == _PlayerGestureMode.volume) {
      _hideVerticalHudTimer?.cancel();
      _hideVerticalHudTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) {
          setState(() {
            _isAdjustingBrightness = false;
            _isAdjustingVolume = false;
          });
          _startHideTimer();
        }
      });
      return true;
    }
    return false;
  }

  // Delete Video Actions with identical Apple confirmation popup
  /// AeroLink files whose owner did not allow changes.
  bool _isViewOnly(VfsNode node) {
    final vfs = widget.vfs;
    if (vfs is AeroLinkVfs) return !vfs.canWrite(node.path);
    return _currentPlaybackUri.contains('/aerolink/stream');
  }

  Future<void> _confirmDeleteCurrentVideo() async {
    if (_playlist.isEmpty || _currentIndex >= _playlist.length) return;
    final currentNode = _playlist[_currentIndex];

    if (_isViewOnly(currentNode)) {
      _showPlayerToast(
        'This shared folder is view-only. Its owner can allow changes in AeroLink settings.',
        tone: AeroToastTone.warning,
      );
      return;
    }

    final moveToTrash = await askHowToDelete(
      context,
      [currentNode],
      isNetwork: widget.vfs != null && widget.vfs is! LocalVfs,
    );
    if (moveToTrash != null && mounted) await _executeDeleteCurrentVideo(currentNode, moveToTrash: moveToTrash);
  }

  Future<void> _executeDeleteCurrentVideo(VfsNode node, {required bool moveToTrash}) async {
    LogService.instance.info('PLAYER', 'Delete requested for "${node.name}" (moveToTrash: $moveToTrash)');
    // Completely stop playback and release media player decoder resources
    await _mediaService.stop();
    await Future.delayed(const Duration(milliseconds: 100));
    _hasDeletedAny = true;

    try {
      final vfsProvider = widget.vfs ?? LocalVfs();
      if (moveToTrash) {
        RecycleBinService.instance.clearRecentlyTrashed();
      }
      if (!await vfsProvider.delete(node.path, moveToTrash: moveToTrash)) {
        throw Exception('"${node.name}" could not be deleted');
      }
      LogService.instance.info('PLAYER', 'Successfully deleted "${node.name}" from storage');

      final deletedIndex = _currentIndex;
      _playlist.removeAt(deletedIndex);

      if (_playlist.isEmpty) {
        if (mounted) {
          final navContext = Navigator.of(context).context;
          Navigator.pop(context, true);
          if (navContext.mounted) {
            AeroToast.show(
              navContext,
              message: moveToTrash
                  ? 'Moved "${node.name}" to Recycle Bin'
                  : 'Deleted "${node.name}" permanently',
              tone: moveToTrash ? AeroToastTone.trash : AeroToastTone.error,
              actionLabel: moveToTrash ? 'Undo' : null,
              onAction: moveToTrash
                  ? () async {
                      final restored = await RecycleBinService.instance.restoreRecentlyTrashed();
                      if (navContext.mounted) {
                        AeroToast.show(
                          navContext,
                          message: restored > 0 ? 'Restored "${node.name}"' : 'Could not restore video',
                          tone: restored > 0 ? AeroToastTone.success : AeroToastTone.error,
                        );
                      }
                    }
                  : null,
            );
          }
        }
      } else {
        if (_currentIndex >= _playlist.length) {
          _currentIndex = _playlist.length - 1;
        }
        await _playVideoAtIndex(_currentIndex);
        if (mounted) {
          _showPlayerToast(
            moveToTrash
                ? 'Moved "${node.name}" to Recycle Bin'
                : 'Deleted "${node.name}" permanently',
            tone: moveToTrash ? AeroToastTone.trash : AeroToastTone.error,
            actionLabel: moveToTrash ? 'Undo' : null,
            onAction: moveToTrash
                ? () async {
                    final restored = await RecycleBinService.instance.restoreRecentlyTrashed();
                    if (mounted && restored > 0) {
                      final insertAt = deletedIndex.clamp(0, _playlist.length);
                      _playlist.insert(insertAt, node);
                      await _mediaService.stop();
                      await _playVideoAtIndex(insertAt);
                      if (mounted) {
                        _showPlayerToast('Restored "${node.name}"', tone: AeroToastTone.success);
                      }
                    }
                  }
                : null,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        _showPlayerToast(e.toString().replaceFirst('Exception: ', ''), tone: AeroToastTone.error);
      }
    }
  }

  @override
  void dispose() {
    _diagnostics.stop('player closed');
    _swipeSeek.cancel();
    _hideTimer?.cancel();
    _hideVerticalHudTimer?.cancel();
    _fitHudTimer?.cancel();
    _zoomHudTimer?.cancel();
    _completedSubscription?.cancel();
    _positionSubscription?.cancel();
    _videoParamsSubscription?.cancel();
    _errorSubscription?.cancel();
    _playingSubscription?.cancel();
    _resumeBannerTimer?.cancel();
    _seekRippleTimer?.cancel();
    _decodeWatchdogTimer?.cancel();
    _upNextTimer?.cancel();
    MediaPlayerService.inPip.removeListener(_pipChanged);
    SettingsService.instance.removeListener(_settingsChanged);
    if (_autoPipSent) _storageChannel.invokeMethod('setAutoPip', {'enabled': false}).catchError((_) => null);

    _mediaService.onMediaNext = null;
    _mediaService.onMediaPrevious = null;
    _mediaService.setSystemBrightness(-1.0);

    // Persist position upon exit
    PlaybackHistoryService.instance.savePosition(
      _currentPlaybackUri,
      _mediaService.player.state.position,
      _mediaService.player.state.duration,
    );

    // Handed to the mini player: the video plays on there
    if (!_minimized) _mediaService.dispose();

    // Restore edge-to-edge UI and unlock all orientations for tablets and phones
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([]);

    _swipeTarget.dispose();
    super.dispose();
  }

  Future<void> _initDeviceSliders() async {
    final sysBright = await _mediaService.getSystemBrightness();
    final sysVol = await _mediaService.getSystemMediaVolume();
    if (!mounted) return;
    setState(() {
      _brightness = sysBright;
      _volume = sysVol;
    });
    // Ensure mpv gain sits cleanly at 100% baseline when hardware stream is used
    await _mediaService.setVolume(sysVol);
  }

  void _startDecodeWatchdog() {
    _decodeWatchdogTimer?.cancel();
    _decodeWatchdogTimer = Timer(const Duration(seconds: 4), () async {
      if (!mounted ||
          _isFallbackSwitching ||
          _playbackError != null ||
          _currentPlaybackUri.isEmpty) {
        return;
      }
      await _mediaService.logPlaybackHealthSnapshot('t4s');
      if (!mounted) return;
      final state = _mediaService.player.state;
      final hasVideoDims = (state.width ?? 0) > 0 && (state.height ?? 0) > 0;
      final hasSurface = _mediaService.controller.id.value != null &&
          _mediaService.controller.rect.value != null;
      final audioOrPosStarted =
          state.position.inMilliseconds > 300 || state.tracks.audio.length > 1;
      LogService.instance.info(
        'PLAYER',
        'Watchdog check (${_mediaService.decoderMode.value.shortLabel}): dims=${state.width}x${state.height} surface=$hasSurface pos=${state.position.inMilliseconds}ms vTracks=${state.tracks.video.length}',
      );
      if ((!hasVideoDims || !hasSurface) && audioOrPosStarted) {
        _attemptDecoderFallback(
          reason: !hasVideoDims
              ? 'No video dimensions reported'
              : 'Video surface texture not ready',
        );
      }
    });
  }

  bool _attemptDecoderFallback({String? reason}) {
    if (_isFallbackSwitching) return true;

    if (!_hasRetriedTsRepair && _mediaService.canRetryWithForcedTsRepair) {
      _hasRetriedTsRepair = true;
      LogService.instance.warn(
        'PLAYER',
        'Retrying with forced MPEG-TS PAT/PMT repair ($reason)',
      );
      _retryWithForcedTsRepair();
      return true;
    }

    if (_mediaService.decoderMode.value == VideoDecoderMode.sw) {
      // Never auto-switch away from SW into less-compatible HW/HW+ when video dims/surface are ready
      final st = _mediaService.player.state;
      if ((st.width ?? 0) > 0 && (st.height ?? 0) > 0) {
        return false;
      }
    }

    final currentMode = _mediaService.decoderMode.value;
    _triedModesForVideo.add(currentMode);
    final nextMode = MediaPlayerService.nextFallbackDecoder(currentMode, _triedModesForVideo);
    if (nextMode == null) return false;

    LogService.instance.warn(
      'PLAYER',
      'Decoder ${currentMode.shortLabel} failed ($reason); falling back to ${nextMode.shortLabel}',
    );
    _switchDecoderAndReload(
      nextMode,
      toastMessage: 'Switched to ${nextMode.shortLabel} decoder for compatibility',
    );
    return true;
  }

  Future<void> _retryWithForcedTsRepair() async {
    if (_isFallbackSwitching) return;
    _isFallbackSwitching = true;
    final savedPos = _mediaService.player.state.position;
    if (mounted) {
      setState(() {
        _playbackError = null;
        _isSwitchingVideo = true;
      });
    }
    try {
      await _mediaService.openMedia(_currentPlaybackUri, forceTsRepair: true);
      if (savedPos.inSeconds > 1) {
        await Future.delayed(const Duration(milliseconds: 350));
        await _mediaService.seek(savedPos);
      }
      _startDecodeWatchdog();
      if (mounted) {
        _showPlayerToast(
          'Applied MPEG-TS stream repair for playback',
          tone: AeroToastTone.info,
        );
      }
    } catch (e) {
      LogService.instance.error('PLAYER', 'Forced TS repair failed: $e');
    } finally {
      _isFallbackSwitching = false;
      if (mounted) {
        setState(() {
          _isSwitchingVideo = false;
        });
      }
    }
  }

  Future<void> _switchDecoderAndReload(
    VideoDecoderMode mode, {
    String? toastMessage,
    bool byUser = false,
  }) async {
    if (_isFallbackSwitching) return;
    _isFallbackSwitching = true;
    final savedPos = _mediaService.player.state.position;

    if (mounted) {
      setState(() {
        _playbackError = null;
        _isSwitchingVideo = true;
      });
    }

    try {
      await _mediaService.setDecoderMode(mode, byUser: byUser);
      await _mediaService.openMedia(_currentPlaybackUri, allowAutoSw: false);
      if (savedPos.inSeconds > 1) {
        await Future.delayed(const Duration(milliseconds: 350));
        await _mediaService.seek(savedPos);
      }
      _startDecodeWatchdog();
      if (mounted) {
        _showPlayerToast(
          toastMessage ?? 'Decoder: ${mode.title}',
          tone: AeroToastTone.info,
        );
      }
    } catch (e) {
      LogService.instance.error('PLAYER', 'Failed switching to ${mode.shortLabel}: $e');
    } finally {
      _isFallbackSwitching = false;
      if (mounted) {
        setState(() => _isSwitchingVideo = false);
      }
    }
  }

  void _showDecoderSheet() {
    final current = _mediaService.decoderMode.value;
    final st = _mediaService.player.state;
    final dims = (st.width != null && st.height != null && st.width! > 0)
        ? '${st.width}x${st.height}'
        : 'None';
    final texId = _mediaService.controller.id.value;
    final rect = _mediaService.controller.rect.value;
    final surfaceText = (texId != null && rect != null) ? 'Ready (#$texId)' : 'Not attached';
    final vCodec = st.track.video.codec ?? st.track.video.id;

    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Video Decoder Engine'),
        message: Text(
          'Switch Hardware / Software decoding (MX-style fallback)\n'
          'Video: $dims ($vCodec) • Surface: $surfaceText',
        ),
        actions: [
          ...VideoDecoderMode.values.map((mode) {
            final isSelected = mode == current;
            return AeroSheetAction(
              label: mode.title,
              subtitle: mode.subtitle,
              selected: isSelected,
              onPressed: () {
                Navigator.pop(ctx);
                if (mode != current) {
                  _triedModesForVideo.clear();
                  _switchDecoderAndReload(mode, byUser: true);
                }
              },
            );
          }),
        ],
      ),
    );
  }

  Future<void> _checkSavedPlaybackPosition() async {
    final saved = await PlaybackHistoryService.instance.getSavedPosition(_currentPlaybackUri);
    if (saved > 15 && mounted) {
      setState(() {
        _savedResumeSeconds = saved;
        _resumeDragOffset = Offset.zero;
        _showResumeBanner = true;
      });
      _resumeBannerTimer?.cancel();
      _resumeBannerTimer = Timer(const Duration(seconds: 8), () {
        if (mounted) setState(() => _showResumeBanner = false);
      });
    }
  }

  /// Displays player notifications near the top so they never obscure the
  /// bottom timeline scrubber or the Resume Playback floating banner.
  void _showPlayerToast(
    String message, {
    AeroToastTone tone = AeroToastTone.info,
    IconData? icon,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    if (!mounted) return;
    final topPad = MediaQuery.of(context).padding.top;
    AeroToast.show(
      context,
      message: message,
      tone: tone,
      icon: icon,
      actionLabel: actionLabel,
      onAction: onAction,
      position: AeroToastPosition.top,
      topOffset: topPad + (_showControls ? 68 : 18),
    );
  }

  void _resumeFromSavedPosition() {
    _resumeBannerTimer?.cancel();
    if (_savedResumeSeconds > 0) {
      _mediaService.seek(Duration(seconds: _savedResumeSeconds));
      AppFeedback.vibrateMedium();
    }
    setState(() => _showResumeBanner = false);
  }

  void _dismissResumeBanner() {
    _resumeBannerTimer?.cancel();
    PlaybackHistoryService.instance.clearPosition(_currentPlaybackUri);
    setState(() => _showResumeBanner = false);
  }

  void _onDoubleTapAt(Offset localPosition) {
    _tapsHandled++;
    final screenWidth = MediaQuery.of(context).size.width;
    final dx = localPosition.dx;
    final currentPos = _mediaService.player.state.position;
    final totalDuration = _mediaService.player.state.duration;

    // Double-tap while zoomed in instantly resets zoom back to 100%
    if (_scale > 1.05) {
      setState(() {
        _scale = 1.0;
        _panOffset = Offset.zero;
        _showZoomHud = true;
      });
      _zoomHudTimer?.cancel();
      _zoomHudTimer = Timer(const Duration(milliseconds: 1200), () {
        if (mounted) setState(() => _showZoomHud = false);
      });
      AppFeedback.vibrateMedium();
      return;
    }

    if (dx < screenWidth * 0.35) {
      // Seek Backward 10s
      final target = currentPos - const Duration(seconds: 10);
      _mediaService.seek(target < Duration.zero ? Duration.zero : target);
      AppFeedback.vibrateLight();

      _seekRippleTimer?.cancel();
      setState(() {
        _showLeftSeekRipple = true;
        _showRightSeekRipple = false;
      });
      _seekRippleTimer = Timer(const Duration(milliseconds: 650), () {
        if (mounted) setState(() => _showLeftSeekRipple = false);
      });
    } else if (dx > screenWidth * 0.65) {
      // Seek Forward 10s
      final target = currentPos + const Duration(seconds: 10);
      _mediaService.seek(totalDuration.inSeconds > 0 && target > totalDuration ? totalDuration : target);
      AppFeedback.vibrateLight();

      _seekRippleTimer?.cancel();
      setState(() {
        _showRightSeekRipple = true;
        _showLeftSeekRipple = false;
      });
      _seekRippleTimer = Timer(const Duration(milliseconds: 650), () {
        if (mounted) setState(() => _showRightSeekRipple = false);
      });
    } else {
      // Center Double-Tap: Play/Pause Toggle
      _mediaService.playOrPause();
      AppFeedback.vibrateMedium();
    }
  }

  Future<void> _enterPipMode() async {
    try {
      setState(() {
        _showControls = false;
        _scale = 1.0;
        _panOffset = Offset.zero;
      });
      final entered = await _storageChannel.invokeMethod<bool>(
        'enterPipMode',
        {'width': _videoWidth, 'height': _videoHeight},
      );
      if (entered != true && mounted) {
        _showPlayerToast('PiP mode not supported on this device', tone: AeroToastTone.warning);
      }
    } catch (e) {
      debugPrint('enterPipMode error: $e');
    }
  }

  String _formatDuration(Duration duration) {
    String twoDigits(int n) => n.toString().padLeft(2, '0');
    final hours = duration.inHours;
    final minutes = twoDigits(duration.inMinutes.remainder(60));
    final seconds = twoDigits(duration.inSeconds.remainder(60));
    if (hours > 0) {
      return '$hours:$minutes:$seconds';
    }
    return '$minutes:$seconds';
  }

  void _showTrackSheet({required bool isAudio}) {
    final player = _mediaService.player;
    final audioTracks = player.state.tracks.audio;
    final subtitleTracks = player.state.tracks.subtitle;
    final selectedAudio = player.state.track.audio;
    final selectedSubtitle = player.state.track.subtitle;

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setSheetState) {
          final isDark = Theme.of(context).brightness == Brightness.dark;

          return Container(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(context).size.height * 0.75,
            ),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF1C1C1E) : Colors.white,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(kAeroPopupRadius)),
            ),
            child: SafeArea(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    margin: const EdgeInsets.only(top: 8, bottom: 4),
                    width: 36,
                    height: 5,
                    decoration: BoxDecoration(
                      color: isDark ? Colors.white24 : Colors.black26,
                      borderRadius: BorderRadius.circular(2.5),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          isAudio ? 'Audio Tracks' : 'Subtitles',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: isDark ? Colors.white : Colors.black,
                          ),
                        ),
                        CupertinoButton(
                          padding: EdgeInsets.zero,
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Done', style: TextStyle(fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        if (!isAudio) ...[
                          ListTile(
                            leading: Icon(
                              selectedSubtitle.id == 'no'
                                  ? CupertinoIcons.checkmark_circle_fill
                                  : CupertinoIcons.circle,
                              color: selectedSubtitle.id == 'no'
                                  ? AppleColors.systemBlue
                                  : AppleColors.textTertiary,
                            ),
                            title: const Text('Off (Disable Subtitles)'),
                            onTap: () {
                              _mediaService.setSubtitleTrack(SubtitleTrack.no());
                              Navigator.pop(ctx);
                              setState(() {});
                            },
                          ),
                          ListTile(
                            leading: Icon(
                              selectedSubtitle.id == 'auto'
                                  ? CupertinoIcons.checkmark_circle_fill
                                  : CupertinoIcons.circle,
                              color: selectedSubtitle.id == 'auto'
                                  ? AppleColors.systemBlue
                                  : AppleColors.textTertiary,
                            ),
                            title: const Text('Auto (Default Stream)'),
                            onTap: () {
                              _mediaService.setSubtitleTrack(SubtitleTrack.auto());
                              Navigator.pop(ctx);
                              setState(() {});
                            },
                          ),
                          const Divider(height: 1, indent: 56),
                        ],
                        if (isAudio) ...[
                          ListTile(
                            leading: Icon(
                              selectedAudio.id == 'auto'
                                  ? CupertinoIcons.checkmark_circle_fill
                                  : CupertinoIcons.circle,
                              color: selectedAudio.id == 'auto'
                                  ? AppleColors.systemBlue
                                  : AppleColors.textTertiary,
                            ),
                            title: const Text('Auto (Default Audio)'),
                            onTap: () {
                              _mediaService.setAudioTrack(AudioTrack.auto());
                              Navigator.pop(ctx);
                              setState(() {});
                            },
                          ),
                          const Divider(height: 1, indent: 56),
                        ],
                        ...(isAudio ? audioTracks : subtitleTracks).map((track) {
                          if (track.id == 'auto' || track.id == 'no') return const SizedBox.shrink();

                          final isSelected = isAudio
                              ? selectedAudio.id == track.id
                              : selectedSubtitle.id == track.id;

                          String label = track.title ?? '';
                          if (label.isEmpty && track.language != null && track.language!.isNotEmpty) {
                            label = track.language!.toUpperCase();
                          }
                          if (label.isEmpty) {
                            label = 'Track ${track.id}';
                          }

                          String? details;
                          if (isAudio && track is AudioTrack) {
                            final channels = track.channels ?? (track.channelscount != null ? '${track.channelscount} ch' : null);
                            final codec = track.codec;
                            if (channels != null || codec != null) {
                              details = [codec, channels].where((e) => e != null).join(' • ');
                            }
                          }

                          return ListTile(
                            leading: Icon(
                              isSelected ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.circle,
                              color: isSelected ? AppleColors.systemBlue : AppleColors.textTertiary,
                            ),
                            title: Text(label, style: TextStyle(fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal)),
                            subtitle: details != null ? Text(details, style: const TextStyle(fontSize: 12, color: AppleColors.textSecondary)) : null,
                            onTap: () {
                              if (isAudio) {
                                _mediaService.setAudioTrack(track as AudioTrack);
                              } else {
                                _mediaService.setSubtitleTrack(track as SubtitleTrack);
                              }
                              Navigator.pop(ctx);
                              setState(() {});
                            },
                          );
                        }),
                        if (!isAudio) ...[
                          const Divider(height: 1),
                          ListTile(
                            leading: const Icon(CupertinoIcons.folder_badge_plus, color: AppleColors.systemBlue),
                            title: const Text('Load Subtitles from Folder...'),
                            subtitle: const Text('Detect .srt, .vtt, .ass files in folder'),
                            onTap: () {
                              Navigator.pop(ctx);
                              _detectAndPickSubtitles();
                            },
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _detectAndPickSubtitles() async {
    try {
      final currentFile = File(_currentPlaybackUri);
      final parentDir = currentFile.parent;
      if (await parentDir.exists()) {
        final subs = <File>[];
        for (final entity in parentDir.listSync()) {
          if (entity is File) {
            final ext = p.extension(entity.path).toLowerCase();
            if (ext == '.srt' || ext == '.vtt' || ext == '.ass' || ext == '.sub') {
              subs.add(entity);
            }
          }
        }

        if (!mounted) return;

        if (subs.isEmpty) {
          _showPlayerToast(
            'No subtitle files (.srt, .vtt, .ass) found in this folder',
            tone: AeroToastTone.info,
          );
          return;
        }

        showCupertinoModalPopup(
          context: context,
          builder: (ctx) => AeroActionSheet(
            title: const Text('Available Subtitle Files'),
            message: const Text('Select a subtitle file to load'),
            actions: [
              ...subs.map((f) => AeroSheetAction(
                label: p.basename(f.path),
                onPressed: () {
                  _mediaService.setSubtitleTrack(SubtitleTrack.uri(f.path, title: p.basename(f.path)));
                  Navigator.pop(ctx);
                  _showPlayerToast(
                    'Loaded subtitle: ${p.basename(f.path)}',
                    tone: AeroToastTone.success,
                  );
                },
              )),
            ],
          ),
        );
      }
    } catch (e) {
      debugPrint('Failed to detect subtitles: $e');
    }
  }

  void _showSpeedSelector() {
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Playback Speed'),
        actions: [
          for (final s in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
            AeroSheetAction(
              label: '${s}x${s == 1.0 ? ' (Normal)' : ''}',
              selected: _playbackSpeed == s,
              onPressed: () {
                Navigator.pop(ctx);
                setState(() => _playbackSpeed = s);
                _mediaService.setRate(s);
              },
            ),
        ],
      ),
    );
  }

  void _showVideoInfo() {
    if (_currentIndex >= _playlist.length) return;
    FileOperationService.instance.showInfo(context, [_playlist[_currentIndex]]);
  }

  /// Trims a video on a server: it is copied here, trimmed, and the new clip is saved next to
  /// the original. The original on the server is never replaced.
  Future<void> _trimServerVideo(VfsNode node) async {
    final vfs = widget.vfs;
    if (vfs == null) return;
    final files = await RemoteFiles.instance.fetch(context, [node], vfs: vfs, onTop: true);
    if (files == null || files.isEmpty || !mounted) return;
    String? saved;
    await Navigator.push<bool>(
      context,
      CupertinoPageRoute(
        builder: (_) => VideoTrimScreen(
          node: RemoteFiles.localNode(node, files.first),
          vfs: LocalVfs(),
          allowReplace: false,
          onSaved: (path) => saved = path,
        ),
      ),
    );
    if (saved != null && mounted) {
      if (await saveToServer(context, saved!, vfs, p.posix.dirname(node.path))) _hasModifiedAny = true;
    }
  }

  Future<void> _trimCurrentVideo() async {
    if (_currentIndex < _playlist.length) {
      _mediaService.pause();
      final currentNode = _playlist[_currentIndex];
      if (currentNode.isRemote) {
        await _trimServerVideo(currentNode);
        return;
      }
      final vfs = widget.vfs ?? LocalVfs();
      final changed = await Navigator.push<bool>(
        context,
        CupertinoPageRoute(
          builder: (_) => VideoTrimScreen(node: currentNode, vfs: vfs),
        ),
      );
      if (changed == true && mounted) {
        setState(() {
          _hasModifiedAny = true;
        });
        try {
          final f = File(currentNode.path);
          if (f.existsSync()) {
            final s = f.statSync();
            _playlist[_currentIndex] = VfsNode(
              path: currentNode.path,
              name: currentNode.name,
              size: s.size,
              isDirectory: false,
              modified: s.modified,
            );
          }
        } catch (_) {}
        _playVideoAtIndex(_currentIndex);
      }
    }
  }

  void _togglePracticeBar() {
    if (_showPracticeBar) _mediaService.clearAbLoop();
    setState(() => _showPracticeBar = !_showPracticeBar);
  }

  void _showMoreMenu({required bool canTrim, required bool readOnly}) {
    if (_currentIndex >= _playlist.length) return;
    final node = _playlist[_currentIndex];
    showActionMenu(
      context,
      title: node.name,
      actions: [
        AeroAction(icon: CupertinoIcons.info_circle, label: 'Video Info', onTap: _showVideoInfo),
        if (canTrim) AeroAction(icon: CupertinoIcons.scissors, label: 'Trim Video', onTap: _trimCurrentVideo),
        AeroAction(
          icon: CupertinoIcons.captions_bubble,
          label: 'Subtitles',
          onTap: () => _showTrackSheet(isAudio: false),
        ),
        AeroAction(
          icon: CupertinoIcons.speaker_2,
          label: 'Audio Tracks',
          onTap: () => _showTrackSheet(isAudio: true),
        ),
        AeroAction(
          icon: CupertinoIcons.speedometer,
          label: 'Speed (${_playbackSpeed}x)',
          onTap: _showSpeedSelector,
        ),
        AeroAction(
          icon: CupertinoIcons.repeat,
          label: _showPracticeBar ? 'Hide A–B Repeat & Frame Step' : 'A–B Repeat & Frame Step',
          onTap: _togglePracticeBar,
        ),
        AeroAction(
          icon: Icons.picture_in_picture_alt_rounded,
          label: 'Picture-in-Picture',
          onTap: _enterPipMode,
        ),
        AeroAction(
          icon: CupertinoIcons.headphones,
          label: SettingsService.instance.backgroundPlay ? 'Background Play: On' : 'Background Play: Off',
          onTap: () {
            final on = !SettingsService.instance.backgroundPlay;
            SettingsService.instance.setBackgroundPlay(on);
            AeroToast.show(
              context,
              message: on
                  ? 'Background Play on: the sound keeps playing with the screen off'
                  : 'Background Play off',
              tone: AeroToastTone.success,
            );
          },
        ),
        AeroAction(
          icon: CupertinoIcons.arrow_up_right_square,
          label: 'Open with...',
          onTap: () => FileOperationService.instance.openWith(context, node, onTop: true),
        ),
        AeroAction(
          icon: CupertinoIcons.trash,
          label: readOnly ? 'Delete (Read-only)' : 'Delete',
          enabled: !readOnly,
          isDestructive: true,
          onTap: _confirmDeleteCurrentVideo,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = _mediaService.player;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_canMinimize) {
          _minimize();
          return;
        }
        Navigator.pop(context, _hasDeletedAny || _hasModifiedAny);
      },
      child: Focus(
        autofocus: true,
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent) {
            if (event.logicalKey == LogicalKeyboardKey.mediaPlayPause ||
                event.logicalKey == LogicalKeyboardKey.headsetHook ||
                event.logicalKey == LogicalKeyboardKey.space) {
              _mediaService.playOrPause();
              return KeyEventResult.handled;
            } else if (event.logicalKey == LogicalKeyboardKey.mediaPlay) {
              _mediaService.play();
              return KeyEventResult.handled;
            } else if (event.logicalKey == LogicalKeyboardKey.mediaPause) {
              _mediaService.pause();
              return KeyEventResult.handled;
            } else if (event.logicalKey == LogicalKeyboardKey.mediaTrackNext) {
              if (_hasNext) _playVideoAtIndex(_currentIndex + 1);
              return KeyEventResult.handled;
            } else if (event.logicalKey == LogicalKeyboardKey.mediaTrackPrevious) {
              if (_hasPrevious) _playVideoAtIndex(_currentIndex - 1);
              return KeyEventResult.handled;
            }
          }
          return KeyEventResult.ignored;
        },
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onRootPointerDown,
          onPointerUp: _onRootPointerUp,
          child: Scaffold(
          // Transparent so the native video layer (black backdrop + SurfaceView) shows through.
          backgroundColor: Colors.transparent,
      // SizedBox.expand: a loose Stack whose only non-positioned child is a SizedBox.shrink()
      // collapses to 0x0, clipping away video + controls and making every tap miss.
      body: SizedBox.expand(
        child: Stack(
        children: [
          // Video is drawn by a native SurfaceView behind the transparent FlutterView (MX style);
          // this only positions it for fit / pinch-zoom / pan.
          Positioned.fill(
            child: IgnorePointer(
              child: NativeVideoSurface(
                controller: _mediaService.controller,
                fit: _videoFit,
                scale: _scale,
                pan: _panOffset,
                keepAttached: () => _minimized,
              ),
            ),
          ),

          // Hides a frame left over from the video played before
          if (!_frameShown) const Positioned.fill(child: IgnorePointer(child: ColoredBox(color: Colors.black))),

          // Fullscreen zero-delay tap & gesture overlay directly above Video and below Controls
          Positioned.fill(
            child: PlayerGestureLayer(
              onSingleTap: _toggleControls,
              onDoubleTap: _onDoubleTapAt,
              onScaleStart: _onScaleStart,
              onScaleUpdate: _onScaleUpdate,
              onScaleEnd: _onScaleEnd,
            ),
          ),

            // Video Loading / Buffering Spinner
            StreamBuilder<bool>(
              stream: _mediaService.player.stream.buffering,
              builder: (context, buffSnap) {
                final isBuffering = buffSnap.data ?? false;
                return DelayedSpinner(
                  active: isBuffering &&
                      !_isSwitchingVideo &&
                      _gestureMode != _PlayerGestureMode.seeking,
                );
              },
            ),

            // Ultra-dim night overlay scrim only below minimum hardware backlight (<5%)
            if (_brightness < 0.05)
              Positioned.fill(
                child: IgnorePointer(
                  child: Container(
                    color: Colors.black.withValues(alpha: ((0.05 - _brightness) * 14.0).clamp(0.0, 0.7)),
                  ),
                ),
              ),

            // Horizontal Swipe Seek Pill, kept above center so the preview frame stays visible
            if (_gestureMode == _PlayerGestureMode.seeking)
              Align(
                alignment: const Alignment(0, -0.6),
                child: IgnorePointer(
                  child: Container(
                    width: 240,
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: Colors.white24, width: 0.8),
                    ),
                    child: ValueListenableBuilder<Duration>(
                      valueListenable: _swipeTarget,
                      builder: (context, target, _) {
                        final totalMs = _mediaService.player.state.duration.inMilliseconds;
                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            FittedBox(
                              child: Text(
                                '${_formatDuration(target)} ${_formatSwipeDelta(target - _dragStartPosition)}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 20,
                                  fontWeight: FontWeight.w700,
                                  fontFeatures: [FontFeature.tabularFigures()],
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            LinearProgressIndicator(
                              value: totalMs > 0 ? (target.inMilliseconds / totalMs).clamp(0.0, 1.0) : 0.0,
                              minHeight: 3,
                              color: AppleColors.systemBlue,
                              backgroundColor: Colors.white24,
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ),

            // Left Brightness HUD Indicator
            if (_isAdjustingBrightness)
              Positioned(
                left: 36,
                top: 0,
                bottom: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24, width: 0.8),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(CupertinoIcons.sun_max_fill, color: AppleColors.systemBlue, size: 24),
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 110,
                          width: 8,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: RotatedBox(
                              quarterTurns: 3,
                              child: LinearProgressIndicator(
                                value: _brightness.clamp(0.0, 1.0),
                                backgroundColor: Colors.white24,
                                valueColor: const AlwaysStoppedAnimation<Color>(AppleColors.systemBlue),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          '${(_brightness * 100).round()}%',
                          style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // Right Volume HUD Indicator (0..100% OS hardware + 100..200% SW Boost)
            if (_isAdjustingVolume)
              Positioned(
                right: 36,
                top: 0,
                bottom: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 20),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.white24, width: 0.8),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _volume <= 0.5
                              ? CupertinoIcons.speaker_slash_fill
                              : _volume < 50
                                  ? CupertinoIcons.speaker_1_fill
                                  : CupertinoIcons.speaker_3_fill,
                          color: _volume > 100.0 ? AppleColors.systemOrange : AppleColors.systemBlue,
                          size: 24,
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          height: 110,
                          width: 8,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: RotatedBox(
                              quarterTurns: 3,
                              child: LinearProgressIndicator(
                                value: _volume > 100.0
                                    ? ((_volume - 100.0) / 100.0).clamp(0.0, 1.0)
                                    : (_volume / 100.0).clamp(0.0, 1.0),
                                backgroundColor: _volume > 100.0 ? AppleColors.systemBlue : Colors.white24,
                                valueColor: AlwaysStoppedAnimation<Color>(
                                  _volume > 100.0 ? AppleColors.systemOrange : AppleColors.systemBlue,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Text(
                          _volume > 100.0 ? 'BOOST ${_volume.round()}%' : '${_volume.round()}%',
                          style: TextStyle(
                            color: _volume > 100.0 ? AppleColors.systemOrange : Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // Loading spinner when switching videos
            if (_isSwitchingVideo)
              const Center(
                child: CupertinoActivityIndicator(
                  radius: 20,
                  color: AppleColors.systemBlue,
                ),
              ),

            // Friendly error banner if video stream fails to open (e.g. unsupported codec or disconnected USB)
            if (_playbackError != null && !_isSwitchingVideo)
              Center(
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 32),
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xE61C1C1E),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: Colors.white24, width: 0.8),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(CupertinoIcons.exclamationmark_triangle_fill, color: AppleColors.systemOrange, size: 36),
                      const SizedBox(height: 12),
                      Text(
                        _missingFile ? 'Video Not Found' : 'Unable to Play Video',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold, decoration: TextDecoration.none),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _playbackError!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white70, fontSize: 12, decoration: TextDecoration.none),
                      ),
                      const SizedBox(height: 16),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 10,
                        runSpacing: 10,
                        children: _missingFile
                            ? [
                                CupertinoButton(
                                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                                  color: AppleColors.systemBlue,
                                  borderRadius: BorderRadius.circular(12),
                                  onPressed: () => Navigator.pop(context, true),
                                  child: const Text(
                                    'Close',
                                    style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                                  ),
                                ),
                                if (_hasNext)
                                  CupertinoButton(
                                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                    color: Colors.white12,
                                    borderRadius: BorderRadius.circular(12),
                                    onPressed: () => _playVideoAtIndex(_currentIndex + 1),
                                    child: const Text(
                                      'Next Video',
                                      style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                                    ),
                                  ),
                              ]
                            : [
                          CupertinoButton(
                            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                            color: AppleColors.systemBlue,
                            borderRadius: BorderRadius.circular(12),
                            onPressed: () {
                              setState(() => _playbackError = null);
                              _triedModesForVideo.clear();
                              _mediaService.openMedia(_currentPlaybackUri);
                              _startDecodeWatchdog();
                            },
                            child: const Text('Retry', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                          ),
                          CupertinoButton(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            color: Colors.white12,
                            borderRadius: BorderRadius.circular(12),
                            onPressed: _showDecoderSheet,
                            child: Text(
                              'Decoder (${_mediaService.decoderMode.value.shortLabel})',
                              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                          ),
                          CupertinoButton(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            color: Colors.white12,
                            borderRadius: BorderRadius.circular(12),
                            onPressed: () {
                              if (_playlist.isNotEmpty && _currentIndex >= 0 && _currentIndex < _playlist.length) {
                                FileOperationService.instance.openWith(context, _playlist[_currentIndex], onTop: true);
                              }
                            },
                            child: const Text('Open With...', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),

            // Pinch-to-zoom HUD Indicator Overlay
            if (_showZoomHud)
              Positioned(
                top: 72,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xD9000000),
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: Colors.white24, width: 0.8),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.45),
                          blurRadius: 16,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _scale > 1.05 ? CupertinoIcons.zoom_in : CupertinoIcons.zoom_out,
                          color: AppleColors.systemBlue,
                          size: 20,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          _scale <= 1.02 ? 'Zoom: 100%' : 'Zoom: ${(_scale * 100).toInt()}%',
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.2,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // Aspect Ratio / Fit HUD Indicator
            if (_showFitHudIndicator)
              Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xCC000000),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: Colors.white24, width: 0.8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _videoFit == BoxFit.contain
                            ? Icons.aspect_ratio
                            : _videoFit == BoxFit.cover
                                ? CupertinoIcons.arrow_up_left_arrow_down_right
                                : CupertinoIcons.arrow_left_right,
                        color: AppleColors.systemBlue,
                        size: 20,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        _fitLabel,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            // Double-Tap Left Seek Ripple (-10s)
            if (_showLeftSeekRipple)
              Positioned(
                left: 48,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                      decoration: BoxDecoration(
                        color: const Color(0xB3000000),
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: Colors.white24, width: 0.8),
                      ),
                      child: const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.gobackward_10, color: Colors.white, size: 36),
                          SizedBox(height: 6),
                          Text('-10s', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

            // Double-Tap Right Seek Ripple (+10s)
            if (_showRightSeekRipple)
              Positioned(
                right: 48,
                top: 0,
                bottom: 0,
                child: Center(
                  child: IgnorePointer(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
                      decoration: BoxDecoration(
                        color: const Color(0xB3000000),
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: Colors.white24, width: 0.8),
                      ),
                      child: const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.goforward_10, color: Colors.white, size: 36),
                          SizedBox(height: 6),
                          Text('+10s', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

            // Resume Playback Floating Banner (Positioned cleanly above bottom controls, swipe right/down to close)
            if (_showResumeBanner && _savedResumeSeconds > 0)
              AnimatedPositioned(
                duration: const Duration(milliseconds: 250),
                curve: Curves.easeOutCubic,
                bottom: _showControls
                    ? MediaQuery.of(context).padding.bottom + 92
                    : MediaQuery.of(context).padding.bottom + 28,
                left: 20,
                right: 20,
                child: Center(
                  child: Transform.translate(
                    offset: _resumeDragOffset,
                    child: GestureDetector(
                      onPanUpdate: (details) {
                        setState(() {
                          _resumeDragOffset = Offset(
                            (_resumeDragOffset.dx + details.delta.dx).clamp(0.0, 260.0),
                            (_resumeDragOffset.dy + details.delta.dy).clamp(0.0, 120.0),
                          );
                        });
                      },
                      onPanEnd: (details) {
                        final vx = details.velocity.pixelsPerSecond.dx;
                        final vy = details.velocity.pixelsPerSecond.dy;
                        if (_resumeDragOffset.dx > 52 ||
                            _resumeDragOffset.dy > 28 ||
                            vx > 320 ||
                            vy > 240) {
                          setState(() {
                            _resumeDragOffset = Offset.zero;
                          });
                          _dismissResumeBanner();
                        } else {
                          setState(() => _resumeDragOffset = Offset.zero);
                        }
                      },
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 480),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                          decoration: BoxDecoration(
                            color: const Color(0xE61C1C1E),
                            borderRadius: BorderRadius.circular(16),
                            boxShadow: const [
                              BoxShadow(
                                color: Colors.black54,
                                blurRadius: 16,
                                offset: Offset(0, 4),
                              ),
                            ],
                            border: Border.all(color: Colors.white24, width: 0.8),
                          ),
                          child: Row(
                            children: [
                              const Icon(CupertinoIcons.play_circle_fill, color: AppleColors.systemBlue, size: 28),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Text(
                                      'Resume Playback',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      'Resume from ${_formatDuration(Duration(seconds: _savedResumeSeconds))}?',
                                      style: const TextStyle(
                                        color: Colors.white70,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              TextButton(
                                onPressed: _resumeFromSavedPosition,
                                style: TextButton.styleFrom(
                                  backgroundColor: AppleColors.systemBlue,
                                  foregroundColor: Colors.white,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                                ),
                                child: const Text('Resume', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                icon: const Icon(CupertinoIcons.xmark, color: Colors.white54, size: 18),
                                tooltip: 'Dismiss',
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(),
                                onPressed: _dismissResumeBanner,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),

            // Always-available low-profile Show Controls corner pill kept mounted to avoid surface/overlay teardown
            Positioned(
              top: MediaQuery.of(context).padding.top + 10,
              right: 14,
              child: IgnorePointer(
                ignoring: _showControls,
                child: AnimatedOpacity(
                  opacity: _showControls ? 0.0 : 1.0,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(18),
                      onTap: () {
                        setState(() => _showControls = true);
                        LogService.instance.info('PLAYER', 'Controls shown (pill)');
                        _startHideTimer();
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                        decoration: BoxDecoration(
                          color: const Color(0x66000000),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: Colors.white24, width: 0.7),
                        ),
                        child: const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.slider_horizontal_3, color: Colors.white70, size: 15),
                            SizedBox(width: 5),
                            Text(
                              'Controls',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),

            // Controls Overlay kept mounted via AnimatedOpacity + IgnorePointer to prevent Android compositor churn
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_showControls,
                child: AnimatedOpacity(
                  opacity: _showControls ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeOutCubic,
                  child: Stack(
                    children: [
              // Top Bar
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.only(
                    top: MediaQuery.of(context).padding.top + 8,
                    left: 16,
                    right: 16,
                    bottom: 16,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Color(0xCC000000), Colors.transparent],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                    ),
                  ),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final isCompact = constraints.maxWidth < 600;
                      final isAeroLink = _isViewOnly(_playlist[_currentIndex]);
                      final isLocal = widget.vfs is LocalVfs || (widget.vfs == null && File(_playlist[_currentIndex].path).existsSync());

                      return Row(
                        children: [
                          CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: () => Navigator.pop(context, _hasDeletedAny || _hasModifiedAny),
                            child: const Icon(CupertinoIcons.chevron_back, color: Colors.white, size: 28),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  _currentTitle,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                if (_playlist.length > 1)
                                  Text(
                                    '${_currentIndex + 1} of ${_playlist.length}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      color: Colors.white54,
                                      fontSize: 12,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          // MX-style Decoder Pill (HW+ / HW / SW)
                          ValueListenableBuilder<VideoDecoderMode>(
                            valueListenable: _mediaService.decoderMode,
                            builder: (context, mode, _) => InkWell(
                              borderRadius: BorderRadius.circular(10),
                              onTap: _showDecoderSheet,
                              child: Container(
                                margin: const EdgeInsets.symmetric(horizontal: 4),
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                                decoration: BoxDecoration(
                                  color: Colors.white12,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: Colors.white30, width: 0.8),
                                ),
                                child: Text(
                                  mode.shortLabel,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.3,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (_playlist.length > 1)
                            IconButton(
                              key: const ValueKey('autoplay_toggle'),
                              icon: Icon(
                                _autoPlayNext ? Icons.playlist_play_rounded : Icons.playlist_remove_rounded,
                                color: _autoPlayNext ? AppleColors.systemBlue : Colors.white70,
                              ),
                              tooltip: _autoPlayNext ? 'Autoplay is on' : 'Autoplay is off',
                              onPressed: _toggleAutoPlayNext,
                            ),
                          FavoriteButton(node: _playlist[_currentIndex]),
                          // Rotate Screen Toggle Button
                          IconButton(
                            icon: Icon(
                              MediaQuery.orientationOf(context) == Orientation.landscape
                                  ? CupertinoIcons.device_phone_portrait
                                  : CupertinoIcons.device_phone_landscape,
                              color: Colors.white,
                            ),
                            tooltip: MediaQuery.orientationOf(context) == Orientation.landscape
                                ? 'Switch to Portrait'
                                : 'Switch to Landscape',
                            onPressed: _toggleOrientation,
                          ),
                          // Aspect Ratio / Fit Mode Toggle Button
                          IconButton(
                            icon: Icon(
                              _videoFit == BoxFit.contain
                                  ? Icons.aspect_ratio
                                  : _videoFit == BoxFit.cover
                                      ? CupertinoIcons.arrow_up_left_arrow_down_right
                                      : CupertinoIcons.arrow_left_right,
                              color: Colors.white,
                            ),
                            tooltip: 'Aspect Ratio: $_fitLabel',
                            onPressed: _toggleVideoFit,
                          ),
                          if (!isCompact) ...[
                            // Wide screen / Landscape mode: Show all icon buttons
                            IconButton(
                              icon: const Icon(Icons.picture_in_picture_alt_rounded, color: Colors.white),
                              tooltip: 'Picture-in-Picture',
                              onPressed: _enterPipMode,
                            ),
                            IconButton(
                              icon: const Icon(CupertinoIcons.captions_bubble, color: Colors.white),
                              tooltip: 'Subtitles',
                              onPressed: () => _showTrackSheet(isAudio: false),
                            ),
                            IconButton(
                              icon: const Icon(CupertinoIcons.speaker_2, color: Colors.white),
                              tooltip: 'Audio Tracks',
                              onPressed: () => _showTrackSheet(isAudio: true),
                            ),
                            IconButton(
                              icon: const Icon(CupertinoIcons.speedometer, color: Colors.white),
                              tooltip: 'Speed',
                              onPressed: _showSpeedSelector,
                            ),
                            IconButton(
                              icon: Icon(
                                CupertinoIcons.repeat,
                                color: _showPracticeBar ? AppleColors.systemBlue : Colors.white,
                              ),
                              tooltip: 'A–B Repeat & Frame Step',
                              onPressed: _togglePracticeBar,
                            ),
                            IconButton(
                              icon: const Icon(CupertinoIcons.info_circle, color: Colors.white),
                              tooltip: 'Video Info',
                              onPressed: _showVideoInfo,
                            ),
                            IconButton(
                              icon: Icon(
                                CupertinoIcons.trash,
                                color: isAeroLink ? Colors.white38 : Colors.white,
                              ),
                              tooltip: isAeroLink ? 'View-only shared folder' : 'Delete Video',
                              onPressed: _confirmDeleteCurrentVideo,
                            ),
                          ] else ...[
                            // Compact phone / Portrait: Clean "More" Menu preventing layout squashing
                            IconButton(
                              icon: const Icon(CupertinoIcons.ellipsis_circle, color: Colors.white),
                              tooltip: 'More options',
                              onPressed: () => _showMoreMenu(
                                canTrim: _currentIndex < _playlist.length &&
                                    (isLocal || (widget.vfs != null && !isAeroLink)),
                                readOnly: isAeroLink,
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),

              // Center Play/Pause, Next/Previous, & Skip Controls
              Center(
                child: StreamBuilder<bool>(
                  stream: player.stream.playing,
                  builder: (context, snapshot) {
                    final isPlaying = snapshot.data ?? true;
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        // Previous Video Button
                        IconButton(
                          iconSize: 34,
                          tooltip: 'Previous Video',
                          icon: Icon(
                            CupertinoIcons.backward_end_fill,
                            color: _hasPrevious ? Colors.white : Colors.white24,
                          ),
                          onPressed: _hasPrevious
                              ? () {
                                  _playVideoAtIndex(_currentIndex - 1);
                                  _startHideTimer();
                                }
                              : null,
                        ),
                        const SizedBox(width: 16),
                        // -10s Rewind
                        IconButton(
                          iconSize: 40,
                          tooltip: 'Rewind 10s',
                          icon: const Icon(CupertinoIcons.gobackward_10, color: Colors.white),
                          onPressed: () {
                            player.seek(player.state.position - const Duration(seconds: 10));
                            _startHideTimer();
                          },
                        ),
                        const SizedBox(width: 20),
                        // Play / Pause Control
                        Container(
                          width: 72,
                          height: 72,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0x66000000),
                          ),
                          child: IconButton(
                            iconSize: 48,
                            tooltip: isPlaying ? 'Pause' : 'Play',
                            icon: Icon(
                              isPlaying ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                              color: AppleColors.systemBlue,
                            ),
                            onPressed: () {
                              _mediaService.playOrPause();
                              _startHideTimer();
                            },
                          ),
                        ),
                        const SizedBox(width: 20),
                        // +10s Forward
                        IconButton(
                          iconSize: 40,
                          tooltip: 'Forward 10s',
                          icon: const Icon(CupertinoIcons.goforward_10, color: Colors.white),
                          onPressed: () {
                            player.seek(player.state.position + const Duration(seconds: 10));
                            _startHideTimer();
                          },
                        ),
                        const SizedBox(width: 16),
                        // Next Video Button
                        IconButton(
                          iconSize: 34,
                          tooltip: 'Next Video',
                          icon: Icon(
                            CupertinoIcons.forward_end_fill,
                            color: _hasNext ? Colors.white : Colors.white24,
                          ),
                          onPressed: _hasNext
                              ? () {
                                  _playVideoAtIndex(_currentIndex + 1);
                                  _startHideTimer();
                                }
                              : null,
                        ),
                      ],
                    );
                  },
                ),
              ),

              // Bottom Progress Bar
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.only(
                    bottom: MediaQuery.of(context).padding.bottom + 12,
                    left: 20,
                    right: 20,
                    top: 16,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Colors.transparent, Color(0xCC000000)],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                    ),
                  ),
                  child: ValueListenableBuilder<Duration>(
                    valueListenable: _swipeTarget,
                    builder: (context, swipeTarget, _) => StreamBuilder<Duration>(
                    stream: player.stream.position,
                    builder: (context, posSnap) {
                      final pos = _gestureMode == _PlayerGestureMode.seeking
                          ? swipeTarget
                          : posSnap.data ?? player.state.position;
                      final total = player.state.duration;
                      final totalMs = total.inMilliseconds;
                      final displayMs = _scrubSeekMs ??
                          pos.inMilliseconds.clamp(0, totalMs > 0 ? totalMs : 0).toDouble();

                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                _formatDuration(Duration(milliseconds: displayMs.round())),
                                style: const TextStyle(color: Colors.white70, fontSize: 13),
                              ),
                              Text(
                                _formatDuration(total),
                                style: const TextStyle(color: Colors.white70, fontSize: 13),
                              ),
                            ],
                          ),
                          SliderTheme(
                            data: SliderTheme.of(context).copyWith(
                              activeTrackColor: AppleColors.systemBlue,
                              inactiveTrackColor: Colors.white24,
                              thumbColor: Colors.white,
                              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                              overlayColor: const Color(0x330A84FF),
                            ),
                            child: Slider(
                              value: displayMs.clamp(0.0, totalMs > 0 ? totalMs.toDouble() : 1.0),
                              max: totalMs > 0 ? totalMs.toDouble() : 1.0,
                              onChanged: (val) {
                                _startHideTimer();
                                setState(() => _scrubSeekMs = val);
                              },
                              onChangeEnd: (val) {
                                setState(() => _scrubSeekMs = null);
                                player.seek(Duration(milliseconds: val.toInt()));
                                _startHideTimer();
                              },
                            ),
                          ),
                        ],
                      );
                    },
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
          if (_showPracticeBar && !MediaPlayerService.inPip.value && !_minimized) _buildPracticeBar(),
          // Up next: on top of the controls, so they never cover it
            if (_showUpNext && _hasNext && !MediaPlayerService.inPip.value) _buildUpNext(),
          ],
        ),
        ),
      ),
      ),
    ),
  );
}
}

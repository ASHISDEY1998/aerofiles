import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/log_service.dart';
import '../../services/media/media_player_service.dart';
import '../../services/media/playback_history_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/settings_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/player_gesture_layer.dart';
import 'video_trim_screen.dart';

class UniversalVideoPlayerScreen extends StatefulWidget {
  final String title;
  final String playbackUri;
  final List<VfsNode>? playlist;
  final int initialIndex;
  final VfsProvider? vfs;

  const UniversalVideoPlayerScreen({
    super.key,
    required this.title,
    required this.playbackUri,
    this.playlist,
    this.initialIndex = 0,
    this.vfs,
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
  Duration _targetSeekPosition = Duration.zero;
  double _dragAccumulatedDx = 0.0;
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
    _mediaService = MediaPlayerService();
    _playlist = widget.playlist != null ? List<VfsNode>.from(widget.playlist!) : [];
    _currentIndex = widget.initialIndex;
    _currentTitle = widget.title;
    _currentPlaybackUri = widget.playbackUri;

    LogService.instance.info('PLAYER', 'Opening initial video: "$_currentTitle" uri: $_currentPlaybackUri (index: $_currentIndex)');
    _triedModesForVideo.clear();
    _initDeviceSliders();
    _startHideTimer();
    _checkSavedPlaybackPosition();
    // Wait until the Video widget and Android SurfaceProducer mount before opening stream
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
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
      if (params.w != null && params.h != null && params.w! > 0 && params.h! > 0) {
        final isPortraitVideo = params.h! > params.w!;
        setState(() {
          _isLandscape = !isPortraitVideo;
        });
      }
    });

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
      if (total.inSeconds > 0 && pos.inSeconds > 0 && pos.inSeconds % 5 == 0) {
        PlaybackHistoryService.instance.savePosition(_currentPlaybackUri, pos, total);
      }
    });

    // Auto-advance to next video when playback finishes
    _completedSubscription = _mediaService.player.stream.completed.listen((completed) {
      if (completed) {
        PlaybackHistoryService.instance.clearPosition(_currentPlaybackUri);
      }
      if (completed && mounted && _hasNext) {
        _playVideoAtIndex(_currentIndex + 1);
      }
    });

    // Keep controls visible while paused; auto-hide only while actively playing
    _playingSubscription = _mediaService.player.stream.playing.listen((isPlaying) {
      if (!mounted) return;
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
        setState(() => _showControls = false);
      }
    });
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) {
      _startHideTimer();
    } else {
      _hideTimer?.cancel();
    }
  }

  void _toggleOrientation() {
    setState(() {
      _isLandscape = !_isLandscape;
    });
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

    final node = _playlist[index];
    setState(() {
      _currentIndex = index;
      _currentTitle = node.name;
      _isSwitchingVideo = true;
      _playbackError = null;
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
    _targetSeekPosition = _dragStartPosition;
    _dragAccumulatedDx = 0.0;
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
        _dragStartPosition = _mediaService.player.state.position;
        _targetSeekPosition = _dragStartPosition;
        _dragAccumulatedDx = 0.0;
    _volumeGestureStart = _volume;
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
      _dragAccumulatedDx += details.focalPointDelta.dx;
      final deltaSec = (_dragAccumulatedDx * 0.35).round();
      final totalDuration = _mediaService.player.state.duration;
      final newPosSec = (_dragStartPosition.inSeconds + deltaSec).clamp(
        0,
        totalDuration.inSeconds > 0 ? totalDuration.inSeconds : 0,
      );
      setState(() {
        _targetSeekPosition = Duration(seconds: newPosSec);
      });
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

  bool _onScaleEnd(ScaleEndDetails details) {
    final mode = _gestureMode;
    _gestureMode = _PlayerGestureMode.none;

    if (_scale <= 1.05) {
      setState(() {
        _scale = 1.0;
        _panOffset = Offset.zero;
      });
    }

    if (mode == _PlayerGestureMode.pinchZoom) {
      _zoomHudTimer?.cancel();
      _zoomHudTimer = Timer(const Duration(milliseconds: 1500), () {
        if (mounted) setState(() => _showZoomHud = false);
      });
      _startHideTimer();
      return true;
    } else if (mode == _PlayerGestureMode.panZoomed) {
      _startHideTimer();
      return true;
    } else if (mode == _PlayerGestureMode.seeking) {
      _mediaService.player.seek(_targetSeekPosition);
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
  void _confirmDeleteCurrentVideo() {
    if (_playlist.isEmpty || _currentIndex >= _playlist.length) return;
    final currentNode = _playlist[_currentIndex];

    final isAeroLink = widget.vfs is AeroLinkVfs || _currentPlaybackUri.contains('/aerolink/stream');

    if (isAeroLink) {
      _showPlayerToast(
        'Cannot modify remote files. AeroLink storage is read-only.',
        tone: AeroToastTone.warning,
      );
      return;
    }

    final settings = SettingsService.instance;
    final behavior = settings.deleteBehavior;

    if (behavior == DeleteBehavior.recycleBin) {
      _executeDeleteCurrentVideo(currentNode, moveToTrash: true);
      return;
    } else if (behavior == DeleteBehavior.permanent) {
      _confirmPermanentDelete(currentNode);
      return;
    }

    bool moveToTrash = true;
    bool rememberChoice = false;

    showCupertinoDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setDialogState) {
          final isDark = Theme.of(context).brightness == Brightness.dark;

          return CupertinoAlertDialog(
            title: Text('Delete "${currentNode.name}"?'),
            content: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Choose how to delete this video:',
                    style: TextStyle(
                      fontSize: 13,
                      color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Option 1: Move to Recycle Bin
                  GestureDetector(
                    onTap: () => setDialogState(() => moveToTrash = true),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: moveToTrash
                            ? (isDark
                                ? AppleColors.systemBlue.withValues(alpha: 0.2)
                                : AppleColors.systemBlueLight.withValues(alpha: 0.15))
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            moveToTrash ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.circle,
                            color: moveToTrash ? AppleColors.systemBlue : AppleColors.textTertiary,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Move to Recycle Bin',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white : Colors.black,
                                  ),
                                ),
                                Text(
                                  'Safely restore anytime from Trash',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),

                  // Option 2: Delete Permanently
                  GestureDetector(
                    onTap: () => setDialogState(() => moveToTrash = false),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: !moveToTrash
                            ? (isDark
                                ? AppleColors.systemRed.withValues(alpha: 0.2)
                                : AppleColors.systemRed.withValues(alpha: 0.15))
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            !moveToTrash ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.circle,
                            color: !moveToTrash ? AppleColors.systemRed : AppleColors.textTertiary,
                            size: 20,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Delete Permanently',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white : Colors.black,
                                  ),
                                ),
                                Text(
                                  'Cannot be undone. Space is freed now.',
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 14),

                  // Remember choice checkbox
                  GestureDetector(
                    onTap: () => setDialogState(() => rememberChoice = !rememberChoice),
                    child: Row(
                      children: [
                        Icon(
                          rememberChoice ? CupertinoIcons.checkmark_square_fill : CupertinoIcons.square,
                          size: 18,
                          color: rememberChoice ? AppleColors.systemBlue : AppleColors.textTertiary,
                        ),
                        const SizedBox(width: 8),
                        const Expanded(
                          child: Text(
                            'Make this the default choice',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              CupertinoDialogAction(
                child: const Text('Cancel'),
                onPressed: () => Navigator.pop(ctx),
              ),
              CupertinoDialogAction(
                isDestructiveAction: !moveToTrash,
                child: Text(moveToTrash ? 'Move to Bin' : 'Delete'),
                onPressed: () async {
                  Navigator.pop(ctx);
                  if (rememberChoice) {
                    await settings.setDeleteBehavior(
                      moveToTrash ? DeleteBehavior.recycleBin : DeleteBehavior.permanent,
                    );
                  }
                  _executeDeleteCurrentVideo(currentNode, moveToTrash: moveToTrash);
                },
              ),
            ],
          );
        },
      ),
    );
  }

  void _confirmPermanentDelete(VfsNode node) {
    showCupertinoDialog(
      context: context,
      builder: (ctx) => CupertinoAlertDialog(
        title: Text('Permanently delete "${node.name}"?'),
        content: const Text('This cannot be undone and will permanently remove this video from your storage.'),
        actions: [
          CupertinoDialogAction(
            child: const Text('Cancel'),
            onPressed: () => Navigator.pop(ctx),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            child: const Text('Delete Permanently'),
            onPressed: () {
              Navigator.pop(ctx);
              _executeDeleteCurrentVideo(node, moveToTrash: false);
            },
          ),
        ],
      ),
    );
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
      await vfsProvider.delete(node.path, moveToTrash: moveToTrash);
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
        _showPlayerToast('Failed to delete video: $e', tone: AeroToastTone.error);
      }
    }
  }

  @override
  void dispose() {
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

    _mediaService.onMediaNext = null;
    _mediaService.onMediaPrevious = null;
    _mediaService.setSystemBrightness(-1.0);

    // Persist position upon exit
    PlaybackHistoryService.instance.savePosition(
      _currentPlaybackUri,
      _mediaService.player.state.position,
      _mediaService.player.state.duration,
    );

    _mediaService.dispose();

    // Restore edge-to-edge UI and unlock all orientations for tablets and phones
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([]);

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
    final isDark = Theme.of(context).brightness == Brightness.dark;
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
      builder: (ctx) => CupertinoActionSheet(
        title: const Text('Video Decoder Engine'),
        message: Text(
          'Switch Hardware / Software decoding (MX-style fallback)\n'
          'Video: $dims ($vCodec) • Surface: $surfaceText',
        ),
        actions: [
          ...VideoDecoderMode.values.map((mode) {
            final isSelected = mode == current;
            return CupertinoActionSheetAction(
              onPressed: () {
                Navigator.pop(ctx);
                if (mode != current) {
                  _triedModesForVideo.clear();
                  _switchDecoderAndReload(mode, byUser: true);
                }
              },
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      if (isSelected) ...[
                        const Icon(CupertinoIcons.checkmark_alt, color: AppleColors.systemBlue, size: 18),
                        const SizedBox(width: 6),
                      ],
                      Text(
                        mode.title,
                        style: TextStyle(
                          color: isSelected
                              ? AppleColors.systemBlue
                              : (isDark ? Colors.white : Colors.black),
                          fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    mode.subtitle,
                    style: TextStyle(
                      fontSize: 11,
                      color: isDark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                ],
              ),
            );
          }),
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.pop(ctx);
              _showPlaybackLogSheet();
            },
            child: const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(CupertinoIcons.doc_text_search, size: 18, color: AppleColors.systemTeal),
                SizedBox(width: 8),
                Text(
                  'View / Share Playback Log',
                  style: TextStyle(color: AppleColors.systemTeal, fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Cancel'),
        ),
      ),
    );
  }

  Future<void> _showPlaybackLogSheet() async {
    final wasPlaying = _mediaService.player.state.playing;
    if (wasPlaying) {
      await _mediaService.pause();
    }
    final report = await _mediaService.buildDiagnosticReport(
      title: _currentTitle,
      uri: _currentPlaybackUri,
    );
    if (!mounted) return;

    final isDark = Theme.of(context).brightness == Brightness.dark;
    showCupertinoModalPopup(
      context: context,
      builder: (modalCtx) => Material(
        color: Colors.transparent,
        child: DefaultTextStyle(
          style: TextStyle(
            color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
            decoration: TextDecoration.none,
            fontFamily: '.SF Pro Text',
          ),
          child: Container(
            height: MediaQuery.of(context).size.height * 0.85,
            decoration: BoxDecoration(
              color: isDark ? AppleColors.darkElevated : AppleColors.lightCard,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
            ),
            child: SafeArea(
              top: false,
              child: Column(
                children: [
                  const SizedBox(height: 8),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: isDark ? Colors.white24 : Colors.black26,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        CupertinoButton(
                          padding: EdgeInsets.zero,
                          onPressed: () => Navigator.pop(modalCtx),
                          child: const Text('Close', style: TextStyle(decoration: TextDecoration.none)),
                        ),
                        Text(
                          'Playback Debug Log',
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                            color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                            decoration: TextDecoration.none,
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              onPressed: () async {
                                try {
                                  final tmpDir = await getTemporaryDirectory();
                                  final f = File('${tmpDir.path}/aerofiles_video_log.txt');
                                  await f.writeAsString(report, flush: true);
                                  await SharePlus.instance.share(
                                    ShareParams(
                                      files: [XFile(f.path)],
                                      subject: 'AeroFiles Video Playback Log',
                                    ),
                                  );
                                } catch (e) {
                                  if (mounted) {
                                    _showPlayerToast('Share failed: $e', tone: AeroToastTone.error);
                                  }
                                }
                              },
                              child: const Text('Share', style: TextStyle(decoration: TextDecoration.none)),
                            ),
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              onPressed: () async {
                                await Clipboard.setData(ClipboardData(text: report));
                                if (modalCtx.mounted) Navigator.pop(modalCtx);
                                if (mounted) {
                                  _showPlayerToast(
                                    'Playback log copied to clipboard',
                                    tone: AeroToastTone.success,
                                  );
                                }
                              },
                              child: const Text('Copy', style: TextStyle(fontWeight: FontWeight.w700, decoration: TextDecoration.none)),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(14),
                      child: SelectableText(
                        report,
                        style: TextStyle(
                          fontFamily: 'Courier',
                          fontSize: 11,
                          height: 1.4,
                          color: isDark ? Colors.white70 : Colors.black87,
                          decoration: TextDecoration.none,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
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
      HapticFeedback.mediumImpact();
    }
    setState(() => _showResumeBanner = false);
  }

  void _dismissResumeBanner() {
    _resumeBannerTimer?.cancel();
    PlaybackHistoryService.instance.clearPosition(_currentPlaybackUri);
    setState(() => _showResumeBanner = false);
  }

  void _onDoubleTapAt(Offset localPosition) {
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
      HapticFeedback.mediumImpact();
      return;
    }

    if (dx < screenWidth * 0.35) {
      // Seek Backward 10s
      final target = currentPos - const Duration(seconds: 10);
      _mediaService.seek(target < Duration.zero ? Duration.zero : target);
      HapticFeedback.lightImpact();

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
      HapticFeedback.lightImpact();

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
      HapticFeedback.mediumImpact();
    }
  }

  Future<void> _enterPipMode() async {
    try {
      setState(() {
        _showControls = false;
        _scale = 1.0;
        _panOffset = Offset.zero;
      });
      const channel = MethodChannel('com.aerofiles.app/storage');
      final entered = await channel.invokeMethod<bool>('enterPipMode');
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
              borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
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
          builder: (ctx) => CupertinoActionSheet(
            title: const Text('Available Subtitle Files'),
            message: const Text('Select a subtitle file to load'),
            actions: [
              ...subs.map((f) => CupertinoActionSheetAction(
                onPressed: () {
                  _mediaService.setSubtitleTrack(SubtitleTrack.uri(f.path, title: p.basename(f.path)));
                  Navigator.pop(ctx);
                  _showPlayerToast(
                    'Loaded subtitle: ${p.basename(f.path)}',
                    tone: AeroToastTone.success,
                  );
                },
                child: Text(p.basename(f.path)),
              )),
            ],
            cancelButton: CupertinoActionSheetAction(
              child: const Text('Cancel'),
              onPressed: () => Navigator.pop(ctx),
            ),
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
      builder: (ctx) => CupertinoActionSheet(
        title: const Text('Playback Speed'),
        actions: [
          for (final s in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
            CupertinoActionSheetAction(
              onPressed: () {
                Navigator.pop(ctx);
                setState(() => _playbackSpeed = s);
                _mediaService.setRate(s);
              },
              child: Text(
                '${s}x${_playbackSpeed == s ? " ✓" : ""}',
                style: TextStyle(
                  color: _playbackSpeed == s ? AppleColors.systemBlue : null,
                  fontWeight: _playbackSpeed == s ? FontWeight.bold : FontWeight.normal,
                ),
              ),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          child: const Text('Cancel'),
          onPressed: () => Navigator.pop(ctx),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final player = _mediaService.player;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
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
        child: Scaffold(
          backgroundColor: Colors.black,
      body: Stack(
        children: [
          // Video Output with Pinch-to-Zoom & Pan (IgnorePointer ensures native/texture layers never block screen taps)
          Positioned.fill(
            child: IgnorePointer(
              child: Center(
                child: ClipRect(
                  child: Transform(
                    alignment: Alignment.center,
                    // ignore: deprecated_member_use
                    transform: Matrix4.identity()
                      // ignore: deprecated_member_use
                      ..translate(_panOffset.dx, _panOffset.dy)
                      // ignore: deprecated_member_use
                      ..scale(_scale),
                    child: Video(
                      controller: _mediaService.controller,
                      width: double.infinity,
                      height: double.infinity,
                      fit: _videoFit,
                      controls: NoVideoControls,
                    ),
                  ),
                ),
              ),
            ),
          ),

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
                if (!isBuffering && !_isSwitchingVideo) return const SizedBox.shrink();
                return const Center(
                  child: CupertinoActivityIndicator(radius: 20, color: Colors.white),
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

            // Horizontal Swipe Seek Preview Pill (commits once on release)
            if (_gestureMode == _PlayerGestureMode.seeking)
              Center(
                child: IgnorePointer(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xCC000000),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: Colors.white24, width: 0.8),
                    ),
                    child: Text(
                      _formatDuration(_targetSeekPosition),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        decoration: TextDecoration.none,
                      ),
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
                      const Text(
                        'Unable to Play Video',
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
                        children: [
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
                            onPressed: _showPlaybackLogSheet,
                            child: const Text('Debug Log', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600)),
                          ),
                          CupertinoButton(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                            color: Colors.white12,
                            borderRadius: BorderRadius.circular(12),
                            onPressed: () {
                              if (_playlist.isNotEmpty && _currentIndex >= 0 && _currentIndex < _playlist.length) {
                                FileOperationService.instance.openWith(_playlist[_currentIndex]);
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

            // Always-available low-profile Show Controls corner pill when controls are hidden
            if (!_showControls)
              Positioned(
                top: MediaQuery.of(context).padding.top + 10,
                right: 14,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () {
                      setState(() => _showControls = true);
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

            // Controls Overlay
            if (_showControls) ...[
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
                      final isAeroLink = widget.vfs is AeroLinkVfs || _currentPlaybackUri.contains('/aerolink/stream');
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
                          // 1-tap Playback Debug Log button
                          IconButton(
                            icon: const Icon(CupertinoIcons.doc_text_search, color: Colors.white, size: 20),
                            tooltip: 'Playback Debug Log',
                            onPressed: _showPlaybackLogSheet,
                          ),
                          // Rotate Screen Toggle Button
                          IconButton(
                            icon: Icon(
                              _isLandscape ? CupertinoIcons.device_phone_portrait : CupertinoIcons.device_phone_landscape,
                              color: Colors.white,
                            ),
                            tooltip: _isLandscape ? 'Switch to Portrait' : 'Switch to Landscape',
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
                            PopupMenuButton<double>(
                              icon: const Icon(CupertinoIcons.speedometer, color: Colors.white),
                              tooltip: 'Speed',
                              color: AppleColors.darkElevated,
                              onSelected: (speed) {
                                setState(() => _playbackSpeed = speed);
                                _mediaService.setRate(speed);
                              },
                              itemBuilder: (ctx) => [
                                for (final s in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0])
                                  PopupMenuItem(
                                    value: s,
                                    child: Text(
                                      '${s}x',
                                      style: TextStyle(
                                        color: _playbackSpeed == s ? AppleColors.systemBlue : Colors.white,
                                        fontWeight: _playbackSpeed == s ? FontWeight.bold : FontWeight.normal,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            IconButton(
                              icon: Icon(
                                CupertinoIcons.trash,
                                color: isAeroLink ? Colors.white38 : Colors.white,
                              ),
                              tooltip: isAeroLink ? 'AeroLink files cannot be deleted' : 'Delete Video',
                              onPressed: _confirmDeleteCurrentVideo,
                            ),
                          ] else ...[
                            // Compact phone / Portrait: Clean "More" Menu preventing layout squashing
                            PopupMenuButton<String>(
                              icon: const Icon(CupertinoIcons.ellipsis_circle, color: Colors.white),
                              tooltip: 'More options',
                              color: AppleColors.darkElevated,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                              onSelected: (val) async {
                                switch (val) {
                                  case 'open_with':
                                    if (_currentIndex < _playlist.length) {
                                      FileOperationService.instance.openWith(_playlist[_currentIndex]);
                                    }
                                    break;
                                  case 'trim':
                                    if (_currentIndex < _playlist.length) {
                                      _mediaService.pause();
                                      final currentNode = _playlist[_currentIndex];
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
                                    break;
                                  case 'pip':
                                    _enterPipMode();
                                    break;
                                  case 'subtitles':
                                    _showTrackSheet(isAudio: false);
                                    break;
                                  case 'audio':
                                    _showTrackSheet(isAudio: true);
                                    break;
                                  case 'speed':
                                    _showSpeedSelector();
                                    break;
                                  case 'debug_log':
                                    _showPlaybackLogSheet();
                                    break;
                                  case 'delete':
                                    _confirmDeleteCurrentVideo();
                                    break;
                                }
                              },
                              itemBuilder: (ctx) => [
                                const PopupMenuItem(
                                  value: 'open_with',
                                  child: Row(
                                    children: [
                                      Icon(CupertinoIcons.arrow_up_right_square, color: Colors.white, size: 20),
                                      SizedBox(width: 12),
                                      Text('Open in External App', style: TextStyle(color: Colors.white)),
                                    ],
                                  ),
                                ),
                                if (isLocal && _currentIndex < _playlist.length)
                                  const PopupMenuItem(
                                    value: 'trim',
                                    child: Row(
                                      children: [
                                        Icon(CupertinoIcons.scissors, color: Colors.white, size: 20),
                                        SizedBox(width: 12),
                                        Text('Trim Video', style: TextStyle(color: Colors.white)),
                                      ],
                                    ),
                                  ),
                                const PopupMenuItem(
                                  value: 'pip',
                                  child: Row(
                                    children: [
                                      Icon(Icons.picture_in_picture_alt_rounded, color: Colors.white, size: 20),
                                      SizedBox(width: 12),
                                      Text('Picture-in-Picture', style: TextStyle(color: Colors.white)),
                                    ],
                                  ),
                                ),
                                const PopupMenuItem(
                                  value: 'subtitles',
                                  child: Row(
                                    children: [
                                      Icon(CupertinoIcons.captions_bubble, color: Colors.white, size: 20),
                                      SizedBox(width: 12),
                                      Text('Subtitles', style: TextStyle(color: Colors.white)),
                                    ],
                                  ),
                                ),
                                const PopupMenuItem(
                                  value: 'audio',
                                  child: Row(
                                    children: [
                                      Icon(CupertinoIcons.speaker_2, color: Colors.white, size: 20),
                                      SizedBox(width: 12),
                                      Text('Audio Tracks', style: TextStyle(color: Colors.white)),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'speed',
                                  child: Row(
                                    children: [
                                      const Icon(CupertinoIcons.speedometer, color: Colors.white, size: 20),
                                      const SizedBox(width: 12),
                                      Text('Speed (${_playbackSpeed}x)', style: const TextStyle(color: Colors.white)),
                                    ],
                                  ),
                                ),
                                const PopupMenuItem(
                                  value: 'debug_log',
                                  child: Row(
                                    children: [
                                      Icon(CupertinoIcons.doc_text_search, color: AppleColors.systemTeal, size: 20),
                                      SizedBox(width: 12),
                                      Text('Playback Debug Log', style: TextStyle(color: AppleColors.systemTeal)),
                                    ],
                                  ),
                                ),
                                PopupMenuItem(
                                  value: 'delete',
                                  child: Row(
                                    children: [
                                      Icon(
                                        CupertinoIcons.trash,
                                        color: isAeroLink ? Colors.grey : AppleColors.systemRed,
                                        size: 20,
                                      ),
                                      const SizedBox(width: 12),
                                      Text(
                                        isAeroLink ? 'Delete (Read-only)' : 'Delete Video',
                                        style: TextStyle(
                                          color: isAeroLink ? Colors.grey : AppleColors.systemRed,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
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
                  child: StreamBuilder<Duration>(
                    stream: player.stream.position,
                    builder: (context, posSnap) {
                      final pos = posSnap.data ?? Duration.zero;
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
            ],
          ],
        ),
      ),
    ),
  );
}
}

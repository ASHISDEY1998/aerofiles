import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../models/vfs_node.dart';
import '../../services/log_service.dart';
import '../../services/media/media_player_service.dart';
import '../../services/media/playback_history_service.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/native_video_surface.dart';
import 'universal_video_player_screen.dart';

/// A video that keeps playing in a small player above the app, as on YouTube.
class MiniPlayerSession {
  final MediaPlayerService service;
  final List<VfsNode> playlist;
  final int index;
  final VfsProvider? vfs;
  final String title;
  final String uri;

  const MiniPlayerSession({
    required this.service,
    required this.playlist,
    required this.index,
    required this.vfs,
    required this.title,
    required this.uri,
  });
}

class MiniPlayer {
  MiniPlayer._();

  /// The video in the mini player, or null when there is none.
  static final ValueNotifier<MiniPlayerSession?> session = ValueNotifier(null);

  static void show(MiniPlayerSession s) {
    if (session.value != null && session.value!.service != s.service) close();
    session.value = s;
    LogService.instance.info('PLAYER', 'Mini player: "${s.title}"');
  }

  /// Stops the video and closes the mini player.
  static Future<void> close() async {
    final s = session.value;
    if (s == null) return;
    session.value = null;
    final state = s.service.player.state;
    await PlaybackHistoryService.instance.savePosition(s.uri, state.position, state.duration);
    LogService.instance.info('PLAYER', 'Mini player closed');
    try {
      await s.service.stop();
    } catch (_) {}
    s.service.dispose();
  }

  /// Back to full screen, with the video playing on where it was.
  static void expand(NavigatorState navigator) {
    final s = session.value;
    if (s == null) return;
    session.value = null;
    navigator.push(
      CupertinoPageRoute(
        builder: (_) => UniversalVideoPlayerScreen(
          title: s.title,
          playbackUri: s.uri,
          playlist: s.playlist,
          initialIndex: s.index,
          vfs: s.vfs,
          resumeService: s.service,
        ),
      ),
    );
  }
}

/// Shows the mini player above every screen of the app.
class MiniPlayerHost extends StatelessWidget {
  final Widget child;
  final GlobalKey<NavigatorState> navigatorKey;

  const MiniPlayerHost({super.key, required this.child, required this.navigatorKey});

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        child,
        ValueListenableBuilder<MiniPlayerSession?>(
          valueListenable: MiniPlayer.session,
          builder: (context, s, _) {
            if (s == null) return const SizedBox.shrink();
            return _MiniPlayerWindow(
              key: ValueKey(s.service),
              session: s,
              onExpand: () {
                final navigator = navigatorKey.currentState;
                if (navigator != null) MiniPlayer.expand(navigator);
              },
            );
          },
        ),
      ],
    );
  }
}

/// A small video window in the bottom right corner, like Picture-in-Picture: tap for its
/// controls, swipe it sideways to close it.
class _MiniPlayerWindow extends StatefulWidget {
  final MiniPlayerSession session;
  final VoidCallback onExpand;

  const _MiniPlayerWindow({super.key, required this.session, required this.onExpand});

  @override
  State<_MiniPlayerWindow> createState() => _MiniPlayerWindowState();
}

class _MiniPlayerWindowState extends State<_MiniPlayerWindow> {
  bool _controls = false;
  Timer? _hide;

  /// The window's long side.
  static const _long = 208.0;

  @override
  void dispose() {
    _hide?.cancel();
    super.dispose();
  }

  void _showControls() {
    setState(() => _controls = !_controls);
    _hide?.cancel();
    if (_controls) _hide = Timer(const Duration(seconds: 3), () => mounted ? setState(() => _controls = false) : null);
  }

  @override
  Widget build(BuildContext context) {
    final service = widget.session.service;
    final player = service.player;
    final params = player.state.videoParams;
    final w = (params.dw ?? params.w ?? 16).toDouble();
    final h = (params.dh ?? params.h ?? 9).toDouble();
    // The video's own shape: wide videos lie, phone videos stand
    final portrait = h > w;
    final size = portrait ? const Size(_long * 9 / 16, _long) : const Size(_long, _long * 9 / 16);

    return Positioned(
      right: 12,
      // Above the tab bar
      bottom: MediaQuery.paddingOf(context).bottom + 76,
      width: size.width,
      height: size.height,
      child: Dismissible(
        key: const ValueKey('mini_player'),
        direction: DismissDirection.horizontal,
        onDismissed: (_) => MiniPlayer.close(),
        child: Material(
          color: Colors.black,
          elevation: 10,
          borderRadius: BorderRadius.circular(12),
          clipBehavior: Clip.antiAlias,
          child: GestureDetector(
            key: const ValueKey('mini_player_window'),
            behavior: HitTestBehavior.opaque,
            onTap: _controls ? widget.onExpand : _showControls,
            onDoubleTap: widget.onExpand,
            child: Stack(
              fit: StackFit.expand,
              children: [
                // A see-through window: the video is drawn behind the app
                const CustomPaint(painter: _ClearPainter()),
                NativeVideoSurface(
                  controller: service.controller,
                  fit: BoxFit.contain,
                  scale: 1,
                  pan: Offset.zero,
                ),
                IgnorePointer(
                  ignoring: !_controls,
                  child: AnimatedOpacity(
                    opacity: _controls ? 1 : 0,
                    duration: const Duration(milliseconds: 180),
                    child: ColoredBox(
                      color: const Color(0x66000000),
                      child: Stack(
                        children: [
                          Positioned(
                            top: 0,
                            left: 0,
                            child: IconButton(
                              key: const ValueKey('mini_player_expand'),
                              icon: const Icon(CupertinoIcons.fullscreen, color: Colors.white, size: 20),
                              tooltip: 'Full screen',
                              onPressed: widget.onExpand,
                            ),
                          ),
                          Positioned(
                            top: 0,
                            right: 0,
                            child: IconButton(
                              key: const ValueKey('mini_player_close'),
                              icon: const Icon(CupertinoIcons.xmark, color: Colors.white, size: 20),
                              tooltip: 'Close',
                              onPressed: MiniPlayer.close,
                            ),
                          ),
                          Center(
                            child: StreamBuilder<bool>(
                              stream: player.stream.playing,
                              initialData: player.state.playing,
                              builder: (context, snap) {
                                final playing = snap.data ?? false;
                                return IconButton(
                                  key: const ValueKey('mini_player_play'),
                                  iconSize: 34,
                                  icon: Icon(
                                    playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                                    color: Colors.white,
                                  ),
                                  tooltip: playing ? 'Pause' : 'Play',
                                  onPressed: () {
                                    service.playOrPause();
                                    _hide?.cancel();
                                    _hide = Timer(const Duration(seconds: 3),
                                        () => mounted ? setState(() => _controls = false) : null);
                                  },
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: StreamBuilder<Duration>(
                    stream: player.stream.position,
                    builder: (context, _) {
                      final total = player.state.duration.inMilliseconds;
                      final at = player.state.position.inMilliseconds;
                      return LinearProgressIndicator(
                        value: total > 0 ? (at / total).clamp(0.0, 1.0) : 0,
                        minHeight: 2.5,
                        backgroundColor: Colors.white24,
                        color: AppleColors.systemRed,
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Clears what the app drew here, so the native video behind it shows.
class _ClearPainter extends CustomPainter {
  const _ClearPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..blendMode = BlendMode.clear);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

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
            return Positioned(
              left: 8,
              right: 8,
              // Above the tab bar
              bottom: MediaQuery.paddingOf(context).bottom + 72,
              child: _MiniPlayerCard(
                key: ValueKey(s.service),
                session: s,
                onExpand: () {
                  final navigator = navigatorKey.currentState;
                  if (navigator != null) MiniPlayer.expand(navigator);
                },
              ),
            );
          },
        ),
      ],
    );
  }
}

class _MiniPlayerCard extends StatelessWidget {
  final MiniPlayerSession session;
  final VoidCallback onExpand;

  const _MiniPlayerCard({super.key, required this.session, required this.onExpand});

  static const _height = 64.0;

  @override
  Widget build(BuildContext context) {
    final player = session.service.player;
    final name = session.playlist.isNotEmpty && session.index < session.playlist.length
        ? session.playlist[session.index].name
        : session.title;
    return Dismissible(
      key: const ValueKey('mini_player'),
      direction: DismissDirection.horizontal,
      onDismissed: (_) => MiniPlayer.close(),
      child: Material(
        color: const Color(0xF21C1C1E),
        elevation: 8,
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: const ValueKey('mini_player_expand'),
          onTap: onExpand,
          child: SizedBox(
            height: _height + 2,
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      SizedBox(
                        width: _height * 16 / 9,
                        height: _height,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            // A see-through window: the video is drawn behind the app
                            const CustomPaint(painter: _ClearPainter()),
                            NativeVideoSurface(
                              controller: session.service.controller,
                              fit: BoxFit.contain,
                              scale: 1,
                              pan: Offset.zero,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                            ),
                            const SizedBox(height: 2),
                            const Text(
                              'Tap to open • swipe to close',
                              maxLines: 1,
                              style: TextStyle(color: Colors.white54, fontSize: 11.5),
                            ),
                          ],
                        ),
                      ),
                      StreamBuilder<bool>(
                        stream: player.stream.playing,
                        initialData: player.state.playing,
                        builder: (context, snap) {
                          final playing = snap.data ?? false;
                          return IconButton(
                            key: const ValueKey('mini_player_play'),
                            icon: Icon(
                              playing ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
                              color: Colors.white,
                            ),
                            tooltip: playing ? 'Pause' : 'Play',
                            onPressed: () => session.service.playOrPause(),
                          );
                        },
                      ),
                      IconButton(
                        key: const ValueKey('mini_player_close'),
                        icon: const Icon(CupertinoIcons.xmark, color: Colors.white70, size: 20),
                        tooltip: 'Close',
                        onPressed: MiniPlayer.close,
                      ),
                    ],
                  ),
                ),
                StreamBuilder<Duration>(
                  stream: player.stream.position,
                  builder: (context, _) {
                    final total = player.state.duration.inMilliseconds;
                    final at = player.state.position.inMilliseconds;
                    return LinearProgressIndicator(
                      value: total > 0 ? (at / total).clamp(0.0, 1.0) : 0,
                      minHeight: 2,
                      backgroundColor: Colors.white12,
                      color: AppleColors.systemRed,
                    );
                  },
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

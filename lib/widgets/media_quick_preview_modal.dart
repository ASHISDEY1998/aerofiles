import 'dart:io';
import 'dart:ui';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../models/vfs_node.dart';
import '../services/media/thumbnail_service.dart';
import '../services/vfs/vfs_provider.dart';
import '../theme/apple_theme.dart';
import '../services/file_operation_service.dart';

enum MediaQuickPreviewAction {
  toggleSelect,
  openFullscreen,
  delete,
}

class MediaQuickPreviewModal extends StatefulWidget {
  final VfsNode node;
  final VfsProvider? vfs;
  final bool isSelected;
  final bool readOnly;

  const MediaQuickPreviewModal({
    super.key,
    required this.node,
    this.vfs,
    this.isSelected = false,
    this.readOnly = false,
  });

  static Future<MediaQuickPreviewAction?> show(
    BuildContext context, {
    required VfsNode node,
    VfsProvider? vfs,
    bool isSelected = false,
    bool readOnly = false,
  }) {
    return showGeneralDialog<MediaQuickPreviewAction>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Dismiss preview',
      barrierColor: Colors.black.withValues(alpha: 0.72),
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (ctx, animation, secondaryAnimation) => MediaQuickPreviewModal(
        node: node,
        vfs: vfs,
        isSelected: isSelected,
        readOnly: readOnly,
      ),
      transitionBuilder: (ctx, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(parent: animation, curve: Curves.easeOutBack);
        return FadeTransition(
          opacity: animation,
          child: ScaleTransition(
            scale: Tween<double>(begin: 0.92, end: 1.0).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  @override
  State<MediaQuickPreviewModal> createState() => _MediaQuickPreviewModalState();
}

class _MediaQuickPreviewModalState extends State<MediaQuickPreviewModal> {
  Player? _previewPlayer;
  VideoController? _previewController;
  bool _isMuted = true;
  bool _isPlaying = true;
  bool _videoInitFailed = false;
  String? _resolvedUri;

  @override
  void initState() {
    super.initState();
    if (widget.node.isVideo) {
      _initVideoPreview();
    } else if (widget.node.isImage && widget.node.remoteStorageId != null && widget.vfs != null) {
      widget.vfs!.getPlaybackUri(widget.node.path).then((uri) {
        if (mounted) setState(() => _resolvedUri = uri);
      });
    }
  }

  Future<void> _initVideoPreview() async {
    try {
      String uri = widget.node.path;
      if (widget.vfs != null) {
        uri = await widget.vfs!.getPlaybackUri(widget.node.path);
      }
      if (uri.startsWith('/') && (uri.contains('#') || uri.contains('?'))) {
        uri = Uri.file(uri).toString();
      }
      if (!mounted) return;

      MediaKit.ensureInitialized();
      final player = Player(
        configuration: const PlayerConfiguration(
          title: 'AeroFiles Quick Preview',
          bufferSize: 16 * 1024 * 1024,
        ),
      );
      final controller = VideoController(
        player,
        configuration: const VideoControllerConfiguration(
          hwdec: 'mediacodec-copy',
          enableHardwareAcceleration: true,
        ),
      );

      _previewPlayer = player;
      _previewController = controller;
      if (mounted) {
        setState(() {});
      }
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;

      try {
        final dynamic native = player.platform;
        if (native != null) {
          await native.waitForPlayerInitialization;
          await native.waitForVideoControllerInitializationIfAttached;
          await native.setProperty('vd-lavc-dr', 'no', waitForInitialization: false);
          await native.setProperty('fbo-format', 'rgba8', waitForInitialization: false);
        }
      } catch (_) {}

      bool retriedSw = false;
      player.stream.error.listen((err) async {
        if (err.trim().isNotEmpty && !retriedSw && mounted) {
          retriedSw = true;
          try {
            final dynamic native = player.platform;
            await native?.setProperty('hwdec', 'no', waitForInitialization: false);
            await native?.setProperty('vf', 'format=yuv420p', waitForInitialization: false);
            await player.open(Media(uri), play: true);
          } catch (_) {}
        }
      });

      await player.setPlaylistMode(PlaylistMode.single);
      await player.setVolume(0.0); // Muted peek by default
      await player.open(Media(uri), play: true);
    } catch (_) {
      if (mounted) {
        setState(() => _videoInitFailed = true);
      }
    }
  }

  @override
  void dispose() {
    _previewPlayer?.dispose();
    super.dispose();
  }

  void _toggleMute() {
    final p = _previewPlayer;
    if (p == null) return;
    setState(() {
      _isMuted = !_isMuted;
    });
    p.setVolume(_isMuted ? 0.0 : 80.0);
  }

  void _togglePlayPause() {
    final p = _previewPlayer;
    if (p == null) return;
    setState(() {
      _isPlaying = !_isPlaying;
    });
    p.playOrPause();
  }

  Widget _buildImagePreview(double maxHeight) {
    final node = widget.node;
    Widget imgWidget;

    if (node.path.startsWith('http://') || node.path.startsWith('https://')) {
      imgWidget = Image.network(
        node.path,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _buildFallbackIcon(CupertinoIcons.photo),
      );
    } else if (node.remoteStorageId != null && widget.vfs != null) {
      if (_resolvedUri == null) {
        return SizedBox(
          height: 220,
          child: const Center(child: CupertinoActivityIndicator(color: Colors.white)),
        );
      }
      imgWidget = Image.network(
        _resolvedUri!,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _buildFallbackIcon(CupertinoIcons.photo),
      );
    } else {
      imgWidget = Image.file(
        File(node.path),
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _buildFallbackIcon(CupertinoIcons.photo),
      );
    }

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight, minHeight: 160),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Container(
          color: Colors.black,
          width: double.infinity,
          child: imgWidget,
        ),
      ),
    );
  }

  Widget _buildVideoPreview(double maxHeight) {
    final controller = _previewController;
    final previewHeight = maxHeight.clamp(190.0, 270.0);

    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        height: previewHeight,
        width: double.infinity,
        color: Colors.black,
        child: Stack(
          alignment: Alignment.center,
          children: [
            if (controller != null && !_videoInitFailed)
              GestureDetector(
                onTap: _togglePlayPause,
                child: Video(
                  controller: controller,
                  fit: BoxFit.contain,
                  controls: NoVideoControls,
                ),
              )
            else if (_videoInitFailed)
              FutureBuilder(
                future: ThumbnailService.instance.getVideoThumbnail(widget.node.path),
                builder: (ctx, snap) {
                  if (snap.hasData && snap.data != null) {
                    return Image.memory(snap.data!, fit: BoxFit.contain);
                  }
                  return _buildFallbackIcon(CupertinoIcons.play_rectangle_fill);
                },
              )
            else
              const CupertinoActivityIndicator(color: Colors.white, radius: 14),

            // Top-left live preview badge
            Positioned(
              top: 10,
              left: 10,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: Colors.white24, width: 0.5),
                ),
                child: const Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(CupertinoIcons.play_fill, color: AppleColors.systemBlue, size: 11),
                    SizedBox(width: 4),
                    Text(
                      'VIDEO PREVIEW',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // Top-right mute / unmute button
            if (controller != null && !_videoInitFailed)
              Positioned(
                top: 10,
                right: 10,
                child: GestureDetector(
                  onTap: _toggleMute,
                  child: Container(
                    padding: const EdgeInsets.all(7),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.65),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white24, width: 0.5),
                    ),
                    child: Icon(
                      _isMuted ? CupertinoIcons.speaker_slash_fill : CupertinoIcons.speaker_2_fill,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                ),
              ),

            // Center play icon overlay when paused
            if (!_isPlaying)
              IgnorePointer(
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.55),
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(CupertinoIcons.play_fill, color: Colors.white, size: 28),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildFallbackIcon(IconData icon) {
    return SizedBox(
      height: 180,
      child: Center(
        child: Icon(icon, color: Colors.white30, size: 56),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final size = MediaQuery.of(context).size;
    final maxMediaHeight = (size.height * 0.44).clamp(180.0, 380.0);

    return Material(
      color: Colors.transparent,
      child: DefaultTextStyle(
        style: TextStyle(
          color: isDark ? Colors.white : AppleColors.textPrimaryLight,
          decoration: TextDecoration.none,
          fontFamily: '.SF Pro Text',
        ),
        child: GestureDetector(
          onTap: () => Navigator.of(context).pop(),
          behavior: HitTestBehavior.opaque,
          child: SafeArea(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
                child: GestureDetector(
                  onTap: () {}, // Prevent backdrop dismiss when tapping inside preview card
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(22),
                      child: BackdropFilter(
                        filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                        child: Container(
                          decoration: BoxDecoration(
                            color: isDark ? const Color(0xEB1C1C1E) : const Color(0xF5FFFFFF),
                            borderRadius: BorderRadius.circular(22),
                            border: Border.all(
                              color: isDark ? const Color(0x33FFFFFF) : const Color(0x22000000),
                              width: 0.8,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.55),
                                blurRadius: 30,
                                offset: const Offset(0, 12),
                              ),
                            ],
                          ),
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // Header Row
                              Row(
                                children: [
                                  Icon(
                                    widget.node.isVideo
                                        ? CupertinoIcons.play_rectangle_fill
                                        : CupertinoIcons.photo_fill,
                                    color: widget.node.isVideo
                                        ? AppleColors.catVideos
                                        : AppleColors.catImages,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          widget.node.name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                                            fontSize: 14,
                                            fontWeight: FontWeight.w600,
                                            decoration: TextDecoration.none,
                                          ),
                                        ),
                                        Text(
                                          '${widget.node.formattedSize} • ${widget.node.formattedDate}',
                                          style: TextStyle(
                                            color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                            fontSize: 11,
                                            decoration: TextDecoration.none,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  CupertinoButton(
                                    padding: const EdgeInsets.all(8),
                                    minimumSize: const Size(38, 38),
                                    onPressed: () => FileOperationService.instance.showInfo(context, [widget.node]),
                                    child: const Icon(
                                      CupertinoIcons.info_circle,
                                      color: AppleColors.systemBlue,
                                      size: 22,
                                      semanticLabel: 'Info',
                                    ),
                                  ),
                                  CupertinoButton(
                                    padding: const EdgeInsets.all(4),
                                    minimumSize: const Size(28, 28),
                                    onPressed: () => Navigator.of(context).pop(),
                                    child: Icon(
                                      CupertinoIcons.xmark_circle_fill,
                                      color: isDark ? Colors.white38 : Colors.black26,
                                      size: 22,
                                    ),
                                  ),
                                ],
                              ),

                              const SizedBox(height: 12),

                              // Static Image or Live Small Video Preview
                              if (widget.node.isVideo)
                                _buildVideoPreview(maxMediaHeight)
                              else
                                _buildImagePreview(maxMediaHeight),

                              const SizedBox(height: 14),

                              // Quick Actions Bar
                              Row(
                                children: [
                                  Expanded(
                                    child: _PreviewActionButton(
                                      icon: widget.isSelected
                                          ? CupertinoIcons.checkmark_circle_fill
                                          : CupertinoIcons.checkmark_circle,
                                      label: widget.isSelected ? 'Deselect' : 'Select',
                                      color: AppleColors.systemBlue,
                                      isDark: isDark,
                                      onTap: () => Navigator.of(context).pop(MediaQuickPreviewAction.toggleSelect),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: _PreviewActionButton(
                                      icon: CupertinoIcons.arrow_up_left_arrow_down_right,
                                      label: 'Open',
                                      color: isDark ? Colors.white : AppleColors.textPrimaryLight,
                                      isDark: isDark,
                                      onTap: () => Navigator.of(context).pop(MediaQuickPreviewAction.openFullscreen),
                                    ),
                                  ),
                                  if (!widget.readOnly) ...[
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: _PreviewActionButton(
                                        icon: CupertinoIcons.trash,
                                        label: 'Delete',
                                        color: AppleColors.systemRed,
                                        isDark: isDark,
                                        onTap: () => Navigator.of(context).pop(MediaQuickPreviewAction.delete),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PreviewActionButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final bool isDark;
  final VoidCallback onTap;

  const _PreviewActionButton({
    required this.icon,
    required this.label,
    required this.color,
    required this.isDark,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return CupertinoButton(
      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
      color: isDark ? const Color(0xFF2C2C2E) : const Color(0xFFE5E5EA),
      borderRadius: BorderRadius.circular(12),
      onPressed: onTap,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: color, size: 16),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: 12,
                fontWeight: FontWeight.w600,
                decoration: TextDecoration.none,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

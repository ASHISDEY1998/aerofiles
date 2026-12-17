import 'dart:async';
import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../services/log_service.dart';
import '../../services/recycle_bin_service.dart';
import '../../services/settings_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';

class ImageViewerScreen extends StatefulWidget {
  final List<VfsNode> images;
  final int initialIndex;
  final VfsProvider? vfs;

  const ImageViewerScreen({
    super.key,
    required this.images,
    required this.initialIndex,
    this.vfs,
  });

  @override
  State<ImageViewerScreen> createState() => _ImageViewerScreenState();
}

class _ImageViewerScreenState extends State<ImageViewerScreen> with SingleTickerProviderStateMixin {
  late final PageController _pageController;
  late int _currentIndex;
  late List<VfsNode> _imageList;
  bool _showBars = true;
  bool _hasDeletedAny = false;
  final Map<int, TransformationController> _transformControllers = {};

  late final AnimationController _zoomAnimController;
  Animation<Matrix4>? _zoomAnimation;
  TapDownDetails? _doubleTapDetails;
  bool _isZoomed = false;
  int _activePointers = 0;

  bool get _isReadOnly {
    if (widget.vfs is AeroLinkVfs) return true;
    if (_imageList.isNotEmpty && _currentIndex < _imageList.length) {
      final cur = _imageList[_currentIndex];
      if (cur.path.contains('/aerolink/stream') || cur.path.startsWith('http://') || cur.path.startsWith('https://')) {
        return true;
      }
    }
    return false;
  }

  void _confirmDeleteCurrentImage() {
    if (_imageList.isEmpty || _currentIndex >= _imageList.length) return;
    final currentImage = _imageList[_currentIndex];

    if (_isReadOnly) {
      AeroToast.show(
        context,
        message: 'Cannot modify remote files. AeroLink storage is read-only.',
        tone: AeroToastTone.warning,
        position: AeroToastPosition.top,
        topOffset: MediaQuery.of(context).padding.top + 64,
      );
      return;
    }

    // Network drives have no Recycle Bin: deleting there is always final, so always ask
    if (widget.vfs != null && widget.vfs is! LocalVfs) {
      _confirmPermanentDelete(currentImage);
      return;
    }

    final settings = SettingsService.instance;
    final behavior = settings.deleteBehavior;

    if (behavior == DeleteBehavior.recycleBin) {
      _executeDeleteCurrentImage(currentImage, moveToTrash: true);
      return;
    } else if (behavior == DeleteBehavior.permanent) {
      _confirmPermanentDelete(currentImage);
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
            title: Text('Delete "${currentImage.name}"?'),
            content: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Choose how to delete this image:',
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
                  _executeDeleteCurrentImage(currentImage, moveToTrash: moveToTrash);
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
        content: const Text('This cannot be undone and will permanently remove this image from your storage.'),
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
              _executeDeleteCurrentImage(node, moveToTrash: false);
            },
          ),
        ],
      ),
    );
  }

  Future<void> _executeDeleteCurrentImage(VfsNode node, {required bool moveToTrash}) async {
    LogService.instance.info('IMAGE', 'Delete requested for "${node.name}" (moveToTrash: $moveToTrash)');
    _hasDeletedAny = true;

    try {
      final vfsProvider = widget.vfs ?? LocalVfs();
      if (moveToTrash) {
        RecycleBinService.instance.clearRecentlyTrashed();
      }
      if (!await vfsProvider.delete(node.path, moveToTrash: moveToTrash)) {
        throw Exception('"${node.name}" could not be deleted');
      }
      await RecycleBinService.notifyMediaScanner(node.path);
      LogService.instance.info('IMAGE', 'Successfully deleted "${node.name}" from storage');

      final deletedIndex = _currentIndex;
      final remainingEmpty = _imageList.length <= 1;

      if (remainingEmpty) {
        if (mounted) {
          final navContext = Navigator.of(context).context;
          _imageList.removeAt(deletedIndex);
          Navigator.pop(context, true);
          if (navContext.mounted) {
            AeroToast.show(
              navContext,
              message: moveToTrash
                  ? '"${node.name}" moved to Recycle Bin'
                  : '"${node.name}" permanently deleted',
              tone: moveToTrash ? AeroToastTone.trash : AeroToastTone.error,
              actionLabel: moveToTrash ? 'Undo' : null,
              onAction: moveToTrash
                  ? () async {
                      final restored = await RecycleBinService.instance.restoreRecentlyTrashed();
                      if (navContext.mounted) {
                        AeroToast.show(
                          navContext,
                          message: restored > 0 ? 'Restored "${node.name}"' : 'Failed to restore image',
                          tone: restored > 0 ? AeroToastTone.success : AeroToastTone.error,
                        );
                      }
                    }
                  : null,
            );
          }
        }
        return;
      }

      setState(() {
        _imageList.removeAt(deletedIndex);
        _currentIndex = _currentIndex.clamp(0, _imageList.length - 1);
        _pageController.jumpToPage(_currentIndex);
      });

      if (mounted) {
        final topPad = MediaQuery.of(context).padding.top;
        AeroToast.show(
          context,
          message: moveToTrash
              ? '"${node.name}" moved to Recycle Bin'
              : '"${node.name}" permanently deleted',
          tone: moveToTrash ? AeroToastTone.trash : AeroToastTone.error,
          position: AeroToastPosition.top,
          topOffset: topPad + 64,
          actionLabel: moveToTrash ? 'Undo' : null,
          onAction: moveToTrash
              ? () async {
                  final restored = await RecycleBinService.instance.restoreRecentlyTrashed();
                  if (mounted && restored > 0) {
                    final insertAt = deletedIndex.clamp(0, _imageList.length);
                    setState(() {
                      _imageList.insert(insertAt, node);
                      _currentIndex = insertAt;
                    });
                    _pageController.jumpToPage(insertAt);
                    AeroToast.show(
                      context,
                      message: 'Restored "${node.name}"',
                      tone: AeroToastTone.success,
                      position: AeroToastPosition.top,
                      topOffset: MediaQuery.of(context).padding.top + 64,
                    );
                  }
                }
              : null,
        );
      }
    } catch (e) {
      LogService.instance.error('IMAGE', 'Failed to delete image: $e');
      if (mounted) {
        AeroToast.show(
          context,
          message: e.toString().replaceFirst('Exception: ', ''),
          tone: AeroToastTone.error,
          position: AeroToastPosition.top,
          topOffset: MediaQuery.of(context).padding.top + 64,
        );
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _imageList = List.from(widget.images);
    _currentIndex = widget.initialIndex.clamp(0, _imageList.isEmpty ? 0 : _imageList.length - 1);
    _pageController = PageController(initialPage: _currentIndex);
    _zoomAnimController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    );
  }

  @override
  void dispose() {
    _zoomAnimController.dispose();
    _pageController.dispose();
    for (final c in _transformControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  TransformationController _getController(int index) {
    return _transformControllers.putIfAbsent(index, () => TransformationController());
  }

  void _toggleBars() {
    setState(() => _showBars = !_showBars);
  }

  void _animateZoomMatrix(
    TransformationController controller,
    Matrix4 begin,
    Matrix4 end,
    bool targetZoomed,
  ) {
    _zoomAnimController.stop();
    _zoomAnimation = Matrix4Tween(begin: begin, end: end).animate(
      CurvedAnimation(parent: _zoomAnimController, curve: Curves.easeOutCubic),
    );
    void listener() {
      controller.value = _zoomAnimation!.value;
    }

    _zoomAnimController.removeListener(listener);
    _zoomAnimController.addListener(listener);
    setState(() => _isZoomed = targetZoomed);
    _zoomAnimController.forward(from: 0.0).whenComplete(() {
      _zoomAnimController.removeListener(listener);
    });
  }

  void _handleDoubleTap(int index, Size viewportSize) {
    final controller = _getController(index);
    final currentScale = controller.value.getMaxScaleOnAxis();
    if (currentScale > 1.05) {
      _animateZoomMatrix(controller, controller.value, Matrix4.identity(), false);
    } else {
      const targetScale = 2.5;
      final tapPos = _doubleTapDetails?.localPosition ??
          Offset(viewportSize.width / 2, viewportSize.height / 2);
      final maxTx = viewportSize.width * (targetScale - 1.0);
      final maxTy = viewportSize.height * (targetScale - 1.0);
      final tx = (-tapPos.dx * (targetScale - 1.0)).clamp(-maxTx, 0.0);
      final ty = (-tapPos.dy * (targetScale - 1.0)).clamp(-maxTy, 0.0);

      final endMatrix = Matrix4.diagonal3Values(targetScale, targetScale, 1.0)
        ..setTranslationRaw(tx, ty, 0.0);
      _animateZoomMatrix(controller, controller.value, endMatrix, true);
    }
  }

  Widget _buildImageWidget(VfsNode node) {
    if (node.path.startsWith('http://') || node.path.startsWith('https://')) {
      return Image.network(
        node.path,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => _buildFallback(),
      );
    }

    if (node.remoteStorageId != null && widget.vfs != null) {
      // Remote image on SMB / WebDAV / SFTP: resolve streaming URI
      return FutureBuilder<String>(
        future: widget.vfs!.getPlaybackUri(node.path),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(
              child: CupertinoActivityIndicator(radius: 14, color: Colors.white),
            );
          }
          if (snapshot.hasData && snapshot.data!.isNotEmpty) {
            return Image.network(
              snapshot.data!,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) => _buildFallback(),
            );
          }
          return _buildFallback();
        },
      );
    }

    // Local device image
    return Image.file(
      File(node.path),
      fit: BoxFit.contain,
      errorBuilder: (_, _, _) => _buildFallback(),
    );
  }

  Widget _buildFallback() {
    return const Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(CupertinoIcons.photo, color: Colors.white24, size: 80),
        SizedBox(height: 12),
        Text(
          'Could not render image preview',
          style: TextStyle(color: Colors.white54, fontSize: 13),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_imageList.isEmpty) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) Navigator.pop(context, _hasDeletedAny);
        },
        child: Scaffold(
          backgroundColor: Colors.black,
          appBar: CupertinoNavigationBar(
            backgroundColor: Colors.transparent,
            leading: CupertinoButton(
              padding: EdgeInsets.zero,
              onPressed: () => Navigator.pop(context, _hasDeletedAny),
              child: const Icon(CupertinoIcons.chevron_back, color: Colors.white, size: 28),
            ),
          ),
          body: const Center(
            child: Text('No images to view', style: TextStyle(color: Colors.white70)),
          ),
        ),
      );
    }

    final currentImage = _imageList[_currentIndex];

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) {
          Navigator.pop(context, _hasDeletedAny);
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Stack(
          children: [
            // Image PageView with Zoom and Smooth Horizontal Paging
            PageView.builder(
              controller: _pageController,
              physics: (_isZoomed || _activePointers >= 2)
                  ? const NeverScrollableScrollPhysics()
                  : const BouncingScrollPhysics(),
              itemCount: _imageList.length,
              onPageChanged: (index) {
                final zoomed = _getController(index).value.getMaxScaleOnAxis() > 1.02;
                setState(() {
                  _currentIndex = index;
                  _isZoomed = zoomed;
                });
              },
              itemBuilder: (context, index) {
                final node = _imageList[index];
                final controller = _getController(index);

                return LayoutBuilder(
                  builder: (context, constraints) {
                    return _ZoomableImagePage(
                      key: ValueKey('zoom_page_${node.path}'),
                      controller: controller,
                      viewportSize: constraints.biggest,
                      onSingleTap: _toggleBars,
                      onDoubleTapDown: (details) => _doubleTapDetails = details,
                      onDoubleTap: () => _handleDoubleTap(index, constraints.biggest),
                      onPointerCountChanged: (count) {
                        if (mounted) {
                          setState(() => _activePointers = count);
                        }
                      },
                      onZoomChanged: (zoomed) {
                        if (mounted && zoomed != _isZoomed && index == _currentIndex) {
                          setState(() => _isZoomed = zoomed);
                        }
                      },
                      onSnapReset: () {
                        _animateZoomMatrix(controller, controller.value, Matrix4.identity(), false);
                      },
                      child: SizedBox(
                        width: constraints.maxWidth,
                        height: constraints.maxHeight,
                        child: Center(child: _buildImageWidget(node)),
                      ),
                    );
                  },
                );
              },
            ),

            // Top Apple Navigation Bar
            if (_showBars)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.only(
                    top: MediaQuery.of(context).padding.top + 6,
                    bottom: 14,
                    left: 12,
                    right: 16,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Color(0xEE000000), Colors.transparent],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                    ),
                  ),
                  child: Row(
                    children: [
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: () => Navigator.pop(context, _hasDeletedAny),
                        child: const Icon(CupertinoIcons.chevron_back, color: Colors.white, size: 28),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              currentImage.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 16,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              '${_currentIndex + 1} of ${_imageList.length} • ${currentImage.formattedSize}',
                              style: const TextStyle(color: Colors.white70, fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            // Bottom Action Bar (Share, Details, Delete)
            if (_showBars)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: Container(
                  padding: EdgeInsets.only(
                    top: 14,
                    bottom: MediaQuery.of(context).padding.bottom + 12,
                    left: 24,
                    right: 24,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      colors: [Colors.transparent, Color(0xEE000000)],
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                    ),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: () {
                          FileOperationService.instance.shareItems(context, [currentImage], onTop: true);
                        },
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.share, color: Colors.white, size: 22),
                            SizedBox(height: 4),
                            Text('Share', style: TextStyle(color: Colors.white70, fontSize: 11)),
                          ],
                        ),
                      ),
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: () {
                          FileOperationService.instance.showFileInfo(context, currentImage);
                        },
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.info_circle, color: Colors.white, size: 22),
                            SizedBox(height: 4),
                            Text('Details', style: TextStyle(color: Colors.white70, fontSize: 11)),
                          ],
                        ),
                      ),
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        onPressed: _confirmDeleteCurrentImage,
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.trash, color: AppleColors.systemRed, size: 22),
                            SizedBox(height: 4),
                            Text('Delete', style: TextStyle(color: AppleColors.systemRed, fontSize: 11)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SmartZoomScaleRecognizer extends ScaleGestureRecognizer {
  final bool Function() canPanWithSingleFinger;
  final int Function() getPointerCount;

  _SmartZoomScaleRecognizer({
    required this.canPanWithSingleFinger,
    required this.getPointerCount,
  });

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerMoveEvent &&
        getPointerCount() < 2 &&
        !canPanWithSingleFinger()) {
      resolve(GestureDisposition.rejected);
      return;
    }
    super.handleEvent(event);
  }
}

class _ZoomableImagePage extends StatefulWidget {
  final TransformationController controller;
  final Size viewportSize;
  final VoidCallback onSingleTap;
  final GestureTapDownCallback onDoubleTapDown;
  final VoidCallback onDoubleTap;
  final ValueChanged<int> onPointerCountChanged;
  final ValueChanged<bool> onZoomChanged;
  final VoidCallback onSnapReset;
  final Widget child;

  const _ZoomableImagePage({
    super.key,
    required this.controller,
    required this.viewportSize,
    required this.onSingleTap,
    required this.onDoubleTapDown,
    required this.onDoubleTap,
    required this.onPointerCountChanged,
    required this.onZoomChanged,
    required this.onSnapReset,
    required this.child,
  });

  @override
  State<_ZoomableImagePage> createState() => _ZoomableImagePageState();
}

class _ZoomableImagePageState extends State<_ZoomableImagePage> {
  final Set<int> _activePointerIds = {};
  double _scaleStart = 1.0;
  Offset _referenceFocalPoint = Offset.zero;

  bool get _isZoomed => widget.controller.value.getMaxScaleOnAxis() > 1.02;

  void _onScaleStart(ScaleStartDetails details) {
    _scaleStart = widget.controller.value.getMaxScaleOnAxis();
    _referenceFocalPoint = widget.controller.toScene(details.localFocalPoint);
  }

  void _onScaleUpdate(ScaleUpdateDetails details) {
    final w = widget.viewportSize.width;
    final h = widget.viewportSize.height;
    final currentScale = widget.controller.value.getMaxScaleOnAxis();

    final desiredScale = details.pointerCount >= 2 || details.scale != 1.0
        ? (_scaleStart * details.scale).clamp(1.0, 5.0)
        : currentScale;

    final rawTx = details.localFocalPoint.dx - _referenceFocalPoint.dx * desiredScale;
    final rawTy = details.localFocalPoint.dy - _referenceFocalPoint.dy * desiredScale;

    final minTx = -(w * (desiredScale - 1.0));
    final minTy = -(h * (desiredScale - 1.0));
    final tx = desiredScale <= 1.0 ? 0.0 : rawTx.clamp(minTx, 0.0);
    final ty = desiredScale <= 1.0 ? 0.0 : rawTy.clamp(minTy, 0.0);

    widget.controller.value = Matrix4.diagonal3Values(desiredScale, desiredScale, 1.0)
      ..setTranslationRaw(tx, ty, 0.0);

    // Re-anchor focal point if translation hit a viewport boundary
    if ((tx - rawTx).abs() > 0.5 || (ty - rawTy).abs() > 0.5) {
      _referenceFocalPoint = widget.controller.toScene(details.localFocalPoint);
    }

    widget.onZoomChanged(desiredScale > 1.02);
  }

  void _onScaleEnd(ScaleEndDetails details) {
    final scale = widget.controller.value.getMaxScaleOnAxis();
    if (scale <= 1.02) {
      if (widget.controller.value != Matrix4.identity()) {
        widget.onSnapReset();
      } else {
        widget.onZoomChanged(false);
      }
    } else {
      widget.onZoomChanged(true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerDown: (e) {
        _activePointerIds.add(e.pointer);
        widget.onPointerCountChanged(_activePointerIds.length);
      },
      onPointerUp: (e) {
        _activePointerIds.remove(e.pointer);
        widget.onPointerCountChanged(_activePointerIds.length);
      },
      onPointerCancel: (e) {
        _activePointerIds.remove(e.pointer);
        widget.onPointerCountChanged(_activePointerIds.length);
      },
      child: ClipRect(
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            _SmartZoomScaleRecognizer: GestureRecognizerFactoryWithHandlers<_SmartZoomScaleRecognizer>(
              () => _SmartZoomScaleRecognizer(
                canPanWithSingleFinger: () => _isZoomed,
                getPointerCount: () => _activePointerIds.length,
              ),
              (_SmartZoomScaleRecognizer instance) {
                instance
                  ..onStart = _onScaleStart
                  ..onUpdate = _onScaleUpdate
                  ..onEnd = _onScaleEnd;
              },
            ),
            DoubleTapGestureRecognizer: GestureRecognizerFactoryWithHandlers<DoubleTapGestureRecognizer>(
              () => DoubleTapGestureRecognizer(),
              (DoubleTapGestureRecognizer instance) {
                instance
                  ..onDoubleTapDown = widget.onDoubleTapDown
                  ..onDoubleTap = widget.onDoubleTap;
              },
            ),
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              () => TapGestureRecognizer(),
              (TapGestureRecognizer instance) {
                instance.onTap = widget.onSingleTap;
              },
            ),
          },
          child: AnimatedBuilder(
            animation: widget.controller,
            builder: (context, child) {
              return Transform(
                key: const ValueKey('zoom_transform'),
                transform: widget.controller.value,
                child: child,
              );
            },
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

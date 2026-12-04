import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import '../theme/apple_theme.dart';

enum AeroToastTone { info, success, warning, error, trash }

enum AeroToastPosition { bottom, top }

/// Unified compact floating toaster for AeroFiles.
///
/// Supports an optional compact trailing action button (e.g. `Undo`),
/// auto-dismisses after [duration], and closes smoothly when dragged to the
/// right or downward (bottom).
class AeroToast {
  static OverlayEntry? _activeEntry;
  static Timer? _dismissTimer;

  /// Displays a standard floating toast in the root [Overlay].
  ///
  /// Any previously visible toast is replaced immediately.
  static void show(
    BuildContext context, {
    required String message,
    AeroToastTone tone = AeroToastTone.info,
    IconData? icon,
    Color? iconColor,
    String? actionLabel,
    VoidCallback? onAction,
    VoidCallback? onDismiss,
    Duration duration = const Duration(seconds: 4),
    AeroToastPosition position = AeroToastPosition.bottom,
    double? bottomOffset,
    double? topOffset,
  }) {
    final overlay = Overlay.maybeOf(context, rootOverlay: true) ??
        Overlay.maybeOf(context);
    if (overlay == null) return;

    dismiss();

    final media = MediaQuery.maybeOf(context);
    final padBottom = media?.padding.bottom ?? 0.0;
    final padTop = media?.padding.top ?? 0.0;
    final resolvedBottom = bottomOffset ?? (padBottom + 24.0);
    final resolvedTop = topOffset ?? (padTop + 16.0);

    late OverlayEntry entry;
    void closeToast() {
      _dismissTimer?.cancel();
      _dismissTimer = null;
      if (_activeEntry == entry) {
        _activeEntry = null;
      }
      if (entry.mounted) {
        entry.remove();
      }
      onDismiss?.call();
    }

    void startTimer() {
      _dismissTimer?.cancel();
      _dismissTimer = Timer(duration, closeToast);
    }

    entry = OverlayEntry(
      builder: (overlayCtx) {
        return Positioned(
          left: 16,
          right: 16,
          bottom: position == AeroToastPosition.bottom ? resolvedBottom : null,
          top: position == AeroToastPosition.top ? resolvedTop : null,
          child: Center(
            child: AeroToastCard(
              message: message,
              tone: tone,
              icon: icon,
              iconColor: iconColor,
              actionLabel: actionLabel,
              onAction: onAction == null
                  ? null
                  : () {
                      closeToast();
                      onAction();
                    },
              onDragStart: () => _dismissTimer?.cancel(),
              onDragCancelOrSnapBack: startTimer,
              onDismissRequested: closeToast,
            ),
          ),
        );
      },
    );

    _activeEntry = entry;
    overlay.insert(entry);
    startTimer();
  }

  /// Dismisses the currently visible toast, if any.
  static void dismiss() {
    _dismissTimer?.cancel();
    _dismissTimer = null;
    final existing = _activeEntry;
    _activeEntry = null;
    if (existing != null && existing.mounted) {
      existing.remove();
    }
  }
}

/// Interactive pill/card UI rendered by [AeroToast].
///
/// Supports dragging toward the right (`+dx`) or bottom (`+dy`) to close.
class AeroToastCard extends StatefulWidget {
  final String message;
  final AeroToastTone tone;
  final IconData? icon;
  final Color? iconColor;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback onDismissRequested;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragCancelOrSnapBack;

  const AeroToastCard({
    super.key,
    required this.message,
    this.tone = AeroToastTone.info,
    this.icon,
    this.iconColor,
    this.actionLabel,
    this.onAction,
    required this.onDismissRequested,
    this.onDragStart,
    this.onDragCancelOrSnapBack,
  });

  @override
  State<AeroToastCard> createState() => _AeroToastCardState();
}

class _AeroToastCardState extends State<AeroToastCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _enterController;
  late final Animation<double> _fadeAnimation;
  Offset _dragOffset = Offset.zero;

  @override
  void initState() {
    super.initState();
    _enterController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
    );
    _fadeAnimation = CurvedAnimation(
      parent: _enterController,
      curve: Curves.easeOutCubic,
    );
    _enterController.forward();
  }

  @override
  void dispose() {
    _enterController.dispose();
    super.dispose();
  }

  IconData _resolvedIcon() {
    if (widget.icon != null) return widget.icon!;
    switch (widget.tone) {
      case AeroToastTone.trash:
        return CupertinoIcons.trash_fill;
      case AeroToastTone.success:
        return CupertinoIcons.checkmark_circle_fill;
      case AeroToastTone.warning:
        return CupertinoIcons.exclamationmark_circle_fill;
      case AeroToastTone.error:
        return CupertinoIcons.xmark_circle_fill;
      case AeroToastTone.info:
        return CupertinoIcons.info_circle_fill;
    }
  }

  Color _resolvedIconColor(bool isDark) {
    if (widget.iconColor != null) return widget.iconColor!;
    switch (widget.tone) {
      case AeroToastTone.trash:
        return AppleColors.systemOrange;
      case AeroToastTone.success:
        return AppleColors.systemGreen;
      case AeroToastTone.warning:
        return AppleColors.systemOrange;
      case AeroToastTone.error:
        return AppleColors.systemRed;
      case AeroToastTone.info:
        return isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight;
    }
  }

  void _handlePanStart(DragStartDetails details) {
    widget.onDragStart?.call();
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    setState(() {
      _dragOffset = Offset(
        (_dragOffset.dx + details.delta.dx).clamp(0.0, 280.0),
        (_dragOffset.dy + details.delta.dy).clamp(0.0, 140.0),
      );
    });
  }

  void _handlePanEnd(DragEndDetails details) {
    final vx = details.velocity.pixelsPerSecond.dx;
    final vy = details.velocity.pixelsPerSecond.dy;
    final shouldDismiss = _dragOffset.dx > 52 ||
        _dragOffset.dy > 28 ||
        vx > 320 ||
        vy > 240;

    if (shouldDismiss) {
      widget.onDismissRequested();
    } else {
      setState(() => _dragOffset = Offset.zero);
      widget.onDragCancelOrSnapBack?.call();
    }
  }

  void _handlePanCancel() {
    if (_dragOffset != Offset.zero) {
      setState(() => _dragOffset = Offset.zero);
    }
    widget.onDragCancelOrSnapBack?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dragFraction = math.max(
      _dragOffset.dx / 120.0,
      _dragOffset.dy / 64.0,
    ).clamp(0.0, 0.75);
    final dragOpacity = (1.0 - dragFraction).clamp(0.25, 1.0);

    final bgColor = isDark
        ? const Color(0xF21C1C1E)
        : const Color(0xF7FFFFFF);
    final borderColor = isDark
        ? const Color(0x2EFFFFFF)
        : AppleColors.lightBorderStroke;
    final textColor = isDark
        ? AppleColors.textPrimary
        : AppleColors.textPrimaryLight;
    final actionBg = (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight)
        .withValues(alpha: 0.16);
    final actionColor = isDark
        ? AppleColors.systemBlue
        : AppleColors.systemBlueLight;

    return FadeTransition(
      opacity: _fadeAnimation,
      child: Transform.translate(
        offset: _dragOffset,
        child: Opacity(
          opacity: dragOpacity,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: _handlePanStart,
            onPanUpdate: _handlePanUpdate,
            onPanEnd: _handlePanEnd,
            onPanCancel: _handlePanCancel,
            child: Material(
              color: Colors.transparent,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Container(
                  padding: EdgeInsets.only(
                    left: 14,
                    right: widget.actionLabel != null ? 8 : 14,
                    top: 9,
                    bottom: 9,
                  ),
                  decoration: BoxDecoration(
                    color: bgColor,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: borderColor, width: 0.8),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.16),
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _resolvedIcon(),
                        size: 17,
                        color: _resolvedIconColor(isDark),
                      ),
                      const SizedBox(width: 9),
                      Flexible(
                        child: Text(
                          widget.message,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: textColor,
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            height: 1.25,
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ),
                      if (widget.actionLabel != null && widget.onAction != null) ...[
                        const SizedBox(width: 10),
                        InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: widget.onAction,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 11,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: actionBg,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Text(
                              widget.actionLabel!,
                              style: TextStyle(
                                color: actionColor,
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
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

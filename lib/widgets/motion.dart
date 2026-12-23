import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../services/feedback_service.dart';
import '../theme/tokens.dart';

/// Fades + lifts a list/grid item into place once, shortly after its list loads. Items scrolled
/// back into view after the entrance window render instantly (no replay). Honors Reduce Motion.
///
/// [epoch] is the moment the list's data was set; pass the same value to every item so their
/// staggered delays line up. [index] is the item's position (the stagger is capped so long lists
/// don't wait).
class AnimatedEntrance extends StatefulWidget {
  const AnimatedEntrance({
    super.key,
    required this.index,
    required this.epoch,
    required this.child,
  });

  final int index;
  final DateTime epoch;
  final Widget child;

  @override
  State<AnimatedEntrance> createState() => _AnimatedEntranceState();
}

class _AnimatedEntranceState extends State<AnimatedEntrance> with SingleTickerProviderStateMixin {
  AnimationController? _controller;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    final delayMs = math.min(widget.index, 12) * AppMotion.stagger.inMilliseconds;
    final windowMs = delayMs + AppMotion.base.inMilliseconds;
    final elapsedMs = DateTime.now().difference(widget.epoch).inMilliseconds;

    if (elapsedMs >= windowMs) {
      _done = true; // Entrance already happened for this batch — show instantly.
      return;
    }

    _controller = AnimationController(vsync: this, duration: AppMotion.base);
    final waitMs = delayMs - elapsedMs;
    if (waitMs <= 0) {
      _controller!.forward();
    } else {
      Future.delayed(Duration(milliseconds: waitMs), () {
        if (mounted) _controller!.forward();
      });
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done || _controller == null || MediaQuery.of(context).disableAnimations) {
      return widget.child;
    }
    final t = CurvedAnimation(parent: _controller!, curve: AppMotion.standard);
    return AnimatedBuilder(
      animation: t,
      child: widget.child,
      builder: (context, child) => Opacity(
        opacity: t.value,
        child: Transform.translate(
          offset: Offset(0, 10 * (1 - t.value)),
          child: child,
        ),
      ),
    );
  }
}

/// Wraps a tappable surface so it scales down slightly while pressed, with optional haptic/sound
/// on release. Use for tiles and cards that don't already use an InkWell. Honors Reduce Motion.
class Pressable extends StatefulWidget {
  const Pressable({
    super.key,
    required this.child,
    this.onTap,
    this.onLongPress,
    this.pressedScale = 0.96,
    this.feedback = true,
    this.borderRadius,
  });

  final Widget child;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;
  final bool feedback;
  final BorderRadius? borderRadius;

  @override
  State<Pressable> createState() => _PressableState();
}

class _PressableState extends State<Pressable> {
  bool _pressed = false;

  void _set(bool v) {
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    final reduce = MediaQuery.of(context).disableAnimations;
    final scale = (_pressed && !reduce) ? widget.pressedScale : 1.0;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _set(true),
      onTapUp: (_) => _set(false),
      onTapCancel: () => _set(false),
      onTap: widget.onTap == null
          ? null
          : () {
              if (widget.feedback) AppFeedback.tap();
              widget.onTap!();
            },
      onLongPress: widget.onLongPress == null
          ? null
          : () {
              if (widget.feedback) AppFeedback.select();
              widget.onLongPress!();
            },
      child: AnimatedScale(
        scale: scale,
        duration: AppMotion.fast,
        curve: AppMotion.standard,
        child: widget.child,
      ),
    );
  }
}

import 'dart:async';
import 'package:flutter/widgets.dart';

class _TrackedTouch {
  final Offset startGlobal;
  final Offset startLocal;
  bool expired = false;
  Timer? timer;

  _TrackedTouch({
    required this.startGlobal,
    required this.startLocal,
  });
}

/// Reliable video-player gesture overlay supporting instant single-tap control
/// toggling (`0ms` delay), fast double-tap actions, and 1/2-finger drag/pinch
/// gestures without locking out taps when controls auto-hide or when a palm/
/// thumb rests on the tablet bezel edge.
class PlayerGestureLayer extends StatefulWidget {
  final VoidCallback onSingleTap;
  final void Function(Offset localPosition) onDoubleTap;
  final void Function(ScaleStartDetails details) onScaleStart;
  final void Function(ScaleUpdateDetails details) onScaleUpdate;

  /// Invoked when a scale/drag gesture finishes.
  /// Must return `true` if a zoom, pan, seek, brightness, or volume gesture
  /// actually engaged so small stationary jitter is still treated as a tap.
  final bool Function(ScaleEndDetails details) onScaleEnd;

  final Widget? child;

  const PlayerGestureLayer({
    super.key,
    required this.onSingleTap,
    required this.onDoubleTap,
    required this.onScaleStart,
    required this.onScaleUpdate,
    required this.onScaleEnd,
    this.child,
  });

  @override
  State<PlayerGestureLayer> createState() => _PlayerGestureLayerState();
}

class _PlayerGestureLayerState extends State<PlayerGestureLayer> {
  final Map<int, _TrackedTouch> _touches = {};
  bool _handledInCurrentCycle = false;

  Offset? _lastTapPos;
  Timer? _doubleTapWindowTimer;

  @override
  void dispose() {
    _doubleTapWindowTimer?.cancel();
    for (final t in _touches.values) {
      t.timer?.cancel();
    }
    _touches.clear();
    super.dispose();
  }

  void _dispatchTap(Offset localPos) {
    if (_lastTapPos != null && (localPos - _lastTapPos!).distance < 56.0) {
      _doubleTapWindowTimer?.cancel();
      _lastTapPos = null;
      widget.onDoubleTap(localPos);
    } else {
      _lastTapPos = localPos;
      _doubleTapWindowTimer?.cancel();
      _doubleTapWindowTimer = Timer(const Duration(milliseconds: 280), () {
        _lastTapPos = null;
      });
      widget.onSingleTap();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        _handledInCurrentCycle = false;
        _touches.remove(event.pointer)?.timer?.cancel();
        final touch = _TrackedTouch(
          startGlobal: event.position,
          startLocal: event.localPosition,
        );
        touch.timer = Timer(const Duration(milliseconds: 450), () {
          touch.expired = true;
        });
        _touches[event.pointer] = touch;
      },
      onPointerUp: (event) {
        final touch = _touches.remove(event.pointer);
        touch?.timer?.cancel();
        if (touch != null && !touch.expired && !_handledInCurrentCycle) {
          final dist = (event.position - touch.startGlobal).distance;
          if (dist < 22.0) {
            final localPos = touch.startLocal;
            Future.microtask(() {
              if (mounted && !_handledInCurrentCycle) {
                _handledInCurrentCycle = true;
                _dispatchTap(localPos);
              }
            });
          }
        }
      },
      onPointerCancel: (event) {
        _touches.remove(event.pointer)?.timer?.cancel();
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (details) {
          if (!_handledInCurrentCycle) {
            _handledInCurrentCycle = true;
            _dispatchTap(details.localPosition);
          }
        },
        onScaleStart: widget.onScaleStart,
        onScaleUpdate: widget.onScaleUpdate,
        onScaleEnd: (details) {
          final consumedByDragOrZoom = widget.onScaleEnd(details);
          if (consumedByDragOrZoom) {
            _handledInCurrentCycle = true;
          }
        },
        child: widget.child ?? const SizedBox.expand(),
      ),
    );
  }
}

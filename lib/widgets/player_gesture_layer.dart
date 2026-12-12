import 'dart:async';
import 'dart:math' as math;
import 'package:flutter/widgets.dart';

/// Reliable video-player gesture overlay supporting instant single-tap control
/// toggling (`0ms` delay), fast double-tap actions, and 1/2-finger drag/pinch
/// gestures without ever locking out taps when controls auto-hide.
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
  int _activeCount = 0;
  bool _wasMultiTouch = false;
  Offset _downPos = Offset.zero;
  Offset _downLocalPos = Offset.zero;
  bool _withinTapHoldWindow = true;
  bool _handledInCurrentTouch = false;

  Offset? _lastTapPos;
  Timer? _doubleTapWindowTimer;
  Timer? _tapHoldTimer;
  Timer? _staleTouchTimer;

  @override
  void dispose() {
    _doubleTapWindowTimer?.cancel();
    _tapHoldTimer?.cancel();
    _staleTouchTimer?.cancel();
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
        if (_activeCount <= 0) {
          _activeCount = 0;
          _wasMultiTouch = false;
        }
        _activeCount++;
        // Guard against missed cancel events on Android bezel/edge touches.
        _staleTouchTimer?.cancel();
        _staleTouchTimer = Timer(const Duration(seconds: 2), () {
          _activeCount = 0;
          _wasMultiTouch = false;
        });

        if (_activeCount == 1) {
          _downPos = event.position;
          _downLocalPos = event.localPosition;
          _handledInCurrentTouch = false;
          _withinTapHoldWindow = true;
          _tapHoldTimer?.cancel();
          _tapHoldTimer = Timer(const Duration(milliseconds: 450), () {
            _withinTapHoldWindow = false;
          });
        } else {
          _wasMultiTouch = true;
        }
      },
      onPointerUp: (event) {
        _activeCount = math.max(0, _activeCount - 1);
        if (_activeCount == 0) {
          _staleTouchTimer?.cancel();
          _tapHoldTimer?.cancel();
        }
        if (_activeCount == 0 &&
            !_wasMultiTouch &&
            !_handledInCurrentTouch &&
            _withinTapHoldWindow) {
          final dist = (event.position - _downPos).distance;
          final tapLocal = _downLocalPos;
          if (dist < 22.0) {
            Future.microtask(() {
              if (mounted && !_handledInCurrentTouch) {
                _handledInCurrentTouch = true;
                _dispatchTap(tapLocal);
              }
            });
          }
        }
      },
      onPointerCancel: (_) {
        _activeCount = math.max(0, _activeCount - 1);
        if (_activeCount == 0) {
          _staleTouchTimer?.cancel();
          _tapHoldTimer?.cancel();
        }
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (details) {
          if (!_handledInCurrentTouch) {
            _handledInCurrentTouch = true;
            _dispatchTap(details.localPosition);
          }
        },
        onScaleStart: widget.onScaleStart,
        onScaleUpdate: widget.onScaleUpdate,
        onScaleEnd: (details) {
          final consumedByDragOrZoom = widget.onScaleEnd(details);
          if (consumedByDragOrZoom) {
            _handledInCurrentTouch = true;
          }
        },
        child: widget.child ?? const SizedBox.expand(),
      ),
    );
  }
}

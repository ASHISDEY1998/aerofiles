import 'dart:async';

import 'package:flutter/cupertino.dart';

/// Centered spinner that appears only once [active] has lasted longer than [delay], so the split
/// second of buffering after a seek does not flash on screen.
class DelayedSpinner extends StatefulWidget {
  const DelayedSpinner({
    super.key,
    required this.active,
    this.delay = const Duration(milliseconds: 500),
  });

  final bool active;
  final Duration delay;

  @override
  State<DelayedSpinner> createState() => _DelayedSpinnerState();
}

class _DelayedSpinnerState extends State<DelayedSpinner> {
  Timer? _timer;
  bool _visible = false;

  @override
  void initState() {
    super.initState();
    if (widget.active) _arm();
  }

  @override
  void didUpdateWidget(DelayedSpinner oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active == oldWidget.active) return;
    _timer?.cancel();
    _visible = false;
    if (widget.active) _arm();
  }

  void _arm() {
    _timer = Timer(widget.delay, () {
      if (mounted) setState(() => _visible = true);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_visible) return const SizedBox.shrink();
    return const IgnorePointer(
      child: Center(child: CupertinoActivityIndicator(radius: 20, color: Color(0xFFFFFFFF))),
    );
  }
}

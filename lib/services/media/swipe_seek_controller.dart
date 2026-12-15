import 'dart:async';

/// Drives MX Player style swipe seeking: frames follow the finger while swiping, then one accurate
/// seek runs on release.
///
/// Only one preview seek is in flight at a time and it always targets the newest finger position,
/// so a fast swipe never queues up stale seeks.
class SwipeSeekController {
  SwipeSeekController({
    required this.previewSeek,
    required this.commitSeek,
    required this.isSeeking,
    required this.isPlaying,
    required this.pause,
    required this.play,
    this.pollInterval = const Duration(milliseconds: 16),
    this.maxPreviewWait = const Duration(milliseconds: 600),
    this.maxCommitWait = const Duration(seconds: 3),
  });

  /// Fast keyframe seek used while the finger is moving.
  final Future<void> Function(Duration target) previewSeek;

  /// Accurate seek used once on release.
  final Future<void> Function(Duration target) commitSeek;
  final Future<bool> Function() isSeeking;
  final bool Function() isPlaying;
  final Future<void> Function() pause;
  final Future<void> Function() play;
  final Duration pollInterval;
  final Duration maxPreviewWait;
  final Duration maxCommitWait;

  static const _minPreviewStep = Duration(milliseconds: 80);

  int _generation = 0;
  bool _livePreview = false;
  bool _resumeAfter = false;
  bool _previewLoopRunning = false;
  Duration? _pending;
  Duration? _lastPreviewed;

  /// [livePreview] is false for network streams: nothing is touched until release.
  void begin({required bool livePreview}) {
    _generation++;
    _livePreview = livePreview;
    _pending = null;
    _lastPreviewed = null;
    if (livePreview && isPlaying()) {
      // Stays set if a new swipe starts before the previous one has resumed playback.
      _resumeAfter = true;
      unawaited(pause());
    }
  }

  void update(Duration target) {
    if (!_livePreview) return;
    final last = _lastPreviewed;
    if (last != null && (target - last).abs() < _minPreviewStep) {
      // Finger came back to the frame already shown: drop any older queued target.
      _pending = null;
      return;
    }
    _pending = target;
    if (!_previewLoopRunning) unawaited(_runPreviews());
  }

  Future<void> _runPreviews() async {
    _previewLoopRunning = true;
    try {
      while (_pending != null) {
        final target = _pending!;
        _pending = null;
        _lastPreviewed = target;
        final generation = _generation;
        await previewSeek(target);
        await _waitUntilSettled(generation, maxPreviewWait);
      }
    } finally {
      _previewLoopRunning = false;
    }
  }

  /// Seeks accurately to [target], then resumes if the video was playing before the swipe.
  /// Returns false if a newer swipe or [cancel] took over.
  Future<bool> end(Duration target) async {
    final generation = ++_generation;
    _livePreview = false;
    _pending = null;
    await commitSeek(target);
    await _waitUntilSettled(generation, maxCommitWait);
    if (generation != _generation) return false;
    if (_resumeAfter) {
      _resumeAfter = false;
      await play();
    }
    return true;
  }

  /// Keeps playback paused after the swipe (phone call, headphones unplugged, ...).
  void dropResume() => _resumeAfter = false;

  void cancel() {
    _generation++;
    _livePreview = false;
    _pending = null;
    _resumeAfter = false;
  }

  Future<void> _waitUntilSettled(int generation, Duration limit) async {
    final watch = Stopwatch()..start();
    do {
      await Future<void>.delayed(pollInterval);
      if (generation != _generation) return;
    } while (watch.elapsed < limit && await isSeeking());
  }

  /// Seconds of video per full-width swipe at normal finger speed.
  static const double secondsPerWidth = 90;

  /// Converts a finger movement into a seek offset. Slow swipes keep the base rate for fine
  /// control; fast ones ([speed] in screen widths per second) cover up to 4x more.
  static Duration offsetFor({
    required double dx,
    required double width,
    required double speed,
    required Duration total,
  }) {
    if (width <= 0) return Duration.zero;
    final totalSec = total.inMilliseconds / 1000;
    final range = totalSec > 0 && totalSec < secondsPerWidth ? totalSec : secondsPerWidth;
    final boost = 1 + ((speed - 0.8) / 2.2).clamp(0.0, 1.0) * 3;
    return Duration(microseconds: (dx / width * range * boost * 1e6).round());
  }

  /// Keeps the target just short of the end so a swipe preview never triggers auto-advance.
  static Duration clampTarget(Duration target, Duration total) {
    final end = total - const Duration(milliseconds: 500);
    if (target < Duration.zero || end <= Duration.zero) return Duration.zero;
    return target > end ? end : target;
  }
}

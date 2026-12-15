import 'package:aerofiles/services/media/swipe_seek_controller.dart';
import 'package:aerofiles/widgets/delayed_spinner.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakePlayer {
  final previews = <int>[];
  final commits = <int>[];
  int plays = 0;
  bool playing = true;
  bool seeking = false;

  late final controller = SwipeSeekController(
    previewSeek: (t) async => previews.add(t.inSeconds),
    commitSeek: (t) async => commits.add(t.inSeconds),
    isSeeking: () async => seeking,
    isPlaying: () => playing,
    pause: () async => playing = false,
    play: () async {
      playing = true;
      plays++;
    },
    pollInterval: const Duration(milliseconds: 1),
  );
}

Future<void> _settle() => Future<void>.delayed(const Duration(milliseconds: 40));

void main() {
  group('SwipeSeekController', () {
    test('keeps one preview in flight and skips stale targets', () async {
      final p = _FakePlayer()..seeking = true;
      p.controller.begin(livePreview: true);
      expect(p.playing, isFalse);
      for (var s = 1; s <= 20; s++) {
        p.controller.update(Duration(seconds: s));
      }
      await _settle();
      expect(p.previews, [1]);
      p.seeking = false;
      await _settle();
      expect(p.previews, [1, 20]);
      expect(p.commits, isEmpty);
    });

    test('release commits once and resumes only if it was playing', () async {
      final p = _FakePlayer();
      p.controller.begin(livePreview: true);
      expect(await p.controller.end(const Duration(seconds: 30)), isTrue);
      expect(p.commits, [30]);
      expect(p.playing, isTrue);

      final paused = _FakePlayer()..playing = false;
      paused.controller.begin(livePreview: true);
      await paused.controller.end(const Duration(seconds: 30));
      expect(paused.plays, 0);
    });

    test('back-to-back swipes still resume playback', () async {
      final p = _FakePlayer()..seeking = true;
      p.controller.begin(livePreview: true);
      final first = p.controller.end(const Duration(seconds: 10));
      p.controller.begin(livePreview: true);
      expect(await first, isFalse);
      expect(p.playing, isFalse);
      p.seeking = false;
      await p.controller.end(const Duration(seconds: 20));
      expect(p.playing, isTrue);
      expect(p.plays, 1);
    });

    test('network streams are untouched until release', () async {
      final p = _FakePlayer();
      p.controller.begin(livePreview: false);
      p.controller.update(const Duration(seconds: 5));
      await _settle();
      expect(p.previews, isEmpty);
      expect(p.playing, isTrue);
      await p.controller.end(const Duration(seconds: 5));
      expect(p.commits, [5]);
    });

    test('interruption during a swipe leaves the video paused', () async {
      final p = _FakePlayer();
      p.controller.begin(livePreview: true);
      p.controller.dropResume();
      await p.controller.end(const Duration(seconds: 5));
      expect(p.playing, isFalse);
    });

    test('offset is 90s per width when slow, up to 4x when fast, finer on short clips', () {
      Duration offset(double speed, int totalSec) => SwipeSeekController.offsetFor(
          dx: 1000, width: 1000, speed: speed, total: Duration(seconds: totalSec));
      expect(offset(0.5, 3600).inSeconds, 90);
      expect(offset(5, 3600).inSeconds, 360);
      expect(offset(0.5, 30).inSeconds, 30);
    });

    test('target stays inside the video', () {
      const total = Duration(seconds: 60);
      expect(SwipeSeekController.clampTarget(const Duration(seconds: -5), total), Duration.zero);
      expect(SwipeSeekController.clampTarget(const Duration(seconds: 90), total),
          const Duration(milliseconds: 59500));
    });
  });

  testWidgets('DelayedSpinner ignores short buffering', (tester) async {
    Widget app(bool active) => CupertinoApp(home: DelayedSpinner(active: active));
    await tester.pumpWidget(app(true));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(app(false));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(CupertinoActivityIndicator), findsNothing);
    await tester.pumpWidget(app(true));
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
  });
}

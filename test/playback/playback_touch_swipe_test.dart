// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/pages/playback/playback_touch_swipe.dart';

void main() {
  PlaybackTouchSwipe pair() => PlaybackTouchSwipe()
    ..down(1, Offset.zero)
    ..down(2, const Offset(30, 0));

  test('single finger and jitter never adjust playback', () {
    var swipe = PlaybackTouchSwipe();
    expect(swipe.down(1, Offset.zero), isFalse);
    expect(swipe.move(1, const Offset(100, 0)), isNull);
    expect(swipe.up(1), isNull);
    swipe = pair();
    swipe.move(1, const Offset(7, 2));
    expect(swipe.move(2, const Offset(37, 2)), isNull);
    expect(swipe.up(1), isNull);
    expect(swipe.up(2), isNull);
  });

  test('pinches and unclear diagonals do not lock the swipe', () {
    var swipe = pair();
    swipe.move(1, const Offset(-40, 0));
    expect(swipe.move(2, const Offset(70, 0)), isNull);
    swipe = pair();
    swipe.move(1, const Offset(30, 30));
    expect(swipe.move(2, const Offset(60, 30)), isNull);
  });

  test('horizontal direction locks and cannot change into volume', () {
    var swipe = pair();
    swipe.move(1, const Offset(40, 0));
    expect(swipe.move(2, const Offset(70, 0)), (
      axis: PlaybackTouchAxis.position,
      pixels: 24.0,
    ));
    swipe.move(1, const Offset(80, 120));
    var last = swipe.move(2, const Offset(110, 120));
    expect(last, (axis: PlaybackTouchAxis.position, pixels: 64.0));
    expect(swipe.up(1), isNull);
    // Movement of the remaining finger cannot move the final target.
    expect(swipe.move(2, const Offset(200, 120)), isNull);
    expect(swipe.up(2), last);
  });

  test('up increases volume and down decreases it, with locked axis', () {
    var swipe = pair();
    swipe.move(1, const Offset(0, -40));
    expect(swipe.move(2, const Offset(30, -40)), (
      axis: PlaybackTouchAxis.volume,
      pixels: 24.0,
    ));
    swipe.move(1, const Offset(0, 40));
    expect(swipe.move(2, const Offset(30, 40)), (
      axis: PlaybackTouchAxis.volume,
      pixels: -24.0,
    ));
  });

  test('third finger, cancellation and late extra contact abort the seek', () {
    var swipe = pair();
    swipe.move(1, const Offset(60, 0));
    swipe.move(2, const Offset(90, 0));
    swipe.down(3, const Offset(100, 0));
    expect(swipe.cancelled, isTrue);
    expect(swipe.up(3), isNull);
    expect(swipe.up(1), isNull);
    expect(swipe.up(2), isNull);

    swipe = pair();
    swipe.move(1, const Offset(60, 0));
    swipe.move(2, const Offset(90, 0));
    expect(swipe.up(1, cancelled: true), isNull);
    expect(swipe.up(2), isNull);

    swipe = pair();
    swipe.move(1, const Offset(60, 0));
    swipe.move(2, const Offset(90, 0));
    expect(swipe.up(1), isNull);
    swipe.down(3, Offset.zero);
    expect(swipe.up(2), isNull);
    expect(swipe.up(3), isNull);
    expect(swipe.down(4, Offset.zero), isFalse);
    expect(swipe.down(5, const Offset(20, 0)), isTrue);
  });

  test('volume and seek scaling are relative, clamped and predictable', () {
    expect(playbackTouchVolume(50, 180, 360), 100);
    expect(playbackTouchVolume(50, -180, 360), 0);
    expect(playbackTouchVolume(51, 36, 360), 61);
    Duration position(int initial, int duration, double dx) =>
        playbackTouchPosition(
          initial: Duration(seconds: initial),
          duration: Duration(seconds: duration),
          pixels: dx,
          width: 600,
        );
    expect(position(100, 1800, 300), const Duration(seconds: 130));
    expect(position(100, 1800, -300), const Duration(seconds: 70));
    expect(position(1, 1800, -600), Duration.zero);
    expect(position(1790, 1800, 600), const Duration(seconds: 1800));
    expect(position(12, 30, 300), const Duration(seconds: 27));
    expect(position(0, 0, 600), Duration.zero);
  });
}

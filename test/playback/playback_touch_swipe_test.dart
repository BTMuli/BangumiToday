// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/pages/playback/playback_touch_swipe.dart';

void main() {
  PlaybackTouchSwipe pair() => PlaybackTouchSwipe()
    ..down(1, Offset.zero)
    ..down(2, const Offset(30, 0));

  test('trackpad uses cumulative pan and commits only on matching end', () {
    var swipe = PlaybackTouchSwipe();
    expect(swipe.startPan(7), isTrue);
    PlaybackTouchAdjustment? pan(Offset offset) =>
        swipe.pan(7, offset, scale: 1, rotation: 0);
    expect(pan(const Offset(5, 0)), isNull);
    expect(pan(const Offset(28, 28)), isNull);
    expect(pan(const Offset(40, 2)), (
      axis: PlaybackTouchAxis.position,
      pixels: 40.0,
    ));
    var last = pan(const Offset(-80, 8));
    expect(last, (axis: PlaybackTouchAxis.position, pixels: -80.0));
    expect(swipe.endPan(8), isNull);
    expect(swipe.endPan(7), last);
    expect(swipe.endPan(7), isNull);
    expect(swipe.hasContacts, isFalse);
    expect(swipe.startPan(8), isTrue);
    expect(swipe.pan(8, const Offset(0, -40), scale: 1, rotation: 0), (
      axis: PlaybackTouchAxis.volume,
      pixels: 24.0,
    ));
    expect(swipe.pan(8, const Offset(0, 40), scale: 1, rotation: 0), (
      axis: PlaybackTouchAxis.volume,
      pixels: -24.0,
    ));
  });

  test('trackpad pinch or rotation invalidates even an existing preview', () {
    var swipe = PlaybackTouchSwipe();
    for (var (scale, rotation) in [(1.2, 0.0), (1.0, 0.15)]) {
      expect(swipe.startPan(7), isTrue);
      const offset = Offset(100, 0);
      expect(swipe.pan(7, offset, scale: 1, rotation: 0), isNotNull);
      expect(swipe.pan(7, offset, scale: scale, rotation: rotation), isNull);
      expect(swipe.cancelled, isTrue);
      expect(swipe.pan(7, offset, scale: 1, rotation: 0), isNull);
      expect(swipe.endPan(7), isNull);
    }
  });

  test('touch and trackpad cannot take over each other’s gesture', () {
    var swipe = pair();
    expect(swipe.startPan(7), isFalse);
    expect(swipe.pan(7, const Offset(60, 0), scale: 1, rotation: 0), isNull);
    swipe.up(1);
    swipe.up(2);
    expect(swipe.startPan(7), isTrue);
    expect(swipe.startPan(8), isFalse);
    expect(swipe.down(1, Offset.zero), isFalse);
    expect(swipe.contains(1), isFalse);
    expect(swipe.pan(7, const Offset(60, 0), scale: 1, rotation: 0), isNotNull);
    swipe.cancel();
    expect(swipe.endPan(7), isNull);
    expect(swipe.hasContacts, isFalse);
  });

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

  test('turning perpendicular cancels both axes in either direction', () {
    for (var horizontal in [true, false]) {
      for (var sign in [-1.0, 1.0]) {
        Offset point(double along, double across) => horizontal
            ? Offset(along, sign * across)
            : Offset(sign * across, along);
        var swipe = PlaybackTouchSwipe()..startPan(7);
        PlaybackTouchAdjustment? pan(double along, double across) =>
            swipe.pan(7, point(along, across), scale: 1, rotation: 0);
        expect(pan(40, 0), isNotNull);
        expect(pan(500, 40), isNotNull);
        expect(pan(505, 52), isNotNull);
        expect(pan(505, 70), isNull);
        expect(swipe.cancelled, isTrue);
        expect(pan(700, 0), isNull);
        expect(swipe.endPan(7), isNull);
        expect(swipe.cancelled, isFalse);

        swipe = pair();
        void moveBoth(Offset delta) {
          swipe.move(1, delta);
          swipe.move(2, delta + const Offset(30, 0));
        }

        moveBoth(point(100, 0));
        expect(swipe.cancelled, isFalse);
        moveBoth(point(100, 40));
        expect(swipe.cancelled, isTrue);
        expect(swipe.up(1), isNull);
        expect(swipe.up(2), isNull);
      }
    }
  });

  test('minor drift keeps a seek active until both fingers lift', () {
    var swipe = pair();
    swipe.move(1, const Offset(40, 0));
    expect(swipe.move(2, const Offset(70, 0)), (
      axis: PlaybackTouchAxis.position,
      pixels: 40.0,
    ));
    swipe.move(1, const Offset(80, 10));
    var last = swipe.move(2, const Offset(110, 10));
    expect(last, (axis: PlaybackTouchAxis.position, pixels: 80.0));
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
    expect(position(100, 1800, 300), const Duration(seconds: 160));
    expect(position(100, 1800, -300), const Duration(seconds: 40));
    expect(position(200, 1800, 600), const Duration(seconds: 320));
    expect(position(200, 1800, -600), const Duration(seconds: 80));
    expect(position(200, 1800, 900), const Duration(seconds: 320));
    expect(position(1, 1800, -600), Duration.zero);
    expect(position(1790, 1800, 600), const Duration(seconds: 1800));
    expect(position(12, 30, 300), const Duration(seconds: 30));
    expect(position(0, 0, 600), Duration.zero);
  });
}

// Dart imports:
import 'dart:async';
import 'dart:ui';

/// Locked direction of a coherent two-finger swipe on the playback surface.
enum PlaybackTouchAxis { position, volume }

typedef PlaybackTouchAdjustment = ({PlaybackTouchAxis axis, double pixels});

/// Only sample the HUD at 24 Hz. Show the first value immediately, read the
/// latest value on each tick, and flush a final change on release.
class PlaybackTouchFeedbackThrottle {
  PlaybackTouchFeedbackThrottle(this._show);

  static const _interval = Duration(microseconds: 41667);

  final VoidCallback _show;
  Timer? _timer;
  bool _pending = false;

  void request() {
    if (_timer != null) {
      _pending = true;
      return;
    }
    _timer = Timer(_interval, () {
      _timer = null;
      if (_pending) request();
    });
    _pending = false;
    _show();
  }

  void finish() {
    var flush = _pending;
    cancel();
    if (flush) _show();
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _pending = false;
  }
}

/// Touchscreens supply two contacts. Precision trackpads supply one cumulative
/// pan for the whole gesture. Never combine contacts from different devices.
class PlaybackTouchSwipe {
  static const _slop = 16.0;
  static const _directionRatio = 1.35;
  static const _turnDistance = 24.0;

  final _positions = <int, Offset>{};
  Map<int, Offset>? _origins;
  int? _panPointer;
  Offset _turnOrigin = Offset.zero;
  PlaybackTouchAdjustment? _last;
  bool _cancelled = false;

  bool contains(int pointer) => _positions.containsKey(pointer);
  bool get hasContacts => _positions.isNotEmpty || _panPointer != null;
  bool get hasPair => _origins != null;
  bool get cancelled => _cancelled;
  bool get panning => _panPointer != null;
  bool isPan(int pointer) => _panPointer == pointer;

  bool startPan(int pointer) {
    if (hasContacts) return false;
    _panPointer = pointer;
    return true;
  }

  PlaybackTouchAdjustment? pan(
    int pointer,
    Offset displacement, {
    required double scale,
    required double rotation,
  }) {
    if (!isPan(pointer) || _cancelled) return null;
    // Allow small sensor noise, but never commit a pinch or rotation as a seek.
    if ((scale - 1).abs() > 0.02 || rotation.abs() > 0.05) {
      cancel();
      return null;
    }
    return _adjust(displacement);
  }

  PlaybackTouchAdjustment? endPan(int pointer) {
    if (!isPan(pointer)) return null;
    var result = _last;
    _reset();
    return result;
  }

  /// Returns true only when the initial pair is formed.
  bool down(int pointer, Offset position) {
    if (panning) return false;
    if (_positions.isEmpty) _reset();
    _positions[pointer] = position;
    if (_origins != null) {
      cancel();
      return false;
    }
    if (_positions.length != 2 || _cancelled) return false;
    _origins = Map.of(_positions);
    return true;
  }

  PlaybackTouchAdjustment? move(int pointer, Offset position) {
    if (!contains(pointer)) return null;
    _positions[pointer] = position;
    var origins = _origins;
    if (_cancelled || origins == null || _positions.length != 2) return null;
    var deltas = [
      for (var entry in _positions.entries) entry.value - origins[entry.key]!,
    ];
    return _adjust((deltas[0] + deltas[1]) / 2, contacts: deltas);
  }

  PlaybackTouchAdjustment? _adjust(
    Offset displacement, {
    List<Offset>? contacts,
  }) {
    var axis = _last?.axis;
    if (axis == null) {
      var x = displacement.dx.abs();
      var y = displacement.dy.abs();
      if (x >= _slop && x >= y * _directionRatio) {
        axis = PlaybackTouchAxis.position;
      } else if (y >= _slop && y >= x * _directionRatio) {
        axis = PlaybackTouchAxis.volume;
      } else {
        return null;
      }
      if (contacts != null) {
        double component(Offset p) =>
            axis == PlaybackTouchAxis.position ? p.dx : p.dy;
        var a = component(contacts[0]);
        var b = component(contacts[1]);
        if (a * b <= 0 || a.abs() < _slop / 2 || b.abs() < _slop / 2) {
          return null;
        }
      }
      _turnOrigin = displacement;
    } else {
      // Measure the turn locally, so a short vertical stroke can cancel even
      // after a long horizontal seek (and vice versa). Ignore gradual drift.
      var movement = displacement - _turnOrigin;
      var horizontal = axis == PlaybackTouchAxis.position;
      var along = (horizontal ? movement.dx : movement.dy).abs();
      var across = (horizontal ? movement.dy : movement.dx).abs();
      if (across >= _turnDistance && across >= along * _directionRatio) {
        cancel();
        return null;
      }
      if (along >= _slop && along >= across) _turnOrigin = displacement;
    }
    // The threshold selects an axis. Subtracting it from a seek would make
    // half-width and full-width swipes fall short of 60 and 120 seconds.
    var dy = -displacement.dy;
    var pixels = axis == PlaybackTouchAxis.position
        ? displacement.dx
        : dy.sign * (dy.abs() - _slop).clamp(0.0, double.infinity);
    return _last = (axis: axis, pixels: pixels);
  }

  void cancel() {
    _cancelled = true;
    _last = null;
  }

  /// Commit only after both original contacts have lifted. The adjustment is
  /// frozen after the first release, and a late third contact still cancels it.
  PlaybackTouchAdjustment? up(int pointer, {bool cancelled = false}) {
    if (!contains(pointer)) return null;
    if (cancelled) cancel();
    _positions.remove(pointer);
    if (_positions.isNotEmpty) return null;
    var result = _cancelled ? null : _last;
    _reset();
    return result;
  }

  void _reset() {
    _origins = null;
    _panPointer = null;
    _last = null;
    _cancelled = false;
  }
}

/// A screen-height swipe covers the usual 0–100 volume range.
int playbackTouchVolume(double initial, double pixels, double height) {
  if (height <= 0) return initial.clamp(0.0, 100.0).round();
  return (initial + pixels / height * 100).clamp(0.0, 100.0).round();
}

/// One video width moves two minutes in either direction, bounded by the clip.
/// Whole seconds keep feedback stable and avoid micro-seeks.
Duration playbackTouchPosition({
  required Duration initial,
  required Duration duration,
  required double pixels,
  required double width,
}) {
  var durationMs = duration.inMilliseconds;
  if (durationMs <= 0) return Duration.zero;
  if (width <= 0) return initial;
  var delta = ((pixels / width).clamp(-1.0, 1.0) * 120).round() * 1000;
  return Duration(
    milliseconds: (initial.inMilliseconds + delta).clamp(0, durationMs),
  );
}

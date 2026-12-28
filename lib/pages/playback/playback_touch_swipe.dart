// Dart imports:
import 'dart:ui';

/// Locked direction of a coherent two-finger swipe on the playback surface.
enum PlaybackTouchAxis { position, volume }

typedef PlaybackTouchAdjustment = ({PlaybackTouchAxis axis, double pixels});

/// Pointer-independent swipe policy. The first finger alone never adjusts
/// playback. A third finger or cancellation invalidates the entire sequence.
class PlaybackTouchSwipe {
  static const _slop = 16.0;
  static const _directionRatio = 1.35;

  final _positions = <int, Offset>{};
  Map<int, Offset>? _origins;
  PlaybackTouchAxis? _axis;
  PlaybackTouchAdjustment? _last;
  bool _cancelled = false;

  bool contains(int pointer) => _positions.containsKey(pointer);
  bool get hasContacts => _positions.isNotEmpty;
  bool get hasPair => _origins != null;
  bool get cancelled => _cancelled;

  /// Returns true only when the initial pair is formed.
  bool down(int pointer, Offset position) {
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
    var average = (deltas[0] + deltas[1]) / 2;
    if (_axis == null) {
      var x = average.dx.abs();
      var y = average.dy.abs();
      // A pinch or turn must not select an axis, and ambiguous diagonal
      // movement waits for a clearer direction.
      bool coherent(double a, double b) =>
          a * b > 0 && a.abs() >= _slop / 2 && b.abs() >= _slop / 2;
      if (x >= _slop &&
          x >= y * _directionRatio &&
          coherent(deltas[0].dx, deltas[1].dx)) {
        _axis = PlaybackTouchAxis.position;
      } else if (y >= _slop &&
          y >= x * _directionRatio &&
          coherent(deltas[0].dy, deltas[1].dy)) {
        _axis = PlaybackTouchAxis.volume;
      } else {
        return null;
      }
    }
    var delta = _axis == PlaybackTouchAxis.position ? average.dx : -average.dy;
    var pixels = delta.sign * (delta.abs() - _slop).clamp(0.0, double.infinity);
    return _last = (axis: _axis!, pixels: pixels);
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
    _axis = null;
    _last = null;
    _cancelled = false;
  }
}

/// A screen-height swipe covers the usual 0–100 volume range.
int playbackTouchVolume(double initial, double pixels, double height) {
  if (height <= 0) return initial.clamp(0.0, 100.0).round();
  return (initial + pixels / height * 100).clamp(0.0, 100.0).round();
}

/// A full-width swipe seeks at most one minute (or the clip's duration).
/// Whole seconds keep feedback stable and avoid micro-seeks.
Duration playbackTouchPosition({
  required Duration initial,
  required Duration duration,
  required double pixels,
  required double width,
}) {
  var durationMs = duration.inMilliseconds;
  if (durationMs <= 0) return Duration.zero;
  var span = durationMs.clamp(0, 60000);
  var delta = width <= 0 ? 0 : (pixels / width * span / 1000).round() * 1000;
  return Duration(
    milliseconds: (initial.inMilliseconds + delta).clamp(0, durationMs),
  );
}

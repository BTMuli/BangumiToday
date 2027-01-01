// Dart imports:
import 'dart:math' as math;

/// Selects hardware frames before inference, without changing their PTS.
class PlaybackJanaiFrameRate {
  const PlaybackJanaiFrameRate({
    required this.playbackRate,
    required this.framesPerSecond,
  });

  final double playbackRate;

  /// Retained frames per wall-clock second, after applying playback speed.
  /// Null selects by frame index until the source cadence becomes available.
  final double? framesPerSecond;
  double? get inputFramesPerSecond =>
      framesPerSecond == null ? null : framesPerSecond! / playbackRate;

  String get graph => graphForRefresh(null);

  /// Decoder pre-roll can start the selector before the paused seek target.
  /// Keep that exact frame even if its bucket already has a selected frame.
  /// Allow for timestamp rounding when mpv converts to the lavfi time base.
  String graphForRefresh(double? position) {
    var keep = position == null ? '' : 'lt(abs(t-$position),0.001)+';
    var input = inputFramesPerSecond;
    if (input == null) {
      var rate = playbackRate.toStringAsPrecision(12);
      // Keep the first frame and one out of every playbackRate input frames,
      // including fractional rates. This also works before PTS/FPS is known.
      return "select='${keep}gt(floor(n/$rate),floor((n-1)/$rate))'";
    }
    // One frame per media-time bucket avoids drift at fractional rates.
    var frequency = input.toStringAsPrecision(12);
    return "select='${keep}isnan(t)+isnan(prev_selected_t)+"
        'lt(t,prev_selected_t)+'
        'gt(floor((t-start_t)*$frequency+0.000001),'
        "floor((prev_selected_t-start_t)*$frequency+0.000001))'";
  }

  @override
  bool operator ==(Object other) =>
      other is PlaybackJanaiFrameRate &&
      playbackRate == other.playbackRate &&
      framesPerSecond == other.framesPerSecond;

  @override
  int get hashCode => Object.hash(playbackRate, framesPerSecond);
}

/// Keeps accelerated AI inference at the source's normal wall-clock cadence.
/// Increasing playback speed must not increase the inference workload. GPU
/// capacity alone cannot budget decoding, rendering and window composition.
/// Core ML can additionally cap ordinary or slow playback; capped cadence uses
/// an integer divisor of source frames for even sampling before inference.
PlaybackJanaiFrameRate? playbackJanaiFrameRate({
  required double sourceFramesPerSecond,
  required double playbackRate,
  double displayFramesPerSecond = 60,
  double? inferenceFramesPerSecondLimit,
}) {
  if (!playbackRate.isFinite || playbackRate <= 0) {
    return null;
  }
  if (!sourceFramesPerSecond.isFinite || sourceFramesPerSecond <= 0) {
    return playbackRate > 1
        ? PlaybackJanaiFrameRate(
            playbackRate: playbackRate,
            framesPerSecond: null,
          )
        : null;
  }
  var display = displayFramesPerSecond.isFinite && displayFramesPerSecond > 0
      ? math.min(displayFramesPerSecond, 60.0)
      : 60.0;
  var sourceWallFps = sourceFramesPerSecond * playbackRate;
  var target = playbackRate > 1
      ? math.min(sourceFramesPerSecond, display)
      : sourceWallFps;
  var limit = inferenceFramesPerSecondLimit;
  if (limit != null && limit.isFinite && limit > 0 && limit < target) {
    target = _wholeFrameCadence(sourceWallFps, limit);
  } else if (playbackRate <= 1) {
    return null;
  }
  return PlaybackJanaiFrameRate(
    playbackRate: playbackRate,
    framesPerSecond: target,
  );
}

double _wholeFrameCadence(
  double sourceWallFps,
  double limit, {
  double minimumFramesPerSecond = 0,
}) {
  // Tolerate round-off when the limit already represents an integer divisor.
  var divisor = math.max(1, (sourceWallFps / limit - 0.000000001).ceil());
  if (minimumFramesPerSecond > 0) {
    divisor = math.min(
      divisor,
      math.max(1, (sourceWallFps / minimumFramesPerSecond).floor()),
    );
  }
  return sourceWallFps / divisor;
}

/// Lowers Core ML inference cadence before giving up AI playback entirely.
/// Samples are fresh native frame counters taken only during active playback.
class PlaybackJanaiAdaptiveFrameRate {
  static const _minimumFramesPerSecond = 4.0;
  static const _maximumSampleGap = Duration(seconds: 6);
  static const _slowSamplesBeforeReduction = 2;
  static const _fastSamplesBeforeRecovery = 8;
  double? _capacity;
  int _slowSamples = 0;
  int _fastSamples = 0;
  double _slowestMilliseconds = 0;
  ({int frame, double position, Duration elapsed, double source, double rate})?
  _sample;

  double? limitFor({
    required double sourceFramesPerSecond,
    required double playbackRate,
  }) {
    var capacity = _capacity;
    var full = sourceFramesPerSecond * playbackRate;
    if (capacity == null || !full.isFinite || full <= 0) return null;
    return _wholeFrameCadence(
      full,
      capacity,
      minimumFramesPerSecond: _minimumFramesPerSecond,
    );
  }

  /// Pause, seek, buffering or speed changes discard evidence, retaining the
  /// measured capacity until the model/media is replaced or playback closes.
  void suspend() {
    _sample = null;
    _slowSamples = _fastSamples = 0;
    _slowestMilliseconds = 0;
  }

  void reset() {
    _capacity = null;
    suspend();
  }

  /// Give rendering more time even when inference itself meets its deadline.
  /// The caller supplies sustained, playback-aware VO pressure windows.
  bool reduceForPlaybackPressure({
    required double sourceFramesPerSecond,
    required double playbackRate,
    double displayFramesPerSecond = 60,
  }) {
    var full = sourceFramesPerSecond * playbackRate;
    if (!sourceFramesPerSecond.isFinite ||
        sourceFramesPerSecond <= 0 ||
        !playbackRate.isFinite ||
        playbackRate <= 0 ||
        !full.isFinite) {
      return false;
    }
    var target = _target(
      sourceFramesPerSecond,
      playbackRate,
      displayFramesPerSecond,
    );
    var divisor = (full / target + 0.000000001).floor() + 1;
    var next = _wholeFrameCadence(
      full,
      full / divisor,
      minimumFramesPerSecond: _minimumFramesPerSecond,
    );
    _slowSamples = _fastSamples = 0;
    _slowestMilliseconds = 0;
    if (next >= target) return false;
    _capacity = next;
    return true;
  }

  double _target(double source, double rate, double display) =>
      playbackJanaiFrameRate(
        sourceFramesPerSecond: source,
        playbackRate: rate,
        displayFramesPerSecond: display,
        inferenceFramesPerSecondLimit: limitFor(
          sourceFramesPerSecond: source,
          playbackRate: rate,
        ),
      )?.framesPerSecond ??
      source * rate;

  bool observe({
    required int frame,
    required double position,
    required Duration elapsed,
    required double sourceFramesPerSecond,
    required double playbackRate,
    required double processingMilliseconds,
    double displayFramesPerSecond = 60,
    bool allowRecovery = true,
  }) {
    if (!allowRecovery) _fastSamples = 0;
    if (frame < 0 ||
        !position.isFinite ||
        !sourceFramesPerSecond.isFinite ||
        sourceFramesPerSecond <= 0 ||
        !playbackRate.isFinite ||
        playbackRate <= 0 ||
        !(sourceFramesPerSecond * playbackRate).isFinite ||
        !processingMilliseconds.isFinite ||
        processingMilliseconds <= 0) {
      suspend();
      return false;
    }
    var previous = _sample;
    var current = (
      frame: frame,
      position: position,
      elapsed: elapsed,
      source: sourceFramesPerSecond,
      rate: playbackRate,
    );
    var seconds = previous == null
        ? 0.0
        : (elapsed - previous.elapsed).inMicroseconds /
              Duration.microsecondsPerSecond;
    if (previous == null ||
        seconds <= 0 ||
        elapsed - previous.elapsed > _maximumSampleGap ||
        previous.source != sourceFramesPerSecond ||
        previous.rate != playbackRate ||
        frame < previous.frame ||
        position < previous.position ||
        position - previous.position > seconds * playbackRate + 2) {
      suspend();
      _sample = current;
      return false;
    }
    if (frame == previous.frame) return false;
    _sample = current;
    var full = sourceFramesPerSecond * playbackRate;
    var baseline =
        playbackJanaiFrameRate(
          sourceFramesPerSecond: sourceFramesPerSecond,
          playbackRate: playbackRate,
          displayFramesPerSecond: displayFramesPerSecond,
        )?.framesPerSecond ??
        full;
    var target = _target(
      sourceFramesPerSecond,
      playbackRate,
      displayFramesPerSecond,
    );
    if (processingMilliseconds > 1000 / target) {
      _fastSamples = 0;
      _slowSamples++;
      _slowestMilliseconds = math.max(
        _slowestMilliseconds,
        processingMilliseconds,
      );
      if (_slowSamples < _slowSamplesBeforeReduction) return false;
      // Leave 15% of frame time for decoding, presentation and load variation.
      var capacity = 850 / _slowestMilliseconds;
      var next = _wholeFrameCadence(
        full,
        capacity,
        minimumFramesPerSecond: _minimumFramesPerSecond,
      );
      _slowSamples = 0;
      _slowestMilliseconds = 0;
      if (next >= target) return false;
      _capacity = capacity;
      return true;
    }
    _slowSamples = 0;
    _slowestMilliseconds = 0;
    if (!allowRecovery || _capacity == null || target >= baseline) {
      _fastSamples = 0;
      return false;
    }
    // Recover one divisor at a time and require 30% headroom at the new rate.
    var divisor = math.max(1, (full / target).round() - 1);
    var next = math.min(baseline, full / divisor);
    if (processingMilliseconds > 700 / next) {
      _fastSamples = 0;
      return false;
    }
    if (++_fastSamples < _fastSamplesBeforeRecovery) return false;
    _fastSamples = 0;
    _capacity = next >= baseline ? null : next;
    return true;
  }
}

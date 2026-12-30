/// Cumulative counts from one Windows video output, sampled together.
class PlaybackRenderDrops {
  const PlaybackRenderDrops(this.skipped, this.superseded);

  final int skipped;
  final int superseded;

  static PlaybackRenderDrops? parse(Object? value) {
    if (value is! String) return null;
    var parts = value.split(',');
    if (parts.length != 2) return null;
    var skipped = int.tryParse(parts.first);
    var superseded = int.tryParse(parts.last);
    if (skipped == null ||
        superseded == null ||
        skipped < 0 ||
        superseded < 0) {
      return null;
    }
    return PlaybackRenderDrops(skipped, superseded);
  }
}

/// Evaluates sustained rendering drops using monotonic, speed-aware windows.
class PlaybackFrameDropMonitor {
  static const _recoveryGrace = Duration(seconds: 4);
  static const _maximumSampleGap = Duration(seconds: 6);
  double _rate = 1;
  double get rate => _rate;
  Duration _eligibleAt = Duration.zero;
  ({
    num dropped,
    num frame,
    num position,
    Duration elapsed,
    PlaybackRenderDrops? render,
  })?
  _baseline;
  int _windows = 0;
  Map<String, Object?>? lastWindow;

  bool speed(double value, Duration elapsed) {
    if (!value.isFinite || value <= 0 || value == _rate) return false;
    _rate = value;
    restart(elapsed);
    return true;
  }

  /// Pause, buffering and speed changes start a fresh playback window after
  /// the decoder and renderer have had time to settle.
  void restart(Duration elapsed) {
    _eligibleAt = elapsed + _recoveryGrace;
    reset();
  }

  void reset() {
    _baseline = null;
    _windows = 0;
    lastWindow = null;
  }

  bool observe({
    required num dropped,
    required num frame,
    required num position,
    required Duration elapsed,
    PlaybackRenderDrops? render,
    double? expectedFramesPerSecond,
    double? processingMilliseconds,
  }) {
    if (elapsed < _eligibleAt ||
        !dropped.isFinite ||
        !frame.isFinite ||
        !position.isFinite ||
        dropped < 0 ||
        frame < 0) {
      reset();
      return false;
    }
    var previous = _baseline;
    var current = (
      dropped: dropped,
      frame: frame,
      position: position,
      elapsed: elapsed,
      render: render,
    );
    if (previous == null) {
      _baseline = current;
      return false;
    }
    // A suspended event loop cannot provide consecutive playback samples.
    // Real output stalls still accumulate through regular two-second polls.
    if (elapsed - previous.elapsed > _maximumSampleGap) {
      restart(elapsed);
      return false;
    }
    var wallSeconds =
        (elapsed - previous.elapsed).inMicroseconds /
        Duration.microsecondsPerSecond;
    // A seek jumps beyond the media time expected at this speed. The margin
    // tolerates asynchronous property sampling and decoder timestamp jitter.
    if (wallSeconds <= 0 ||
        position < previous.position ||
        position - previous.position > wallSeconds * _rate + 2 ||
        frame < previous.frame ||
        dropped < previous.dropped) {
      _baseline = current;
      _windows = 0;
      lastWindow = null;
      return false;
    }
    // Accumulate a real time window, including intervals with zero successful
    // frames. Moving the baseline on every undersized sample hid severe stalls.
    if (wallSeconds < 2) return false;
    _baseline = current;
    var frames = frame - previous.frame;
    var drops = dropped - previous.dropped;
    var previousRender = previous.render;
    var comparable =
        render != null &&
        previousRender != null &&
        render.skipped >= previousRender.skipped &&
        render.superseded >= previousRender.superseded;
    var skipped = comparable ? render.skipped - previousRender.skipped : 0;
    var superseded = comparable
        ? render.superseded - previousRender.superseded
        : 0;
    // A skipped frame was never submitted and cannot also be superseded.
    // mpv may count the same loss, so never add VO and producer totals.
    var nativeDrops = skipped + superseded;
    var losses = drops > nativeDrops ? drops : nativeDrops;
    var fraction = frames > 0 ? losses / frames : (losses > 0 ? 1.0 : 0.0);
    var expected = expectedFramesPerSecond ?? 0;
    var minimum = expected * 0.25;
    if (minimum > 5) minimum = 5;
    var starved =
        expected.isFinite && expected > 0 && frames / wallSeconds < minimum;
    var budget = expected.isFinite && expected > 0 ? 1000 / expected : 0.0;
    // Core ML reports complete synchronous frame processing time. Its output
    // can remain above the starvation floor while still missing every frame's
    // deadline, without mpv reporting a VO drop. Count only fresh frame samples
    // so a stale snapshot cannot carry an old slow frame across idle windows.
    var overBudget =
        frames > 0 &&
        budget > 0 &&
        processingMilliseconds != null &&
        processingMilliseconds.isFinite &&
        processingMilliseconds > budget;
    _windows = fraction > 0.01 || starved || overBudget ? _windows + 1 : 0;
    lastWindow = {
      'wall_seconds': wallSeconds,
      'inferred_frames': frames,
      'vo_drops': drops,
      if (comparable) 'deadline_skips': skipped,
      if (comparable) 'async_superseded': superseded,
      'inferred_fps': frames / wallSeconds,
      'expected_fps': expected,
      'drop_fraction': fraction,
      'drop_threshold': 0.01,
      'minimum_fps': minimum,
      'starved': starved,
      'frame_budget_ms': budget,
      'processing_ms': processingMilliseconds,
      'processing_over_budget': overBudget,
      'consecutive_bad_windows': _windows,
      'required_bad_windows': 3,
    };
    return _windows >= 3;
  }
}

enum PlaybackSegment { watched, history, buffered, unplayed }

/// Continuous playback in one open file. A resume position or a seek target
/// alone is never evidence that the intervening video has been played.
class PlaybackWatchedRanges {
  final _ranges = <({int start, int end})>[];
  int? _previous;
  int _historyEndMs = 0;

  Iterable<({int start, int end})> get ranges => _ranges;

  /// Hide brief gaps after resuming without changing watch history.
  Iterable<({int start, int end})> get displayRanges sync* {
    const minGapMs = 250;
    if (_ranges.isEmpty) return;
    var current = _ranges.first;
    for (var i = 1; i < _ranges.length; i++) {
      var next = _ranges[i];
      if (next.start - current.end < minGapMs) {
        current = (start: current.start, end: next.end);
      } else {
        yield current;
        current = next;
      }
    }
    yield current;
  }

  /// Snapshot taken before opening the file. Periodic saves must not move it.
  int get historyEndMs => _historyEndMs;

  bool contains(int milliseconds) => _ranges.any(
    (range) => range.start <= milliseconds && milliseconds <= range.end,
  );

  PlaybackSegment segmentAt(int milliseconds, {required bool buffered}) {
    if (contains(milliseconds)) return PlaybackSegment.watched;
    if (_historyEndMs > 0 && milliseconds <= _historyEndMs) {
      return PlaybackSegment.history;
    }
    return buffered ? PlaybackSegment.buffered : PlaybackSegment.unplayed;
  }

  void reset({int historyEndMs = 0}) {
    interrupt();
    _ranges.clear();
    _historyEndMs = historyEndMs;
  }

  void interrupt() => _previous = null;

  void sample(int milliseconds, {required double rate}) {
    var previous = _previous;
    _previous = milliseconds;
    if (previous == null || milliseconds <= previous) return;
    // Explicit seeks interrupt sampling. Also reject discontinuities from
    // native playback if more than a second of position updates is missing.
    if (milliseconds - previous > 1000 * rate) return;

    var start = previous;
    var end = milliseconds;
    var index = _ranges.indexWhere((range) => range.end >= previous);
    if (index < 0) {
      _ranges.add((start: start, end: end));
      return;
    }
    var next = index;
    while (next < _ranges.length && _ranges[next].start <= end) {
      var range = _ranges[next++];
      if (range.start < start) start = range.start;
      if (range.end > end) end = range.end;
    }
    _ranges.replaceRange(index, next, [(start: start, end: end)]);
  }
}

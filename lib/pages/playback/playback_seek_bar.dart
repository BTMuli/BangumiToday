part of 'playback_page.dart';

/// A compact, rounded progress bar shown above the playback control bar.
///
/// The track and filled portions use fully rounded ends on both sides. It
/// supports click-to-seek and horizontal drag, and reports interaction to the
/// owning controls so the chrome stays visible while scrubbing.
class _PlaybackSeekBar extends StatefulWidget {
  const _PlaybackSeekBar({
    super.key,
    required this.player,
    required this.store,
    required this.visible,
    required this.chapters,
    required this.onChapter,
    required this.run,
    required this.onInteraction,
  });

  final Player player;
  final PlaybackStore store;
  final bool visible;
  final List<PlaybackChapter> chapters;
  final ValueChanged<PlaybackChapter> onChapter;
  final Future<void> Function(Future<void> Function()) run;
  final void Function(bool) onInteraction;

  @override
  State<_PlaybackSeekBar> createState() => _PlaybackSeekBarState();
}

class _PlaybackSeekBarState extends State<_PlaybackSeekBar> {
  static const _trackHeight = 4.0;
  static const _thumbRadius = 6.0;
  static const _hitHeight = 24.0;
  static const _historyOpacity = 0.38;

  final _preview = OverlayPortalController();
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration>? _durationSub;
  StreamSubscription<Duration>? _bufferSub;
  bool _tickersEnabled = true;
  bool _dragging = false;
  bool _hovering = false;
  double _hoverFraction = 0;
  double _positionMs = 0;
  double _durationMs = 0;
  double _bufferMs = 0;
  double _trackWidth = 0;

  @override
  void initState() {
    super.initState();
    _positionMs = widget.player.state.position.inMilliseconds.toDouble();
    _durationMs = widget.player.state.duration.inMilliseconds.toDouble();
    _bufferMs = widget.player.state.buffer.inMilliseconds.toDouble();
    _positionSub = widget.player.stream.position.listen((value) {
      if (!mounted) return;
      _updatePlayback(position: value.inMilliseconds.toDouble());
    });
    _durationSub = widget.player.stream.duration.listen((value) {
      if (!mounted) return;
      _updatePlayback(duration: value.inMilliseconds.toDouble());
    });
    _bufferSub = widget.player.stream.buffer.listen((value) {
      if (mounted) _updatePlayback(buffer: value.inMilliseconds.toDouble());
    });
  }

  void _updatePlayback({double? position, double? duration, double? buffer}) {
    var next = (
      position ?? _positionMs,
      duration ?? _durationMs,
      buffer ?? _bufferMs,
    );
    if (next == (_positionMs, _durationMs, _bufferMs)) return;
    void update() {
      _positionMs = next.$1;
      _durationMs = next.$2;
      _bufferMs = next.$3;
    }

    // Keep the latest values while hidden, without building an invisible bar.
    // Showing the chrome rebuilds it with these values immediately.
    if (widget.visible && _tickersEnabled) {
      setState(update);
    } else {
      update();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickersEnabled = TickerMode.valuesOf(context).enabled;
  }

  @override
  void dispose() {
    unawaited(_positionSub?.cancel());
    unawaited(_durationSub?.cancel());
    unawaited(_bufferSub?.cancel());
    super.dispose();
  }

  double get _fraction {
    if (_durationMs <= 0) return 0;
    if (_dragging) return _hoverFraction;
    return (_positionMs / _durationMs).clamp(0.0, 1.0);
  }

  Duration _timeAt(double dx) => Duration(
    milliseconds: ((dx / _trackWidth).clamp(0.0, 1.0) * _durationMs).round(),
  );

  void _updateFromX(double dx, {bool? hovering}) {
    if (_trackWidth <= 0) return;
    var fraction = (dx / _trackWidth).clamp(0.0, 1.0);
    setState(() {
      _hoverFraction = fraction;
      if (hovering != null) _hovering = hovering;
    });
    if (!_preview.isShowing) _preview.show();
  }

  void _exit() {
    setState(() => _hovering = false);
    if (!_dragging) _preview.hide();
  }

  void _startDrag(DragStartDetails details) {
    if (_durationMs <= 0 || _trackWidth <= 0) return;
    _dragging = true;
    widget.onInteraction(true);
    _updateFromX(details.localPosition.dx);
  }

  void _drag(DragUpdateDetails details) {
    if (_dragging) _updateFromX(details.localPosition.dx);
  }

  Future<void> _endDrag() async {
    if (!_dragging) return;
    var target = Duration(milliseconds: (_hoverFraction * _durationMs).round());
    if (!_hovering) _preview.hide();
    setState(() {
      _dragging = false;
      _positionMs = target.inMilliseconds.toDouble();
    });
    try {
      await widget.run(() => widget.store.seek(target));
    } finally {
      if (mounted) widget.onInteraction(false);
    }
  }

  void _cancelDrag() {
    if (!_dragging) return;
    _dragging = false;
    if (!_hovering) _preview.hide();
    if (mounted) setState(() {});
    widget.onInteraction(false);
  }

  PlaybackChapter? _nearChapter(double dx) {
    if (_durationMs <= 0 || _trackWidth <= 0) return null;
    PlaybackChapter? nearest;
    var distance = 8.0;
    for (var chapter in widget.chapters) {
      var milliseconds = chapter.start.inMicroseconds / 1000;
      if (milliseconds >= _durationMs) continue;
      var x = milliseconds / _durationMs * _trackWidth;
      var delta = (x - dx).abs();
      if (delta <= distance) {
        nearest = chapter;
        distance = delta;
      }
    }
    return nearest;
  }

  void _tap(TapUpDetails details) {
    if (_trackWidth <= 0 || _durationMs <= 0) return;
    var chapter = _nearChapter(details.localPosition.dx);
    if (chapter != null) {
      widget.onChapter(chapter);
      return;
    }
    var target = _timeAt(details.localPosition.dx);
    setState(() => _positionMs = target.inMilliseconds.toDouble());
    widget.onInteraction(true);
    unawaited(
      widget.run(() => widget.store.seek(target)).whenComplete(() {
        if (mounted) widget.onInteraction(false);
      }),
    );
  }

  Widget _buildPreview(BuildContext context, OverlayChildLayoutInfo info) {
    var item = widget.store.current;
    if (!widget.visible ||
        !_tickersEnabled ||
        _durationMs <= 0 ||
        _trackWidth <= 0 ||
        item == null ||
        widget.store.loading) {
      return const SizedBox.shrink();
    }
    var dx = _hoverFraction * _trackWidth;
    var marker = _dragging ? null : _nearChapter(dx);
    var time = _timeAt(dx);
    var ms = time.inMilliseconds;
    var watched = widget.store.watched;
    var segment = watched.segmentAt(
      ms,
      buffered: _bufferMs > _positionMs && ms >= _positionMs && ms <= _bufferMs,
    );
    var historyEnd = Duration(milliseconds: watched.historyEndMs);
    var accent = FluentTheme.of(context).accentColor;
    var (status, color) = switch (segment) {
      PlaybackSegment.watched => ('本次已播放', accent),
      PlaybackSegment.history => (
        '上次播到 ${_playbackTime(historyEnd)}',
        accent.withValues(alpha: _historyOpacity),
      ),
      PlaybackSegment.buffered => ('未播放 · 已缓冲', material.Colors.white70),
      PlaybackSegment.unplayed => ('本次未播放', material.Colors.white38),
    };
    var origin = info.childPaintTransform.getTranslation();
    var width = _trackWidth.clamp(0.0, 208.0);
    var left = (dx - width / 2).clamp(0.0, _trackWidth - width);
    return IgnorePointer(
      child: Stack(
        children: [
          Positioned(
            left: origin.x + left,
            bottom: info.overlaySize.height - origin.y + 4,
            width: width,
            child: _PlaybackSeekPreview(
              filePath: item.filePath,
              time: time,
              frameTime: origin.y >= 204
                  ? Duration(milliseconds: ms.clamp(0, _durationMs.toInt() - 1))
                  : null,
              chapter: marker ?? playbackChapterAt(widget.chapters, time),
              onMarker: marker != null,
              status: status,
              statusColor: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _segment(num start, num end, Color color) {
    double x(num ms) => (ms / _durationMs).clamp(0.0, 1.0) * _trackWidth;
    return Positioned(
      left: x(start),
      width: x(end) - x(start),
      top: 0,
      bottom: 0,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(99),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    var accent = FluentTheme.of(context).accentColor;
    var watched = widget.store.watched;
    var fraction = _fraction;
    var thumbRadius = _hovering || _dragging ? _thumbRadius : 4.0;
    var trackHeight = _hovering || _dragging ? 6.0 : _trackHeight;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: MouseRegion(
        cursor: _durationMs > 0
            ? SystemMouseCursors.click
            : SystemMouseCursors.basic,
        onEnter: (event) =>
            _updateFromX(event.localPosition.dx, hovering: true),
        onExit: (_) => _exit(),
        onHover: (event) => _updateFromX(event.localPosition.dx),
        child: OverlayPortal.overlayChildLayoutBuilder(
          controller: _preview,
          overlayChildBuilder: _buildPreview,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: _tap,
            onHorizontalDragStart: _startDrag,
            onHorizontalDragUpdate: _drag,
            onHorizontalDragEnd: (_) => unawaited(_endDrag()),
            onHorizontalDragCancel: _cancelDrag,
            child: SizedBox(
              height: _hitHeight,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  _trackWidth = constraints.maxWidth;
                  return Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 120),
                        width: constraints.maxWidth,
                        height: trackHeight,
                        clipBehavior: Clip.antiAlias,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Stack(
                          alignment: Alignment.centerLeft,
                          children: [
                            if (_durationMs > 0 && _bufferMs > _positionMs)
                              _segment(
                                _positionMs,
                                _bufferMs,
                                material.Colors.white24,
                              ),
                            if (_durationMs > 0 && watched.historyEndMs > 0)
                              _segment(
                                0,
                                watched.historyEndMs,
                                accent.withValues(alpha: _historyOpacity),
                              ),
                            if (_durationMs > 0)
                              for (var range in watched.displayRanges)
                                _segment(range.start, range.end, accent),
                          ],
                        ),
                      ),
                      if (_durationMs > 0 && constraints.maxWidth >= 4)
                        for (var chapter in widget.chapters)
                          if (chapter.start.inMicroseconds / 1000 < _durationMs)
                            Positioned(
                              left:
                                  (chapter.start.inMicroseconds /
                                              1000 /
                                              _durationMs *
                                              constraints.maxWidth -
                                          2)
                                      .clamp(0.0, constraints.maxWidth - 4),
                              child: IgnorePointer(
                                child: Container(
                                  width: 4,
                                  height: trackHeight + 6,
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    border: Border.all(color: Colors.black),
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                ),
                              ),
                            ),
                      if (_hovering && !_dragging && _durationMs > 0)
                        Positioned(
                          left: _hoverFraction * _trackWidth - 1,
                          child: Container(
                            width: 2,
                            height: 14,
                            color: Colors.white,
                          ),
                        ),
                      if (_durationMs > 0)
                        Positioned(
                          left: fraction * _trackWidth - thumbRadius,
                          child: Container(
                            width: thumbRadius * 2,
                            height: thumbRadius * 2,
                            decoration: BoxDecoration(
                              color: accent,
                              border: Border.all(color: Colors.white),
                              shape: BoxShape.circle,
                              boxShadow: const [
                                BoxShadow(
                                  color: material.Colors.black38,
                                  blurRadius: 3,
                                  offset: Offset(0, 1),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

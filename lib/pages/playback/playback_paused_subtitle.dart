part of 'playback_page.dart';

/// Exists only for a paused video. Captures once per stable paused position or
/// subtitle/texture change, not per hover or during normal playback.
class _PlaybackPausedSubtitle extends StatefulWidget {
  const _PlaybackPausedSubtitle({
    super.key,
    required this.player,
    required this.store,
    required this.sessionId,
    required this.aspectRatio,
    required this.pointerInside,
    required this.onHoverChanged,
  });

  final Player player;
  final PlaybackStore store;
  final String sessionId;
  final double? aspectRatio;
  final bool pointerInside;
  final ValueChanged<bool> onHoverChanged;

  @override
  State<_PlaybackPausedSubtitle> createState() =>
      _PlaybackPausedSubtitleState();
}

class _PlaybackPausedSubtitleState extends State<_PlaybackPausedSubtitle> {
  final _box = GlobalKey();
  List<Rect> _hitRects = const [];
  final _subscriptions = <StreamSubscription<dynamic>>[];
  ValueNotifier<Rect?>? _textureRect;
  PlaybackSubtitleSelection? _selection;
  Timer? _debounce;
  int _epoch = 0;
  int _attemptedEpoch = -1;
  bool _active = false;
  bool _pointerInside = false;
  bool _capturing = false;
  bool _repeat = false;
  int? _hoveredRegion;
  bool get hovering => _hoveredRegion != null;

  bool containsGlobal(Offset point) {
    var render = _box.currentContext?.findRenderObject();
    if (render is! RenderBox || !render.hasSize) return false;
    var local = render.globalToLocal(point);
    return _hitRects.any((rect) => rect.contains(local));
  }

  @override
  void initState() {
    super.initState();
    _pointerInside = widget.pointerInside;
    _bindPlayer();
    _bindTexture();
  }

  void _bindPlayer() {
    for (var subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions
      ..clear()
      ..add(
        widget.player.stream.position.distinct().listen((_) => _invalidate()),
      )
      ..add(widget.player.stream.track.distinct().listen((_) => _invalidate()));
  }

  bool _bindTexture() {
    var rect = widget.store.video?.rect;
    if (identical(rect, _textureRect)) return false;
    _textureRect?.removeListener(_invalidate);
    _textureRect = rect;
    rect?.addListener(_invalidate);
    return true;
  }

  void setPointerInside(bool value) {
    if (_pointerInside == value) return;
    _pointerInside = value;
    if (!value) {
      _debounce?.cancel();
      _repeat = false;
    } else {
      _scheduleCapture();
    }
  }

  void _scheduleCapture() {
    if (!_canCapture || !_pointerInside || _attemptedEpoch == _epoch) return;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), _refresh);
  }

  void _setHover(int index, bool value) {
    if (!mounted) return;
    var before = hovering;
    if (value) {
      _hoveredRegion = index;
    } else if (_hoveredRegion == index) {
      _hoveredRegion = null;
    }
    if (hovering != before) widget.onHoverChanged(hovering);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    var active =
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.of(context)?.isCurrent != false;
    if (active != _active) {
      _active = active;
      _invalidate();
    }
  }

  @override
  void didUpdateWidget(covariant _PlaybackPausedSubtitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    var textureChanged = _bindTexture();
    if (!identical(oldWidget.player, widget.player)) _bindPlayer();
    if (textureChanged ||
        !identical(oldWidget.player, widget.player) ||
        oldWidget.sessionId != widget.sessionId ||
        oldWidget.aspectRatio != widget.aspectRatio) {
      _invalidate();
    }
    setPointerInside(widget.pointerInside);
  }

  bool get _canCapture =>
      mounted &&
      _active &&
      !widget.store.isClosed &&
      !widget.store.loading &&
      !widget.store.isOpening &&
      widget.store.player == widget.player &&
      !widget.player.state.playing &&
      !widget.player.state.buffering &&
      !widget.player.state.completed &&
      widget.store.sessionId == widget.sessionId;

  void _invalidate() {
    ++_epoch;
    _debounce?.cancel();
    _repeat = false;
    if (_selection != null) {
      _hitRects = const [];
      if (hovering) {
        _hoveredRegion = null;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) widget.onHoverChanged(false);
        });
      }
      setState(() => _selection = null);
    }
    _scheduleCapture();
  }

  Future<void> _refresh() async {
    if (!_canCapture || !_pointerInside || _attemptedEpoch == _epoch) return;
    if (_capturing) {
      _repeat = true;
      return;
    }
    var rect = _textureRect?.value;
    if (rect == null || rect.width <= 1 || rect.height <= 1) return;
    var epoch = _epoch;
    _attemptedEpoch = epoch;
    _capturing = true;
    var watch = Stopwatch()..start();
    try {
      var selection = await PlaybackScreenshot.subtitleSelection(
        widget.player,
        textureWidth: rect.width.round(),
        textureHeight: rect.height.round(),
      );
      if (_canCapture && _epoch == epoch) {
        if (selection != null) {
          setState(() => _selection = selection);
          BTLogTool.info(
            '字幕框选：已识别 ${selection.regions.length} 个区域，'
            '${selection.width}x${selection.height}，'
            '耗时 ${watch.elapsedMilliseconds}ms',
          );
        } else {
          BTLogTool.info('字幕框选：没有可用的字幕区域，耗时 ${watch.elapsedMilliseconds}ms');
        }
      }
    } catch (error) {
      if (_canCapture && _epoch == epoch) {
        BTLogTool.warn('字幕框选识别失败：$error');
      }
      // A renderer without subtitle-only screenshots (or a changing frame)
      // must leave the normal paused video untouched.
    } finally {
      _capturing = false;
      if (_repeat) {
        _repeat = false;
        _scheduleCapture();
      }
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    if (hovering) {
      var onHoverChanged = widget.onHoverChanged;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => onHoverChanged(false),
      );
    }
    _textureRect?.removeListener(_invalidate);
    for (var subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var selection = _selection;
    if (selection == null || !_canCapture) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) {
        var fit = playbackSurfaceSize(
          constraints.maxWidth,
          constraints.maxHeight,
          selection.width / selection.height,
        );
        var origin = Offset(
          (constraints.maxWidth - fit.width) / 2,
          (constraints.maxHeight - fit.height) / 2,
        );
        var sx = fit.width / selection.width;
        var sy = fit.height / selection.height;
        Rect map(PlaybackSubtitleRegion region) => Rect.fromLTRB(
          origin.dx + region.left * sx,
          origin.dy + region.top * sy,
          origin.dx + region.right * sx,
          origin.dy + region.bottom * sy,
        );
        var groups = selection.independentRegions
            ? selection.regions.map((region) => [region]).toList()
            : [selection.regions];
        var bounds = [
          for (var group in groups)
            group.map(map).reduce((a, b) => a.expandToInclude(b)).inflate(1),
        ];
        _hitRects = bounds;
        var accent = FluentTheme.of(context).accentColor;
        return Stack(
          key: _box,
          children: [
            for (var index = 0; index < groups.length; index++)
              Positioned.fromRect(
                rect: bounds[index],
                child: _PlaybackSubtitleSelectionBox(
                  key: ValueKey((_epoch, index)),
                  onHover: (hovered) => _setHover(index, hovered),
                  child: Stack(
                    children: [
                      for (var region in groups[index])
                        Positioned.fromRect(
                          rect: map(region).shift(-bounds[index].topLeft),
                          child: FittedBox(
                            fit: BoxFit.fill,
                            child: RotatedBox(
                              quarterTurns: region.quarterTurns,
                              child: Text.rich(
                                TextSpan(text: region.text),
                                style: const TextStyle(
                                  inherit: false,
                                  color: Colors.transparent,
                                  fontFamily: 'SMonoSC',
                                  fontSize: 24,
                                  height: 1.05,
                                ),
                                textScaler: TextScaler.noScaling,
                                textAlign: TextAlign.center,
                                softWrap: false,
                                selectionColor: accent.withValues(alpha: 0.4),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

/// Each independent ASS event owns its own focus and hit region. The space
/// between subtitles remains part of the ordinary video controls.
class _PlaybackSubtitleSelectionBox extends StatefulWidget {
  const _PlaybackSubtitleSelectionBox({
    super.key,
    required this.onHover,
    required this.child,
  });

  final ValueChanged<bool> onHover;
  final Widget child;

  @override
  State<_PlaybackSubtitleSelectionBox> createState() =>
      _PlaybackSubtitleSelectionBoxState();
}

class _PlaybackSubtitleSelectionBoxState
    extends State<_PlaybackSubtitleSelectionBox> {
  final _focus = FocusNode(debugLabel: 'paused-subtitle-selection');
  bool _hovering = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
  }

  void _focusChanged() {
    if (mounted) setState(() {});
  }

  void _hover(bool value) {
    if (!mounted || value == _hovering) return;
    setState(() => _hovering = value);
    widget.onHover(value);
  }

  @override
  void dispose() {
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    var accent = FluentTheme.of(context).accentColor;
    return MouseRegion(
      cursor: SystemMouseCursors.text,
      onEnter: (_) => _hover(true),
      onExit: (_) => _hover(false),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.transparent,
          border: _hovering || _focus.hasFocus
              ? Border.all(color: accent, width: 1)
              : null,
        ),
        child: BTSelectionArea(focusNode: _focus, child: widget.child),
      ),
    );
  }
}

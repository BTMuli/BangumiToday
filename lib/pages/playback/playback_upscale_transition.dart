part of 'playback_page.dart';

/// Retains the old rendered frame until the new preset can be revealed.
class _PlaybackUpscaleTransition extends StatefulWidget {
  const _PlaybackUpscaleTransition({
    required this.mode,
    required this.selectedMode,
    required this.aspectRatio,
    required this.store,
    required this.overlay,
    super.key,
  });

  final PlaybackUpscaleMode? mode;
  final PlaybackUpscaleMode selectedMode;
  final double? aspectRatio;
  final PlaybackStore store;
  final _PlaybackOverlayController overlay;

  @override
  State<_PlaybackUpscaleTransition> createState() =>
      _PlaybackUpscaleTransitionState();
}

class _PlaybackUpscaleTransitionState extends State<_PlaybackUpscaleTransition>
    with SingleTickerProviderStateMixin {
  late final AnimationController _sweep;
  final _previousFrame = ValueNotifier<ui.Image?>(null);
  final _turningOff = ValueNotifier<bool>(false);
  PlaybackUpscaleMode? _targetMode;
  PlaybackUpscaleMode? _targetSelection;
  String? _mediaKey;
  Timer? _deadline;
  int _epoch = 0;
  int? _revealingEpoch;
  double? _capturedPosition;
  PlaybackTransitionPause? _pauseOwner;
  int? _pauseToken;
  bool _enabled = false;

  @override
  void initState() {
    super.initState();
    _mediaKey = widget.store.current?.key;
    _sweep = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
      value: 1,
    )..addStatusListener(_onSweepStatus);
    widget.overlay.upscalePreparers.add(_prepare);
    widget.overlay.upscaleCancellers.add(_cancel);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _enabled =
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context) &&
        !(ModalRoute.of(context)?.offstage ?? false);
    if (!_enabled) _discard();
  }

  @override
  void didUpdateWidget(covariant _PlaybackUpscaleTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.overlay != widget.overlay) {
      oldWidget.overlay.upscalePreparers.remove(_prepare);
      oldWidget.overlay.upscaleCancellers.remove(_cancel);
      widget.overlay.upscalePreparers.add(_prepare);
      widget.overlay.upscaleCancellers.add(_cancel);
      _discard();
    }
    if (widget.store.isClosed ||
        widget.store.loading ||
        widget.store.isOpening ||
        widget.store.current?.key != _mediaKey) {
      _discard(resume: false);
      return;
    }
    if (widget.store.upscaler?.warning != null ||
        (_targetMode == null && _pauseToken != null && widget.mode != null)) {
      _discard();
      return;
    }
    if (_targetMode != null && widget.selectedMode != _targetSelection) {
      // Let the next preset take over the original playback intent. Releasing
      // here would briefly play before the replacement has finished applying.
      var waiting = widget.mode != widget.selectedMode;
      _discard(keepPause: waiting);
      if (waiting) _deadline = Timer(const Duration(seconds: 5), _discard);
      return;
    }
    if (_previousFrame.value == null || widget.mode == null) return;
    if (widget.mode != _targetMode) {
      // A newer viewport can settle back on the original mode without ever
      // applying the captured target. Release its pause as soon as it settles.
      _discard();
      return;
    }
    if (_revealingEpoch != _epoch) {
      _revealingEpoch = _epoch;
      unawaited(_reveal(_epoch));
    }
  }

  Future<bool> _prepare(PlaybackUpscaleMode mode) async {
    var store = widget.store;
    var player = store.player;
    var video = store.video;
    var textureId = video?.id.value;
    var rect = video?.rect.value;
    if (!_enabled ||
        !mounted ||
        store.isClosed ||
        store.loading ||
        store.isOpening ||
        store.current?.key != _mediaKey ||
        player == null ||
        textureId == null ||
        rect == null ||
        rect.width <= 1 ||
        rect.height <= 1) {
      return false;
    }
    var bounds = context.size;
    if (bounds == null || bounds.isEmpty) return false;
    var size = playbackSurfaceSize(
      bounds.width,
      bounds.height,
      widget.aspectRatio,
    );
    var dpr = View.of(context).devicePixelRatio;
    var width = (size.width * dpr).ceil().clamp(1, rect.width.ceil());
    var height = (size.height * dpr).ceil().clamp(1, rect.height.ceil());
    var sessionId = store.sessionId;
    var pauseOwner = widget.overlay.upscalePause;
    var pauseToken = pauseOwner.begin(
      session: (player, sessionId),
      playing: player.state.playing,
      pause: player.pause,
      play: player.play,
      isCurrent: () =>
          !store.isClosed &&
          !store.loading &&
          !store.isOpening &&
          store.player == player &&
          store.sessionId == sessionId,
    );
    // Acquire before discarding so a rapid preset change keeps the same pause.
    _discard();
    _pauseOwner = pauseOwner;
    _pauseToken = pauseToken;
    var epoch = _epoch;
    _targetMode = mode;
    // Automatic deactivation targets off while retaining the selected preset.
    _targetSelection = store.upscaleMode;
    try {
      await pauseOwner.ready(pauseToken).timeout(const Duration(seconds: 1));
      if (!mounted || epoch != _epoch || !_enabled || store.isClosed) {
        return true;
      }
      var position = await store.upscaler?.pausedFramePosition(textureId);
      if (!mounted || epoch != _epoch || !_enabled || store.isClosed) {
        return true;
      }
      // Let Flutter sample the confirmed texture before taking the snapshot.
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 350),
      );
      if (!mounted || epoch != _epoch || !_enabled || store.isClosed) {
        return true;
      }
      if (position == null || video?.id.value != textureId) {
        _discard();
        return true;
      }
      var image = await _captureTexture(textureId, width, height);
      if (image == null) {
        if (epoch == _epoch) _discard();
        return true;
      }
      if (!mounted || epoch != _epoch || !_enabled || store.isClosed) {
        image.dispose();
        return true;
      }
      _sweep.value = 0;
      _capturedPosition = position;
      _turningOff.value = mode == PlaybackUpscaleMode.off;
      _previousFrame.value = image;
      BTLogTool.info('超分过渡：旧画面已保留，目标=${mode.name}');
      var timeout = playbackUpscaleTransitionTimeout(
        store.upscaler?.configuredMode,
        mode,
      );
      _deadline = Timer(timeout, () {
        BTLogTool.warn('超分过渡等待画面超时，目标=${mode.name}');
        _discard();
      });
      // Paint the full old frame before allowing the native chain to change.
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 350),
      );
    } catch (error) {
      if (mounted && epoch == _epoch) _discard();
      BTLogTool.warn('超分过渡准备失败：$error');
    }
    return true;
  }

  Future<ui.Image?> _captureTexture(int id, int width, int height) async {
    // Capture only the registered output texture, including the old shaders
    // and libass subtitles on both desktop platforms. No PNG round trip.
    var scene =
        (ui.SceneBuilder()..addTexture(
              id,
              width: width.toDouble(),
              height: height.toDouble(),
            ))
            .build();
    var accepting = true;
    try {
      return await scene
          .toImage(width, height)
          .then<ui.Image?>((image) {
            if (accepting) return image;
            image.dispose();
            return null;
          })
          .whenComplete(scene.dispose)
          .timeout(const Duration(milliseconds: 350));
    } finally {
      // Dispose late captures instead of retaining a frame after a timeout.
      accepting = false;
    }
  }

  Future<void> _reveal(int epoch) async {
    var textureId = widget.store.video?.id.value;
    var position = textureId == null
        ? null
        : await widget.store.upscaler?.pausedFramePosition(textureId);
    if (!mounted || epoch != _epoch) return;
    // Give the confirmed configuration a presentation frame before revealing.
    // The old-frame clip and line then advance together in the same repaint.
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || epoch != _epoch) return;
    if (!_enabled ||
        widget.mode != _targetMode ||
        _previousFrame.value == null) {
      // A resize can temporarily withdraw readiness in the presentation frame.
      // Allow its next confirmation to retry instead of freezing until timeout.
      _revealingEpoch = null;
      return;
    }
    var captured = _capturedPosition;
    if (position == null ||
        widget.store.video?.id.value != textureId ||
        captured == null ||
        (position - captured).abs() >= 0.001) {
      BTLogTool.warn('超分过渡：跳过不同步的扫线，旧帧=$captured，新帧=$position');
      _discard();
      return;
    }
    _deadline?.cancel();
    BTLogTool.info('超分过渡：目标画面就绪，开始扫线，目标=${_targetMode?.name}');
    unawaited(_sweep.forward(from: 0));
  }

  void _onSweepStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _discard();
  }

  void _cancel(bool resume) => _discard(resume: resume);

  void _discard({bool resume = true, bool keepPause = false}) {
    _epoch++;
    _targetMode = null;
    _targetSelection = null;
    _revealingEpoch = null;
    _capturedPosition = null;
    _deadline?.cancel();
    _deadline = null;
    _sweep.stop();
    var image = _previousFrame.value;
    _previousFrame.value = null;
    image?.dispose();
    if (!keepPause) {
      var owner = _pauseOwner;
      var token = _pauseToken;
      _pauseOwner = null;
      _pauseToken = null;
      if (owner != null && token != null) {
        unawaited(_finishPause(owner, token, resume: resume));
      }
    }
  }

  Future<void> _finishPause(
    PlaybackTransitionPause owner,
    int token, {
    required bool resume,
  }) async {
    try {
      await owner.finish(token, resume: resume);
    } catch (error) {
      BTLogTool.warn('超分过渡恢复播放失败：$error');
    }
  }

  @override
  void dispose() {
    widget.overlay.upscalePreparers.remove(_prepare);
    widget.overlay.upscaleCancellers.remove(_cancel);
    _discard();
    _previousFrame.dispose();
    _turningOff.dispose();
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: LayoutBuilder(
      builder: (context, constraints) {
        // Match BoxFit.contain: keep the line out of fullscreen letterboxing.
        var size = playbackSurfaceSize(
          constraints.maxWidth,
          constraints.maxHeight,
          widget.aspectRatio,
        );
        return Center(
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: RepaintBoundary(
              child: CustomPaint(
                willChange: true,
                painter: _PlaybackUpscaleSweepPainter(
                  progress: _sweep,
                  previousFrame: _previousFrame,
                  turningOff: _turningOff,
                  color: FluentTheme.of(context).accentColor,
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _PlaybackUpscaleSweepPainter extends CustomPainter {
  _PlaybackUpscaleSweepPainter({
    required this.progress,
    required this.previousFrame,
    required this.turningOff,
    required this.color,
  }) : super(repaint: Listenable.merge([progress, previousFrame, turningOff]));

  final Animation<double> progress;
  final ValueNotifier<ui.Image?> previousFrame;
  final ValueNotifier<bool> turningOff;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    var value = progress.value;
    var image = previousFrame.value;
    if (image == null || value >= 1 || size.isEmpty) return;
    var trailColor = turningOff.value ? const Color(0xFFFF5252) : color;
    var lineColor = turningOff.value ? const Color(0xFFFF5252) : Colors.white;
    var x = size.width * Curves.slowMiddle.transform(value);
    var bounds = Offset.zero & size;
    // The old-frame clip and the line share x, so replacement follows the
    // visible boundary exactly while the new texture remains paused beneath.
    canvas.save();
    canvas.clipRect(Rect.fromLTRB(x, 0, size.width, size.height));
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      bounds,
      Paint()..filterQuality = FilterQuality.low,
    );
    canvas.restore();
    if (value <= 0) return;
    var opacity =
        (value / 0.08).clamp(0.0, 1.0) * ((1 - value) / 0.12).clamp(0.0, 1.0);
    var trail = Rect.fromLTWH(x - 32, 0, 32, size.height);
    canvas.save();
    canvas.clipRect(bounds);
    canvas.drawRect(
      trail,
      Paint()
        ..shader = LinearGradient(
          colors: [
            trailColor.withValues(alpha: 0),
            trailColor.withValues(alpha: 0.18 * opacity),
          ],
        ).createShader(trail),
    );
    var start = Offset(x, 0);
    var end = Offset(x, size.height);
    // The dark edge keeps the fine line visible on bright video frames.
    canvas.drawLine(
      start,
      end,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.35 * opacity)
        ..strokeWidth = 3,
    );
    canvas.drawLine(
      start,
      end,
      Paint()
        ..color = lineColor.withValues(alpha: 0.9 * opacity)
        ..strokeWidth = 1.5,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _PlaybackUpscaleSweepPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.previousFrame != previousFrame ||
      oldDelegate.turningOff != turningOff ||
      oldDelegate.color != color;
}

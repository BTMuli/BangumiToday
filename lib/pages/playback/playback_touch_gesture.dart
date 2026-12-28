part of 'playback_page.dart';

/// Claims the two touch arenas as soon as a pair forms, so the surrounding
/// single-pointer double-tap recognizer cannot interpret a two-finger swipe.
/// A lone touch is rejected on release, leaving existing gestures alone.
class _PlaybackTwoFingerRecognizer extends OneSequenceGestureRecognizer {
  _PlaybackTwoFingerRecognizer()
    : super(
        supportedDevices: const {
          PointerDeviceKind.touch,
          PointerDeviceKind.trackpad,
        },
      );

  final _swipe = PlaybackTouchSwipe();
  int? _pairViewId;
  VoidCallback? onBegin;
  ValueChanged<PlaybackTouchAdjustment>? onUpdate;
  ValueChanged<PlaybackTouchAdjustment?>? onEnd;
  VoidCallback? onCancel;

  @override
  String get debugDescription => 'playback two-finger swipe';

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.touch || _swipe.panning) return;
    super.addAllowedPointer(event);
    var cancelled = _swipe.cancelled;
    var pair = _swipe.down(event.pointer, event.localPosition);
    if (!_swipe.hasPair) return;
    resolve(GestureDisposition.accepted);
    // An additional contact cancels without releasing the claimed arenas.
    if (pair && !_swipe.cancelled) {
      _pairViewId = event.viewId;
      GestureBinding.instance.pointerRouter.addGlobalRoute(_extraTouch);
      onBegin?.call();
    } else if (!cancelled && _swipe.cancelled) {
      onCancel?.call();
    }
  }

  @override
  void addAllowedPointerPanZoom(PointerPanZoomStartEvent event) {
    if (!_swipe.startPan(event.pointer)) return;
    startTrackingPointer(event.pointer, event.transform);
    resolvePointer(event.pointer, GestureDisposition.accepted);
    onBegin?.call();
  }

  // Only while a pair already owns the video gesture, catch an additional
  // touch in this view (even if it lands on the control bar). Claim its arena
  // as well and cancel the pending adjustment, rather than clicking a button.
  void _extraTouch(PointerEvent event) {
    if (event is PointerDownEvent &&
        event.kind == PointerDeviceKind.touch &&
        event.viewId == _pairViewId &&
        !_swipe.contains(event.pointer)) {
      addPointer(event);
    }
  }

  void _stopExtraTouch() {
    if (_pairViewId == null) return;
    _pairViewId = null;
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_extraTouch);
  }

  @override
  void handleNonAllowedPointer(PointerDownEvent event) {
    // Mouse and stylus events do not participate in this sequence.
  }

  @override
  void handleEvent(PointerEvent event) {
    if (_swipe.isPan(event.pointer)) {
      if (event is PointerPanZoomUpdateEvent) {
        var cancelled = _swipe.cancelled;
        var adjustment = _swipe.pan(
          event.pointer,
          event.pan,
          scale: event.scale,
          rotation: event.rotation,
        );
        if (!cancelled && _swipe.cancelled) onCancel?.call();
        if (adjustment != null) onUpdate?.call(adjustment);
      } else if (event is PointerPanZoomEndEvent ||
          event is PointerCancelEvent) {
        var result = _swipe.endPan(event.pointer);
        stopTrackingPointer(event.pointer);
        onEnd?.call(event is PointerCancelEvent ? null : result);
      }
      return;
    }
    if (event is PointerMoveEvent) {
      var cancelled = _swipe.cancelled;
      var adjustment = _swipe.move(event.pointer, event.localPosition);
      if (!cancelled && _swipe.cancelled) onCancel?.call();
      if (adjustment != null) onUpdate?.call(adjustment);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      var paired = _swipe.hasPair;
      var cancelled = _swipe.cancelled;
      var result = _swipe.up(
        event.pointer,
        cancelled: event is PointerCancelEvent,
      );
      if (paired && !cancelled && event is PointerCancelEvent) onCancel?.call();
      if (!paired) resolvePointer(event.pointer, GestureDisposition.rejected);
      stopTrackingPointer(event.pointer);
      if (paired && !_swipe.hasContacts) onEnd?.call(result);
    }
  }

  @override
  void rejectGesture(int pointer) {
    if (_swipe.isPan(pointer)) {
      _swipe.endPan(pointer);
      onCancel?.call();
    } else if (_swipe.contains(pointer)) {
      if (_swipe.hasPair && !_swipe.cancelled) onCancel?.call();
      _swipe.up(pointer, cancelled: true);
    }
    stopTrackingPointer(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _stopExtraTouch();
    resolve(GestureDisposition.rejected);
  }

  @override
  void dispose() {
    _stopExtraTouch();
    super.dispose();
  }
}

class _PlaybackTouchSession {
  _PlaybackTouchSession(
    this.player,
    PlaybackStore store,
    this.surface,
    this.audibleVolume,
  ) : mediaKey = store.current?.key,
      sessionId = store.sessionId,
      position = player.state.position,
      duration = player.state.duration,
      volume = player.state.volume;

  final Player player;
  final String? mediaKey;
  final String sessionId;
  final Duration position;
  final Duration duration;
  final double volume;
  final double audibleVolume;
  final Size surface;
  final elapsed = Stopwatch()..start();
  int previews = 0;

  bool isCurrent(PlaybackStore store) =>
      mediaKey != null &&
      store.current?.key == mediaKey &&
      store.sessionId == sessionId &&
      identical(store.player, player) &&
      !store.isClosed &&
      !store.loading &&
      !store.isOpening;
}

/// Occupies only the video image, below the normal interactive controls.
/// It is reused for windowed and fullscreen playback, without intercepting
/// taps on the seek bar, volume controls, or menus.
class _PlaybackTouchSurface extends StatefulWidget {
  const _PlaybackTouchSurface({
    super.key,
    required this.player,
    required this.store,
    required this.overlay,
    required this.run,
  });

  final Player player;
  final PlaybackStore store;
  final _PlaybackOverlayController overlay;
  final Future<void> Function(Future<void> Function()) run;

  @override
  State<_PlaybackTouchSurface> createState() => _PlaybackTouchSurfaceState();
}

class _PlaybackTouchSurfaceState extends State<_PlaybackTouchSurface> {
  _PlaybackTouchSession? _session;
  Duration? _previewPosition;
  int? _previewVolume;
  int? _feedbackId;
  late final _feedback = PlaybackTouchFeedbackThrottle(_showPreview);
  Timer? _volumeTimer;
  ({_PlaybackTouchSession session, double value, bool restore})? _pendingVolume;
  bool _volumeWriting = false;

  bool _isCurrent(_PlaybackTouchSession session) =>
      mounted &&
      identical(widget.player, session.player) &&
      session.isCurrent(widget.store) &&
      !widget.overlay.showHelp;

  void _begin(Size surface) {
    _feedback.cancel();
    _previewPosition = null;
    _previewVolume = null;
    _feedbackId = null;
    var session = _PlaybackTouchSession(
      widget.player,
      widget.store,
      surface,
      widget.overlay.audibleVolume,
    );
    _session = _isCurrent(session) ? session : null;
  }

  void _update(PlaybackTouchAdjustment adjustment) {
    var session = _session;
    if (session == null || !_isCurrent(session)) {
      _cancel();
      return;
    }
    switch (adjustment.axis) {
      case PlaybackTouchAxis.position:
        if (session.duration <= Duration.zero) return;
        var target = playbackTouchPosition(
          initial: session.position,
          duration: session.duration,
          pixels: adjustment.pixels,
          width: session.surface.width,
        );
        if (_previewPosition == target) return;
        _previewPosition = target;
      case PlaybackTouchAxis.volume:
        var target = playbackTouchVolume(
          session.volume,
          adjustment.pixels,
          session.surface.height,
        );
        if (_previewVolume == target) return;
        _previewVolume = target;
        _pendingVolume = (
          session: session,
          value: target.toDouble(),
          restore: false,
        );
        _scheduleVolume();
    }
    _feedback.request();
  }

  void _showPreview() {
    var session = _session;
    if (session == null || !_isCurrent(session)) return;
    if (_previewPosition case var target?) {
      var seconds = (target - session.position).inMilliseconds / 1000;
      widget.overlay.show(
        seconds == 0
            ? '当前进度'
            : '${seconds < 0 ? '后退' : '前进'} ${seconds.abs().round()} 秒',
        seconds < 0
            ? material.Icons.fast_rewind_rounded
            : material.Icons.fast_forward_rounded,
        detail: '${_playbackTime(target)} / ${_playbackTime(session.duration)}',
        level: target.inMilliseconds / session.duration.inMilliseconds,
        replaceId: _feedbackId,
      );
    } else if (_previewVolume case var target?) {
      widget.overlay.show(
        target == 0 ? '已静音' : '音量 $target%',
        target == 0
            ? material.Icons.volume_off_rounded
            : material.Icons.volume_up_rounded,
        level: target / 100,
        replaceId: _feedbackId,
      );
    }
    _feedbackId = widget.overlay.feedback?.id;
    session.previews++;
  }

  // A single interval lets playback logs correlate GPU stalls with actual
  // gestures without logging individual pointer events.
  void _finishSession(_PlaybackTouchSession session, {bool cancelled = false}) {
    _session = null;
    if (session.previews == 0) return;
    BTLogTool.info(
      '播放双指手势 axis=${_previewVolume == null ? 'position' : 'volume'} '
      'duration_ms=${session.elapsed.elapsedMilliseconds} '
      'previews=${session.previews} cancelled=$cancelled '
      'configured=${widget.store.upscaler?.configuredMode?.name}',
    );
  }

  // Coalesce rapid touch movement into a single in-flight native volume
  // request, retaining the latest target and flushing it on release.
  void _scheduleVolume() {
    if (_volumeTimer != null || _volumeWriting || _pendingVolume == null) {
      return;
    }
    _volumeTimer = Timer(const Duration(milliseconds: 60), _writePendingVolume);
  }

  void _writePendingVolume() {
    _volumeTimer?.cancel();
    _volumeTimer = null;
    if (_volumeWriting) return;
    var pending = _pendingVolume;
    _pendingVolume = null;
    if (pending == null || !_isCurrent(pending.session)) return;
    _volumeWriting = true;
    unawaited(
      widget.run(() async {
        try {
          if (!_isCurrent(pending.session)) return;
          await pending.session.player.setVolume(pending.value);
          if (_isCurrent(pending.session)) {
            if (pending.restore) {
              widget.overlay.audibleVolume = pending.session.audibleVolume;
            } else if (pending.value > 0) {
              widget.overlay.audibleVolume = pending.value;
            }
          }
        } finally {
          _volumeWriting = false;
          if (mounted && _pendingVolume != null) {
            if (_pendingVolume!.restore) {
              _writePendingVolume();
            } else {
              _scheduleVolume();
            }
          }
        }
      }),
    );
  }

  void _end(PlaybackTouchAdjustment? adjustment) {
    var session = _session;
    var target = _previewPosition;
    if (session == null || adjustment == null || !_isCurrent(session)) {
      _cancel();
      return;
    }
    _feedback.finish();
    _finishSession(session);
    if (adjustment.axis == PlaybackTouchAxis.position &&
        target != null &&
        target != session.position) {
      // No seek while tracking the fingers. Only the final target is applied.
      unawaited(
        widget.run(() async {
          if (!_isCurrent(session)) return;
          widget.overlay.cancelUpscaleTransition(resume: true);
          await widget.store.seek(target);
        }),
      );
    } else if (adjustment.axis == PlaybackTouchAxis.volume) {
      _writePendingVolume();
    }
  }

  void _cancel() {
    _feedback.cancel();
    var session = _session;
    if (session == null) return;
    _finishSession(session, cancelled: true);
    var current = _isCurrent(session);
    if (_previewVolume != null) {
      // Serialize rollback after any in-flight preview. A second cancellation
      // on pointer release must not discard the pending restore.
      _pendingVolume = current
          ? (session: session, value: session.volume, restore: true)
          : null;
      _writePendingVolume();
    }
    if (_feedbackId case var id?) {
      if (current && widget.overlay.feedback?.id == id) {
        widget.overlay.show(
          _previewVolume == null ? '已取消进度调整' : '已取消音量调整',
          material.Icons.undo_rounded,
          replaceId: id,
        );
      } else {
        widget.overlay.clearFeedback(id);
      }
    }
    _feedbackId = null;
  }

  @override
  void dispose() {
    _feedback.cancel();
    _volumeTimer?.cancel();
    _pendingVolume = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      var fitted = playbackSurfaceSize(
        constraints.maxWidth,
        constraints.maxHeight,
        widget.store.aspectRatio,
      );
      var surface = Size(fitted.width, fitted.height);
      return Center(
        child: SizedBox.fromSize(
          size: surface,
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            // This augments the existing input; it is not a new accessibility
            // action or keyboard control.
            excludeFromSemantics: true,
            gestures: {
              _PlaybackTwoFingerRecognizer:
                  GestureRecognizerFactoryWithHandlers<
                    _PlaybackTwoFingerRecognizer
                  >(_PlaybackTwoFingerRecognizer.new, (recognizer) {
                    recognizer
                      ..onUpdate = _update
                      ..onEnd = _end
                      ..onCancel = _cancel
                      ..onBegin = () => _begin(surface);
                  }),
            },
            child: const SizedBox.expand(),
          ),
        ),
      );
    },
  );
}

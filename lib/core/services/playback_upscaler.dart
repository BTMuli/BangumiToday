// Dart imports:
import 'dart:async';
import 'dart:convert';

// Project imports:
import '../../models/playback/playback_frame_drop_monitor.dart';
import '../../models/playback/playback_janai_frame_rate.dart';
import '../../models/playback/playback_janai_status.dart';
import '../../models/playback/playback_upscale.dart';

abstract class PlaybackUpscaleBackend {
  /// Explicit mpv label used to address this Player's inference filter.
  static const janaiFilterLabel = 'bt-janai';
  static const janaiFrameRateLabel = 'bt-janai-rate';

  String get janaiFilterName => 'animejanai';
  PlaybackJanaiBackend get janaiBackend => PlaybackJanaiBackend.tensorrt;
  bool get nativeFrameSelection => false;
  bool get pollsJanaiPreparation => true;

  /// Timestamp protected by the installed lavfi selector, if any.
  double? get janaiRefreshPosition => null;

  Future<void> command(List<String> arguments);
  Future<Object?> read(String property);
  Future<bool> confirmPausedFrame(int textureId) async => true;
  Future<void> shaders(List<String> paths);

  /// Prepares the selected engine independently of the installed filter
  /// chain. Mode changes keep this work alive; explicit cancellation and
  /// close stop it.
  Future<void> prepareJanai(
    int slot,
    PlaybackVideoSource source,
    String renderer,
  );

  /// Increments whenever the shared engine cache may no longer hold what an
  /// earlier [prepareJanai] checked. Prepared targets are discarded on change.
  int get engineCacheEpoch => 0;

  /// Installs or clears the AnimeJaNai filter chain. `slot` selects the model
  /// (1 smooth, 2 high quality); null clears the chain. All modes share the
  /// decoder configured at Player creation.
  /// Selection is installed in the same mutation, before the first AI frame.
  Future<void> janai(int? slot, {PlaybackJanaiFrameRate? frameRate});

  /// Adds a timestamp selector before the existing inference filter, or clears
  /// only that selector. Calls share the coordinator's serialized apply queue.
  Future<void> janaiFrameRate(PlaybackJanaiFrameRate? value);

  /// Speed changes below 1x affect the budget even without a selector.
  void janaiBudget(double speed, double targetFps) {}

  Future<PlaybackJanaiStatus?> janaiStatus();

  /// Interrupts compilation immediately, independently of pending mpv calls.
  void cancelJanaiBuild() {}

  /// The installed video filter entries as mpv reports them: one map per filter
  /// with at least `name`, plus `enabled` and `params` when mpv provides them.
  /// Verification reads this structure rather than a serialized string, so a
  /// value that merely contains the filter name cannot pass the check.
  Future<List<Map<Object?, Object?>>> filterList();

  /// Rendering options and texture resizing redraw through libmpv's update
  /// callback. The filter adapter owns paused-frame refresh and confirmation;
  /// resizing must not add another seek.
  Future<void> resize(PlaybackPixels? size);
  Future<void> close();
}

/// One coordinator per Player. Layout events replace a single pending plan;
/// they never join the Store's media-operation queue.
class PlaybackUpscaler {
  static final _rendererPattern = RegExp("GL_RENDERER='([^']+)'");
  static const _nativeFrameBudgetFailure =
      'AnimeJaNai exceeded the frame budget for three windows';
  PlaybackUpscaler({
    required this.backend,
    required this.loadShaders,
    required this.onChanged,
    required this.onError,
    this.onBeforeModeChange,
    this.onDiagnostics,
    this.debounce = const Duration(milliseconds: 150),
    this.viewportGrace = const Duration(seconds: 1),
  });

  final PlaybackUpscaleBackend backend;
  final Future<List<String>> Function(PlaybackUpscaleMode) loadShaders;
  final void Function() onChanged;
  final void Function(Object) onError;

  /// Captures before the effective upscale mode changes, including automatic
  /// activation/deactivation as the viewport crosses the scaling threshold.
  final Future<void> Function(PlaybackUpscaleMode)? onBeforeModeChange;
  final void Function(String)? onDiagnostics;
  final Duration debounce;
  final Duration viewportGrace;
  PlaybackUpscaleMode mode = PlaybackUpscaleMode.off;
  PlaybackVideoSource? _source;
  PlaybackViewport? _viewport;
  PlaybackViewport? _transitionViewport;
  int _viewportTransitions = 0;
  String? _glRenderer;
  String? _nativeRenderer;
  String? get renderer => _nativeRenderer ?? _glRenderer;
  PlaybackPixels? actualOutput;
  PlaybackUpscalePlan plan = const PlaybackUpscalePlan('已关闭');
  String? warning;
  PlaybackJanaiStatus? janaiStatus;
  bool _warned = false;
  bool _failed = false;
  PlaybackUpscaleMode? _failedMode;
  bool _closed = false;
  bool _mediaReady = false;
  bool _dirty = false;
  bool _janaiDirty = false;
  final _preparedJanai = <({int slot, int width, int height})>{};
  Future<void>? _preparation;
  int _preparationEpoch = 0;
  int _engineEpoch = 0;
  PlaybackUpscaleMode? _loadedMode;
  PlaybackUpscaleMode? get configuredMode => _loadedMode;

  String? get janaiColorMismatch {
    var source = _source;
    return source == null ? null : backend.janaiBackend.colorMismatch(source);
  }

  /// The old preset can remain loaded while its replacement output is pending.
  bool get applying => _applying != null && _applying != _applied;

  /// During a seek, time-pos can already report the requested position while
  /// the output still shows a different frame. Never use it for a comparison.
  Future<double?> pausedFramePosition(int textureId) async {
    if (_closed || !_mediaReady) return null;
    var generation = _generation;
    try {
      var published = await backend.confirmPausedFrame(textureId);
      if (!published || !_current(generation)) return null;
      var (paused, seeking, position) = await (
        backend.read('pause'),
        backend.read('seeking'),
        backend.read('time-pos'),
      ).wait.timeout(const Duration(milliseconds: 350));
      if (_current(generation) &&
          paused == true &&
          seeking == false &&
          position is num &&
          position.isFinite &&
          position >= 0) {
        return position.toDouble();
      }
    } catch (error) {
      _trace('paused_frame unavailable error=$error');
    }
    return null;
  }

  /// Mode confirmed by the refreshed filter frame and published output texture.
  /// AI status counters are throttled diagnostics, not presentation fences.
  PlaybackUpscaleMode? get readyMode {
    if (_closed || !_mediaReady || applying) return null;
    if (!plan.enabled) {
      var source = _source;
      return _loadedMode == null &&
              source != null &&
              actualOutput == (width: source.width, height: source.height)
          ? PlaybackUpscaleMode.off
          : null;
    }
    if (plan.mode != mode ||
        _loadedMode != plan.mode ||
        actualOutput != plan.output) {
      return null;
    }
    return plan.mode;
  }

  bool _restorationFailed = false;
  bool _unsupported = false;

  /// Reflect a completed recovery in menus while retaining the preference for
  /// the next media and the existing retry after reducing playback speed.
  PlaybackUpscaleMode get selectedMode =>
      (_failed || (mode.isJanai && janaiColorMismatch != null)) &&
          !_dirty &&
          !_restorationFailed
      ? PlaybackUpscaleMode.off
      : mode;

  /// Retry the retained preference only after recovery has completed.
  PlaybackUpscaleMode? get restorableMode =>
      !_closed &&
          _mediaReady &&
          _failed &&
          !_dirty &&
          !_restorationFailed &&
          mode != PlaybackUpscaleMode.off
      ? mode
      : null;

  /// Reason of the last failed apply, surfaced so a failure can be diagnosed
  /// from the playback UI instead of only from the log.
  Object? _lastFailure;
  String? _baselineDumbMode;
  bool _resizeInvalidated = false;
  PlaybackPixels? _fixedOutput;
  PlaybackPixels? _retainedOutputSource;
  List<String> _paths = [];
  int _generation = 0;
  PlaybackUpscalePlan? _applied;
  PlaybackUpscalePlan? _applying;
  PlaybackUpscalePlan? _pending;
  bool _pendingReady = false;
  Future<void>? _flight;
  Future<void>? _resetWork;
  Future<void>? _closeFuture;
  Timer? _timer;
  Timer? _confirmation;
  Timer? _viewportRelease;
  Timer? _outputDeadline;
  Timer? _dropTimer;
  bool _readingDrops = false;
  bool _playing = false;
  bool _buffering = false;
  final _dropMonitor = PlaybackFrameDropMonitor();
  final _adaptiveFrameRate = PlaybackJanaiAdaptiveFrameRate();
  final _dropClock = Stopwatch()..start();
  double? _performanceFailureRate;
  int _dropEpoch = 0;
  PlaybackJanaiFrameRate? _desiredFrameRate;
  PlaybackJanaiFrameRate? _appliedFrameRate;
  double _sourceFramesPerSecond = 0;
  double _displayFramesPerSecond = 60;
  Completer<bool>? _outputReady;
  PlaybackPixels? _awaitingOutput;
  final _forwardedErrors = <String>{};

  String _pixels(PlaybackPixels? value) =>
      value == null ? 'none' : '${value.width}x${value.height}';

  void _trace(String message, {int? generation}) {
    // Diagnostic sinks must never change playback or recovery behavior.
    try {
      onDiagnostics?.call(
        '超分 generation=${generation ?? _generation} $message',
      );
    } catch (_) {}
  }

  Future<T> _step<T>(
    String name,
    Future<T> Function() action, {
    int? generation,
  }) async {
    var clock = Stopwatch();
    _trace('step=$name begin', generation: generation);
    clock.start();
    try {
      var result = await action();
      _trace(
        'step=$name completed elapsed_ms=${clock.elapsedMilliseconds}',
        generation: generation,
      );
      return result;
    } catch (error) {
      _trace(
        'step=$name failed elapsed_ms=${clock.elapsedMilliseconds} '
        'error=$error',
        generation: generation,
      );
      rethrow;
    }
  }

  void preferences(PlaybackUpscaleMode value) {
    if (_closed || (mode == value && !_failed)) return;
    _trace('preferences old_mode=${mode.name} new_mode=${value.name}');
    _invalidatePreparedEngines();
    // A deliberate quality change may retry after a recovered shader failure.
    // Layout changes never retry, and failed restoration still blocks work.
    if (!_restorationFailed) {
      _failed = false;
      _failedMode = null;
      _warned = false;
      _lastFailure = null;
      _performanceFailureRate = null;
      warning = null;
    }
    mode = value;
    _schedule(immediate: true);
  }

  void inferencePreferenceChanged() {
    if (_closed) return;
    _preparedJanai.clear();
    _engineEpoch = backend.engineCacheEpoch;
    _stopDropMonitor();
    _loadedMode = null;
    _applied = null;
    janaiStatus = null;
    if (!_restorationFailed) {
      _failed = _warned = false;
      _failedMode = null;
      warning = null;
      _lastFailure = null;
      _performanceFailureRate = null;
    }
    _schedule(immediate: true, invalidate: true);
  }

  /// A cache rebuild elsewhere (Settings cleanup, another window, or a build
  /// this Player ran) means earlier checks no longer describe the disk.
  void _invalidatePreparedEngines() {
    var epoch = backend.engineCacheEpoch;
    if (epoch == _engineEpoch) return;
    _preparedJanai.clear();
    _engineEpoch = epoch;
  }

  void cancelInferenceBuild() {
    _preparationEpoch++;
    backend.cancelJanaiBuild();
    // Invalidate pending installs now, before the Store can persist the new
    // preference through its media-operation queue.
    preferences(PlaybackUpscaleMode.off);
  }

  void playbackRate(double value) {
    if (_closed || !_dropMonitor.speed(value, _dropClock.elapsed)) return;
    _adaptiveFrameRate.suspend();
    _dropEpoch++;
    _trace('playback rate=$value reset_drop_windows');
    _refreshJanaiFrameRate();
    var failedRate = _performanceFailureRate;
    if (failedRate == null || value >= failedRate || _restorationFailed) return;
    // Retry only a performance fallback after reducing demand. Model, device
    // and restoration failures still require an explicit retry.
    _performanceFailureRate = null;
    _failed = _warned = false;
    _failedMode = null;
    _lastFailure = null;
    warning = null;
    _schedule(immediate: true, invalidate: true);
  }

  void playbackState({required bool playing, required bool buffering}) {
    if (_closed || (_playing == playing && _buffering == buffering)) return;
    _playing = playing;
    _buffering = buffering;
    _adaptiveFrameRate.suspend();
    _dropMonitor.restart(_dropClock.elapsed);
    _dropEpoch++;
    _trace('playback playing=$playing buffering=$buffering reset_drop_windows');
  }

  void source(PlaybackVideoSource? value) {
    if (_closed || !_mediaReady || _source == value) return;
    var dimensionsChanged =
        _validateRetainedOutput(value) ??
        (_source?.width != value?.width || _source?.height != value?.height);
    _source = value;
    // media_kit_video resets the texture when display parameters change. Its
    // cached fixed dimensions must be invalidated before applying the new plan.
    if (dimensionsChanged) {
      _resizeInvalidated = true;
      _applied = null;
    }
    _schedule(invalidate: dimensionsChanged);
  }

  void viewport(PlaybackViewport? value) {
    if (_closed) return;
    if (_viewportTransitions > 0) {
      _transitionViewport = value;
      return;
    }
    if (value == null && _viewportRelease != null) return;
    _viewportRelease?.cancel();
    _viewportRelease = null;
    if (value == null && _viewport != null && _mediaReady) {
      // Fullscreen/routes can temporarily detach both reporters. Keep the
      // installed chain through that handoff instead of recompiling it.
      _viewportRelease = Timer(viewportGrace, () {
        _viewportRelease = null;
        _viewport = null;
        _schedule();
      });
      return;
    }
    if (_viewport == value) return;
    _viewport = value;
    _schedule();
  }

  /// Native fullscreen bounds and the video route change in separate frames.
  /// Keep the installed chain until their final viewport has been reported.
  void beginViewportTransition() {
    if (_closed || _viewportTransitions++ > 0) return;
    _transitionViewport = _viewport;
    _viewportRelease?.cancel();
    _viewportRelease = null;
    _timer?.cancel();
    _pending = null;
    _pendingReady = false;
    _adaptiveFrameRate.suspend();
    _dropMonitor.reset();
    _dropEpoch++;
    _trace('viewport_transition begin');
  }

  void endViewportTransition() {
    if (_closed || _viewportTransitions == 0 || --_viewportTransitions > 0) {
      return;
    }
    var latest = _transitionViewport;
    _transitionViewport = null;
    _trace('viewport_transition end viewport=$latest');
    if (latest == null) {
      // A reporter can still be attaching. Use the ordinary absence grace.
      viewport(null);
    } else {
      _viewport = latest;
    }
    _adaptiveFrameRate.suspend();
    _dropMonitor.reset();
    _dropEpoch++;
    _schedule(immediate: true);
  }

  void texture(PlaybackPixels? value) {
    if (_closed || actualOutput == value) return;
    _trace(
      'output observed old=${_pixels(actualOutput)} new=${_pixels(value)} '
      'expected=${_pixels(_applied?.output ?? _applying?.output)}',
    );
    actualOutput = value;
    if (value != null && value == _awaitingOutput) {
      _cancelOutputWait(ready: true);
    }
    if (value == _applied?.output) _confirmation?.cancel();
    onChanged();
  }

  void dismissWarning() {
    if (warning == null) return;
    warning = null;
    onChanged();
  }

  /// Stop scheduling and settle accepted commands without rebuilding the
  /// active video's filter chain. Unload media before resetting that chain.
  Future<void> suspendMedia() async {
    if (_closed) return;
    _mediaReady = false;
    _stopDropMonitor();
    _generation++;
    _timer?.cancel();
    _confirmation?.cancel();
    if (_viewportRelease != null) _viewport = null;
    _viewportRelease?.cancel();
    _viewportRelease = null;
    _cancelOutputWait();
    _pending = null;
    _pendingReady = false;
    await _flight;
  }

  /// Called before open, or after stop. No old application can write after this
  /// returns.
  /// Episode switches can retain a confirmed Anime4K output while clearing the
  /// old shaders, keeping new SDR frames on the same mpv scaling path.
  Future<void> resetMedia({bool keepOutput = false}) => _resetWork ??=
      _resetMedia(keepOutput: keepOutput).whenComplete(() => _resetWork = null);

  Future<void> _resetMedia({required bool keepOutput}) async {
    if (_closed) return;
    await suspendMedia();
    if (_closed) return;
    var retainOutput =
        keepOutput &&
        !_failed &&
        !_restorationFailed &&
        mode != PlaybackUpscaleMode.off &&
        !mode.isJanai &&
        _loadedMode == mode &&
        _source != null &&
        _fixedOutput != null &&
        actualOutput == _fixedOutput;
    var retainedSource = retainOutput
        ? (width: _source!.width, height: _source!.height)
        : null;
    _trace(
      'media reset retain_output=$retainOutput '
      'output=${_pixels(_fixedOutput)} source=${_pixels(retainedSource)}',
    );
    if (_dirty) await _restore(keepOutput: retainOutput);
    if (_closed) return;
    _retainedOutputSource = retainedSource;
    _source = null;
    _applied = null;
    _resizeInvalidated = false;
    if (!retainOutput) actualOutput = null;
    _failed = false;
    _failedMode = null;
    _performanceFailureRate = null;
    _restorationFailed = false;
    _warned = false;
    warning = null;
    _forwardedErrors.clear();
    plan = const PlaybackUpscalePlan('等待视频参数');
    onChanged();
  }

  void mediaReady(PlaybackVideoSource? value) {
    if (_closed) return;
    _mediaReady = true;
    _invalidatePreparedEngines();
    _resizeInvalidated = _validateRetainedOutput(value) ?? false;
    _source = value;
    _schedule(immediate: true);
  }

  bool? _validateRetainedOutput(PlaybackVideoSource? source) {
    var previous = _retainedOutputSource;
    if (previous == null || source == null) return null;
    _retainedOutputSource = null;
    return previous.width != source.width || previous.height != source.height;
  }

  void _schedule({bool immediate = false, bool invalidate = false}) {
    if (_closed ||
        !_mediaReady ||
        _restorationFailed ||
        _viewportTransitions > 0) {
      return;
    }
    var next = _failed && mode != PlaybackUpscaleMode.off
        ? const PlaybackUpscalePlan('暂不可用，已恢复普通播放')
        : _unsupported && mode != PlaybackUpscaleMode.off
        ? const PlaybackUpscalePlan('渲染器不支持所需 FBO')
        : playbackUpscalePlan(
            mode: mode,
            janaiBackend: backend.janaiBackend,
            source: _source,
            viewport: _viewport,
            renderer: renderer,
            previouslyEnabled: _pending?.enabled ?? _applied?.enabled ?? false,
          );
    // Equivalent layouts must not cancel an in-flight application or its
    // output confirmation, nor notify/rebuild the playback page again.
    if (!invalidate &&
        (next == _pending ||
            (next == _applying && _pending == null) ||
            (next == _applied &&
                _pending == null &&
                _flight == null &&
                !_resizeInvalidated))) {
      return;
    }
    _pending = next;
    _pendingReady = immediate;
    _generation++;
    _timer?.cancel();
    _confirmation?.cancel();
    _cancelOutputWait();
    if (immediate) {
      _start();
    } else {
      _timer = Timer(debounce, () {
        _pendingReady = true;
        _start();
      });
    }
  }

  void _start() {
    if (_closed ||
        !_mediaReady ||
        _restorationFailed ||
        !_pendingReady ||
        _flight != null ||
        _pending == null) {
      return;
    }
    var work = _drain();
    _flight = work;
    unawaited(
      work.whenComplete(() {
        _flight = null;
        _applying = null;
        if (!_closed && _pending != null) _start();
      }),
    );
  }

  bool _current(int generation) =>
      !_closed && _mediaReady && generation == _generation;

  void _cancelOutputWait({bool ready = false}) {
    _outputDeadline?.cancel();
    _outputDeadline = null;
    _awaitingOutput = null;
    var pending = _outputReady;
    _outputReady = null;
    pending?.complete(ready);
  }

  Future<bool> _waitForOutput(PlaybackPixels output) {
    if (actualOutput == output) return Future.value(true);
    _cancelOutputWait();
    var ready = _outputReady = Completer<bool>();
    _awaitingOutput = output;
    _trace('waiting_for_output=${_pixels(output)} before_shader_install');
    _outputDeadline = Timer(const Duration(seconds: 3), _cancelOutputWait);
    return ready.future;
  }

  Future<bool> _resizeOutput(PlaybackUpscalePlan next, int generation) async {
    // Only source-size changes invalidate media_kit's fixed-size cache.
    if (_resizeInvalidated) {
      _applied = null;
      await _step(
        'invalidate_output',
        () => backend.resize(null),
        generation: generation,
      );
      _fixedOutput = null;
      if (!_current(generation)) return false;
    }
    if (_fixedOutput != next.output) {
      _applied = null;
      await _step(
        'resize:${_pixels(next.output)}',
        () => backend.resize(next.output),
        generation: generation,
      );
      _fixedOutput = next.output;
      if (!_current(generation)) return false;
    }
    _resizeInvalidated = false;
    return true;
  }

  bool _janaiInstalled(List<Map<Object?, Object?>> filters, int? slot) =>
      filters.any((entry) {
        if (entry['name'] != backend.janaiFilterName ||
            entry['label'] != PlaybackUpscaleBackend.janaiFilterLabel ||
            entry['enabled'] != true) {
          return false;
        }
        var params = entry['params'];
        return slot != null &&
            params is Map &&
            params['slot'].toString() == slot.toString() &&
            params['conf'] is String &&
            (params['conf'] as String).isNotEmpty;
      });

  bool _janaiChainInstalled(
    List<Map<Object?, Object?>> filters,
    int? slot,
    PlaybackJanaiFrameRate? frameRate,
  ) {
    if (!_janaiInstalled(filters, slot)) return false;
    var rateIndex = filters.indexWhere(
      (entry) => entry['label'] == PlaybackUpscaleBackend.janaiFrameRateLabel,
    );
    if (backend.nativeFrameSelection) return rateIndex < 0;
    if (frameRate == null) return rateIndex < 0;
    var inferenceIndex = filters.indexWhere(
      (entry) => entry['label'] == PlaybackUpscaleBackend.janaiFilterLabel,
    );
    if (rateIndex < 0 || rateIndex >= inferenceIndex) return false;
    var selector = filters[rateIndex];
    var params = selector['params'];
    return selector['name'] == 'lavfi' &&
        selector['enabled'] == true &&
        params is Map &&
        params['graph'] ==
            frameRate.graphForRefresh(backend.janaiRefreshPosition);
  }

  bool _prepareJanai(PlaybackUpscalePlan next) {
    var source = _source!;
    var renderer = this.renderer;
    // Without the renderer string there is no adapter to target. Capability
    // evidence from mpv or the native producer reschedules the plan.
    if (renderer == null) return false;
    // The engine is keyed by the decoder's frame dimensions, not by the
    // aspect-corrected display size used for the output texture.
    var target = (
      slot: next.mode.janaiSlot!,
      width: source.pixelWidth,
      height: source.pixelHeight,
    );
    if (_preparedJanai.contains(target)) return true;
    if (_preparation != null) return false;
    var epoch = _preparationEpoch;
    _preparation = () async {
      try {
        await backend.prepareJanai(target.slot, source, renderer);
        if (!_closed && epoch == _preparationEpoch) {
          _invalidatePreparedEngines();
          _preparedJanai.add(target);
        }
      } catch (error) {
        if (!_closed && epoch == _preparationEpoch) {
          onError(error);
          // A completed background job must not undo a newer mode or episode.
          if (mode.janaiSlot == target.slot &&
              _source?.pixelWidth == target.width &&
              _source?.pixelHeight == target.height) {
            _failed = true;
            _failedMode = next.mode;
            _lastFailure = error;
          }
        }
      } finally {
        _preparation = null;
        if (!_closed && mode.isJanai) {
          _schedule(immediate: true, invalidate: true);
        }
      }
    }();
    return false;
  }

  Future<void> _drain() async {
    while (!_closed && _mediaReady && _pendingReady && _pending != null) {
      var next = _pending!;
      _pending = null;
      if (next.enabled && next.mode.isJanai && !_prepareJanai(next)) {
        // Keep rendering with the confirmed mode until its replacement is
        // ready. Recalculate its output for viewport/source changes as usual.
        next = playbackUpscalePlan(
          mode: _loadedMode ?? PlaybackUpscaleMode.off,
          janaiBackend: backend.janaiBackend,
          source: _source,
          viewport: _viewport,
          renderer: renderer,
          previouslyEnabled: _applied?.enabled ?? false,
        );
      }
      _applying = next;
      var generation = _generation;
      if (next == _applied) {
        plan = next;
        onChanged();
        _watchOutput(generation, next);
        continue;
      }
      var clock = Stopwatch()..start();
      _trace(
        'apply begin configured=${_loadedMode?.name ?? 'none'} '
        'mode=${next.mode.name} enabled=${next.enabled} reason=${next.reason} '
        'old_output=${_pixels(_fixedOutput)} '
        'new_output=${_pixels(next.output)} '
        'actual=${_pixels(actualOutput)} source=$_source viewport=$_viewport '
        'resize_invalidated=$_resizeInvalidated',
        generation: generation,
      );
      var outcome = 'superseded';
      try {
        var effectiveMode = next.enabled ? next.mode : PlaybackUpscaleMode.off;
        var beforeModeChange = onBeforeModeChange;
        if (!_failed &&
            beforeModeChange != null &&
            effectiveMode != (_loadedMode ?? PlaybackUpscaleMode.off)) {
          try {
            await beforeModeChange(effectiveMode);
          } catch (error) {
            // Visual transitions are optional and must never fail playback.
            _trace(
              'before_mode_change failed error=$error',
              generation: generation,
            );
          }
          if (!_current(generation)) continue;
        }
        if (!next.enabled) {
          // open() may return before the first video-params event. The old
          // shaders are already cleared; keep its output until new parameters
          // can confirm the plan, rather than briefly restoring source size.
          if (_retainedOutputSource != null &&
              _source == null &&
              !_failed &&
              !_unsupported &&
              mode != PlaybackUpscaleMode.off &&
              !mode.isJanai) {
            plan = next;
            outcome = 'waiting_source';
            onChanged();
            continue;
          }
          if (_dirty) await _restore(generation: generation);
          if (!_current(generation)) continue;
        } else if (next.mode.isJanai) {
          // The filter produces fixed 2x frames. media_kit_video observes the
          // decoder's video-params, so explicitly request the planned viewport
          // texture size and let mpv scale the filtered frame to that target.
          if (_dirty && !(_loadedMode?.isJanai ?? false)) {
            await _restore(generation: generation);
          }
          if (!_current(generation)) continue;
          _dirty = true;
          if (_loadedMode != next.mode) {
            _stopDropMonitor();
            // Track metadata is available before the bridge publishes its
            // first status snapshot. Never wait two seconds at full AI load.
            try {
              var fps = await _step(
                'read_source_fps',
                () => backend.read('current-tracks/video/demux-fps'),
                generation: generation,
              );
              if (!_current(generation)) continue;
              if (fps is num && fps.isFinite && fps > 0) {
                _sourceFramesPerSecond = fps.toDouble();
              }
            } catch (_) {
              // Unknown cadence uses proportional frame-index selection.
            }
            if (!_current(generation)) continue;
            var initialFrameRate = _desiredFrameRate = _janaiFrameRate();
            _updateJanaiBudget(initialFrameRate);
            _trace(
              'initial_sampling rate=${_dropMonitor.rate} '
              'source_fps=$_sourceFramesPerSecond '
              'target_fps=${initialFrameRate?.framesPerSecond ?? 'unknown'} '
              'selector=${initialFrameRate?.graph ?? 'none'}',
              generation: generation,
            );
            _janaiDirty = true;
            _loadedMode = null;
            _applied = null;
            await _step(
              'install_janai:${next.mode.name}',
              () => backend.janai(
                next.mode.janaiSlot,
                frameRate: initialFrameRate,
              ),
              generation: generation,
            );
            _appliedFrameRate = initialFrameRate;
            if (!_current(generation)) continue;
            // Verification inspects mpv's structured filter list: an entry has
            // to be the AnimeJaNai filter, be enabled, and name the requested
            // model slot when mpv reports the parameters.
            var filters = await _step(
              'verify_vf',
              backend.filterList,
              generation: generation,
            );
            if (!_current(generation)) continue;
            if (!_janaiChainInstalled(
              filters,
              next.mode.janaiSlot,
              initialFrameRate,
            )) {
              throw StateError('AI 滤镜未生效：$filters');
            }
            _loadedMode = next.mode;
          }
          // Speed may have changed while the initial installation awaited mpv.
          var frameRate = _desiredFrameRate = _janaiFrameRate();
          _updateJanaiBudget(frameRate);
          if (_appliedFrameRate != frameRate) {
            var target = frameRate == null
                ? 'full'
                : frameRate.framesPerSecond ?? 'index';
            await _step(
              'janai_frame_rate:$target',
              () => backend.janaiFrameRate(frameRate),
              generation: generation,
            );
            _appliedFrameRate = frameRate;
            if (!_current(generation)) continue;
            if (backend.janaiBackend == PlaybackJanaiBackend.coreml) {
              // Begin settling only after native sampling really changed.
              _dropMonitor.restart(_dropClock.elapsed);
            }
            var filters = await backend.filterList();
            if (!_current(generation)) continue;
            if (!_janaiChainInstalled(
              filters,
              next.mode.janaiSlot,
              frameRate,
            )) {
              throw StateError('AI 抽帧滤镜未生效：$filters');
            }
          }
          if (!await _resizeOutput(next, generation)) continue;
        } else {
          // Leaving an AnimeJaNai mode has to clear its filter chain; otherwise
          // the shader preset would stack on top of the AI upscaler.
          if (_janaiDirty) {
            await _step(
              'clear_janai',
              () => backend.janai(null),
              generation: generation,
            );
            _janaiDirty = false;
            if (!_current(generation)) continue;
            _loadedMode = null;
          }
          if (_baselineDumbMode == null) {
            var baseline = await _step(
              'read_gpu_dumb_mode',
              () => backend.read('gpu-dumb-mode'),
              generation: generation,
            );
            if (!_current(generation)) continue;
            // mpv returns yes/no choices as MPV_FORMAT_FLAG, while auto is
            // a string. Keep the command form for restoring the same option.
            if (baseline is bool) baseline = baseline ? 'yes' : 'no';
            if (baseline is! String ||
                !['yes', 'no', 'auto'].contains(baseline)) {
              throw StateError('无法确认渲染器的普通播放配置');
            }
            var original = await _step(
              'read_original_shaders',
              () => backend.read('glsl-shaders'),
              generation: generation,
            );
            if (!_current(generation)) continue;
            if (original is! List || original.isNotEmpty) {
              throw StateError('当前渲染器已有其他着色器');
            }
            _baselineDumbMode = baseline;
          }
          List<String>? shaders;
          if (_loadedMode != next.mode) {
            var loaded = await _step(
              'load_shaders:${next.mode.name}',
              () => loadShaders(next.mode),
              generation: generation,
            );
            if (!_current(generation)) continue;
            shaders = loaded;
            _paths = loaded;
          }
          _dirty = true;
          if (!await _resizeOutput(next, generation)) continue;
          var selectedShaders = shaders;
          if (selectedShaders != null) {
            // Installing first compiles the chain at the old dimensions and
            // again after resize. SetSize acceptance is asynchronous: wait
            // for its first published frame, including during paused playback.
            var ready = await _waitForOutput(next.output!);
            if (!_current(generation)) continue;
            if (!ready) throw StateError('超分安装前未能确认目标纹理尺寸');
            // Invalidate before mutating. A superseded partial chain must be
            // reloaded even if the latest preference returns to the old mode.
            _loadedMode = null;
            _applied = null;
            await _step(
              'gpu_dumb_mode:no',
              () => backend.command(['set', 'gpu-dumb-mode', 'no']),
              generation: generation,
            );
            if (!_current(generation)) continue;
            _trace('shader_chain=$selectedShaders', generation: generation);
            await _step(
              'install_shaders',
              () => backend.shaders(selectedShaders),
              generation: generation,
            );
            if (!_current(generation)) continue;
            var configured = await _step(
              'verify_shaders',
              () => backend.read('glsl-shaders'),
              generation: generation,
            );
            if (!_current(generation)) continue;
            if (configured is! List ||
                configured.length != selectedShaders.length ||
                [
                  for (var i = 0; i < selectedShaders.length; i++)
                    configured[i] != selectedShaders[i],
                ].any((different) => different)) {
              throw StateError('着色器链路读回与已验证清单不一致');
            }
            _loadedMode = next.mode;
          }
        }
        _applied = next;
        outcome = 'configured';
        plan = next;
        if (_failed && mode != PlaybackUpscaleMode.off) {
          _showFailure();
        } else {
          // A retained AI preference can meet an incompatible episode. Keep
          // the preference and resume automatically when the source changes.
          var mismatch = mode.isJanai ? janaiColorMismatch : null;
          warning = mismatch == null ? null : '$mismatch，当前使用普通播放';
          onChanged();
        }
        _watchOutput(generation, next);
      } catch (error) {
        outcome = 'failed';
        _lastFailure = error;
        onError(error);
        if (_closed) return;
        _failed = true;
        _failedMode = next.enabled ? next.mode : _failedMode ?? mode;
        try {
          if (_dirty) await _restore(generation: generation);
        } catch (restorationError) {
          _restorationFailed = true;
          onError(restorationError);
        }
        // A newer layout request cannot retry a failed chain in this file.
        // Media reset or a deliberate quality change clears this latch.
        _pending = null;
        _timer?.cancel();
        _confirmation?.cancel();
        _cancelOutputWait();
        if (_mediaReady) _showFailure();
      } finally {
        _trace(
          'apply end outcome=$outcome elapsed_ms=${clock.elapsedMilliseconds} '
          'current_generation=$_generation configured=${_loadedMode?.name} '
          'actual=${_pixels(actualOutput)} target=${_pixels(next.output)}',
          generation: generation,
        );
        // A retained chain may fail while its replacement is preparing. Once
        // recovery settles, keep pursuing the newer preference; its own errors
        // and failed cleanup must still require an explicit retry.
        if (_failed &&
            !_dirty &&
            !_restorationFailed &&
            _failedMode != null &&
            _failedMode != mode &&
            mode.isJanai) {
          preferences(mode);
        }
      }
    }
  }

  Future<void> _restore({int? generation, bool keepOutput = false}) async {
    _stopDropMonitor();
    var operation = generation ?? _generation;
    // Try every part of recovery even when clearing the shader list fails.
    Object? failure;
    for (var action in <Future<void> Function()>[
      () => _step(
        'restore_shaders',
        () => backend.shaders(const []),
        generation: operation,
      ),
      if (_janaiDirty)
        () async {
          await _step(
            'restore_janai',
            () => backend.janai(null),
            generation: operation,
          );
          _janaiDirty = false;
        },
      if (!keepOutput)
        () async {
          await _step(
            'restore_output',
            () => backend.resize(null),
            generation: operation,
          );
          _fixedOutput = null;
          _retainedOutputSource = null;
          _resizeInvalidated = false;
        },
      if (!keepOutput && _baselineDumbMode != null)
        () => _step(
          'restore_gpu_dumb_mode:$_baselineDumbMode',
          () => backend.command(['set', 'gpu-dumb-mode', _baselineDumbMode!]),
          generation: operation,
        ),
    ]) {
      try {
        await action();
      } catch (error) {
        failure ??= error;
      }
    }
    _loadedMode = null;
    _applied = null;
    if (failure != null) throw failure;
    // Retained output and gpu-dumb-mode still need full recovery on stop,
    // disabled/unsupported media, a preference change, or a failed apply.
    _dirty = keepOutput;
  }

  void _watchOutput(int generation, PlaybackUpscalePlan next) {
    if (next.enabled && next.mode.isJanai) {
      _dropTimer ??= Timer.periodic(const Duration(seconds: 2), (_) {
        unawaited(_checkDrops());
      });
    }
    if (!next.enabled || actualOutput == next.output) return;
    _trace(
      'output confirmation pending actual=${_pixels(actualOutput)} '
      'expected=${_pixels(next.output)} timeout_ms=3000',
      generation: generation,
    );
    _confirmation = Timer(const Duration(seconds: 3), () {
      if (!_current(generation) || actualOutput == next.output) return;
      _trace(
        'output confirmation timed_out actual=${_pixels(actualOutput)} '
        'expected=${_pixels(next.output)}',
        generation: generation,
      );
      _failed = true;
      _failedMode = next.mode;
      _lastFailure = StateError('超分纹理尺寸未能确认');
      onError(_lastFailure!);
      _schedule(immediate: true);
    });
  }

  void _showFailure() {
    plan = PlaybackUpscalePlan(
      _restorationFailed ? '普通播放恢复失败，请重新打开播放器' : '暂不可用，已恢复普通播放',
    );
    if (!_warned) {
      _warned = true;
      var reason = _lastFailure?.toString() ?? '';
      if (reason.length > 80) reason = '${reason.substring(0, 80)}…';
      warning = _restorationFailed
          ? '超分清理失败，请关闭并重新打开播放器'
          : _performanceFailureRate != null
          ? 'AI 超分性能不足，已回退到普通播放'
          : reason.isEmpty
          ? '超分暂不可用，已回退到普通播放'
          : '超分暂不可用，已回退到普通播放：$reason';
    }
    onChanged();
  }

  void _stopDropMonitor() {
    janaiStatus = null;
    _desiredFrameRate = _appliedFrameRate = null;
    _sourceFramesPerSecond = 0;
    _displayFramesPerSecond = 60;
    _dropTimer?.cancel();
    _dropTimer = null;
    _adaptiveFrameRate.reset();
    _dropMonitor.reset();
    _dropEpoch++;
  }

  PlaybackJanaiFrameRate? _janaiFrameRate() => playbackJanaiFrameRate(
    sourceFramesPerSecond: _sourceFramesPerSecond,
    playbackRate: _dropMonitor.rate,
    displayFramesPerSecond: _displayFramesPerSecond,
    inferenceFramesPerSecondLimit:
        backend.janaiBackend == PlaybackJanaiBackend.coreml
        ? _adaptiveFrameRate.limitFor(
            sourceFramesPerSecond: _sourceFramesPerSecond,
            playbackRate: _dropMonitor.rate,
          )
        : null,
  );

  double _targetFps(PlaybackJanaiFrameRate? selection) =>
      selection?.framesPerSecond ?? _sourceFramesPerSecond * _dropMonitor.rate;

  void _updateJanaiBudget(PlaybackJanaiFrameRate? selection) {
    if (backend.janaiBackend == PlaybackJanaiBackend.tensorrt) {
      backend.janaiBudget(_dropMonitor.rate, _targetFps(selection));
    }
  }

  bool _refreshJanaiFrameRate() {
    if (_failed || !(_loadedMode?.isJanai ?? false)) return false;
    var status = janaiStatus;
    var next = _janaiFrameRate();
    _updateJanaiBudget(next);
    if (next == _desiredFrameRate) return false;
    var target = next?.framesPerSecond ?? (next == null ? 'full' : 'unknown');
    _trace(
      'sampling rate=${_dropMonitor.rate} '
      'source_fps=$_sourceFramesPerSecond '
      'target_fps=$target '
      'retained_media_fps=${next?.inputFramesPerSecond ?? 'unknown'} '
      'inferred_frames=${status?.frames ?? 0}',
    );
    _desiredFrameRate = next;
    _applied = null;
    _dropMonitor.reset();
    _dropEpoch++;
    _schedule(immediate: true, invalidate: true);
    return true;
  }

  Future<void> _checkDrops() async {
    if (_readingDrops ||
        _closed ||
        _viewportTransitions > 0 ||
        !_mediaReady ||
        _failed ||
        !(_loadedMode?.isJanai ?? false)) {
      return;
    }
    _readingDrops = true;
    var epoch = _dropEpoch;
    try {
      var status = await backend.janaiStatus();
      if (_closed || epoch != _dropEpoch || _failed) return;
      if (status?.preparing == true && backend.pollsJanaiPreparation) {
        // Paused playback has no filter process() calls. Reading the snapshot
        // alone cannot publish build progress or activate a finished engine;
        // the pinned filter's poll command wakes that work without resuming.
        await backend.command([
          'vf-command',
          PlaybackUpscaleBackend.janaiFilterLabel,
          'poll',
          '',
        ]);
        if (_closed || epoch != _dropEpoch || _failed) return;
        status = await backend.janaiStatus();
        if (_closed || epoch != _dropEpoch || _failed) return;
      }
      var presentationChanged = status == null
          ? janaiStatus != null
          : !status.hasSamePresentation(janaiStatus);
      janaiStatus = status;
      if (presentationChanged) onChanged();
      if (status != null &&
          (status.failed ||
              (status.active && status.backend != backend.janaiBackend.name))) {
        if (status.reason == _nativeFrameBudgetFailure) {
          _performanceFailureRate = _dropMonitor.rate;
        }
        _lastFailure = StateError(
          status.failed && status.reason.isNotEmpty
              ? status.reason
              : 'AI 超分后端与当前播放配置不一致',
        );
        _failed = true;
        _failedMode = _loadedMode;
        onError(_lastFailure!);
        _schedule(immediate: true);
        return;
      }
      if (status?.active == false ||
          status == null ||
          !_playing ||
          _buffering) {
        // Keep polling build progress while paused, but never carry inactive
        // samples or decoder warmup into the performance fallback decision.
        _adaptiveFrameRate.suspend();
        _dropMonitor.restart(_dropClock.elapsed);
        return;
      }
      var sourceFps = status.sourceFramesPerSecond;
      // Native stats use six significant digits. Keep the precise track rate
      // when only its printed rounding differs (24000/1001 vs 23.976), so the
      // first status poll cannot rebuild an already limited inference chain.
      if (sourceFps.isFinite &&
          sourceFps > 0 &&
          (sourceFps - _sourceFramesPerSecond).abs() > 0.0001) {
        _sourceFramesPerSecond = sourceFps;
      }
      // libmpv may not expose a display rate. The AI route uses a conservative
      // 60-FPS ceiling in that case; never reconfigure ordinary playback.
      try {
        var display = await backend
            .read('display-fps')
            .timeout(const Duration(seconds: 1));
        if (display is num && display.isFinite && display > 0) {
          _displayFramesPerSecond = display.toDouble();
        }
      } catch (_) {
        // An unavailable optional display property leaves the default ceiling.
      }
      if (_closed || epoch != _dropEpoch || _failed) return;
      if (_refreshJanaiFrameRate()) return;
      var values = await Future.wait([
        backend.read('frame-drop-count'),
        backend.read('time-pos'),
        backend.read('pause'),
        backend.read('seeking'),
        backend.read('paused-for-cache'),
        if (backend.janaiBackend == PlaybackJanaiBackend.tensorrt)
          backend
              .read('user-data/bangumi/render-drops')
              .timeout(const Duration(seconds: 1))
              .catchError((Object _) => null),
      ]).timeout(const Duration(seconds: 2));
      if (_closed || epoch != _dropEpoch || _failed) return;
      var dropped = values[0];
      var position = values[1];
      if (dropped is! num ||
          position is! num ||
          values[2] != false ||
          values[3] != false ||
          values[4] != false) {
        _adaptiveFrameRate.suspend();
        _dropMonitor.restart(_dropClock.elapsed);
        return;
      }
      var fallback = _dropMonitor.observe(
        dropped: dropped,
        render: PlaybackRenderDrops.parse(values.elementAtOrNull(5)),
        // Planned pre-inference selection is separate from actual VO drops.
        frame: status.frames,
        position: position,
        elapsed: _dropClock.elapsed,
        expectedFramesPerSecond: _targetFps(_desiredFrameRate),
        processingMilliseconds: status.backend == 'coreml'
            ? status.processingMilliseconds
            : null,
      );
      var window = _dropMonitor.lastWindow;
      var renderPressure =
          window != null &&
          (window['drop_fraction']! as num) >
              (window['drop_threshold']! as num);
      if (status.backend == 'coreml' &&
          _adaptiveFrameRate.observe(
            frame: status.frames,
            position: position.toDouble(),
            elapsed: _dropClock.elapsed,
            sourceFramesPerSecond: _sourceFramesPerSecond,
            playbackRate: _dropMonitor.rate,
            processingMilliseconds: status.processingMilliseconds,
            displayFramesPerSecond: _displayFramesPerSecond,
            allowRecovery: window != null && !renderPressure,
          ) &&
          _refreshJanaiFrameRate()) {
        return;
      }
      if (status.backend == 'coreml' &&
          renderPressure &&
          (window['consecutive_bad_windows']! as num) >= 2 &&
          _adaptiveFrameRate.reduceForPlaybackPressure(
            sourceFramesPerSecond: _sourceFramesPerSecond,
            playbackRate: _dropMonitor.rate,
            displayFramesPerSecond: _displayFramesPerSecond,
          )) {
        _trace('sampling render_pressure $window');
        if (_refreshJanaiFrameRate()) return;
      }
      if (!fallback) return;
      _trace('performance fallback ${_dropMonitor.lastWindow}');
      _lastFailure = StateError('AI 超分持续掉帧或输出速度不足');
      _performanceFailureRate = _dropMonitor.rate;
      _failed = true;
      _failedMode = _loadedMode;
      onError(_lastFailure!);
      _schedule(immediate: true);
    } catch (error) {
      if (epoch != _dropEpoch || _closed) return;
      _adaptiveFrameRate.suspend();
      _dropMonitor.reset();
      _trace('drop_monitor unavailable error=$error');
    } finally {
      _readingDrops = false;
    }
  }

  /// Native D3D11 does not emit GL_RENDERER. The Windows producer publishes
  /// the actual DXGI adapter name as a per-Player mpv user-data string.
  /// mpv exposes it as JSON through the property string API.
  void nativeRendererProperty(String value) {
    if (_closed) return;
    Object? decoded;
    try {
      decoded = jsonDecode(value);
    } on FormatException {
      return;
    }
    if (decoded is! String) return;
    var previous = renderer;
    _nativeRenderer = decoded.isEmpty ? null : decoded;
    if (previous != renderer) {
      _trace('native_renderer adapter=$renderer');
      _schedule();
    }
  }

  /// Log evidence is scoped to this Player and an installed/applying chain.
  /// Only the exact same forwarded file error is consumed by stream.error.
  void log(String prefix, String level, String text) {
    if (_closed) return;
    var renderLog = prefix.startsWith('vo/') || prefix.startsWith('libmpv');
    var lower = text.toLowerCase();
    var unsupported =
        renderLog && lower.contains('high bit depth fbos unsupported');
    if (unsupported) {
      _unsupported = true;
      _schedule();
    }
    var glRenderer = _rendererPattern.firstMatch(text);
    if (glRenderer != null) {
      var previous = renderer;
      _glRenderer = glRenderer.group(1);
      if (previous != renderer) _schedule();
    }
    if (!_mediaReady || !_dirty || _failed) return;
    var shaderFileError =
        prefix == 'file' &&
        level == 'error' &&
        _paths.any((shader) => text.contains(shader));
    var shaderError =
        renderLog &&
        (level == 'error' || level == 'fatal') &&
        (lower.contains('shader') ||
            lower.contains('glsl') ||
            lower.contains('framebuffer'));
    var janaiError =
        _janaiDirty &&
        prefix.contains('animejanai') &&
        (level == 'error' || level == 'fatal');
    if (!shaderFileError && !shaderError && !unsupported && !janaiError) return;
    if (shaderFileError) _forwardedErrors.add(text.trim());
    if (janaiError && text.contains(_nativeFrameBudgetFailure)) {
      _performanceFailureRate = _dropMonitor.rate;
    }
    _failed = true;
    _failedMode = _loadedMode ?? _applying?.mode ?? mode;
    _lastFailure = StateError(text.trim());
    onError(_lastFailure!);
    _schedule(immediate: true);
  }

  bool consumesError(String text) => _forwardedErrors.remove(text.trim());

  /// Closing does not initiate another compile/redraw. Wait for all accepted
  /// commands before closing the adapter and letting Store dispose the Player.
  Future<void> close() => _closeFuture ??= () async {
    _closed = true;
    _stopDropMonitor();
    _generation++;
    _pending = null;
    _timer?.cancel();
    _confirmation?.cancel();
    _viewportRelease?.cancel();
    _cancelOutputWait();
    await _flight;
    await _resetWork;
    await backend.close();
    await _preparation;
  }();
}

// Dart imports:
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

// Project imports:
import '../../models/playback/playback_janai_frame_rate.dart';
import '../../models/playback/playback_janai_status.dart';
import '../../models/playback/playback_renderer.dart';
import '../../models/playback/playback_upscale.dart';
import '../utils/playback_build_log.dart';
import 'native_upscale_adapter.dart';
import 'playback_build_cancellation.dart';
import 'playback_tensorrt_precompile.dart';
import 'playback_tensorrt_resources.dart';
import 'playback_upscaler.dart';

class NativePlaybackUpscaleBackend extends PlaybackUpscaleBackend {
  NativePlaybackUpscaleBackend(
    this.player,
    this.video, {
    bool Function()? tensorRtEnabled,
    required this.tensorRtResources,
  }) : tensorRtEnabled = tensorRtEnabled ?? (() => true),
       adapter = NativeUpscaleAdapter(player.platform as NativePlayer);

  /// Shared by plain playback, shader presets and AnimeJaNai. Keep decoded
  /// frames on the GPU and avoid decoder reinitialization when changing modes.
  static const hardwareDecoder = 'd3d11va';

  /// The shim configuration the filter must be given. The pinned filter only
  /// loads its inference shim when `conf` (or `engine`) is set; without it the
  /// filter stays a plain GPU copy. The name is resolved next to the installed
  /// shim, so no Windows path enters the filter's `:`-separated option syntax.
  static const janaiConfig = 'animejanai.conf';

  final Player player;
  final VideoController video;
  final NativeUpscaleAdapter adapter;
  final bool Function() tensorRtEnabled;
  final PlaybackTensorRtResources tensorRtResources;
  static int _sequence = 0;
  final String _identity =
      '$pid-${DateTime.now().microsecondsSinceEpoch}-'
      '${_sequence++}';
  File? _config;
  File? _status;
  String? _janaiFilter;
  PlaybackJanaiFrameRate? _frameRate;
  @override
  double? janaiRefreshPosition;
  int _configRevision = 0;
  final List<File> _files = [];
  final List<PlaybackBuildCancellation> _buildCancellations = [];
  bool _cancelBuildRequested = false;
  final _precompiler = PlaybackTensorRtPrecompile();
  bool _preparing = false;
  (double, double)? _budget;

  static final _setBudget =
      DynamicLibrary.open(
        path.join(path.dirname(Platform.resolvedExecutable), 'aji.dll'),
      ).lookupFunction<
        Int32 Function(Pointer<Utf8>, Double, Double),
        int Function(Pointer<Utf8>, double, double)
      >('bt_aji_playback_budget');

  @override
  void janaiBudget(double speed, double targetFps) {
    if (_budget == (speed, targetFps)) return;
    var result = using(
      (arena) => _setBudget(
        _identity.toNativeUtf8(allocator: arena),
        speed,
        targetFps,
      ),
    );
    if (result != 0) throw StateError('无法更新 AI 超分帧预算');
    _budget = speed == 0 ? null : (speed, targetFps);
  }

  void _releaseBudget() {
    if (_budget != null) janaiBudget(0, 0);
  }

  @override
  int get engineCacheEpoch => tensorRtResources.engineEpoch;

  @override
  Future<void> prepareJanai(
    int slot,
    PlaybackVideoSource source,
    String renderer,
  ) async {
    if (!tensorRtEnabled() || !tensorRtResources.canEnable) {
      throw StateError('AI 实时超分需要 NVIDIA 显卡，并先配置 TensorRT');
    }
    _preparing = true;
    tensorRtResources.beginBuild();
    try {
      await _precompiler.run(
        bundle: tensorRtResources.bundleDirectory,
        runtime: tensorRtResources.runtimeDirectory,
        cache: tensorRtResources.engineDirectory,
        sm: tensorRtResources.gpu!.sm,
        target: (
          slot: slot,
          width: source.pixelWidth,
          height: source.pixelHeight,
          renderer: renderer,
        ),
        onProgress: (progress) {
          if (progress.phase == 'cancelled') {
            tensorRtResources.observe(null);
            return;
          }
          tensorRtResources.observe(
            PlaybackJanaiStatus(
              phase: progress.phase == 'ready' ? 'configured' : progress.phase,
              backend: 'tensorrt',
              reason: progress.reason,
              backendReason: '',
              frames: 0,
              gpuMilliseconds: 0,
              buildLines: progress.lines,
              buildRequired: progress.buildRequired,
            ),
          );
        },
      );
      // Include this job's published engine before recording its prepared
      // target, rather than invalidating it at the next episode's first poll.
      await tensorRtResources.refreshEngineCache();
    } finally {
      _preparing = false;
    }
  }

  Future<String> _janaiConfiguration() async {
    if (!tensorRtEnabled() || !tensorRtResources.canEnable) {
      throw StateError('AI 实时超分需要 NVIDIA 显卡，并先配置 TensorRT');
    }
    var directory = Directory(
      path.join(
        (await getApplicationSupportDirectory()).path,
        'playback-janai',
      ),
    );
    await directory.create(recursive: true);
    var bundled = File(
      path.join(path.dirname(Platform.resolvedExecutable), janaiConfig),
    );
    var text = await bundled.readAsString();
    // Make the bundle's relative paths absolute before moving its configuration
    // to writable app data. Keep models and runtime immutable in the bundle.
    text = text
        .split('\n')
        .map((line) {
          for (var key in ['runtime_dir', 'model_dir']) {
            if (line.startsWith('$key=')) {
              var value = line.substring(key.length + 1).trim();
              var absolute = path.normalize(
                path.join(bundled.parent.path, value),
              );
              return '$key=$absolute';
            }
          }
          return line;
        })
        .where(
          (line) => !RegExp(
            r'^\s*(backend|trt_dir|engine_cache|build_cancel_event|'
            r'playback_budget)\s*=',
          ).hasMatch(line),
        )
        .join('\n');
    var revision = ++_configRevision;
    var cancellation = PlaybackBuildCancellation(
      'Local\\BangumiToday.TrtBuild.Cancel.$_identity-$revision',
    );
    _buildCancellations.add(cancellation);
    if (_cancelBuildRequested) cancellation.cancel();
    var config = _config = File(
      path.join(directory.path, '$_identity-$revision.conf'),
    );
    var status = _status = File(
      path.join(directory.path, '$_identity-$revision.stats'),
    );
    _files.addAll([config, status]);
    await config.writeAsString(
      '$text\nbackend=tensorrt\n'
      'trt_dir=${tensorRtResources.runtimeDirectory}\n'
      'engine_cache=${tensorRtResources.engineDirectory}\n'
      'build_cancel_event=${cancellation.name}\n'
      'playback_budget=$_identity\n'
      'stats=${status.path}\n',
    );
    // mpv's fixed-length quoting protects Windows colons, commas, spaces and
    // Chinese paths in the filter option grammar; lengths are UTF-8 bytes.
    return '%${utf8.encode(config.path).length}%${config.path}';
  }

  @override
  Future<void> command(List<String> arguments) => adapter.command(arguments);

  @override
  Future<Object?> read(String property) => adapter.read(property);

  @override
  Future<bool> confirmPausedFrame(int textureId) async {
    if (!Platform.isWindows) return true;
    var value = await adapter
        .read(PlaybackRendererBackend.activeProperty)
        .timeout(const Duration(milliseconds: 350));
    var renderer = PlaybackActiveRenderer.parse(value as String?);
    if (renderer == null) return false;
    // Only D3D11 runs ahead of presentation with queued, timed snapshots.
    if (renderer != PlaybackActiveRenderer.d3d11) return true;
    return adapter.confirmD3D11Frame(textureId);
  }

  @override
  Future<void> shaders(List<String> paths) =>
      adapter.setStringList('glsl-shaders', paths);

  /// Only change the filter chain. The decoder stays on the shared GPU path;
  /// Wait for the adapter's paused-frame refresh before revealing the picture.
  @override
  Future<void> janai(int? slot, {PlaybackJanaiFrameRate? frameRate}) async {
    var preserveFailure = false;
    if (slot == null) {
      _cancelFilterBuild();
      // Capture the terminal build log before mpv releases the old filter.
      try {
        var previous = await janaiStatus();
        preserveFailure =
            previous?.phase == 'failed' && !tensorRtResources.cancellingBuild;
      } on FileSystemException {
        // Removing the filter still settles its build and cancellation event.
      } on FormatException {
        // A partial diagnostic file must not block cancellation.
      }
    } else {
      _cancelBuildRequested = false;
    }
    // The config path is what makes the pinned filter load the shim at all, so
    // it is part of the chain string rather than a separate option. This is the
    // only place that builds the chain; verification reads it back from mpv.
    // Keep one frame of lookahead, rather than two: further queued inference
    // competes with the render queue for GPU time during realtime playback.
    // Offline exports retain the deeper queue and their own pacing.
    var filter = slot == null
        ? null
        : '@${PlaybackUpscaleBackend.janaiFilterLabel}:'
              'animejanai=slot=$slot:queue-depth=2:'
              'conf=${await _janaiConfiguration()}';
    // Install selection and inference atomically: no accelerated frame may
    // reach a fresh AI filter before its workload limit is in place.
    await _setJanaiChain(filter, frameRate);
    _janaiFilter = filter;
    _frameRate = filter == null ? null : frameRate;
    if (filter == null) _releaseBudget();
    // mpv has released the previous configuration. Native workers also own
    // their event handles, so closing ours cannot invalidate their handles.
    var keep = slot == null ? null : _buildCancellations.lastOrNull;
    for (var cancellation in _buildCancellations.toList()) {
      if (cancellation == keep) continue;
      cancellation.dispose();
      _buildCancellations.remove(cancellation);
    }
    if (slot == null && !preserveFailure && !_preparing) {
      tensorRtResources.observe(null);
    }
    for (var file in _files.toList()) {
      if (slot != null && (file == _config || file == _status)) continue;
      if (await file.exists()) await file.delete();
      if (file.path.endsWith('.stats')) {
        // The optional trace belongs to the same released filter revision.
        try {
          var trace = File('${file.path}.trace');
          if (await trace.exists()) await trace.delete();
        } on FileSystemException {
          // A diagnostic reader may still have the trace open.
        }
      }
      _files.remove(file);
    }
    if (slot == null) _config = _status = null;
  }

  @override
  void cancelJanaiBuild() {
    _precompiler.cancel();
    _cancelFilterBuild();
  }

  void _cancelFilterBuild() {
    _cancelBuildRequested = true;
    for (var cancellation in _buildCancellations) {
      cancellation.cancel();
    }
  }

  /// The metadata-only selector preserves the decoder's D3D11 textures and
  /// original timestamps. Retain the exact inference entry and configuration
  /// so mpv can reuse it when only the selector changes.
  @override
  Future<void> janaiFrameRate(PlaybackJanaiFrameRate? value) async {
    var filter = _janaiFilter;
    if (filter == null || value == _frameRate) return;
    await _setJanaiChain(filter, value);
    _frameRate = value;
  }

  Future<void> _setJanaiChain(
    String? filter,
    PlaybackJanaiFrameRate? rate,
  ) async {
    double? refreshPosition;
    await adapter.setVideoFiltersForFrame((position) {
      if (filter == null) return '';
      if (rate == null) return filter;
      refreshPosition = position;
      return '@${PlaybackUpscaleBackend.janaiFrameRateLabel}:'
          'lavfi=[${rate.graphForRefresh(position)}],$filter';
    });
    janaiRefreshPosition = refreshPosition;
  }

  @override
  Future<PlaybackJanaiStatus?> janaiStatus() async {
    var file = _status;
    if (file == null || !await file.exists()) return null;
    if (await file.length() > 16384) {
      throw const FormatException('AI 超分状态文件超出大小限制');
    }
    var text = await file.readAsString();
    if (file != _status) return null;
    var status = PlaybackJanaiStatus.parse(text);
    if (status.buildLog.isNotEmpty &&
        path.isWithin(
          tensorRtResources.engineDirectory,
          path.normalize(status.buildLog),
        ) &&
        RegExp(
          r'^[a-f0-9]{64}\.engine\.part-\d+-\d+\.log$',
        ).hasMatch(path.basename(status.buildLog))) {
      var log = File(status.buildLog);
      try {
        if (await log.exists()) {
          status = status.withBuildLines(await readPlaybackBuildLog(log));
        }
      } on FileSystemException {
        // A log can be rotated/pruned between exists() and open(). Do not turn
        // a diagnostic read failure into failed inference or clear old output.
      }
    }
    if (file != _status) return null;
    if (!_preparing) tensorRtResources.observe(status);
    return status;
  }

  /// Read mpv's MPV_FORMAT_NODE array of filter maps without string matching.
  @override
  Future<List<Map<Object?, Object?>>> filterList() async {
    var value = await adapter.read('vf');
    if (value is List) {
      var entries = <Map<Object?, Object?>>[];
      for (var entry in value) {
        if (entry is Map) {
          var params = entry['params'];
          entries.add({
            'name': entry['name'],
            if (entry['label'] != null) 'label': entry['label'],
            if (entry['enabled'] != null) 'enabled': entry['enabled'],
            if (params is Map) 'params': params,
          });
        } else {
          throw StateError('滤镜链路包含无法识别的节点');
        }
      }
      return entries;
    }
    throw StateError('滤镜链路返回了无法识别的结果：${value.runtimeType}');
  }

  @override
  Future<void> resize(PlaybackPixels? size) async {
    await video.setSize(width: size?.width, height: size?.height);
    if (Platform.isMacOS) {
      // The macOS plugin applies SetSize on its next render callback. An empty
      // ASS overlay requests that callback even while paused and on repeated
      // resizes; it renders no text and belongs only to this weak client.
      await adapter.command(['osd-overlay', '0', 'ass-events', '']);
    }
  }

  @override
  Future<void> close() async {
    cancelJanaiBuild();
    try {
      await adapter.close();
    } finally {
      for (var cancellation in _buildCancellations) {
        cancellation.dispose();
      }
      _buildCancellations.clear();
      _releaseBudget();
    }
  }
}

// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';

// Project imports:
import '../../models/playback/playback_janai_frame_rate.dart';
import '../../models/playback/playback_janai_status.dart';
import '../../models/playback/playback_upscale.dart';
import 'native_playback_upscale_backend.dart';
import 'playback_coreml_preparation.dart';
import 'playback_coreml_resources.dart';
import 'playback_upscaler.dart';

/// Uses the bundle's VideoToolbox filter; no CUDA, TensorRT or lavfi selection.
class NativeCoreMlPlaybackUpscaleBackend extends NativePlaybackUpscaleBackend {
  NativeCoreMlPlaybackUpscaleBackend(
    super.player,
    super.video, {
    required this.resources,
    required super.tensorRtResources,
  });

  final PlaybackCoreMlResources resources;
  final _preparation = PlaybackCoreMlPreparation();
  File? _configuration;
  File? _snapshot;
  PlaybackJanaiFrameRate? _sampling;
  int _revision = 0;
  int _preparationRevision = 0;
  bool _closed = false;
  final _identity = '$pid-${DateTime.now().microsecondsSinceEpoch}';

  @override
  String get janaiFilterName => 'bt_animejanai';
  @override
  PlaybackJanaiBackend get janaiBackend => PlaybackJanaiBackend.coreml;
  @override
  bool get nativeFrameSelection => true;
  @override
  bool get pollsJanaiPreparation => false;
  @override
  int get engineCacheEpoch => _preparation.epoch;

  @override
  Future<void> prepareJanai(
    int slot,
    PlaybackVideoSource source,
    String renderer,
  ) async {
    if (_closed) return;
    var revision = ++_preparationRevision;
    await resources.initialize();
    if (_closed || revision != _preparationRevision) return;
    if (!resources.ready) {
      throw StateError(resources.error ?? '当前应用未包含 Core ML 播放运行时');
    }
    if (source.width != source.pixelWidth ||
        source.height != source.pixelHeight) {
      throw StateError('Core ML 超分暂不支持旋转或非方形像素');
    }
    var model = resources.modelPath(
      slot,
      source.pixelWidth,
      source.pixelHeight,
    );
    var cache = await _cacheDirectory();
    if (_closed || revision != _preparationRevision) return;
    await _preparation.prepare((
      libraryPath: resources.libraryPath,
      modelPath: model,
      cacheDirectory: cache,
      manifestSha256: resources.manifestSha256!,
      slot: slot,
      width: source.pixelWidth,
      height: source.pixelHeight,
    ));
  }

  Future<String> _cacheDirectory() async => path.join(
    (await getApplicationCacheDirectory()).path,
    'playback',
    'coreml',
  );

  String _quote(String value) => '%${utf8.encode(value).length}%$value';

  @override
  Future<void> janai(int? slot, {PlaybackJanaiFrameRate? frameRate}) async {
    if (slot == null) {
      await adapter.setVideoFilters('');
      _sampling = null;
      await _deleteConfiguration();
      return;
    }
    if (!resources.ready) throw StateError('Core ML 资源尚未准备完成');
    var preparedModel = _preparation.tokenFor(slot);
    var directory = Directory(
      path.join(
        (await getApplicationSupportDirectory()).path,
        'playback-coreml',
      ),
    );
    await directory.create(recursive: true);
    var cache = await _cacheDirectory();
    var identity = '$_identity-${++_revision}';
    var configuration = File(path.join(directory.path, '$identity.conf'));
    var snapshot = File(path.join(directory.path, '$identity.stats'));
    var values = <String, String>{
      'lib': resources.libraryPath,
      'cache': cache,
      'manifest_sha256': resources.manifestSha256!,
      'prepared_model': preparedModel.toString(),
      for (var modelSlot in [1, 2])
        for (var size in [
          (width: 1280, height: 720),
          (width: 1920, height: 1080),
        ])
          'model_slot${modelSlot}_${size.height}': resources.modelPath(
            modelSlot,
            size.width,
            size.height,
          ),
      'stats': snapshot.path,
    };
    if (values.values.any((value) => value.contains(RegExp(r'[\r\n\x00]')))) {
      throw const FormatException('Core ML 配置路径包含无效字符');
    }
    var text = values.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('\n');
    await configuration.writeAsString('$text\n');
    late PlaybackJanaiFrameRate? installedRate;
    try {
      await adapter.setVideoFiltersForFrame((position) {
        // Core ML selects frames internally. Let the paused seek reach its
        // exact frame, then enable sampling in place without another seek.
        installedRate = position == null ? frameRate : null;
        var sampling = _samplingOptions(installedRate);
        return '@${PlaybackUpscaleBackend.janaiFilterLabel}:'
            '$janaiFilterName=slot=$slot:conf=${_quote(configuration.path)}'
            ':fps=${sampling.fps}:rate=${sampling.rate}';
      });
    } catch (_) {
      if (await configuration.exists()) await configuration.delete();
      if (await snapshot.exists()) await snapshot.delete();
      rethrow;
    }
    await _deleteConfiguration();
    _configuration = configuration;
    _snapshot = snapshot;
    _sampling = installedRate;
    await janaiFrameRate(frameRate);
  }

  ({String fps, String rate}) _samplingOptions(PlaybackJanaiFrameRate? value) =>
      (
        fps: (value?.framesPerSecond ?? 0).toStringAsPrecision(12),
        rate: (value?.playbackRate ?? 1).toStringAsPrecision(12),
      );

  @override
  Future<void> janaiFrameRate(PlaybackJanaiFrameRate? value) async {
    if (_configuration == null || _sampling == value) return;
    var sampling = _samplingOptions(value);
    await adapter.command([
      'vf-command',
      PlaybackUpscaleBackend.janaiFilterLabel,
      'frame-rate',
      '${sampling.fps},${sampling.rate}',
    ]);
    _sampling = value;
  }

  @override
  Future<PlaybackJanaiStatus?> janaiStatus() async {
    var file = _snapshot;
    if (file == null || !await file.exists()) return null;
    if (await file.length() > 16384) {
      throw const FormatException('Core ML 超分状态文件超出大小限制');
    }
    var text = await file.readAsString();
    if (file != _snapshot) return null;
    return PlaybackJanaiStatus.parse(text);
  }

  @override
  void cancelJanaiBuild() {
    _preparationRevision++;
    _preparation.cancel();
  }

  Future<void> _deleteConfiguration() async {
    for (var file in [_configuration, _snapshot]) {
      if (file != null && await file.exists()) await file.delete();
    }
    _configuration = null;
    _snapshot = null;
  }

  @override
  Future<void> close() async {
    _closed = true;
    cancelJanaiBuild();
    try {
      await super.close();
    } finally {
      try {
        await _deleteConfiguration();
      } finally {
        await _preparation.close();
      }
    }
  }
}

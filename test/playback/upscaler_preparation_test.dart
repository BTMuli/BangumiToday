// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/playback_upscaler.dart';
import 'package:bangumi_today/models/playback/playback_export.dart';
import 'package:bangumi_today/models/playback/playback_janai_frame_rate.dart';
import 'package:bangumi_today/models/playback/playback_janai_status.dart';
import 'package:bangumi_today/models/playback/playback_upscale.dart';

const _budgetFailure = 'AnimeJaNai exceeded the frame budget for three windows';

PlaybackVideoSource _dvd({
  String? matrix = 'bt.601',
  String levels = 'limited',
}) => playbackVideoSource(
  width: 853,
  height: 480,
  pixelWidth: 720,
  pixelHeight: 480,
  gamma: 'bt.1886',
  colorMatrix: matrix,
  colorLevels: levels,
)!;

void main() {
  test(
    'native D3D11 adapter enables AI plan without GL renderer log',
    () async {
      var backend = _Backend();
      var upscaler = _createUpscaler(backend, reportGlRenderer: false);
      upscaler.preferences(PlaybackUpscaleMode.janaiQuality);
      await _settle();
      expect(upscaler.renderer, isNull);
      expect(backend.preparations, isEmpty);

      upscaler.nativeRendererProperty('invalid JSON');
      await _settle();
      expect(upscaler.renderer, isNull);
      upscaler.nativeRendererProperty('"NVIDIA GeForce RTX 4070 Laptop GPU"');
      await _until(() => backend.preparations.length == 1);
      expect(backend.preparedRenderer, 'NVIDIA GeForce RTX 4070 Laptop GPU');
      backend.preparations.single.complete();
      await _until(
        () => upscaler.configuredMode == PlaybackUpscaleMode.janaiQuality,
      );
      upscaler.log('libmpv_render', 'v', "GL_RENDERER='Unrelated GL'");
      expect(upscaler.renderer, 'NVIDIA GeForce RTX 4070 Laptop GPU');
      upscaler.nativeRendererProperty('"software renderer"');
      await _until(() => upscaler.configuredMode == null);
      expect(upscaler.plan.enabled, isFalse);
      expect(upscaler.renderer, 'software renderer');
      upscaler.preferences(PlaybackUpscaleMode.off);
      upscaler.nativeRendererProperty('""');
      expect(upscaler.renderer, 'Unrelated GL');
    },
  );

  test('BT.601 有限范围 DVD 用解码尺寸准备引擎，按显示比例播放和导出', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    upscaler.source(_dvd());
    await _enableQuality(upscaler, backend);
    expect(backend.preparedSource, _dvd());
    expect(upscaler.plan.output, (width: 1919, height: 1080));
    expect(upscaler.warning, isNull);
    expect(
      playbackExportSize(
        _dvd(),
        PlaybackUpscaleMode.janaiQuality,
        PlaybackExportResolution.qhd,
      ),
      (width: 2558, height: 1440),
    );
  });

  test('等待解码色彩，拒绝全范围和 BT.2020，不误编译，同尺寸兼容片源自动恢复', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    upscaler.source(_dvd(matrix: null));
    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _settle();
    expect(upscaler.plan.reason, contains('等待确认'));
    expect(upscaler.warning, isNull);
    for (var source in [_dvd(levels: 'full'), _dvd(matrix: 'bt.2020-ncl')]) {
      upscaler.source(source);
      await _settle();
      expect(upscaler.warning, contains(source.colorMatrix!.toUpperCase()));
      expect(upscaler.selectedMode, PlaybackUpscaleMode.off);
      expect(upscaler.restorableMode, isNull);
      expect(backend.preparations, isEmpty);
      expect(backend.installs, isEmpty);
      expect(
        playbackUpscaleSourceUnavailable(
          source,
          PlaybackUpscaleMode.high,
          janaiBackend: PlaybackJanaiBackend.tensorrt,
        ),
        isNull,
      );
      expect(
        () => playbackExportSize(
          source,
          PlaybackUpscaleMode.janaiSmooth,
          PlaybackExportResolution.qhd,
        ),
        throwsStateError,
      );
    }
    upscaler.source(_dvd(matrix: 'BT.709'));
    await _until(() => backend.preparations.isNotEmpty);
    backend.preparations.single.complete();
    await _until(() => backend.installedSlot == 1);
    expect(upscaler.warning, isNull);
  });

  test('Core ML 仍只接受 BT.709 有限范围', () async {
    var backend = _Backend()..coreMl = true;
    var upscaler = _createUpscaler(backend);
    upscaler.source(_dvd());
    upscaler.preferences(PlaybackUpscaleMode.janaiQuality);
    await _settle();
    expect(backend.preparations, isEmpty);
    expect(upscaler.warning, contains('仅支持 BT.709'));
  });

  test('Core ML 准备状态只读快照，不发送 TensorRT poll 命令', () async {
    var backend = _Backend()..coreMl = true;
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    backend.reportedStatus = const PlaybackJanaiStatus(
      phase: 'preparing',
      backend: 'coreml',
      reason: '',
      backendReason: '',
      frames: 0,
      gpuMilliseconds: 0,
    );
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    expect(upscaler.janaiStatus?.preparing, isTrue);
    expect(backend.commands.where((args) => args.contains('poll')), isEmpty);
  });

  test('TensorRT 慢放独立更新预算，倍速按抽帧后的目标计算', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    upscaler.playbackRate(0.5);
    await _enableQuality(upscaler, backend);
    expect(backend.budget, (0.5, 12.0));
    upscaler.playbackRate(1);
    expect(backend.budget, (1.0, 24.0));
    expect(backend.frameRateUpdates, 0);
    upscaler.playbackRate(1.5);
    await _until(() => backend._frameRate?.playbackRate == 1.5);
    expect(backend.budget, (1.5, 24.0));
    expect(backend.installs, [2]);
  });

  test('Core ML 在原生滤镜内更新倍速选帧，不插入 lavfi', () async {
    var backend = _Backend()..coreMl = true;
    var upscaler = _createUpscaler(backend);
    upscaler.log('libmpv_render', 'v', "GL_RENDERER='Apple M2'");
    await _enableQuality(upscaler, backend);
    upscaler.playbackRate(2);
    await _until(() => backend._frameRate?.playbackRate == 2);
    expect(upscaler.configuredMode, PlaybackUpscaleMode.janaiQuality);
    expect(upscaler.warning, isNull);
    expect((await backend.filterList()).map((entry) => entry['name']), [
      'bt_animejanai',
    ]);
  });

  test('Core ML 慢推理优先原位抽帧，抽帧后不重新准备或回退', () async {
    var backend = _Backend()
      ..coreMl = true
      ..processingMilliseconds = 50;
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.playbackState(playing: true, buffering: false);
    expect(backend._frameRate, isNull);
    await Future<void>.delayed(const Duration(milliseconds: 6500));
    expect(backend._frameRate?.framesPerSecond, 12);
    expect(backend.frameRateUpdates, 1);
    expect(backend.preparations, hasLength(1));
    expect(backend.installs, [2]);
    await Future<void>.delayed(const Duration(milliseconds: 6500));
    expect(upscaler.configuredMode, PlaybackUpscaleMode.janaiQuality);
    expect(upscaler.warning, isNull);
    expect(backend.frameRateUpdates, 1);
    expect(backend.preparations, hasLength(1));
    expect(backend.installs, [2]);
  });

  test('Core ML 推理满足抽后预算但 VO 持续掉帧时继续降档保留 AI', () async {
    var backend = _Backend()
      ..coreMl = true
      ..sourceFramesPerSecond = 24000 / 1001
      ..processingMilliseconds = 101.513
      ..framesPerSnapshot = 31
      ..voDropsPerSnapshot = 9
      ..stopVoDropsAtFramesPerSecond = 6;
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.playbackState(playing: true, buffering: false);
    await Future<void>.delayed(const Duration(milliseconds: 6500));
    expect(backend._frameRate?.framesPerSecond, closeTo(7.992, 0.001));
    expect(backend.frameRateUpdates, 1);
    // The newly applied cadence starts a four-second settling grace. Old VO
    // counters must not cause a second reduction or a terminal fallback here.
    await Future<void>.delayed(const Duration(milliseconds: 4000));
    expect(backend.frameRateUpdates, 1);
    expect(upscaler.warning, isNull);
    // Periodic callbacks slightly under two seconds accumulate a four-second
    // monitor window. Await two actual windows rather than an exact timer tick.
    var deadline = Stopwatch()..start();
    while (backend.frameRateUpdates < 2 &&
        deadline.elapsed < const Duration(seconds: 16)) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    expect(
      backend._frameRate?.framesPerSecond,
      closeTo(5.994, 0.001),
      reason: backend.diagnostics.join('\n'),
    );
    expect(backend.frameRateUpdates, 2);
    await Future<void>.delayed(const Duration(milliseconds: 6500));
    expect(upscaler.configuredMode, PlaybackUpscaleMode.janaiQuality);
    expect(upscaler.warning, isNull);
    expect(backend.preparations, hasLength(1));
    expect(backend.installs, [2]);
    expect(backend.frameRateUpdates, 2);
    expect(
      backend.diagnostics.where((line) => line.contains('render_pressure')),
      hasLength(1),
    );
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('本次准备写入引擎后，同尺寸切集复用已准备记录', () async {
    var backend = _Backend()..publishEngineOnPrepare = true;
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    expect(backend.cacheEpoch, 1);
    await upscaler.resetMedia();
    upscaler.mediaReady(
      playbackVideoSource(
        width: 1280,
        height: 720,
        gamma: 'bt.1886',
        colorMatrix: 'bt.709',
        colorLevels: 'limited',
      ),
    );
    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiQuality,
    );
    expect(backend.preparations, hasLength(1));
  });

  test('其他窗口清理引擎缓存后，同尺寸切集仍重新准备', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    await upscaler.resetMedia();
    backend.cacheEpoch++;
    upscaler.mediaReady(
      playbackVideoSource(
        width: 1280,
        height: 720,
        gamma: 'bt.1886',
        colorMatrix: 'bt.709',
        colorLevels: 'limited',
      ),
    );
    await _until(() => backend.preparations.length == 2);
    backend.preparations.last.complete();
    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiQuality,
    );
  });

  test('旧 AI 档位性能回退后继续等待并启用已请求的新档位', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);

    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    expect(upscaler.configuredMode, PlaybackUpscaleMode.janaiQuality);

    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => backend.installedSlot == null);
    backend.preparations.last.complete();

    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiSmooth,
    );
    expect(upscaler.selectedMode, PlaybackUpscaleMode.janaiSmooth);
    expect(upscaler.warning, isNull);
    expect(backend.installs, [2, null, 1]);
    expect(backend.preparations, hasLength(2));
  });

  test('准备在旧档位清理完成前结束时仍能启用新档位', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);

    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    var recovery = backend.recovery = Completer<void>();
    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => backend.restoring);
    backend.preparations.last.complete();
    await _settle();
    expect(backend.installs, [2]);

    recovery.complete();
    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiSmooth,
    );
    expect(backend.installs, [2, null, 1]);
  });

  test('新档位编译失败保持普通播放且不自动重试', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);

    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    backend.preparations.last.completeError(StateError('compile failed'));
    await _until(() => upscaler.warning != null);
    await _settle();

    expect(upscaler.selectedMode, PlaybackUpscaleMode.off);
    expect(upscaler.configuredMode, isNull);
    expect(backend.installs, [2, null]);
    expect(backend.preparations, hasLength(2));
  });

  test('新档位启用后自身性能不足仍回退且不自动重试', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    backend.preparations.last.complete();
    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiSmooth,
    );

    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => upscaler.warning != null);
    await _settle();

    expect(upscaler.selectedMode, PlaybackUpscaleMode.off);
    expect(upscaler.configuredMode, isNull);
    expect(backend.installs, [2, 1, null]);
    expect(backend.preparations, hasLength(2));
  });

  test('清理重试成功不会覆盖新档位的编译失败状态', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    var recovery = backend.recovery = Completer<void>();
    backend.recoveryFailures = 1;
    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => backend.restoring);

    backend.preparations.last.completeError(StateError('compile failed'));
    await _settle();
    recovery.complete();
    await _until(() => upscaler.warning != null);
    await _settle();

    expect(upscaler.selectedMode, PlaybackUpscaleMode.off);
    expect(upscaler.configuredMode, isNull);
    expect(backend.preparations, hasLength(2));
    expect(backend.installs, isNot(contains(1)));
  });

  test('用户在旧档位清理期间关闭超分后不再启用新档位', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    var recovery = backend.recovery = Completer<void>();
    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => backend.restoring);

    upscaler.preferences(PlaybackUpscaleMode.off);
    backend.preparations.last.complete();
    recovery.complete();
    await _until(() => upscaler.configuredMode == null);
    await _settle();

    expect(upscaler.selectedMode, PlaybackUpscaleMode.off);
    expect(backend.installs, [2, null]);
  });

  test('旧档位清理失败时新引擎就绪也不继续应用', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend);
    await _enableQuality(upscaler, backend);
    upscaler.preferences(PlaybackUpscaleMode.janaiSmooth);
    await _until(() => backend.preparations.length == 2);
    backend.recoveryFailures = 2;
    upscaler.log('vf/animejanai', 'error', _budgetFailure);
    await _until(() => upscaler.warning?.contains('清理失败') == true);
    backend.preparations.last.complete();
    await _settle();

    expect(upscaler.configuredMode, isNull);
    expect(backend.installs, isNot(contains(1)));
    expect(upscaler.warning, contains('清理失败'));
  });
}

PlaybackUpscaler _createUpscaler(
  _Backend backend, {
  bool reportGlRenderer = true,
}) {
  var upscaler = PlaybackUpscaler(
    backend: backend,
    loadShaders: (_) async => const [],
    onChanged: () {},
    onError: (_) {},
    onDiagnostics: backend.diagnostics.add,
    debounce: Duration.zero,
  );
  backend.upscaler = upscaler;
  addTearDown(upscaler.close);
  if (reportGlRenderer) {
    upscaler.log('vo/gpu', 'info', "GL_RENDERER='NVIDIA Test'");
  }
  upscaler.viewport((width: 1920, height: 1080, dpr: 1));
  upscaler.mediaReady(
    playbackVideoSource(
      width: 1280,
      height: 720,
      gamma: 'bt.1886',
      colorMatrix: 'bt.709',
      colorLevels: 'limited',
    ),
  );
  return upscaler;
}

Future<void> _enableQuality(PlaybackUpscaler upscaler, _Backend backend) async {
  upscaler.preferences(PlaybackUpscaleMode.janaiQuality);
  await _until(() => backend.preparations.isNotEmpty);
  backend.preparations.single.complete();
  await _until(
    () => upscaler.configuredMode == PlaybackUpscaleMode.janaiQuality,
  );
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('超分状态未完成预期转换');
}

Future<void> _settle() async {
  for (var i = 0; i < 10; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Backend extends PlaybackUpscaleBackend {
  bool coreMl = false;
  @override
  String get janaiFilterName => coreMl ? 'bt_animejanai' : 'animejanai';
  @override
  PlaybackJanaiBackend get janaiBackend =>
      coreMl ? PlaybackJanaiBackend.coreml : PlaybackJanaiBackend.tensorrt;
  @override
  bool get nativeFrameSelection => coreMl;
  @override
  bool get pollsJanaiPreparation => !coreMl;
  PlaybackJanaiStatus? reportedStatus;
  double? processingMilliseconds;
  double sourceFramesPerSecond = 24;
  int framesPerSnapshot = 20;
  int voDropsPerSnapshot = 0;
  double? stopVoDropsAtFramesPerSecond;
  int _voDrops = 0;
  int _frames = 0;
  double _position = 0;
  int frameRateUpdates = 0;
  (double, double)? budget;

  @override
  void janaiBudget(double speed, double targetFps) {
    budget = (speed, targetFps);
  }

  final diagnostics = <String>[];
  final commands = <List<String>>[];
  late final PlaybackUpscaler upscaler;
  final preparations = <Completer<void>>[];
  PlaybackVideoSource? preparedSource;
  String? preparedRenderer;
  final installs = <int?>[];
  int? installedSlot;
  PlaybackJanaiFrameRate? _frameRate;
  Completer<void>? recovery;
  bool restoring = false;
  int recoveryFailures = 0;
  int cacheEpoch = 0;
  bool publishEngineOnPrepare = false;

  @override
  int get engineCacheEpoch => cacheEpoch;

  @override
  Future<void> prepareJanai(
    int slot,
    PlaybackVideoSource source,
    String renderer,
  ) {
    preparedSource = source;
    preparedRenderer = renderer;
    var preparation = Completer<void>();
    preparations.add(preparation);
    return preparation.future.then((_) {
      if (publishEngineOnPrepare) cacheEpoch++;
    });
  }

  @override
  Future<void> command(List<String> arguments) async {
    commands.add(arguments);
  }

  @override
  Future<Object?> read(String property) async => switch (property) {
    'current-tracks/video/demux-fps' => sourceFramesPerSecond,
    'frame-drop-count' when processingMilliseconds != null => _voDrops,
    'time-pos' when processingMilliseconds != null => _position,
    'pause' ||
    'seeking' ||
    'paused-for-cache' when processingMilliseconds != null => false,
    _ => null,
  };

  @override
  Future<void> shaders(List<String> paths) async {
    if (paths.isEmpty) {
      restoring = true;
      await recovery?.future;
      if (recoveryFailures > 0) {
        recoveryFailures--;
        throw StateError('cleanup failed');
      }
    }
  }

  @override
  Future<void> janai(int? slot, {PlaybackJanaiFrameRate? frameRate}) async {
    installedSlot = slot;
    _frameRate = frameRate;
    installs.add(slot);
  }

  @override
  Future<void> janaiFrameRate(PlaybackJanaiFrameRate? value) async {
    frameRateUpdates++;
    _frameRate = value;
  }

  @override
  Future<PlaybackJanaiStatus?> janaiStatus() async {
    var processing = processingMilliseconds;
    if (processing == null) return reportedStatus;
    _frames += framesPerSnapshot;
    _position += 2;
    var cadence = _frameRate?.framesPerSecond ?? sourceFramesPerSecond;
    if (cadence > (stopVoDropsAtFramesPerSecond ?? 0)) {
      _voDrops += voDropsPerSnapshot;
    }
    return PlaybackJanaiStatus(
      phase: 'active',
      backend: janaiBackend.name,
      reason: '',
      backendReason: '',
      frames: _frames,
      gpuMilliseconds: 0,
      sourceFramesPerSecond: sourceFramesPerSecond,
      processingMilliseconds: processing,
    );
  }

  @override
  Future<List<Map<Object?, Object?>>> filterList() async => [
    if (_frameRate != null && !coreMl)
      {
        'name': 'lavfi',
        'label': PlaybackUpscaleBackend.janaiFrameRateLabel,
        'enabled': true,
        'params': {'graph': _frameRate!.graph},
      },
    if (installedSlot != null)
      {
        'name': janaiFilterName,
        'label': PlaybackUpscaleBackend.janaiFilterLabel,
        'enabled': true,
        'params': {'slot': '$installedSlot', 'conf': 'test.conf'},
      },
  ];

  @override
  Future<void> resize(PlaybackPixels? size) async => upscaler.texture(size);

  @override
  Future<void> close() async {
    for (var preparation in preparations) {
      if (!preparation.isCompleted) {
        preparation.completeError(StateError('closed'));
      }
    }
  }
}

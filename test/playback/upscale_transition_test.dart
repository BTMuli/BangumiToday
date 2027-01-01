// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/playback_upscaler.dart';
import 'package:bangumi_today/models/playback/playback_janai_frame_rate.dart';
import 'package:bangumi_today/models/playback/playback_janai_status.dart';
import 'package:bangumi_today/models/playback/playback_upscale.dart';

void main() {
  test('扫线只采用已暂停且定位完成的原生帧时间戳', () async {
    var backend = _Backend();
    var upscaler = _createUpscaler(backend, onBeforeModeChange: (_) async {});
    backend.position = 1.125;
    expect(await upscaler.pausedFramePosition(10), isNull);
    backend.paused = true;
    backend.seeking = true;
    expect(await upscaler.pausedFramePosition(10), isNull);
    backend.seeking = false;
    expect(await upscaler.pausedFramePosition(11), isNull);
    expect(await upscaler.pausedFramePosition(10), 1.125);
    backend.position = double.nan;
    expect(await upscaler.pausedFramePosition(10), isNull);
  });

  test(
    'native D3D11 adapter enables shader plan without GL renderer log',
    () async {
      var backend = _Backend();
      var upscaler = _createUpscaler(
        backend,
        reportGlRenderer: false,
        onBeforeModeChange: (_) async {},
      );
      upscaler.preferences(PlaybackUpscaleMode.high);
      await _until(() => upscaler.plan.reason == '等待渲染器信息');
      expect(backend.shaderWrites, isEmpty);
      upscaler.nativeRendererProperty('"NVIDIA GeForce RTX 4070 Laptop GPU"');
      await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);
      expect(backend.shaderWrites, [
        ['high.glsl'],
      ]);
      expect(backend.resizes, [(width: 1920, height: 1080)]);
    },
  );

  test('AI 过渡覆盖暂停滤镜刷新和纹理确认时间，普通着色器保留原超时', () {
    const ai = PlaybackUpscaleMode.janaiQuality;
    const shader = PlaybackUpscaleMode.standard;
    const off = PlaybackUpscaleMode.off;
    var minimum = playbackFilterRefreshTimeout + const Duration(seconds: 3);
    for (var (from, to) in [
      (null, ai),
      (ai, off),
      (shader, ai),
      (ai, shader),
    ]) {
      expect(playbackUpscaleTransitionTimeout(from, to), greaterThan(minimum));
    }
    expect(
      playbackUpscaleTransitionTimeout(null, shader),
      const Duration(seconds: 5),
    );
    expect(
      playbackUpscaleTransitionTimeout(shader, off),
      const Duration(seconds: 5),
    );
  });

  test('暂停全屏启用 AI 等待新滤镜帧和纹理，但不等待诊断计数', () async {
    var backend = _Backend()..publishOutput = false;
    var filterFrame = Completer<void>();
    backend.filterFrame = filterFrame;
    _releaseOnTearDown(filterFrame);
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      viewport: (width: 1280, height: 720, dpr: 1),
      onBeforeModeChange: (mode) async => targets.add(mode),
    );
    upscaler.preferences(PlaybackUpscaleMode.janaiQuality);
    await _until(() => upscaler.plan.reason == '当前无需放大');
    upscaler.texture((width: 1280, height: 720));
    expect(upscaler.readyMode, PlaybackUpscaleMode.off);

    upscaler.playbackState(playing: false, buffering: false);
    upscaler.beginViewportTransition();
    upscaler.viewport((width: 3840, height: 2160, dpr: 1));
    upscaler.endViewportTransition();
    await _until(() => targets.isNotEmpty);
    expect(targets, [PlaybackUpscaleMode.janaiQuality]);
    upscaler.texture((width: 3840, height: 2160));
    expect(upscaler.readyMode, isNull);
    expect(upscaler.configuredMode, isNull);

    filterFrame.complete();
    await _until(
      () => upscaler.configuredMode == PlaybackUpscaleMode.janaiQuality,
    );
    upscaler.texture((width: 1280, height: 720));
    expect(upscaler.readyMode, isNull);

    upscaler.texture((width: 3840, height: 2160));
    expect(upscaler.janaiStatus, isNull);
    expect(upscaler.readyMode, PlaybackUpscaleMode.janaiQuality);

    upscaler.janaiStatus = const PlaybackJanaiStatus(
      phase: 'active',
      backend: 'tensorrt',
      reason: '',
      backendReason: '',
      frames: 0,
      gpuMilliseconds: 0,
    );
    expect(upscaler.janaiStatus!.active, isFalse);
    expect(upscaler.readyMode, PlaybackUpscaleMode.janaiQuality);

    upscaler.beginViewportTransition();
    upscaler.viewport((width: 1280, height: 720, dpr: 1));
    upscaler.endViewportTransition();
    await _until(() => !upscaler.plan.enabled && !upscaler.applying);
    expect(upscaler.readyMode, isNull);
    upscaler.texture((width: 1280, height: 720));
    await _until(() => upscaler.readyMode == PlaybackUpscaleMode.off);
    expect(upscaler.selectedMode, PlaybackUpscaleMode.janaiQuality);
    expect(targets, [
      PlaybackUpscaleMode.janaiQuality,
      PlaybackUpscaleMode.off,
    ]);
  });

  test('画面捕获完成前不改变滤镜、渲染配置或输出尺寸', () async {
    var backend = _Backend();
    var captured = Completer<void>();
    var release = Completer<void>();
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async {
        backend.events.add('capture:${mode.name}');
        captured.complete();
        await release.future;
      },
    );
    _releaseOnTearDown(release);

    upscaler.preferences(PlaybackUpscaleMode.high);
    await captured.future;

    expect(backend.events, ['capture:high']);
    expect(backend.shaderWrites, isEmpty);
    expect(backend.resizes, isEmpty);
    expect(upscaler.configuredMode, isNull);

    release.complete();
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);

    expect(backend.events.first, 'capture:high');
    expect(backend.shaderWrites, [
      ['high.glsl'],
    ]);
    expect(backend.resizes, [(width: 1920, height: 1080)]);
  });

  test('等待捕获时新选择淘汰旧计划且不安装旧档位', () async {
    var backend = _Backend();
    var captured = Completer<void>();
    var release = Completer<void>();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async {
        targets.add(mode);
        if (mode == PlaybackUpscaleMode.standard) {
          captured.complete();
          await release.future;
        }
      },
    );
    _releaseOnTearDown(release);

    upscaler.preferences(PlaybackUpscaleMode.standard);
    await captured.future;
    upscaler.preferences(PlaybackUpscaleMode.high);
    expect(backend.events, isEmpty);

    release.complete();
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);

    expect(targets, [PlaybackUpscaleMode.standard, PlaybackUpscaleMode.high]);
    expect(backend.shaderWrites, [
      ['high.glsl'],
    ]);
    expect(upscaler.selectedMode, PlaybackUpscaleMode.high);
  });

  test('同档位仅调整视口尺寸不重复捕获画面', () async {
    var backend = _Backend();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async => targets.add(mode),
    );
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);
    expect(targets, [PlaybackUpscaleMode.standard]);

    upscaler.viewport((width: 2560, height: 1440, dpr: 1));
    await _until(() => upscaler.actualOutput == (width: 2560, height: 1440));

    upscaler.beginViewportTransition();
    upscaler.viewport((width: 3840, height: 2160, dpr: 1));
    upscaler.endViewportTransition();
    await _until(() => upscaler.plan.output == (width: 3840, height: 2160));

    expect(targets, [PlaybackUpscaleMode.standard]);
    expect(backend.shaderWrites, [
      ['standard.glsl'],
    ]);
    expect(backend.resizes, [
      (width: 1920, height: 1080),
      (width: 2560, height: 1440),
      (width: 3840, height: 2160),
    ]);
  });

  test('暂停时从无需超分的窗口切到 4K 全屏先捕获再启用超分', () async {
    var backend = _Backend();
    var captured = Completer<void>();
    var release = Completer<void>();
    var upscaler = _createUpscaler(
      backend,
      viewport: (width: 1280, height: 720, dpr: 1),
      onBeforeModeChange: (mode) async {
        backend.events.add('capture:${mode.name}');
        captured.complete();
        await release.future;
      },
    );
    _releaseOnTearDown(release);
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.plan.reason == '当前无需放大');
    expect(backend.events, isEmpty);

    upscaler.playbackState(playing: false, buffering: false);
    upscaler.beginViewportTransition();
    upscaler.viewport((width: 2560, height: 1440, dpr: 1));
    upscaler.viewport((width: 3840, height: 2160, dpr: 1));
    expect(backend.events, isEmpty);
    upscaler.endViewportTransition();
    await captured.future;

    expect(backend.events, ['capture:standard']);
    expect(upscaler.applying, isTrue);
    expect(upscaler.actualOutput, isNull);
    expect(backend.resizes, isEmpty);
    expect(backend.shaderWrites, isEmpty);

    release.complete();
    await _until(() => upscaler.plan.output == (width: 3840, height: 2160));

    expect(upscaler.applying, isFalse);
    expect(backend.shaderWrites, [
      ['standard.glsl'],
    ]);
    expect(backend.resizes, [(width: 3840, height: 2160)]);
  });

  test('窗口缩小自动停用超分先捕获且保留偏好，重新放大再次触发', () async {
    var backend = _Backend();
    var captured = Completer<void>();
    var release = Completer<void>();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async {
        targets.add(mode);
        if (mode == PlaybackUpscaleMode.off) {
          captured.complete();
          await release.future;
        }
      },
    );
    _releaseOnTearDown(release);
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);

    upscaler.viewport((width: 1280, height: 720, dpr: 1));
    await captured.future;
    expect(upscaler.applying, isTrue);
    expect(upscaler.configuredMode, PlaybackUpscaleMode.standard);
    expect(backend.resizes, [(width: 1920, height: 1080)]);
    expect(targets, [PlaybackUpscaleMode.standard, PlaybackUpscaleMode.off]);

    release.complete();
    await _until(() => !upscaler.plan.enabled && !upscaler.applying);
    expect(upscaler.configuredMode, isNull);
    expect(upscaler.selectedMode, PlaybackUpscaleMode.standard);

    upscaler.viewport((width: 1920, height: 1080, dpr: 1));
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);
    expect(targets, [
      PlaybackUpscaleMode.standard,
      PlaybackUpscaleMode.off,
      PlaybackUpscaleMode.standard,
    ]);
  });

  test('窗口无需超分时切换偏好不捕获，放大后按最新档位启用', () async {
    var backend = _Backend();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      viewport: (width: 1280, height: 720, dpr: 1),
      onBeforeModeChange: (mode) async => targets.add(mode),
    );
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.plan.reason == '当前无需放大');
    upscaler.preferences(PlaybackUpscaleMode.high);
    upscaler.preferences(PlaybackUpscaleMode.off);
    upscaler.preferences(PlaybackUpscaleMode.high);
    await _until(() => !upscaler.applying);
    expect(targets, isEmpty);
    expect(backend.shaderWrites, isEmpty);

    upscaler.viewport((width: 1920, height: 1080, dpr: 1));
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);
    expect(targets, [PlaybackUpscaleMode.high]);
  });

  test('实际采用的超分档位切换时重新捕获', () async {
    var backend = _Backend();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async => targets.add(mode),
    );
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);
    upscaler.preferences(PlaybackUpscaleMode.high);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);
    expect(targets, [PlaybackUpscaleMode.standard, PlaybackUpscaleMode.high]);
  });

  test('全屏切换没有改变输出尺寸时不重复捕获画面', () async {
    var backend = _Backend();
    var targets = <PlaybackUpscaleMode>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async => targets.add(mode),
    );
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);

    upscaler.beginViewportTransition();
    upscaler.viewport((width: 1920, height: 1080, dpr: 1));
    upscaler.endViewportTransition();
    await _until(() => !upscaler.applying);

    expect(targets, [PlaybackUpscaleMode.standard]);
    expect(backend.resizes, [(width: 1920, height: 1080)]);
  });

  test('画面捕获失败仅记录诊断且不阻止超分配置', () async {
    var backend = _Backend();
    var errors = <Object>[];
    var diagnostics = <String>[];
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (_) async => throw StateError('capture failed'),
      onError: errors.add,
      onDiagnostics: diagnostics.add,
    );

    upscaler.preferences(PlaybackUpscaleMode.high);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.high);

    expect(errors, isEmpty);
    expect(upscaler.warning, isNull);
    expect(upscaler.plan.enabled, isTrue);
    expect(backend.shaderWrites, [
      ['high.glsl'],
    ]);
    expect(diagnostics, contains(contains('before_mode_change failed error=')));
  });

  test('关闭超分在旧滤镜清理及输出还原之前捕获', () async {
    var backend = _Backend();
    var captured = Completer<void>();
    var release = Completer<void>();
    var upscaler = _createUpscaler(
      backend,
      onBeforeModeChange: (mode) async {
        backend.events.add('capture:${mode.name}');
        if (mode == PlaybackUpscaleMode.off) {
          captured.complete();
          await release.future;
        }
      },
    );
    _releaseOnTearDown(release);
    upscaler.preferences(PlaybackUpscaleMode.standard);
    await _until(() => upscaler.configuredMode == PlaybackUpscaleMode.standard);
    backend.events.clear();

    upscaler.preferences(PlaybackUpscaleMode.off);
    await captured.future;

    expect(backend.events, ['capture:off']);
    expect(upscaler.configuredMode, PlaybackUpscaleMode.standard);
    expect(backend.shaderWrites, hasLength(1));
    expect(backend.resizes, hasLength(1));

    release.complete();
    await _until(
      () => upscaler.configuredMode == null && !upscaler.plan.enabled,
    );

    expect(backend.events.first, 'capture:off');
    expect(backend.shaderWrites, [
      ['standard.glsl'],
      <String>[],
    ]);
    expect(backend.resizes, [(width: 1920, height: 1080), null]);
  });
}

PlaybackUpscaler _createUpscaler(
  _Backend backend, {
  required Future<void> Function(PlaybackUpscaleMode) onBeforeModeChange,
  PlaybackViewport viewport = (width: 1920, height: 1080, dpr: 1),
  void Function(Object)? onError,
  void Function(String)? onDiagnostics,
  bool reportGlRenderer = true,
}) {
  var upscaler = PlaybackUpscaler(
    backend: backend,
    loadShaders: (mode) async => ['${mode.name}.glsl'],
    onBeforeModeChange: onBeforeModeChange,
    onChanged: () {},
    onError: onError ?? (_) {},
    onDiagnostics: onDiagnostics,
    debounce: Duration.zero,
  );
  backend.upscaler = upscaler;
  addTearDown(upscaler.close);
  if (reportGlRenderer) {
    upscaler.log('vo/gpu', 'info', "GL_RENDERER='NVIDIA Test'");
  }
  upscaler.viewport(viewport);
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

void _releaseOnTearDown(Completer<void> release) {
  addTearDown(() {
    if (!release.isCompleted) release.complete();
  });
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 100; i++) {
    if (condition()) return;
    await Future<void>.delayed(Duration.zero);
  }
  fail('超分状态未完成预期转换');
}

class _Backend extends PlaybackUpscaleBackend {
  late final PlaybackUpscaler upscaler;
  final events = <String>[];
  final shaderWrites = <List<String>>[];
  final resizes = <PlaybackPixels?>[];
  List<String> _shaders = [];
  int? _janaiSlot;
  bool publishOutput = true;
  bool paused = false;
  bool seeking = false;
  double? position;
  Completer<void>? filterFrame;

  @override
  Future<bool> confirmPausedFrame(int textureId) async => textureId == 10;

  @override
  Future<void> command(List<String> arguments) async {
    events.add('command:${arguments.join(' ')}');
  }

  @override
  Future<Object?> read(String property) async => switch (property) {
    'pause' => paused,
    'seeking' => seeking,
    'time-pos' => position,
    'gpu-dumb-mode' => 'auto',
    'glsl-shaders' => List<String>.of(_shaders),
    _ => null,
  };

  @override
  Future<void> shaders(List<String> paths) async {
    events.add('shaders:${paths.join(',')}');
    _shaders = List<String>.of(paths);
    shaderWrites.add(_shaders);
  }

  @override
  Future<void> resize(PlaybackPixels? size) async {
    events.add('resize:$size');
    resizes.add(size);
    if (publishOutput) upscaler.texture(size);
  }

  @override
  Future<void> prepareJanai(
    int slot,
    PlaybackVideoSource source,
    String renderer,
  ) async {}

  @override
  Future<void> janai(int? slot, {PlaybackJanaiFrameRate? frameRate}) async {
    _janaiSlot = slot;
    await filterFrame?.future;
  }

  @override
  Future<void> janaiFrameRate(PlaybackJanaiFrameRate? value) async {}

  @override
  Future<PlaybackJanaiStatus?> janaiStatus() async => null;

  @override
  Future<List<Map<Object?, Object?>>> filterList() async => [
    if (_janaiSlot != null)
      {
        'name': janaiFilterName,
        'label': PlaybackUpscaleBackend.janaiFilterLabel,
        'enabled': true,
        'params': {'slot': _janaiSlot.toString(), 'conf': 'test.conf'},
      },
  ];

  @override
  Future<void> close() async {}
}

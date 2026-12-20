/// Status from this Player's own native bridge, scoped to its configuration.
class PlaybackJanaiStatus {
  const PlaybackJanaiStatus({
    required this.phase,
    required this.backend,
    required this.reason,
    required this.backendReason,
    required this.frames,
    required this.gpuMilliseconds,
    this.sourceFramesPerSecond = 0,
    this.gpuName = '',
    this.gpuVendor = 0,
    this.gpuSm = 0,
    this.gpuDriver = 0,
    this.buildLog = '',
    this.buildLines = const [],
    this.buildRequired = false,
    this.processingMilliseconds = 0,
    this.predictionMilliseconds = 0,
  });

  final String phase;
  final String backend;
  final String reason;
  final String backendReason;
  final int frames;
  final double gpuMilliseconds;
  final double sourceFramesPerSecond;
  final String gpuName;
  final int gpuVendor;
  final int gpuSm;
  final int gpuDriver;
  final String buildLog;
  final List<String> buildLines;
  final bool buildRequired;
  final double processingMilliseconds;
  final double predictionMilliseconds;
  bool get preparing => phase == 'preparing';
  bool get compiling => preparing && buildRequired;
  bool get failed => phase == 'failed' || phase == 'inference_failed';
  bool get active => phase == 'active' && frames > 0;

  /// Counters and GPU timings are sampled by the OSD's own timer. Only changes
  /// to controls, recommendations or build notices need a Store notification.
  bool hasSamePresentation(PlaybackJanaiStatus? other) {
    if (other == null ||
        phase != other.phase ||
        backend != other.backend ||
        reason != other.reason ||
        backendReason != other.backendReason ||
        active != other.active ||
        gpuName != other.gpuName ||
        gpuVendor != other.gpuVendor ||
        gpuSm != other.gpuSm ||
        gpuDriver != other.gpuDriver ||
        buildLog != other.buildLog ||
        buildRequired != other.buildRequired ||
        buildLines.length != other.buildLines.length) {
      return false;
    }
    for (var i = 0; i < buildLines.length; i++) {
      if (buildLines[i] != other.buildLines[i]) return false;
    }
    return true;
  }

  String get backendLabel => switch (backend) {
    'tensorrt' => 'TensorRT',
    'coreml' => 'Core ML',
    _ => 'DirectML',
  };
  double get displayedMilliseconds =>
      backend == 'coreml' ? processingMilliseconds : gpuMilliseconds;
  String get preparationLabel =>
      backend == 'coreml' ? '正在准备 Core ML 模型' : '正在准备 TensorRT 模型，准备期间正常播放';

  String get label => preparing
      ? preparationLabel
      : phase == 'resources_missing'
      ? '请在应用设置中安装 TensorRT 组件，当前正常播放'
      : active
      ? '$backendLabel · '
            '${displayedMilliseconds.toStringAsFixed(1)} ms'
      : 'AI 模型尚未输出';

  static PlaybackJanaiStatus parse(String text) {
    var fields = <String, String>{};
    for (var line in text.split('\n')) {
      var index = line.indexOf('=');
      if (index > 0) {
        fields[line.substring(0, index)] = line.substring(index + 1).trim();
      }
    }
    if (fields['schemaVersion'] != '1' ||
        !['0', '1'].contains(fields['buildRequired']) ||
        ![
          'preparing',
          'resources_missing',
          'configured',
          'active',
          'failed',
          'inference_failed',
          'passthrough',
        ].contains(fields['phase']) ||
        ![
          'none',
          'directml',
          'tensorrt',
          'coreml',
        ].contains(fields['backend']) ||
        (fields['phase'] == 'active' && fields['backend'] == 'none')) {
      throw const FormatException('无法识别的 AI 超分状态');
    }
    var frames = int.parse(fields['framesInferred']!);
    var elapsed = double.parse(fields['lastGpuMs']!);
    var sourceFps = double.parse(fields['sourceFps']!);
    var processing = fields['backend'] == 'coreml'
        ? double.parse(fields['processingMs']!)
        : 0.0;
    var prediction = fields['backend'] == 'coreml'
        ? double.parse(fields['predictionMs']!)
        : 0.0;
    if (frames < 0 ||
        !elapsed.isFinite ||
        elapsed < 0 ||
        !sourceFps.isFinite ||
        sourceFps < 0 ||
        !processing.isFinite ||
        processing < 0 ||
        !prediction.isFinite ||
        prediction < 0) {
      throw const FormatException('无效的 AI 超分计数');
    }
    return PlaybackJanaiStatus(
      phase: fields['phase']!,
      backend: fields['backend']!,
      reason: fields['reason']!,
      backendReason: fields['backendReason']!,
      frames: frames,
      gpuMilliseconds: elapsed,
      sourceFramesPerSecond: sourceFps,
      gpuName: fields['gpuName'] ?? '',
      gpuVendor: int.parse(fields['gpuVendor'] ?? '0'),
      gpuSm: int.parse(fields['gpuSm'] ?? '0'),
      gpuDriver: int.parse(fields['gpuDriver'] ?? '0'),
      buildLog: fields['buildLog'] ?? '',
      buildRequired: fields['buildRequired'] == '1',
      processingMilliseconds: processing,
      predictionMilliseconds: prediction,
    );
  }

  PlaybackJanaiStatus withBuildLines(List<String> lines) => PlaybackJanaiStatus(
    phase: phase,
    backend: backend,
    reason: reason,
    backendReason: backendReason,
    frames: frames,
    gpuMilliseconds: gpuMilliseconds,
    sourceFramesPerSecond: sourceFramesPerSecond,
    gpuName: gpuName,
    gpuVendor: gpuVendor,
    gpuSm: gpuSm,
    gpuDriver: gpuDriver,
    buildLog: buildLog,
    buildLines: List.unmodifiable(lines),
    buildRequired: buildRequired,
    processingMilliseconds: processingMilliseconds,
    predictionMilliseconds: predictionMilliseconds,
  );
}

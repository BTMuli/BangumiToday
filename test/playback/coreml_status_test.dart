// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_janai_status.dart';

const _coreMl = '''
schemaVersion=1
buildRequired=0
phase=active
backend=coreml
framesInferred=3
lastGpuMs=0.7
sourceFps=23.976
processingMs=46.8
predictionMs=46.1
reason=
backendReason=
gpuName=Apple M2
''';

void main() {
  test('Core ML 状态区分整帧、预测与 Metal 耗时', () {
    var status = PlaybackJanaiStatus.parse(_coreMl);
    expect(status.active, isTrue);
    expect(status.gpuMilliseconds, 0.7);
    expect(status.predictionMilliseconds, 46.1);
    expect(status.processingMilliseconds, 46.8);
    expect(status.label, 'Core ML · 46.8 ms');
    expect(status.withBuildLines(['日志']).processingMilliseconds, 46.8);
  });

  test('Core ML 状态拒绝无效的处理耗时', () {
    for (var value in ['NaN', '-1', 'Infinity']) {
      expect(
        () => PlaybackJanaiStatus.parse(
          _coreMl.replaceFirst('processingMs=46.8', 'processingMs=$value'),
        ),
        throwsFormatException,
      );
    }
  });

  test('原有 TensorRT 状态继续使用 GPU 耗时', () {
    var text = _coreMl
        .replaceFirst('backend=coreml', 'backend=tensorrt')
        .replaceFirst('processingMs=46.8\n', '')
        .replaceFirst('predictionMs=46.1\n', '');
    var status = PlaybackJanaiStatus.parse(text);
    expect(status.label, 'TensorRT · 0.7 ms');
    expect(status.processingMilliseconds, 0);
  });
}

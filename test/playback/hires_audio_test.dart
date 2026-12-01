// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/utils/playback_audio_recovery.dart';
import 'package:bangumi_today/models/playback/playback_hires.dart';

PlaybackAudioSource _source({
  String codec = 'flac',
  int sampleRate = 96000,
  int? bits = 24,
  String format = 's32',
}) => PlaybackAudioSource(
  id: '1',
  codec: codec,
  sampleRate: sampleRate,
  format: format,
  channels: 2,
  encodedBits: bits,
);

PlaybackAudioOutput _output({
  int sampleRate = 96000,
  String format = 's32',
  String driver = 'wasapi',
  int? devicePrecision = 24,
  bool? exclusive = true,
}) => PlaybackAudioOutput(
  sampleRate: sampleRate,
  format: format,
  channels: 2,
  driver: driver,
  devicePrecision: devicePrecision,
  exclusive: exclusive,
);

PlaybackAudioState _exclusive({
  PlaybackAudioSource? source,
  PlaybackAudioOutput? output,
  double rate = 1,
}) => PlaybackAudioState(
  source: source ?? _source(),
  output: output,
  outputMode: PlaybackAudioOutputMode.exclusive,
  configured: true,
  rate: rate,
);

void main() {
  group('Hi-Res 音源判定', () {
    for (var (sampleRate, bits, expected) in [
      (44100, 16, false),
      (48000, 16, false),
      (44100, 24, true),
      (48000, 24, true),
      (96000, 16, true),
      (96000, 24, true),
      (32000, 24, false),
      (96000, 12, false),
      (96000, 8, false),
    ]) {
      test('$bits bit / $sampleRate Hz 无损音源', () {
        expect(_source(sampleRate: sampleRate, bits: bits).hiRes, expected);
      });
    }

    test('AAC 浮点解码不能充当高位深无损音源', () {
      var source = _source(codec: 'aac', format: 'float', bits: null);
      expect(source.lossless, isFalse);
      expect(source.hiRes, isFalse);
      expect(source.precisionLabel, contains('有损编码'));
    });

    test('未知 s16 容器不能证明达到 16 位下限', () {
      for (var format in ['s16', 's16p']) {
        var source = _source(format: format, bits: null);
        expect(source.minimumBits, 0);
        expect(source.hiRes, isFalse);
        expect(source.precisionLabel, contains('源位深未知'));
        expect(_source(format: format, bits: 16).hiRes, isTrue);
      }
    });

    test('FLAC s32 只证明超过 16 位，TrueHD s32 仍不能证明源位深', () {
      var flac = _source(bits: null);
      expect(flac.minimumBits, greaterThan(16));
      expect(flac.hiRes, isTrue);
      expect(flac.precisionLabel, '>16 位（s32 解码）');
      var trueHd = _source(codec: 'truehd', bits: null);
      expect(trueHd.minimumBits, 0);
      expect(trueHd.hiRes, isFalse);
    });

    test('音源标识不受输出模式、失败、倍速和平台支持状态影响', () {
      var source = _source();
      var baseline = PlaybackAudioState(source: source);
      for (var mode in PlaybackAudioOutputMode.values) {
        for (var supported in [true, false]) {
          var state = PlaybackAudioState(
            source: source,
            outputMode: mode,
            supported: supported,
            rate: 2,
            failure: '设备不可用',
          );
          expect(state.isHiResSource, isTrue);
          expect(state.sourceStatus, baseline.sourceStatus);
          expect(state.sourceTooltip, baseline.sourceTooltip);
          expect(state.sourceTooltip, isNot(contains('点击')));
        }
      }
    });
  });

  group('独立音频输出状态', () {
    test('普通解析度音源也能使用独占输出', () {
      var state = _exclusive(
        source: _source(sampleRate: 48000, bits: 16, format: 's16'),
        output: _output(sampleRate: 48000),
      );
      expect(state.isHiResSource, isFalse);
      expect(state.active, isTrue);
      expect(state.status, '独占输出 · 播放器输出格式与音源一致');
    });

    test('共享格式转换仅显示差异，不作为设备故障恢复', () {
      var state = PlaybackAudioState(
        source: _source(),
        output: _output(sampleRate: 48000, exclusive: false),
      );
      expect(state.deviceMismatch, isNull);
      expect(state.outputMismatch, '输出未保持源采样率');
      expect(state.status, contains('共享输出'));
      expect(state.status, contains('输出未保持源采样率'));
      expect(PlaybackAudioRecovery().check(const Duration(seconds: 5), state), (
        retry: false,
        failure: null,
      ));
    });

    test('WASAPI 以有效位深校验，不能把 32 位容器当成 32 位精度', () {
      var state = _exclusive(
        source: _source(bits: 32),
        output: _output(devicePrecision: 24),
      );
      expect(state.active, isFalse);
      expect(state.deviceMismatch, '输出精度不足或无法确认');
      expect(_exclusive(output: _output()).active, isTrue);
    });

    test('接受 CoreAudio 独占后端，共享后端不能满足独占请求', () {
      var exclusive = _exclusive(
        output: _output(
          driver: 'coreaudio_exclusive',
          format: 'float',
          devicePrecision: null,
          exclusive: null,
        ),
      );
      expect(exclusive.active, isTrue);
      expect(exclusive.deviceMismatch, isNull);
      var shared = _exclusive(output: _output(driver: 'coreaudio'));
      expect(shared.deviceMismatch, '设备未进入独占输出');
    });

    test('失败状态使用当前请求的输出模式，不混入音源标识', () {
      for (var mode in PlaybackAudioOutputMode.values) {
        var state = PlaybackAudioState(
          source: _source(),
          outputMode: mode,
          failure: '设备不可用',
        );
        expect(state.status, '${mode.label}失败：设备不可用');
        expect(state.isHiResSource, isTrue);
      }
    });
  });

  group('输出恢复时限', () {
    test('重开设备先等待稳定，缺失输出最多等待三秒', () {
      var recovery = PlaybackAudioRecovery()..configured(Duration.zero);
      var state = _exclusive();
      for (var milliseconds in [0, 899, 900, 2999]) {
        expect(recovery.check(Duration(milliseconds: milliseconds), state), (
          retry: true,
          failure: null,
        ));
      }
      expect(recovery.check(const Duration(seconds: 3), state), (
        retry: false,
        failure: '等待输出设备参数',
      ));
    });

    test('WASAPI 格式确认超时后报告失败', () {
      var recovery = PlaybackAudioRecovery()..configured(Duration.zero);
      var state = _exclusive(output: _output(exclusive: null));
      expect(recovery.check(const Duration(seconds: 1), state), (
        retry: true,
        failure: null,
      ));
      expect(recovery.check(const Duration(seconds: 3), state), (
        retry: false,
        failure: '等待设备独占格式确认',
      ));
    });

    test('已确认的格式不匹配在稳定期后失败，倍速不掩盖设备故障', () {
      var recovery = PlaybackAudioRecovery()..configured(Duration.zero);
      var state = _exclusive(output: _output(sampleRate: 48000), rate: 2);
      expect(recovery.check(const Duration(milliseconds: 899), state), (
        retry: true,
        failure: null,
      ));
      expect(recovery.check(const Duration(milliseconds: 900), state), (
        retry: false,
        failure: '输出未保持源采样率',
      ));
    });

    test('输出恢复后再丢失设备，重新计算等待时限', () {
      var recovery = PlaybackAudioRecovery()..configured(Duration.zero);
      expect(
        recovery.check(
          const Duration(seconds: 1),
          _exclusive(output: _output(), rate: 2),
        ),
        (retry: false, failure: null),
      );
      var missing = _exclusive();
      expect(recovery.check(const Duration(seconds: 10), missing), (
        retry: true,
        failure: null,
      ));
      expect(recovery.check(const Duration(seconds: 13), missing), (
        retry: false,
        failure: '等待输出设备参数',
      ));
    });

    test('回到共享输出会清除恢复计时，下次独占重新等待稳定', () {
      var recovery = PlaybackAudioRecovery()..configured(Duration.zero);
      recovery.check(const Duration(seconds: 3), _exclusive());
      expect(
        recovery.check(const Duration(seconds: 4), const PlaybackAudioState()),
        (retry: false, failure: null),
      );
      expect(recovery.check(const Duration(seconds: 5), _exclusive()), (
        retry: true,
        failure: null,
      ));
    });
  });
}

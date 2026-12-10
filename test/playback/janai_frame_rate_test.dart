// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_janai_frame_rate.dart';

void main() {
  test('无推理上限时保留现有普通和倍速抽帧策略', () {
    expect(
      playbackJanaiFrameRate(sourceFramesPerSecond: 24, playbackRate: 1),
      isNull,
    );
    expect(
      playbackJanaiFrameRate(sourceFramesPerSecond: 24, playbackRate: 0.5),
      isNull,
    );
    for (var rate in [1.5, 2.0, 3.0]) {
      expect(
        playbackJanaiFrameRate(
          sourceFramesPerSecond: 24,
          playbackRate: rate,
        )!.framesPerSecond,
        24,
      );
    }
    expect(
      playbackJanaiFrameRate(
        sourceFramesPerSecond: 120,
        playbackRate: 2,
        displayFramesPerSecond: 144,
      )!.framesPerSecond,
      60,
    );
  });

  test('24 FPS 的 50 ms 和 90 ms 推理分别降至 12 和 8 FPS', () {
    for (var example in [(50.0, 12.0), (90.0, 8.0)]) {
      var playback = _Samples();
      expect(playback.step(example.$1), isFalse);
      expect(playback.step(example.$1), isFalse);
      expect(playback.step(example.$1), isTrue);
      expect(playback.target, example.$2);
      for (var i = 0; i < 10; i++) {
        expect(playback.step(example.$1), isFalse);
        expect(playback.target, example.$2);
      }
    }
  });

  test('单次慢帧和重复快照不积累两次新慢帧', () {
    var playback = _Samples();
    playback.step(50);
    playback.step(50);
    for (var i = 0; i < 2; i++) {
      expect(playback.step(50, fresh: false), isFalse);
    }
    expect(playback.target, 24);
    expect(playback.step(35), isFalse);
    for (var i = 0; i < 6; i++) {
      expect(playback.step(i.isEven ? 50 : 35), isFalse);
    }
    expect(playback.target, 24);
  });

  test('恢复需要八次好样本和额外裕量，每次只升一档', () {
    var playback = _Samples();
    for (var i = 0; i < 3; i++) {
      playback.step(90);
    }
    expect(playback.target, 8);
    for (var i = 0; i < 7; i++) {
      expect(playback.step(40), isFalse);
    }
    expect(playback.target, 8);
    expect(playback.step(40), isTrue);
    expect(playback.target, 12);
    for (var i = 0; i < 10; i++) {
      expect(playback.step(40), isFalse);
    }
    expect(playback.target, 12);
    for (var i = 0; i < 7; i++) {
      expect(playback.step(20), isFalse);
    }
    expect(playback.step(20), isTrue);
    expect(playback.target, 24);
    expect(playback.limit, isNull);
  });

  test('倍速以原基础目标降负载，保持源帧的整数分频', () {
    var playback = _Samples()..rate = 2;
    expect(playback.target, 24);
    for (var i = 0; i < 3; i++) {
      playback.step(50);
    }
    expect(playback.target, 16);
    var sampling = playback.sampling!;
    expect(sampling.inputFramesPerSecond, 8);
    expect(playback.source / sampling.inputFramesPerSecond!, 3);
    playback.rate = 1.5;
    expect(playback.target, 12);
    expect(playback.sampling!.inputFramesPerSecond, 8);
  });

  test('慢速无需抽帧时保留所有源帧，否则按慢速预算降档', () {
    var playback = _Samples()..rate = 0.5;
    for (var i = 0; i < 10; i++) {
      expect(playback.step(50), isFalse);
    }
    expect(playback.target, 12);
    expect(playback.sampling, isNull);
    expect(playback.step(90), isFalse);
    expect(playback.step(90), isTrue);
    expect(playback.target, 6);
    expect(playback.sampling!.inputFramesPerSecond, 12);
  });

  test('已知能力随倍速重算，恢复低速无需继续丢弃源帧', () {
    var playback = _Samples();
    for (var i = 0; i < 3; i++) {
      playback.step(50);
    }
    expect(playback.target, 12);
    playback.rate = 2;
    playback.controller.suspend();
    expect(playback.target, 16);
    playback.rate = 0.5;
    playback.controller.suspend();
    expect(playback.sampling, isNull);
    expect(playback.target, 12);
  });

  test('未知源帧率不推断推理频率，已知后等待新样本', () {
    var playback = _Samples()..source = 0;
    for (var i = 0; i < 4; i++) {
      expect(playback.step(90), isFalse);
    }
    expect(playback.limit, isNull);
    expect(playback.sampling, isNull);
    playback.rate = 2;
    expect(playback.sampling!.framesPerSecond, isNull);
    playback.source = 24;
    expect(playback.step(90), isFalse);
    expect(playback.step(90), isFalse);
    expect(playback.step(90), isTrue);
    expect(playback.target, 8);
  });

  test('暂停跳转和长采样间隔不沿用之前的慢帧证据', () {
    var playback = _Samples();
    playback.step(50);
    playback.step(50);
    playback.controller.suspend();
    expect(playback.step(50), isFalse);
    expect(playback.step(50), isFalse);
    playback.position = 100;
    expect(playback.step(50), isFalse);
    expect(playback.step(50), isFalse);
    expect(playback.step(50, seconds: 8), isFalse);
    expect(playback.step(50), isFalse);
    expect(playback.step(50), isTrue);
    expect(playback.target, 12);
    playback.controller.reset();
    expect(playback.limit, isNull);
  });

  test('最低四个 wall FPS 后继续超预算由现有降级保护处理', () {
    var playback = _Samples()..source = 24000 / 1001;
    for (var i = 0; i < 3; i++) {
      playback.step(500);
    }
    expect(playback.target, closeTo(playback.source / 5, 0.000001));
    expect(playback.target, greaterThanOrEqualTo(4));
    for (var i = 0; i < 5; i++) {
      expect(playback.step(500), isFalse);
    }
  });

  test('推理低于预算仍有渲染压力时继续降整数分频，直到最低档', () {
    var playback = _Samples()..source = 24000 / 1001;
    for (var i = 0; i < 3; i++) {
      playback.step(101.513);
    }
    expect(playback.target, closeTo(7.992, 0.001));
    expect(101.513, lessThan(1000 / playback.target));
    expect(playback.reduceForPlaybackPressure(), isTrue);
    expect(playback.target, closeTo(5.994, 0.001));
    expect(playback.reduceForPlaybackPressure(), isTrue);
    expect(playback.target, closeTo(4.795, 0.001));
    expect(playback.reduceForPlaybackPressure(), isFalse);
    expect(playback.target, closeTo(4.795, 0.001));
  });

  test('渲染压力和恢复期会清空耗时好样本，旧快照也不能延续升档计数', () {
    var playback = _Samples();
    for (var i = 0; i < 3; i++) {
      playback.step(90);
    }
    for (var i = 0; i < 7; i++) {
      expect(playback.step(40), isFalse);
    }
    expect(playback.step(40, fresh: false, allowRecovery: false), isFalse);
    expect(playback.target, 8);
    for (var i = 0; i < 7; i++) {
      expect(playback.step(40), isFalse);
    }
    expect(playback.target, 8);
    expect(playback.step(40), isTrue);
    expect(playback.target, 12);
  });
}

class _Samples {
  final controller = PlaybackJanaiAdaptiveFrameRate();
  double source = 24;
  double rate = 1;
  double position = 0;
  int _frame = 0;
  Duration _elapsed = Duration.zero;

  double? get limit =>
      controller.limitFor(sourceFramesPerSecond: source, playbackRate: rate);
  PlaybackJanaiFrameRate? get sampling => playbackJanaiFrameRate(
    sourceFramesPerSecond: source,
    playbackRate: rate,
    inferenceFramesPerSecondLimit: limit,
  );
  double get target => sampling?.framesPerSecond ?? source * rate;

  bool reduceForPlaybackPressure() => controller.reduceForPlaybackPressure(
    sourceFramesPerSecond: source,
    playbackRate: rate,
  );

  bool step(
    double milliseconds, {
    bool fresh = true,
    int seconds = 2,
    bool allowRecovery = true,
  }) {
    _elapsed += Duration(seconds: seconds);
    position += seconds * rate;
    if (fresh) _frame += 10;
    return controller.observe(
      frame: _frame,
      position: position,
      elapsed: _elapsed,
      sourceFramesPerSecond: source,
      playbackRate: rate,
      processingMilliseconds: milliseconds,
      allowRecovery: allowRecovery,
    );
  }
}

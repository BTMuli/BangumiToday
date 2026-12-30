// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_frame_drop_monitor.dart';

void main() {
  test('原生跳帧与异步替换独立累计，持续三窗触发降级', () {
    var monitor = PlaybackFrameDropMonitor();
    for (var i = 0; i <= 3; ++i) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: i * 120,
          position: i * 2,
          elapsed: Duration(seconds: 2 * i),
          render: PlaybackRenderDrops.parse('${10 + i},${20 + i}'),
        ),
        i == 3,
      );
    }
    expect(monitor.lastWindow!['deadline_skips'], 1);
    expect(monitor.lastWindow!['async_superseded'], 1);
    expect(monitor.lastWindow!['drop_fraction'], 2 / 120);
  });

  test('VO 与原生计数不叠加，缺失或重置后重新建立原生基线', () {
    var monitor = PlaybackFrameDropMonitor();
    var samples = ['1,4', '2,4', '2,5', '3,5', '-1,6', '50,60', '0,0'];
    for (var i = 0; i < samples.length; ++i) {
      expect(
        monitor.observe(
          dropped: i,
          frame: i * 100,
          position: i * 2,
          elapsed: Duration(seconds: 2 * i),
          render: PlaybackRenderDrops.parse(samples[i]),
        ),
        isFalse,
      );
      if (i > 0) expect(monitor.lastWindow!['drop_fraction'], 0.01);
    }
    expect(monitor.lastWindow!.containsKey('deadline_skips'), isFalse);
    expect(PlaybackRenderDrops.parse('1'), isNull);
    expect(PlaybackRenderDrops.parse('1,2,3'), isNull);
    expect(PlaybackRenderDrops.parse(null), isNull);
  });

  test('正常推理抽帧不触发降级，连续掉帧保留判定窗口', () {
    var monitor = PlaybackFrameDropMonitor();
    for (var i = 0; i <= 5; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 48 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
        ),
        isFalse,
      );
    }
    for (var i = 6; i <= 8; i++) {
      expect(
        monitor.observe(
          dropped: i - 5,
          frame: 48 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
        ),
        i == 8,
      );
    }
    expect(monitor.lastWindow, {
      'wall_seconds': 2.0,
      'inferred_frames': 48,
      'vo_drops': 1,
      'inferred_fps': 24.0,
      'expected_fps': 24.0,
      'drop_fraction': 1 / 48,
      'drop_threshold': 0.01,
      'minimum_fps': 5.0,
      'starved': false,
      'frame_budget_ms': 1000 / 24,
      'processing_ms': null,
      'processing_over_budget': false,
      'consecutive_bad_windows': 3,
      'required_bad_windows': 3,
    });
    monitor.reset();
    expect(monitor.lastWindow, isNull);
  });

  test('零输出仍触发保护，暂停样本间隙清空旧判定', () {
    var monitor = PlaybackFrameDropMonitor();
    for (var i = 0; i <= 3; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 0,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
        ),
        i == 3,
      );
    }
    expect(monitor.lastWindow!['starved'], isTrue);
    expect(
      monitor.observe(
        dropped: 0,
        frame: 0,
        position: 16,
        elapsed: const Duration(seconds: 16),
        expectedFramesPerSecond: 24,
      ),
      isFalse,
    );
    expect(monitor.lastWindow, isNull);
  });

  test('Core ML 持续超出帧预算时无需 VO 掉帧即可降级', () {
    var monitor = PlaybackFrameDropMonitor();
    for (var i = 0; i <= 3; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 27 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: 74,
        ),
        i == 3,
      );
    }
    expect(monitor.lastWindow!['starved'], isFalse);
    expect(monitor.lastWindow!['processing_over_budget'], isTrue);
    expect(monitor.lastWindow!['frame_budget_ms'], 1000 / 24);
  });

  test('单次慢帧及无效耗时不会积累持续超预算窗口', () {
    var monitor = PlaybackFrameDropMonitor();
    var times = [74.0, 74.0, 30.0, 74.0, 74.0, double.nan, 74.0, 74.0];
    for (var i = 0; i < times.length; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 27 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: times[i],
        ),
        isFalse,
      );
    }
  });

  test('恢复宽限及跳转清空旧的超预算窗口', () {
    var monitor = PlaybackFrameDropMonitor();
    for (var i = 0; i <= 2; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 27 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: 74,
        ),
        isFalse,
      );
    }
    monitor.restart(const Duration(seconds: 4));
    for (var i = 3; i <= 6; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 27 * i,
          position: 2 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: 74,
        ),
        isFalse,
      );
    }
    expect(monitor.lastWindow!['consecutive_bad_windows'], 2);
    expect(
      monitor.observe(
        dropped: 0,
        frame: 189,
        position: 100,
        elapsed: const Duration(seconds: 14),
        expectedFramesPerSecond: 24,
        processingMilliseconds: 74,
      ),
      isFalse,
    );
    for (var i = 1; i <= 3; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 189 + 27 * i,
          position: 100 + 2 * i,
          elapsed: Duration(seconds: 14 + 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: 74,
        ),
        i == 3,
      );
    }
  });

  test('处理预算遵循倍速抽帧后的目标帧率和慢速播放帧率', () {
    var monitor = PlaybackFrameDropMonitor();
    monitor.speed(2, Duration.zero);
    for (var i = 2; i <= 5; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 48 * i,
          position: 4 * i,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 24,
          processingMilliseconds: 35,
        ),
        isFalse,
      );
    }
    monitor.speed(0.5, const Duration(seconds: 10));
    for (var i = 7; i <= 10; i++) {
      expect(
        monitor.observe(
          dropped: 0,
          frame: 240 + 24 * (i - 5),
          position: 20 + i - 5,
          elapsed: Duration(seconds: 2 * i),
          expectedFramesPerSecond: 12,
          processingMilliseconds: 74,
        ),
        isFalse,
      );
    }
    expect(monitor.lastWindow!['frame_budget_ms'], 1000 / 12);
    expect(monitor.lastWindow!['processing_over_budget'], isFalse);
  });
}

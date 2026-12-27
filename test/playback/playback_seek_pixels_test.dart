// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/pages/playback/playback_seek_pixels.dart';

void main() {
  PlaybackSeekPixels pixels(
    int position, {
    int buffer = 0,
    int duration = 1440000,
    double width = 2400,
  }) => playbackSeekPixels(
    positionMs: position,
    durationMs: duration,
    bufferMs: buffer,
    widthPx: width,
  );

  test('24 分钟视频的 2400 像素轨道每 600 毫秒跨一个像素', () {
    var samples = {for (var ms = 0; ms < 600; ms++) pixels(ms)};
    expect(samples.single, (position: 0, buffer: 0));
    expect(pixels(600), (position: 1, buffer: 1));
    expect(pixels(1199), pixels(600));
    expect(pixels(1200), (position: 2, buffer: 2));
  });

  test('缓冲边界单独更新，落后于进度的缓冲不触发刷新', () {
    expect(pixels(1200, buffer: 1199), pixels(1200));
    expect(pixels(1200, buffer: 1799), pixels(1200));
    expect(pixels(1200, buffer: 1800), (position: 2, buffer: 3));
    expect(pixels(1200, buffer: 1800), pixels(1200, buffer: 2300));
    expect(pixels(1200, buffer: 1800), isNot(pixels(1200, buffer: 2400)));
  });

  test('跳转、时长和物理宽度变化直接按新坐标计算', () {
    expect(pixels(720000).position, 1200);
    expect(pixels(360000).position, 600);
    expect(pixels(360000, duration: 720000).position, 1200);
    expect(pixels(360000, width: 1600).position, 400);
    expect(pixels(360000, width: 1600 * 1.5).position, 600);
  });

  test('未就绪和越界的进度与缓冲安全限制在轨道内', () {
    expect(pixels(1234, duration: 0), (position: 0, buffer: 0));
    expect(pixels(1234, width: 0), (position: 0, buffer: 0));
    expect(pixels(-10, buffer: 1500000), (position: 0, buffer: 2400));
    expect(pixels(1500000), (position: 2400, buffer: 2400));
  });
}

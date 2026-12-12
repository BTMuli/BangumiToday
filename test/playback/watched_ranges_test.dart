// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_watched_ranges.dart';

void main() {
  late PlaybackWatchedRanges watched;
  setUp(() => watched = PlaybackWatchedRanges());

  void play(int from, int to) {
    watched.sample(from, rate: 1);
    for (var time = from + 100; time <= to; time += 100) {
      watched.sample(time, rate: 1);
    }
  }

  test('上次播到三分钟，历史进度与本次播放、缓冲分开显示', () {
    watched.reset(historyEndMs: 180000);
    expect(watched.contains(60000), isFalse);
    expect(watched.segmentAt(0, buffered: false), PlaybackSegment.history);
    expect(watched.segmentAt(180000, buffered: true), PlaybackSegment.history);
    expect(watched.segmentAt(180001, buffered: true), PlaybackSegment.buffered);

    play(180000, 181000);
    watched.interrupt();
    play(600000, 601000);
    expect(watched.historyEndMs, 180000);
    expect(watched.segmentAt(180500, buffered: false), PlaybackSegment.watched);
    expect(
      watched.segmentAt(300000, buffered: false),
      PlaybackSegment.unplayed,
    );
  });

  test('回看只覆盖历史进度中实际播过的部分，换集时清空历史底色', () {
    watched.reset(historyEndMs: 180000);
    play(60000, 61000);
    expect(watched.segmentAt(59000, buffered: false), PlaybackSegment.history);
    expect(watched.segmentAt(60500, buffered: true), PlaybackSegment.watched);
    expect(watched.segmentAt(62000, buffered: true), PlaybackSegment.history);
    watched.reset();
    expect(watched.historyEndMs, 0);
    expect(watched.segmentAt(0, buffered: false), PlaybackSegment.unplayed);
    expect(watched.segmentAt(60500, buffered: false), PlaybackSegment.unplayed);
  });

  test('续播和跳转只记录实际连续播放的区间', () {
    play(119000, 120000);
    watched.interrupt();
    play(600000, 601000);
    expect(watched.contains(0), isFalse);
    expect(watched.contains(120000), isTrue);
    expect(watched.contains(300000), isFalse);
    expect(watched.contains(600500), isTrue);
    expect(watched.contains(601100), isFalse);
  });

  test('短距离跳转和暂停时定位都不填补空白', () {
    play(0, 500);
    watched.interrupt();
    watched.sample(700, rate: 1);
    expect(watched.contains(700), isFalse);
    watched.interrupt();
    play(900, 1200);
    expect(watched.contains(600), isFalse);
    expect(watched.contains(800), isFalse);
  });

  test('绘制时只合并不足 250 毫秒的间隙，保留原始记录', () {
    play(0, 500);
    watched.interrupt();
    play(550, 850);
    watched.interrupt();
    play(1099, 1299);
    watched.interrupt();
    play(1549, 1849);

    expect(watched.displayRanges, [
      (start: 0, end: 1299),
      (start: 1549, end: 1849),
    ]);
    expect(watched.segmentAt(525, buffered: false), PlaybackSegment.unplayed);
    expect(watched.ranges, hasLength(4));
  });

  test('回看保留后面的播放区间，补看后合并重叠区间', () {
    play(1200, 1600);
    play(0, 400);
    watched.interrupt();
    play(700, 900);
    expect(watched.ranges, [
      (start: 0, end: 400),
      (start: 700, end: 900),
      (start: 1200, end: 1600),
    ]);
    play(200, 1400);
    expect(watched.ranges, [(start: 0, end: 1600)]);
  });

  test('按倍速识别连续播放，原生位置突变和换集不继承进度', () {
    watched.sample(0, rate: 2);
    watched.sample(1500, rate: 2);
    watched.sample(10000, rate: 2);
    expect(watched.contains(1200), isTrue);
    expect(watched.contains(5000), isFalse);
    watched.reset();
    watched.sample(10100, rate: 1);
    expect(watched.ranges, isEmpty);
  });
}

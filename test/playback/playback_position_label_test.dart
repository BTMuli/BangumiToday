// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/pages/playback/playback_position_label.dart';

void main() {
  test('同一秒内的高频进度与时长更新不改变时间标签', () {
    var labels = {
      for (var ms = 0; ms < 1000; ms++)
        playbackPositionLabel(
          Duration(seconds: 32, milliseconds: ms),
          Duration(minutes: 24, milliseconds: ms),
        ),
    };
    expect(labels.single.text, '00:32 / 24:00');
  });

  test('跨秒、倍速跳跃、向后定位和时长变化立即更新标签', () {
    PlaybackPositionLabel label(int ms, {int minutes = 24}) =>
        playbackPositionLabel(
          Duration(milliseconds: ms),
          Duration(minutes: minutes),
        );

    expect(label(999), isNot(label(1000)));
    expect(label(75600).text, '01:15 / 24:00');
    expect(label(1200).text, '00:01 / 24:00');
    expect(label(1200, minutes: 25), isNot(label(1200)));
    expect(label(1200, minutes: 0).text, '00:01 / 00:00');
  });

  test('长视频两侧保留相同的时分秒与天数位数', () {
    var position = const Duration(minutes: 1, seconds: 2);
    expect(
      playbackPositionLabel(position, const Duration(hours: 1)).text,
      '00:01:02 / 01:00:00',
    );
    expect(
      playbackPositionLabel(position, const Duration(days: 1)).text,
      '000:00:01:02 / 001:00:00:00',
    );
  });
}

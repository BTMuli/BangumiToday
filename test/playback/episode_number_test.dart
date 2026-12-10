// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/utils/episode_num_extractor.dart';
import 'package:bangumi_today/core/utils/playback_episode_number.dart';

void main() {
  group('编码参数与集数范围', () {
    for (var codec in [
      'x265-10Bit',
      'x264-8bit',
      'H.265-10Bit',
      'HEVC-10bit',
    ]) {
      test('$codec 不会被误判为合集', () {
        var number = PlaybackEpisodeNumber.fromPath(
          '[Moozzi2] Val x Love - 01 (BD 1920x1080 $codec FLACx2).mkv',
        );
        expect(number?.number, 1);
      });
    }
    for (var range in [
      '01-02',
      '01+02',
      '01~02',
      '01～02',
      '01至02',
      '01-02.5',
    ]) {
      test('真实集数范围 $range 仍需手动选择', () {
        expect(PlaybackEpisodeNumber.parse('Show - $range'), isNull);
      });
    }
  });

  group('显式特别篇编号', () {
    for (var (file, expected) in [
      ('Show SP01.mkv', 1.0),
      ('Show [SP 01v2] [1080p].mkv', 1.0),
      ('Show.SP.01.1080p.mkv', 1.0),
      ('Show SP13.5.mkv', 13.5),
      ('Show.SP13.5v2.1080p.mkv', 13.5),
      ('D:\\Anime\\Show SP02.mkv', 2.0),
      ('[Group] takt op.Destiny SP03 [1080p].mkv', 3.0),
    ]) {
      test('仅提取明确的特别篇编号：$file', () {
        var number = extractPlaybackSpecialNumber(file);

        expect(number?.kind, EpisodeNumberKind.single);
        expect(number?.number, expected);
        expect(number?.evidence, contains(RegExp('SP', caseSensitive: false)));
      });
    }

    for (var file in [
      'Show - 01.mkv',
      'Show SP.mkv',
      'Show SP00.mkv',
      'Show SP01-SP02.mkv',
      'Show SP01-02.mkv',
      'Show SP01 [BATCH].mkv',
      'Show SP01 - 02.mkv',
      'Show SP01 [02].mkv',
      'Show SP01 SP02.mkv',
      'Show SP01 [OP].mkv',
      'Show SP01 [ED01].mkv',
      'Show SP01 [PV].mkv',
      'Show SP01 [特典].mkv',
      'Extras/Show SP01.mkv',
      '特典\\Show SP01.mkv',
    ]) {
      test('不从特典、合集或冲突证据推断特别篇：$file', () {
        expect(extractPlaybackSpecialNumber(file), isNull);
      });
    }

    test('原通用解析器继续保守处理整数SP与小数回顾篇', () {
      expect(isPlaybackExtra('Show SP01.mkv'), isTrue);
      expect(
        extractEpisodeNumber('Show SP01.mkv').kind,
        EpisodeNumberKind.special,
      );
      expect(isPlaybackExtra('Show SP13.5.mkv'), isFalse);
      expect(extractEpisodeNumber('Show SP13.5.mkv').number, 13.5);
    });
  });

  group('标题缩写与片头片尾标记的上下文', () {
    for (var file in [
      '[Group] Prelude op.Afterlife - 03 [1080p].mkv',
      '[Group] Another ed.World [03] [1080p].mkv',
      'ANOTHER OP.WORLD - 03 [1080p].mkv',
      'Another ed.World S02E03 [1080p].mkv',
      'Another op.World 2x03 [1080p].mkv',
      'Another op.World Episode 03 [1080p].mkv',
      'Another ed.World 第03话 [1080p].mkv',
      'Another op.World of Music - 03 [1080p].mkv',
      '序曲 op.World - 03 [1080p].mkv',
    ]) {
      test('标题中的连写缩写不会阻止第03集匹配：$file', () {
        var number = extractEpisodeNumber(file);

        expect(isPlaybackExtra(file), isFalse);
        expect(number.kind, EpisodeNumberKind.single);
        expect(number.number, 3);
        expect(PlaybackEpisodeNumber.fromPath(file)?.number, 3);
      });
    }

    for (var file in [
      'Another OP - 03.mkv',
      'Another ed - 03.mkv',
      'Another OP01.Theme - 03.mkv',
      'Another NCOP.Theme - 03.mkv',
      'Another NCED02.Theme - 03.mkv',
      'Another [OP.Theme] - 03.mkv',
      'Another 【ED.Theme】 - 03.mkv',
      'Another (OP.Theme) - 03.mkv',
      '[Another OP.Theme] - 03.mkv',
      'Another - OP.Theme - 03.mkv',
      'Another.OP.Theme - 03.mkv',
      'OP.Theme - 03.mkv',
      'Another - 03 OP.Theme.mkv',
      'Another OP.WEB-DL - 03.mkv',
      'Another ED.WebRip - 03.mkv',
      'Another OP.BDRip - 03.mkv',
      'Another OP.HEVC - 03.mkv',
      'Another ED.AAC - 03.mkv',
      'Another OP.1080p - 03.mkv',
      'Another op.World.mkv',
      'Another op.World 03.mkv',
      'Another op.World [1080].mkv',
      'Another op.World [2026].mkv',
      'Another op.World [00].mkv',
      'Another op.World - 03 [OP].mkv',
      'Another ed.World - 03 [NCED].mkv',
      'Extras/Another op.World - 03.mkv',
    ]) {
      test('真实标记及证据不足的文件继续排除：$file', () {
        expect(isPlaybackExtra(file), isTrue);
        expect(extractEpisodeNumber(file).kind, EpisodeNumberKind.special);
        expect(PlaybackEpisodeNumber.fromPath(file), isNull);
      });
    }
  });
}

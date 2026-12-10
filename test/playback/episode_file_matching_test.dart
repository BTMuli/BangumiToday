// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/episode_mark_service.dart';
import 'package:bangumi_today/core/utils/episode_num_extractor.dart';
import 'package:bangumi_today/core/utils/playback_episode_files.dart';
import 'package:bangumi_today/core/utils/playback_episode_match.dart';
import 'package:bangumi_today/core/utils/playback_episode_number.dart';
import 'package:bangumi_today/domain/repositories/episode_mark_gateway.dart';
import 'package:bangumi_today/models/playback/playback_episode_link.dart';
import 'package:bangumi_today/models/playback/playback_episode_rule.dart';
import 'package:bangumi_today/models/playback/playback_item.dart';

const _demiFile =
    '[Lilith-Raws] Demi-chan wa Kataritai - '
    '13 [Baha][WEB-DL][1080p][AVC AAC][CHT][MKV].mkv';
const _taktTitle =
    '[Nekomoe kissaten&LoliHouse] takt op.Destiny - '
    '03 [WebRip 1080p HEVC-10bit AAC]';
const _special = EpisodeMarkEpisode(
  id: 1013,
  type: 1,
  sort: 13,
  withinSubject: 1,
  name: '亚人酱的暑假',
);

EpisodeMarkEpisode _main(int number, {double? sort}) => EpisodeMarkEpisode(
  id: 100 + number,
  type: 0,
  sort: sort ?? number.toDouble(),
  withinSubject: number.toDouble(),
  name: 'episode $number',
);

PlaybackItem _item(String name) =>
    PlaybackItem(filePath: 'D:/Anime/$name', title: name, subject: 42);

void main() {
  late List<EpisodeMarkEpisode> chapters;

  setUp(() {
    chapters = [for (var number = 1; number <= 12; number++) _main(number)];
    chapters.add(_special);
  });

  test('takt op.Destiny 标题中的 op 不会阻止第03集匹配', () {
    for (var file in [
      _taktTitle,
      '$_taktTitle.mkv',
      'D:/Anime/$_taktTitle.mp4',
      'D:\\Anime\\$_taktTitle.mkv',
      '${_taktTitle.toUpperCase()}.mkv',
    ]) {
      var evidence = extractEpisodeNumber(file);

      expect(isPlaybackExtra(file), isFalse, reason: file);
      expect(evidence.kind, EpisodeNumberKind.single, reason: file);
      expect(evidence.number, 3, reason: file);
      expect(PlaybackEpisodeNumber.fromPath(file)?.number, 3, reason: file);
      expect(
        EpisodeMarkService.matchingEpisode(_item(file), chapters)?.id,
        103,
        reason: file,
      );
    }
  });

  test('takt op.Destiny 的真实特典标记和特典目录仍被排除', () {
    for (var file in [
      for (var marker in [
        'OP',
        'OP01',
        'NCOP',
        'ED',
        'NCED02',
        'SP',
        'OVA',
      ]) ...[
        '$_taktTitle [$marker].mkv',
        '${_taktTitle.replaceFirst(' - 03 ', '.$marker.03.1080p ')}.mkv',
      ],
      for (var directory in ['OP', 'NCOP', 'ED', 'NCED', 'Extras', '特典'])
        '$directory/$_taktTitle.mkv',
      'Extras\\$_taktTitle.mkv',
    ]) {
      expect(isPlaybackExtra(file), isTrue, reason: file);
      expect(
        extractEpisodeNumber(file).kind,
        EpisodeNumberKind.special,
        reason: file,
      );
      expect(PlaybackEpisodeNumber.fromPath(file), isNull, reason: file);
      expect(
        EpisodeMarkService.matchingEpisode(_item(file), chapters),
        isNull,
        reason: file,
      );
    }
  });

  test('山田君第01話撞号时优先本篇，SP01 只匹配特别篇', () {
    const sp = EpisodeMarkEpisode(id: 901, type: 1, sort: 1, name: 'SP1');
    var yamada = [_main(1), _main(2), sp];
    const prefix = '[Snow-Raws] 山田くんと7人の魔女';
    const suffix = '(BD 1920x1080 HEVC-YUV420P10 FLAC).mkv';
    var first = _item('$prefix 第01話 $suffix');
    var second = _item('$prefix 第02話 $suffix');
    var special = _item('$prefix SP01 $suffix');

    expect(extractEpisodeNumber(first.filePath).explicitEpisode, isTrue);
    expect(EpisodeMarkService.matchingEpisode(first, yamada)?.id, 101);
    expect(EpisodeMarkService.matchingEpisode(second, yamada)?.id, 102);
    expect(EpisodeMarkService.matchingEpisode(special, yamada)?.id, sp.id);
    expect(matchPlaybackEpisode(special, [_main(1)]).chapter, isNull);
    expect(
      matchPlaybackEpisode(_item('Show 第13話.mkv'), chapters).chapter?.id,
      _special.id,
    );

    for (var name in ['01.mkv', 'Show - 01.mkv', 'Show [01].mkv']) {
      var evidence = extractEpisodeNumber(name);
      expect(evidence.number, 1);
      expect(evidence.explicitEpisode, isFalse);
      var match = matchPlaybackEpisode(_item(name), yamada);
      expect(match.chapter, isNull);
      expect(match.reason, contains('同时对应本篇和特别篇'));
      expect(match.allowsFilenameFallback, isFalse);
    }

    var duplicate = EpisodeMarkEpisode(
      id: 999,
      type: 0,
      sort: 3,
      withinSubject: 1,
      name: '另一个正篇候选',
    );
    expect(matchPlaybackEpisode(first, [...yamada, duplicate]).chapter, isNull);
    expect(
      nextPlaybackEpisodeIndex(
        items: [first, special, second],
        currentIndex: 0,
        episodes: yamada,
        manualLinks: const {},
      ),
      2,
    );
  });

  test('手动关联覆盖规则，规则只作用于命中的文件且失败不回退', () {
    const sp = EpisodeMarkEpisode(id: 901, type: 1, sort: 0, name: 'SP0');
    var yamada = [_main(1), sp];
    var item = _item('Show OAD01.mkv');
    var rule = PlaybackEpisodeRule(
      id: 'oad',
      subject: 42,
      pattern: r'^Show OAD(\d+)$',
      offset: -1,
      type: 1,
      exampleFile: item.filePath,
    );
    var rules = [rule];
    var automatic = matchPlaybackEpisode(item, yamada, rules: rules);
    expect(automatic.source, PlaybackEpisodeMatchSource.rule);
    expect(automatic.chapter?.id, sp.id);

    var manual = PlaybackEpisodeLink(
      filePath: item.filePath,
      subject: 42,
      episode: 101,
    );
    var fixed = matchPlaybackEpisode(
      item,
      yamada,
      manualLink: manual,
      rules: rules,
    );
    expect(fixed.chapter?.id, 101);
    expect(fixed.source, PlaybackEpisodeMatchSource.manual);

    var stale = matchPlaybackEpisode(
      item,
      [sp],
      manualLink: manual,
      rules: rules,
    );
    expect(stale.chapter, isNull);
    expect(stale.reason, contains('手动关联的章节已不存在'));
    var missing = matchPlaybackEpisode(item, [_main(1)], rules: rules);
    expect(missing.chapter, isNull);
    expect(missing.reason, contains('已命中规则，但目标章节不存在'));
    expect(missing.allowsFilenameFallback, isFalse);

    var conflictingRule = PlaybackEpisodeRule(
      id: 'conflict',
      subject: 42,
      pattern: rule.pattern,
      offset: 0,
      type: 0,
      exampleFile: item.filePath,
    );
    var conflict = matchPlaybackEpisode(
      item,
      yamada,
      rules: [rule, conflictingRule],
    );
    expect(conflict.chapter, isNull);
    expect(conflict.reason, contains('多条规则映射到不同章节'));

    var another = matchPlaybackEpisode(
      _item('Show 第01話.mkv'),
      yamada,
      rules: rules,
    );
    expect(another.chapter?.id, 101);
    expect(another.source, PlaybackEpisodeMatchSource.filename);
    expect(matchPlaybackEpisode(item, yamada).chapter, isNull);
  });

  test('亚人酱第13集按播出编号自动匹配特别篇', () {
    expect(
      EpisodeMarkService.matchingEpisode(_item(_demiFile), chapters)?.id,
      _special.id,
    );
  });

  test('显式SP编号仅匹配特别篇，不与同编号正篇混淆', () {
    chapters.add(_main(13));
    for (var name in ['Show SP13.mkv', 'Show [SP 13v2] [1080p].mkv']) {
      expect(
        EpisodeMarkService.matchingEpisode(_item(name), chapters)?.id,
        _special.id,
        reason: name,
      );
      expect(
        EpisodeMarkService.matchingEpisode(_item(name), [_main(13)]),
        isNull,
        reason: name,
      );
    }
  });

  test('显式小数SP编号同样只使用特别篇类型', () {
    const special = EpisodeMarkEpisode(
      id: 999,
      type: 1,
      sort: 12.5,
      name: '回顾篇',
    );
    var item = _item('Show SP12.5.mkv');
    var main = _main(13, sort: 12.5);

    expect(
      EpisodeMarkService.matchingEpisode(item, [main, special])?.id,
      special.id,
    );
    expect(EpisodeMarkService.matchingEpisode(item, [main]), isNull);
  });

  test('显式SP仍要求完整章节和唯一的特别篇播出编号', () {
    var item = _item('Show SP13.mkv');
    expect(
      EpisodeMarkService.matchingEpisode(item, chapters, complete: false),
      isNull,
    );
    expect(
      EpisodeMarkService.matchingEpisode(item, [
        ...chapters,
        const EpisodeMarkEpisode(id: 999, type: 1, sort: 13, name: '重复编号'),
      ]),
      isNull,
    );
    // 特别篇的条目内ep=1并不表示其播出编号为1。
    expect(
      EpisodeMarkService.matchingEpisode(_item('Show SP01.mkv'), chapters),
      isNull,
    );
  });

  test('同目录的12集正篇和第13集特别篇都能自动关联', () {
    var files = [
      for (var number = 1; number <= 13; number++)
        _item(_demiFile.replaceFirst(' - 13 ', ' - $number ')),
    ];
    var matched = resolvePlaybackEpisodeFiles(
      subject: 42,
      files: files.map((file) => file.filePath),
      episodes: chapters,
      manualLinks: const {},
    );

    expect(matched.length, 13);
    for (var number = 1; number <= 13; number++) {
      expect(
        matched[files[number - 1].key]?.episode,
        number == 13 ? _special.id : 100 + number,
      );
    }
  });

  test('特别篇条目内编号不会与正篇第1集冲突', () {
    expect(
      EpisodeMarkService.matchingEpisode(
        _item('Demi-chan wa Kataritai - 01.mkv'),
        chapters,
      )?.id,
      101,
    );
    expect(
      EpisodeMarkService.matchingEpisode(
        _item('Demi-chan wa Kataritai - 01.mkv'),
        [_special],
      ),
      isNull,
    );
  });

  for (var sort in [13.0, 25.0]) {
    test('特别篇编号与正篇${sort == 13 ? '播出' : '条目内'}编号冲突时不匹配', () {
      chapters.add(_main(13, sort: sort));

      expect(
        EpisodeMarkService.matchingEpisode(_item(_demiFile), chapters),
        isNull,
      );
    });
  }

  test('多个特别篇具有相同播出编号时不匹配', () {
    chapters.add(
      const EpisodeMarkEpisode(id: 999, type: 1, sort: 13, name: '另一个特别篇'),
    );

    expect(
      EpisodeMarkService.matchingEpisode(_item(_demiFile), chapters),
      isNull,
    );
  });

  test('章节列表不完整时不推断特别篇，已有正篇观察仍可使用', () {
    expect(
      EpisodeMarkService.matchingEpisode(_item(_demiFile), [
        _special,
      ], complete: false),
      isNull,
    );
    expect(
      EpisodeMarkService.matchingEpisode(
        _item('Demi-chan wa Kataritai - 01.mkv'),
        [_main(1)],
        complete: false,
      )?.id,
      101,
    );
  });

  test('明确的季集编号继续优先使用正篇条目内编号', () {
    expect(
      EpisodeMarkService.matchingEpisode(_item('Show.S02E13.mkv'), [
        _main(13, sort: 25),
        _special,
      ])?.id,
      113,
    );
  });

  test('相同编号的OP、ED等章节不参与普通集数匹配', () {
    for (var type in [2, 3, 4, 5, 6]) {
      expect(
        EpisodeMarkService.matchingEpisode(_item(_demiFile), [
          EpisodeMarkEpisode(id: 999, type: type, sort: 13, name: 'extra'),
        ]),
        isNull,
      );
    }
  });

  test('特典、合集和无编号文件不因特别篇编号而自动关联', () {
    for (var name in [
      'Demi-chan wa Kataritai SP.mkv',
      'Demi-chan wa Kataritai SP13 [OP].mkv',
      'Demi-chan wa Kataritai NCOP - 13.mkv',
      'Extras/Demi-chan wa Kataritai - 13.mkv',
      'Demi-chan wa Kataritai - 01-13.mkv',
      'Demi-chan wa Kataritai.mkv',
    ]) {
      expect(
        EpisodeMarkService.matchingEpisode(_item(name), [_special]),
        isNull,
        reason: name,
      );
    }
  });

  test('手动修正、排除及其他条目关联优先于特别篇自动匹配', () {
    var item = _item(_demiFile);
    for (var (subject, episode) in [(42, 101), (42, null), (99, 113)]) {
      var matched = resolvePlaybackEpisodeFiles(
        subject: 42,
        files: [item.filePath],
        episodes: chapters,
        manualLinks: {
          item.key: PlaybackEpisodeLink(
            filePath: item.filePath,
            subject: subject,
            episode: episode,
          ),
        },
      );

      expect(matched[item.key]?.episode, subject == 42 ? episode : null);
    }
  });
}

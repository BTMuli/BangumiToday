// Dart imports:
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/services/playback_subtitle_files.dart';
import 'package:bangumi_today/core/services/playback_window_data_host.dart';
import 'package:bangumi_today/core/services/playback_window_protocol.dart';
import 'package:bangumi_today/core/utils/playback_paths.dart';
import 'package:bangumi_today/data/repositories/playback_library_impl.dart';
import 'package:bangumi_today/data/repositories/playback_window_remote.dart';
import 'package:bangumi_today/domain/repositories/episode_mark_gateway.dart';
import 'package:bangumi_today/domain/repositories/playback_cover.dart';
import 'package:bangumi_today/domain/repositories/playback_episode_links.dart';
import 'package:bangumi_today/domain/repositories/playback_history.dart';
import 'package:bangumi_today/domain/repositories/playback_library.dart';
import 'package:bangumi_today/domain/repositories/playback_settings.dart';
import 'package:bangumi_today/domain/repositories/playback_subjects.dart';
import 'package:bangumi_today/models/playback/playback_episode_link.dart';
import 'package:bangumi_today/models/playback/playback_episode_rule.dart';
import 'package:bangumi_today/models/playback/playback_item.dart';
import 'package:bangumi_today/models/playback/playback_subtitle.dart';
import 'package:bangumi_today/models/playback/playback_track_links.dart';

PlaybackItem _video(String name) =>
    PlaybackItem(filePath: path.absolute('videos/$name'), title: name);

class _Settings extends PlaybackSettingsStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key] ?? '';

  @override
  Future<void> write(String key, String value) async => values[key] = value;
}

class _UnusedPlaybackData extends Fake
    implements
        PlaybackLibrary,
        PlaybackHistoryStore,
        PlaybackSubjectResolver,
        PlaybackCoverResolver {}

class _Links extends Fake implements PlaybackEpisodeLinks {
  final values = <String, PlaybackEpisodeLink>{};
  final rules = <PlaybackEpisodeRule>[];

  @override
  Future<Map<String, PlaybackEpisodeLink>> readAll() async => Map.of(values);

  @override
  Future<List<PlaybackEpisodeRule>> readRules() async => List.of(rules);
}

RemotePlaybackSettings _remoteSettings(PlaybackSettingsStore settings) =>
    RemotePlaybackSettings(_remoteCall(settings));

PlaybackWindowCall _remoteCall(
  PlaybackSettingsStore settings, {
  PlaybackLibrary? library,
}) {
  const identity = PlaybackWindowIdentity('subtitle-settings-test');
  const codec = StandardMessageCodec();
  var unused = _UnusedPlaybackData();
  var host = PlaybackWindowDataHost(
    identity: identity,
    library: library ?? unused,
    history: unused,
    settings: settings,
    subjects: unused,
    cover: unused,
    onCoverResolved: () {},
    onHistoryChanged: () {},
  );
  addTearDown(host.close);
  var sequence = 0;
  return (method, body) async {
    var request = codec.decodeMessage(
      codec.encodeMessage(identity.request(++sequence, body)),
    );
    var reply = await host.handle(method, request);
    return codec.decodeMessage(codec.encodeMessage(reply));
  };
}

void main() {
  test('拖入字幕文件和目录时保留中文、空格及方括号', () {
    var file = path.absolute('[字幕组] 第 01 集.ASS');
    var directory = path.absolute('繁体 字幕');
    var uris = [
      Uri.https('example.com', '01.ass'),
      Uri.file(file),
      Uri.directory(directory),
      Uri.file(file).replace(query: 'invalid=1'),
    ];
    expect(PlaybackPaths.droppedLocalPaths(uris), [file, directory]);
  });

  test('只接受支持的字幕扩展名，忽略无扩展名文件', () {
    expect(PlaybackSubtitleFiles.isSubtitle('readme'), isFalse);
    expect(PlaybackSubtitleFiles.isSubtitle('fonts/font.ttf'), isFalse);
    expect(PlaybackSubtitleFiles.isSubtitle('episode.ASS'), isTrue);
    expect(PlaybackSubtitleFiles.isSubtitle('episode.srt'), isTrue);
  });

  test('整季同名字幕按集关联，保留每集全部语言', () {
    var first = _video('[Group] Show - 01 [1080p].mkv');
    var second = _video('[Group] Show - 02 [1080p].mkv');
    var files = [
      'subs/[Group] Show - 01 [1080p].chs.ass',
      'subs/[Group] Show - 01 [1080p].cht.ass',
      'subs/[Group] Show - 02 [1080p].zh-Hans.srt',
    ];
    var result = PlaybackSubtitleFiles.match(files, [first, second]);
    expect(result.matches[first.key], files.take(2));
    expect(result.matches[second.key], [files.last]);
    expect(result.matchedFiles, 3);
    expect(result.unmatchedFiles, 0);
  });

  test('字幕组和画质不同仍可按片名及集数匹配', () {
    var video = _video('[Group A] Show - 02 [1080p].mkv');
    var file = 'subs/[Group B] Show [02] [720p].简日.ass';
    var result = PlaybackSubtitleFiles.match([file], [video]);
    expect(result.matches[video.key], [file]);
  });

  test('纯集数和中文集数字幕支持多个剧集', () {
    var first = _video('Show - 01.mkv');
    var second = _video('Show - 02.mkv');
    var files = ['subs/01.chs.ass', 'subs/第02集.繁体.ass'];
    var result = PlaybackSubtitleFiles.match(files, [first, second]);
    expect(result.matches[first.key], [files.first]);
    expect(result.matches[second.key], [files.last]);
  });

  test('ANK 罗马字字幕默认按集数匹配 Snow 日文视频的全部 12 集', () {
    var videos = <PlaybackItem>[];
    var files = <String>[];
    for (var episode = 1; episode <= 12; episode++) {
      var number = episode.toString().padLeft(2, '0');
      videos.add(
        _video(
          '[Snow-Raws] ましろ色シンフォニー -The color of lovers- '
          '第$number話 (BD 1920x1080 HEVC-YUV420P10 FLAC).mkv',
        ),
      );
      files.add(
        'subs/[ANK-Raws] Mashiroiro Symphony - $number '
        '(BDrip 1920x1080 x264 FLAC Hi10P).SC-OL.ass',
      );
    }
    expect(
      PlaybackSubtitleFiles.match(files, videos, matchByEpisode: false).matches,
      isEmpty,
    );
    var result = PlaybackSubtitleFiles.match(files, videos.reversed.toList());
    for (var index = 0; index < videos.length; index++) {
      expect(result.matches[videos[index].key], [files[index]]);
    }
    expect(result.matchedFiles, 12);
    expect(result.unmatchedFiles, 0);
  });

  test('日志中的战×恋 x265-10Bit 视频匹配 MMSUB 全部 12 集字幕', () {
    var videos = <PlaybackItem>[];
    var files = <String>[];
    for (var episode = 1; episode <= 12; episode++) {
      var number = episode.toString().padLeft(2, '0');
      var end = episode == 12 ? ' END' : '';
      videos.add(
        _video(
          '[Moozzi2] Val x Love - $number$end '
          '(BD 1920x1080 x265-10Bit FLACx2).mkv',
        ),
      );
      files.add(
        'subs/[MMSUB] Val x Love - $number '
        '[WebRip 1080p AVC-8bit AAC ASSx2].SC.ass',
      );
    }
    var result = PlaybackSubtitleFiles.match(files, videos.reversed.toList());
    for (var index = 0; index < videos.length; index++) {
      expect(result.matches[videos[index].key], [files[index]]);
    }
    expect(result.unmatchedPaths, isEmpty);
  });

  test('日志中的鹡鸰女神支持 DmzJ 与 HKG 简繁字幕', () {
    var video = _video(
      '[VCB-Studio] Sekirei - Pure Engagement '
      '[02][Ma10p_1080p][x265_flac].mkv',
    );
    var files = [
      'subs/[DmzJ][Sekirei_～Pure Engagement～][02]'
          '[x264_AAC][BDrip][FULL-HD][1582CEAE].ass',
      'subs/[Sekirei_Pure_Engagement][02][BDRIP][720P].HKG-sc.ass',
      'subs/[Sekirei_Pure_Engagement][02][BDRIP][720P].HKG-tc.ass',
    ];
    expect(PlaybackSubtitleFiles.match(files, [video]).matches, {
      video.key: files,
    });
  });

  test('按集数导入仍跳过重复集号、季数冲突、范围和特典', () {
    var videos = [
      _video('作品 第01話.mkv'),
      _video('其他作品 第01話.mkv'),
      _video('作品 S02E02.mkv'),
      _video('作品 NCOP01.mkv'),
    ];
    var files = [
      'subs/Show - 01.chs.ass',
      'subs/Show S01E02.chs.ass',
      'subs/Show - 01-02.chs.ass',
      'subs/Show NCOP01.chs.ass',
      'subs/Show - 03.chs.ass',
    ];
    var result = PlaybackSubtitleFiles.match(
      files,
      videos,
      matchByEpisode: true,
    );
    expect(result.matches, isEmpty);
    expect(result.unmatchedFiles, files.length);
  });

  test('按集数导入保留同名及同片名的优先级，未标季数时不猜跨季集号', () {
    var first = _video('[Group A] Show - 01.mkv');
    var second = _video('[Group B] Show - 01.mkv');
    var other = _video('其他作品 第01話.mkv');
    var files = ['subs/[Group B] Show - 01.chs.ass'];
    var exact = PlaybackSubtitleFiles.match(files, [
      first,
      second,
      other,
    ], matchByEpisode: true);
    expect(exact.matches, {second.key: files});
    var named = PlaybackSubtitleFiles.match(files, [
      first,
      other,
    ], matchByEpisode: true);
    expect(named.matches, {first.key: files});
    var seasonal = PlaybackSubtitleFiles.match(
      ['subs/Show - 01.chs.ass'],
      [_video('作品 S01E01.mkv'), _video('作品 S02E01.mkv')],
      matchByEpisode: true,
    );
    expect(seasonal.matches, isEmpty);
  });

  test('同季不同集和不同季同集均不混配', () {
    var first = _video('Show S01E01.mkv');
    var second = _video('Show S02E01.mkv');
    var files = [
      'subs/Show.S02E01.chs.ass',
      'subs/Show.S01E02.chs.ass',
      'subs/01.chs.ass',
    ];
    var result = PlaybackSubtitleFiles.match(files, [first, second]);
    expect(result.matches[first.key], isNull);
    expect(result.matches[second.key], [files.first]);
    expect(result.unmatchedFiles, 2);
  });

  test('同集号对应多个视频时跳过，同名文件仍能精确匹配', () {
    var first = _video('[Group A] Show - 01.mkv');
    var second = _video('[Group B] Show - 01.mkv');
    var files = ['subs/01.chs.ass', 'subs/[Group B] Show - 01.chs.ass'];
    var result = PlaybackSubtitleFiles.match(files, [first, second]);
    expect(result.matches[first.key], isNull);
    expect(result.matches[second.key], [files.last]);
    expect(result.unmatchedFiles, 1);
  });

  test('唯一集号支持不同片名，范围字幕、特典和不同集号仍需手动选择', () {
    var video = _video('Show - 01.mkv');
    var files = [
      'subs/Another Show - 01.chs.ass',
      'subs/Show - 01-02.chs.ass',
      'subs/Show NCOP01.chs.ass',
      'subs/Show - 010.chs.ass',
    ];
    var result = PlaybackSubtitleFiles.match(files, [video]);
    expect(result.matches, {
      video.key: [files.first],
    });
    expect(result.unmatchedFiles, files.length - 1);
    expect(result.unmatchedPaths, files.skip(1));
  });

  test('部分匹配成功后仍保留无法解析及歧义字幕供手动关联', () {
    var video = _video('Show - 02.mkv');
    var files = ['subs/02.chs.ass', 'subs/字幕.ass', 'subs/03.chs.ass'];
    var result = PlaybackSubtitleFiles.match(files, [video]);
    expect(result.matches, {
      video.key: [files.first],
    });
    expect(result.unmatchedPaths, files.skip(1));
  });

  for (var remote in [false, true]) {
    test('${remote ? '独立窗口' : '主窗口'}按最新规则和手动章节关联匹配字幕', () async {
      var links = _Links();
      var video = PlaybackItem(
        filePath: path.absolute('videos/Release - 27.mkv'),
        title: 'Release - 27',
        subject: 42,
      );
      var library = PlaybackLibraryImpl(
        tasks: () => [],
        taskFiles: (_, _) => throw StateError('unexpected file lookup'),
        links: links,
        episodes: (_) async => [
          for (var number = 1; number <= 2; number++)
            EpisodeMarkEpisode(
              id: 100 + number,
              type: 0,
              sort: (number + 12).toDouble(),
              withinSubject: number.toDouble(),
              name: 'episode $number',
            ),
        ],
      );
      PlaybackLibrary reader = remote
          ? RemotePlaybackLibrary(_remoteCall(_Settings(), library: library))
          : library;
      var files = [
        'subs/01.chs.ass',
        'subs/02.chs.ass',
        'subs/13.chs.ass',
        'subs/14.chs.ass',
        'subs/27.chs.ass',
      ];
      Future<PlaybackSubtitleImport> match() async =>
          PlaybackSubtitleFiles.match(files, [
            video,
          ], episodeNumbers: await reader.subtitleEpisodeNumbers([video]));
      links.rules.add(
        PlaybackEpisodeRule(
          id: 'release',
          subject: 42,
          pattern: r'^Release - (\d+)$',
          offset: -14,
          type: 0,
          exampleFile: video.filePath,
        ),
      );
      expect((await match()).matches, {
        video.key: [files[0], files[2]],
      });
      links.values[video.key] = PlaybackEpisodeLink(
        filePath: video.filePath,
        subject: 42,
        episode: 102,
      );
      expect((await match()).matches, {
        video.key: [files[1], files[3]],
      });
      links.values[video.key] = PlaybackEpisodeLink(
        filePath: video.filePath,
        subject: 42,
        episode: null,
      );
      expect((await match()).matches, isEmpty);
      links.values.clear();
      links.rules.clear();
      expect((await match()).matches, {
        video.key: [files[4]],
      });
    });
  }

  test('字幕导入沿用正篇撞号处理，不回退猜测歧义裸集号', () async {
    var library = PlaybackLibraryImpl(
      tasks: () => [],
      taskFiles: (_, _) => throw StateError('unexpected file lookup'),
      links: _Links(),
      episodes: (_) async => const [
        EpisodeMarkEpisode(id: 101, type: 0, sort: 1, name: 'main'),
        EpisodeMarkEpisode(id: 201, type: 1, sort: 1, name: 'special'),
      ],
    );
    PlaybackItem video(String name) => PlaybackItem(
      filePath: path.absolute('videos/$name'),
      title: name,
      subject: 42,
    );
    var main = video('Show 第01話.mkv');
    var bare = video('Other - 01.mkv');
    var special = video('Show SP01.mkv');
    var items = [main, bare, special];
    var numbers = await library.subtitleEpisodeNumbers(items);
    expect(numbers, {
      main.key: [1.0],
      bare.key: null,
      special.key: null,
    });

    const subtitle = 'subs/01.chs.ass';
    expect(
      PlaybackSubtitleFiles.match(
        [subtitle],
        items,
        episodeNumbers: numbers,
      ).matches,
      {
        main.key: [subtitle],
      },
    );
  });

  test('播出编号和条目集号不同视频撞号时保留手动匹配', () {
    var first = _video('Show - 13.mkv');
    var second = _video('Show - 25.mkv');
    var files = ['subs/13.chs.ass', 'subs/01.chs.ass'];
    var result = PlaybackSubtitleFiles.match(
      files,
      [first, second],
      episodeNumbers: {
        first.key: [13, 1],
        second.key: [25, 13],
      },
    );
    expect(result.matches, {
      first.key: [files.last],
    });
    expect(result.unmatchedPaths, [files.first]);
  });

  test('电影与特典支持同名字幕，语言词片名优先完整匹配', () {
    var movie = _video('Movie.mkv');
    var english = _video('Movie English.mkv');
    var extra = _video('Show NCOP01.mkv');
    var files = [
      'subs/Movie.chs.ass',
      'subs/Movie English.chs.ass',
      'subs/Show NCOP01.chs.ass',
    ];
    var result = PlaybackSubtitleFiles.match(files, [movie, english, extra]);
    expect(result.matches[movie.key], [files[0]]);
    expect(result.matches[english.key], [files[1]]);
    expect(result.matches[extra.key], [files[2]]);
  });

  test('同名电影可以一起导入正片和带评论标记的外挂字幕', () {
    var video = _video('Movie.mkv');
    var files = [
      'subs/Movie.chs.ass',
      'subs/Movie.Comment.chs.ass',
      'subs/Movie.cht[Commentary2].ass',
    ];
    expect(PlaybackSubtitleFiles.match(files, [video]).matches, {
      video.key: files,
    });
  });

  test('重复路径不会重复导入，大小写扩展名可匹配', () {
    var video = _video('Show - 01.mkv');
    var files = ['subs/SHOW - 01.CHS.ASS', 'subs/SHOW - 01.CHS.ASS'];
    var result = PlaybackSubtitleFiles.match(files, [video, video]);
    expect(result.matches[video.key], [files.first]);
    expect(result.files, [files.first]);
  });

  test('小数集数与整数集数分别匹配', () {
    var first = _video('Show - 13.mkv');
    var recap = _video('Show - 13.5.mkv');
    var files = ['subs/13.chs.ass', 'subs/13.5.chs.ass'];
    var result = PlaybackSubtitleFiles.match(files, [first, recap]);
    expect(result.matches[first.key], [files.first]);
    expect(result.matches[recap.key], [files.last]);
  });

  group('字幕轨道名称', () {
    test('同名外挂只返回 ass 标题时，从字幕 ID 对应的完整文件名识别繁中', () {
      const name =
          '[KNA][Trinity_Seven][01][1920x1080][x264_Hi10P_AAC][BIG5].ass';
      var file = path.join('videos', name);
      var paths = playbackSubtitlePaths([
        {'type': 'video', 'id': 1},
        {'type': 'sub', 'id': 1, 'title': 'ass', 'external-filename': file},
        {'type': 'audio', 'id': 1, 'external-filename': '01.flac'},
        {'type': 'sub', 'id': 2, 'title': 'ass'},
        {'type': 'sub', 'id': 3, 'external-filename': ' '},
      ]);
      expect(paths, {'1': file});
      var title = path.basename(paths['1']!);
      var label = playbackSubtitleLabel('1', title, null, codec: 'ass');
      expect(label, (title: '繁体中文', description: name));
      expect(label.compact, '繁体中文 · $name');
      expect(playbackSubtitlePriority(title: title), 1);
    });

    test('仅含格式的标题不重复显示，保留语言或有意义的描述', () {
      expect(playbackSubtitleLabel('1', 'ass', 'und', codec: 'ass'), (
        title: '轨道 1（ASS）',
        description: null,
      ));
      expect(
        playbackSubtitleLabel('2', null, null, codec: 'ssa').compact,
        '轨道 2（SSA）',
      );
      expect(playbackSubtitleLabel('3', 'ASS', 'sc').compact, '简体中文');
      expect(
        playbackSubtitleLabel('4', '注释', 'ja', codec: 'ass').compact,
        '日语 · 注释',
      );
      expect(playbackSubtitleLabel('5', null, null).compact, '轨道 5');
      expect(playbackSubtitleLabel('auto', null, null).compact, '自动选择');
      expect(playbackSubtitleLabel('no', null, null).compact, '关闭');
    });
  });

  group('导入后的自动轨道选择', () {
    PlaybackSubtitleMetadata track(
      String id,
      String? title, {
      bool isDefault = false,
    }) => (id: id, title: title, language: null, isDefault: isDefault);

    test('切到评论音轨再切回正片，按用途匹配而不受默认标记、导入或轨道顺序影响', () {
      var tracks = [
        track('9', '01.Comment.chs.ass', isDefault: true),
        track('3', '简体中文'),
        track('1', '日语'),
        track('4', '繁体中文（副音声）'),
      ];
      String select(String? audio) => preferredPlaybackSubtitle(
        tracks,
        audioTitle: audio,
        imported: {'9', '4'},
      );
      expect(select(null), '3');
      expect(select('Japanese Audio Comment'), '9');
      expect(select('オーディオコメンタリー'), '9');
      expect(select('日语原声'), '3');
    });

    test('评论编号和参与者优先于语言，未标明细分用途时保留通用评论字幕', () {
      var tracks = [
        track('1', '简中 评论1', isDefault: true),
        track('2', '繁中 Commentary #02'),
        track('3', '简中 评论'),
        track('4', '繁中 声优评论'),
        track('5', '简中 Staff Commentary'),
      ];
      String select(String audio) =>
          preferredPlaybackSubtitle(tracks, audioTitle: audio);
      expect(select('Comment2'), '2');
      expect(select('Cast Commentary'), '4');
      expect(select('Commentary 3'), '3');
    });

    test('只有评论标记也可以匹配，缺少对应字幕时不串用其他轨道', () {
      var comment = track('8', 'Comment');
      expect(preferredPlaybackSubtitle([comment], audioTitle: '解说'), '8');
      expect(preferredPlaybackSubtitle([comment], imported: {'8'}), 'no');
      expect(
        preferredPlaybackSubtitle([
          track('2', '简体中文'),
          track('3', '简中 Comment1'),
        ], audioTitle: 'Comment2'),
        'no',
      );
    });

    test('手动链接覆盖评论识别，正片不抢占已链接的字幕', () {
      var tracks = [
        track('1', '简中', isDefault: true),
        track('2', '繁中'),
        track('3', '简中 Comment'),
      ];
      String select(String audio) => preferredPlaybackSubtitle(
        tracks,
        audioId: audio,
        audioTitle: audio == '8' ? 'Comment' : null,
        links: {'8': '1'},
      );
      expect(select('8'), '1');
      expect(select('1'), '2');
    });

    test('同语言优先导入字幕，语言优先级保持简中优于繁中', () {
      var tracks = [
        track('1', '简体中文', isDefault: true),
        track('2', '02.chs.ass'),
        track('3', '02.cht.ass'),
      ];
      expect(preferredPlaybackSubtitle(tracks, imported: {'2', '3'}), '2');
      expect(preferredPlaybackSubtitle(tracks, imported: {'3'}), '1');
      expect(preferredPlaybackSubtitle(tracks), '1');
    });

    test('语言未知时可选导入字幕，普通未知轨道仍保持关闭', () {
      var tracks = [
        track('auto', null),
        track('no', null),
        track('1', '01.ass'),
      ];
      expect(preferredPlaybackSubtitle(tracks, imported: {'1'}), '1');
      expect(preferredPlaybackSubtitle(tracks), 'no');
      expect(preferredPlaybackSubtitle(tracks, imported: {'auto', 'no'}), 'no');
    });

    test('导入轨道的默认标记只在同一语言内生效', () {
      var tracks = [
        track('1', '01.chs.ass'),
        track('2', '01.chs.ass', isDefault: true),
        track('3', '01.cht.ass', isDefault: true),
      ];
      expect(preferredPlaybackSubtitle(tracks, imported: {'1', '2', '3'}), '2');
    });
  });

  test('独立窗口读写含中文、空格和方括号的视频字幕关联', () async {
    var settings = _Settings();
    var remote = _remoteSettings(settings);
    var subtitles = PlaybackSubtitleFiles(remote);
    var video = _video(
      '剃须。 然后捡到女高中生。/[BDRip]/'
      '[Nekomoe kissaten] Higehiro [01][BDRip 1080p HEVC-10bit FLAC].mkv',
    );
    expect(await subtitles.read(video), isEmpty);
    var key = '${PlaybackSubtitleFiles.settingsKeyPrefix}${video.key}';
    var files = [path.absolute('字幕/第一集.chs.ass')];
    await remote.write(key, jsonEncode(files));
    expect(await subtitles.read(video), files);
    expect(await PlaybackSubtitleFiles(settings).read(video), files);
  });

  group('手动链接音轨和字幕', () {
    var first = _video('Show - 01.mkv');
    var second = _video('Show - 02.mkv');
    const tracks = Tracks(
      audio: [
        AudioTrack('1', '本篇', 'jpn'),
        AudioTrack('2', 'Audio Commentary', 'jpn'),
      ],
      subtitle: [
        SubtitleTrack('2', '简体', 'chi'),
        SubtitleTrack('4', '版本 B', 'chi'),
      ],
    );
    var keys = PlaybackTrackKeys(first, tracks, (_) => null);
    var links = const PlaybackTrackLinks().update(keys, '2', '4');

    test('独立窗口按目录保存规则，换集时允许重排、语言别名和评论简写', () async {
      var remote = _remoteSettings(_Settings());
      await remote.write(PlaybackTrackLinks.settingKey(first), links.encode());
      var saved = PlaybackTrackLinks.parse(
        await remote.read(PlaybackTrackLinks.settingKey(second)),
      );
      var next = PlaybackTrackKeys(
        second,
        const Tracks(
          audio: [
            AudioTrack('7', 'Comment', 'ja'),
            AudioTrack('2', '本篇', 'ja'),
          ],
          subtitle: [
            SubtitleTrack('9', '版本 B', 'zh'),
            SubtitleTrack('4', '简体', 'zh'),
          ],
        ),
        (_) => null,
      );
      expect(saved.resolve(next), {'7': '9'});
      var other = _video('other/Show - 02.mkv');
      expect(
        PlaybackTrackLinks.settingKey(other),
        isNot(PlaybackTrackLinks.settingKey(second)),
      );
    });

    test('换绑和解除双向生效，不允许链接自动或关闭占位项', () {
      var both = links.update(keys, '1', '2');
      expect(both.resolve(keys), {'2': '4', '1': '2'});
      var changed = both.update(keys, '1', '4');
      expect(changed.resolve(keys), {'1': '4'});
      expect(changed.update(keys, '1', null).resolve(keys), isEmpty);
      expect(() => links.update(keys, 'auto', '2'), throwsStateError);
      expect(() => links.update(keys, '1', 'no'), throwsStateError);
    });

    test('字幕缺失或重复时不按旧编号套用，无法区分的手动选择仅限当前文件', () {
      var missing = Tracks(
        audio: tracks.audio,
        subtitle: [tracks.subtitle.first],
      );
      var duplicate = Tracks(
        audio: tracks.audio,
        subtitle: [...tracks.subtitle, const SubtitleTrack('6', '版本 B', 'chi')],
      );
      var same = PlaybackTrackKeys(first, duplicate, (_) => null);
      var next = PlaybackTrackKeys(second, duplicate, (_) => null);
      expect(
        links.resolve(PlaybackTrackKeys(second, missing, (_) => null)),
        isEmpty,
      );
      expect(links.resolve(next), isEmpty);
      var local = const PlaybackTrackLinks().update(same, '2', '6');
      expect(local.resolve(same), {'2': '6'});
      expect(local.resolve(next), isEmpty);
      expect(links.resolve(keys), {'2': '4'});
    });

    test('外挂字幕忽略片名和集数，保留评论编号，缺少对应编号时不串轨', () {
      PlaybackTrackKeys external(PlaybackItem item, String name) =>
          PlaybackTrackKeys(item, tracks, (id) => id == '4' ? name : null);
      var original = external(first, 'Show - 01.Comment1.chs.ass');
      var saved = const PlaybackTrackLinks().update(original, '2', '4');
      expect(saved.resolve(external(second, 'Show - 02.Comment1.chs.ass')), {
        '2': '4',
      });
      expect(
        saved.resolve(external(second, 'Show - 02.Comment2.chs.ass')),
        isEmpty,
      );
    });
  });

  test('独立窗口允许原有配置，继续拒绝其他配置和不完整字幕键', () async {
    var settings = _Settings();
    var remote = _remoteSettings(settings);
    await remote.write('playbackRememberedRate', '1.5');
    expect(await remote.read('playbackRememberedRate'), '1.5');
    for (var key in [
      'bangumiToken',
      PlaybackSubtitleFiles.settingsKeyPrefix,
      PlaybackTrackLinks.prefix,
      'playbackSubtitlesOther:video.mkv',
    ]) {
      await expectLater(remote.read(key), throwsStateError);
      await expectLater(remote.write(key, '[]'), throwsStateError);
      expect(settings.values.containsKey(key), isFalse);
    }
  });

  for (var remote in [false, true]) {
    group(remote ? '独立窗口目录扫描与关联存储' : '目录扫描与关联存储', () {
      late Directory directory;

      setUp(() async {
        var parent = Directory(path.absolute('temp/subtitle-directory-check'));
        await parent.create(recursive: true);
        directory = await parent.createTemp('fixtures-');
      });

      tearDown(() async {
        var parent = directory.parent;
        await directory.delete(recursive: true);
        if (await parent.list().isEmpty) await parent.delete();
      });

      test('递归扫描子目录并持久保存多集关联，重复导入合并去重', () async {
        var first = _video('Show - 01.mkv');
        var second = _video('Show - 02.mkv');
        var settings = _Settings();
        var subtitles = PlaybackSubtitleFiles(
          remote ? _remoteSettings(settings) : settings,
        );
        var nested = await Directory(path.join(directory.path, '简体')).create();
        var firstSubtitle = await File(
          path.join(nested.path, '01.chs.ass'),
        ).writeAsString('');
        var secondSubtitle = await File(
          path.join(directory.path, '02.chs.srt'),
        ).writeAsString('');
        await File(path.join(directory.path, 'README')).writeAsString('');
        await File(path.join(nested.path, 'font.ttf')).writeAsString('');

        var result = await subtitles.importDirectories(
          [directory.path],
          [first, second],
        );
        expect(result.files, hasLength(2));
        expect(result.matches, hasLength(2));
        var reopened = PlaybackSubtitleFiles(
          remote ? _remoteSettings(settings) : settings,
        );
        expect(await reopened.read(first), [firstSubtitle.path]);
        expect(await reopened.read(second), [secondSubtitle.path]);

        var traditional = await File(
          path.join(directory.path, '01.cht.ass'),
        ).writeAsString('');
        await reopened.importDirectories([directory.path], [first, second]);
        expect(await reopened.read(first), [
          firstSubtitle.path,
          traditional.path,
        ]);
        expect(await reopened.read(second), [secondSubtitle.path]);
      });

      test('多个字幕目录合并匹配，重叠的目录只关联一次', () async {
        var first = _video('Show - 01.mkv');
        var second = _video('Show - 02.mkv');
        var settings = _Settings();
        var subtitles = PlaybackSubtitleFiles(
          remote ? _remoteSettings(settings) : settings,
        );
        var simplified = await Directory(
          path.join(directory.path, '简体 字幕'),
        ).create();
        var traditional = await Directory(
          path.join(directory.path, '繁体 字幕'),
        ).create();
        var firstSubtitle = await File(
          path.join(simplified.path, '01.chs.ASS'),
        ).writeAsString('');
        var secondSubtitle = await File(
          path.join(traditional.path, '02.cht.srt'),
        ).writeAsString('');

        var result = await subtitles.importDirectories(
          [simplified.path, traditional.path, directory.path],
          [first, second],
        );

        expect(result.matchedFiles, 2);
        expect(result.unmatchedFiles, 0);
        expect(await subtitles.read(first), [firstSubtitle.path]);
        expect(await subtitles.read(second), [secondSubtitle.path]);
      });

      test('空目录和未匹配文件不写入关联', () async {
        var settings = _Settings();
        var subtitles = PlaybackSubtitleFiles(
          remote ? _remoteSettings(settings) : settings,
        );
        var video = _video('Show - 01.mkv');
        var empty = await subtitles.importDirectories(
          [directory.path],
          [video],
        );
        expect(empty.files, isEmpty);
        await File(path.join(directory.path, '03.chs.ass')).writeAsString('');
        var unmatched = await subtitles.importDirectories(
          [directory.path],
          [video],
        );
        expect(unmatched.unmatchedFiles, 1);
        expect(settings.values, isEmpty);
      });

      test('不同片名字幕默认按集数保存关联，重复导入去重', () async {
        var video = _video('作品 第01話.mkv');
        var settings = _Settings();
        var subtitles = PlaybackSubtitleFiles(
          remote ? _remoteSettings(settings) : settings,
        );
        var file = await File(
          path.join(
            directory.path,
            'Show - 01 (BDrip 1920x1080 x264 FLAC Hi10P).SC-OL.ass',
          ),
        ).writeAsString('');
        var unmatched = await subtitles.importDirectories(
          [directory.path],
          [video],
          matchByEpisode: false,
        );
        expect(unmatched.matches, isEmpty);
        expect(settings.values, isEmpty);
        for (var attempt = 0; attempt < 2; attempt++) {
          var result = await subtitles.importDirectories(
            [directory.path],
            [video],
          );
          expect(result.matchedFiles, 1);
          expect(await subtitles.read(video), [file.path]);
        }
      });

      test('手动关联不限制文件名和集号，重开后保留且合并去重', () async {
        var video = _video('Show - 01.mkv');
        var other = _video('Show - 02.mkv');
        var settings = _Settings();
        var storage = remote ? _remoteSettings(settings) : settings;
        var subtitles = PlaybackSubtitleFiles(storage);
        var automatic = path.join(directory.path, '01.chs.ass');
        var manual = path.join(directory.path, '无集号字幕.cht.ass');
        await File(automatic).writeAsString('');
        await File(manual).writeAsString('');
        var result = await subtitles.importDirectories(
          [directory.path],
          [video, other],
        );
        expect(result.unmatchedPaths, [manual]);
        for (var attempt = 0; attempt < 2; attempt++) {
          await subtitles.saveMatches(
            {
              video.key: [manual, manual],
              other.key: [manual],
            },
            [video, other],
          );
        }
        var reopened = PlaybackSubtitleFiles(storage);
        expect(await reopened.read(video), [automatic, manual]);
        expect(await reopened.read(other), [manual]);
      });
    });
  }
}

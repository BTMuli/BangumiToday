// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart' as sqlite;

// Project imports:
import 'package:bangumi_today/data/repositories/playback_episodes.dart';
import 'package:bangumi_today/data/repositories/playback_subjects_impl.dart';
import 'package:bangumi_today/database/app/playback_episode_links.dart';
import 'package:bangumi_today/database/bt_hive.dart';
import 'package:bangumi_today/database/drift/bt_database.dart';
import 'package:bangumi_today/domain/repositories/episode_mark_gateway.dart';
import 'package:bangumi_today/models/database/app_bmf_model.dart';
import 'package:bangumi_today/models/playback/playback_episode_link.dart';
import 'package:bangumi_today/models/playback/playback_episode_rule.dart';
import 'package:bangumi_today/models/playback/playback_item.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('playback_episode_v5_');
    BTHiveTool.debugHiveRootOverride = path.join(tempDir.path, 'hive');
  });

  tearDown(() async {
    for (var name in const [
      'playback_episode_links',
      'playback_episode_rules',
    ]) {
      if (Hive.isBoxOpen(name)) {
        await Hive.box<String>(name).close();
      }
    }
    try {
      await Hive.close();
    } catch (_) {}
    BTHiveTool.debugResetHiveRoot();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('Drift 读写关联与规则，并保留条件删除语义', () async {
    var db = BtDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    var storage = PlaybackEpisodeLinksStorage(database: db);
    var video = path.join(tempDir.path, 'ep01.mkv');
    await File(video).create(recursive: true);
    var link = PlaybackEpisodeLink(filePath: video, subject: 42, episode: 1);
    var rule = PlaybackEpisodeRule(
      id: 'rule-1',
      subject: 42,
      pattern: r'ep(\d+)',
      offset: 0,
      type: 0,
      exampleFile: 'ep01.mkv',
    );

    await storage.write(link);
    await storage.writeRule(rule);
    var stored = await storage.readAll();
    expect(stored.keys, [link.key]);
    expect(stored[link.key]?.subject, 42);
    expect(stored[link.key]?.episode, 1);
    expect((await storage.readRules()).single.id, rule.id);

    await storage.remove(
      PlaybackEpisodeLink(filePath: video, subject: 42, episode: 2),
    );
    expect((await storage.readAll())[link.key]?.episode, 1);
    await storage.remove(link);
    expect(await storage.readAll(), isEmpty);

    await storage.removeRule(
      PlaybackEpisodeRule(
        id: rule.id,
        subject: rule.subject,
        pattern: rule.pattern,
        offset: 1,
        type: rule.type,
        exampleFile: rule.exampleFile,
      ),
    );
    expect((await storage.readRules()).single.id, rule.id);
    await storage.removeRule(rule);
    expect(await storage.readRules(), isEmpty);
  });

  test('拖入视频按集号和规则保存关联，冲突与未匹配文件按原顺序交给用户', () async {
    var db = BtDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    var storage = PlaybackEpisodeLinksStorage(database: db);
    String file(String name) => path.join(tempDir.path, '$name.mkv');
    var manual = PlaybackEpisodeLink(
      filePath: file('EP03'),
      subject: 42,
      episode: 101,
    );
    var foreign = PlaybackEpisodeLink(
      filePath: file('EP02'),
      subject: 7,
      episode: 202,
    );
    var excluded = PlaybackEpisodeLink(
      filePath: file('EP01'),
      subject: 42,
      episode: null,
    );
    await storage.write(manual);
    await storage.write(foreign);
    await storage.write(excluded);
    await storage.writeRule(
      PlaybackEpisodeRule(
        id: 'offset',
        subject: 42,
        pattern: r'番剧-(\d+)',
        offset: -10,
        type: 0,
        exampleFile: '番剧-12.mkv',
      ),
    );
    var result = await linkDroppedVideos(
      subject: 42,
      directories: PlaybackDownloadDirectories([]),
      confirmReassign: (_, _) async => fail('没有目录冲突'),
      files: [
        file('番剧-12'),
        foreign.filePath,
        file('未知'),
        file('[字幕组] 第03話'),
        excluded.filePath,
        manual.filePath,
      ],
      episodes: [
        for (var i = 1; i <= 3; i++)
          EpisodeMarkEpisode(
            id: 100 + i,
            type: 0,
            sort: i.toDouble(),
            name: '',
          ),
      ],
      storage: storage,
    );
    expect(result.pending, [foreign.filePath, file('未知'), excluded.filePath]);
    expect(result.matched, 3);
    // 在扫描和批量保存之间新增的手动修正也必须保留。
    await storage.addMissing([
      PlaybackEpisodeLink(filePath: manual.filePath, subject: 42, episode: 103),
    ]);
    var links = await storage.readAll();
    expect(links, hasLength(5));
    expect(links[manual.key]?.episode, 101);
    expect(links[foreign.key]?.subject, 7);
    expect(links[excluded.key]?.excluded, isTrue);
    var byFile = {for (var link in links.values) link.filePath: link.episode};
    expect(byFile[file('番剧-12')], 102);
    expect(byFile[file('[字幕组] 第03話')], 103);
  });

  test('拖入视频按最近下载目录分组确认，拒绝时仅跳过该组', () async {
    var db = BtDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    var storage = PlaybackEpisodeLinksStorage(database: db);
    var root = path.join(tempDir.path, '番剧');
    var nested = path.join(root, '新番');
    var other = path.join(nested, '续集');
    var directories = PlaybackDownloadDirectories([
      AppBmfModel(subject: 7, download: root),
      AppBmfModel(subject: 42, download: nested),
      AppBmfModel(subject: 8, download: other),
    ]);
    var denied = [path.join(root, 'EP01.mkv'), path.join(root, 'EP02.mkv')];
    var own = path.join(nested, 'EP01.mkv');
    var allowed = path.join(other, 'EP02.mkv');
    var sibling = path.join('$root-收藏', 'EP01.mkv');
    var linked = path.join(root, '第01话.mp4');
    await storage.write(
      PlaybackEpisodeLink(subject: 42, episode: 101, filePath: linked),
    );
    var confirmations = <int>[];
    var result = await linkDroppedVideos(
      subject: 42,
      files: [denied.first, own, allowed, denied.last, sibling, linked],
      episodes: const [
        EpisodeMarkEpisode(id: 101, type: 0, sort: 1, name: ''),
        EpisodeMarkEpisode(id: 102, type: 0, sort: 2, name: ''),
      ],
      storage: storage,
      directories: directories,
      confirmReassign: (owner, files) async {
        confirmations.add(owner.subject);
        expect(files, owner.subject == 7 ? denied : [allowed]);
        return owner.subject == 8;
      },
    );
    expect(confirmations, [7, 8]);
    expect(result.pending, isEmpty);
    expect(result.matched, 4);
    var saved = await storage.readAll();
    expect(
      saved.keys,
      unorderedEquals(
        [own, allowed, sibling, linked].map(PlaybackItem.pathKey),
      ),
    );
    expect(saved[PlaybackItem.pathKey(allowed)]?.subject, 42);
  });

  test('v4 升级至 v5 时导入并删除 Hive 剧集盒', () async {
    var raw = sqlite.sqlite3.openInMemory();
    var old = BtDatabase(
      NativeDatabase.opened(raw, closeUnderlyingOnClose: false),
    );
    await old.customSelect('SELECT 1').get();
    await old.close();
    raw.execute('DROP TABLE AppPlaybackEpisodeLink');
    raw.execute('DROP TABLE AppPlaybackEpisodeRule');
    raw.execute('PRAGMA user_version = 4');

    var hiveDir = Directory(BTHiveTool.debugHiveRootOverride!);
    await hiveDir.create(recursive: true);
    BTHiveTool.debugResetHiveRoot();
    BTHiveTool.debugHiveRootOverride = hiveDir.path;
    await BTHiveTool.ensureHiveRoot();

    var video = path.join(tempDir.path, 'show', 'S01E02.mkv');
    await File(video).create(recursive: true);
    var link = PlaybackEpisodeLink(filePath: video, subject: 7, episode: 2);
    var rule = PlaybackEpisodeRule(
      id: 'r7',
      subject: 7,
      pattern: r'E(\d+)',
      offset: -1,
      type: 0,
      exampleFile: 'S01E02.mkv',
    );

    var linksBox = await Hive.openBox<String>('playback_episode_links');
    await linksBox.put(link.key, jsonEncode(link.toJson()));
    await linksBox.close();
    var rulesBox = await Hive.openBox<String>('playback_episode_rules');
    await rulesBox.put(rule.id, jsonEncode(rule.toJson()));
    await rulesBox.close();

    var db = BtDatabase(NativeDatabase.opened(raw));
    addTearDown(db.close);
    expect(
      (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
        'user_version',
      ),
      5,
    );
    var storage = PlaybackEpisodeLinksStorage(database: db);
    expect((await storage.readAll())[link.key]?.episode, 2);
    expect((await storage.readRules()).single.offset, -1);
    expect(await Hive.boxExists('playback_episode_links'), isFalse);
    expect(await Hive.boxExists('playback_episode_rules'), isFalse);
  });
}

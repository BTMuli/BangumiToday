// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/cache/cache_manager.dart';
import 'package:bangumi_today/domain/repositories/bangumi_repository.dart';
import 'package:bangumi_today/models/app/response.dart';
import 'package:bangumi_today/models/bangumi/bangumi_data_model.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_episode.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_index.dart';
import 'package:bangumi_today/pages/rss_bmf/bmf_episode_schedule_loader.dart';
import 'package:bangumi_today/pages/rss_bmf/bmf_subject_data.dart';
import 'bmf_episode_fixture.dart';

class _Cache extends Fake implements BTCacheManager {
  final values = <String, CacheEntry<Map<String, dynamic>>>{};
  DateTime now = DateTime.utc(2026, 12, 23);

  @override
  Future<Set<String>> keysWithPrefix(String prefix) async =>
      values.keys.where((key) => key.startsWith(prefix)).toSet();

  @override
  Future<CacheEntry<T>?> getJsonEntry<T>(
    String key, {
    required T Function(Map<String, dynamic>) fromJson,
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    expect(maxAge, isNull);
    var json = values[key];
    if (json == null) return null;
    return CacheEntry(data: fromJson(json.data), timestamp: json.timestamp);
  }

  @override
  Future<void> setJson<T>(
    String key,
    T data, {
    required Map<String, dynamic> Function(T) toJson,
    required T Function(Map<String, dynamic>) fromJson,
    String? etag,
    bool saveToMemory = true,
    bool saveToDisk = true,
  }) async {
    values[key] = CacheEntry(data: toJson(data), timestamp: now);
  }
}

class _Repository extends Fake implements BTBangumiRepository {
  _Repository(int count)
    : episodes = List.generate(count, (index) {
        var date = DateTime.utc(2000).add(Duration(days: index * 7));
        return episodeFixture(
          number: index + 1,
          date: date.toIso8601String().substring(0, 10),
        );
      });

  final List<BangumiEpisode> episodes;
  final requests = <({int offset, int limit})>[];
  int? failAt;
  bool duplicatePage = false;
  Completer<void>? gate;

  @override
  Future<BTResponse<BangumiPageT<BangumiEpisode>>> getBroadcastEpisodePage(
    int id, {
    required int limit,
    required int offset,
  }) async {
    requests.add((offset: offset, limit: limit));
    await gate?.future;
    if (offset == failAt) {
      return BTResponse.error(
        code: 500,
        message: 'expected failure',
        data: null,
      );
    }
    var data = episodes.skip(offset).take(limit).toList();
    if (duplicatePage && data.length > 1) data[1] = data[0];
    return BTResponse.success(
      data: BangumiPageT(
        total: episodes.length,
        limit: limit,
        offset: offset,
        data: data,
      ),
    );
  }
}

void main() {
  late _Cache cache;
  late BmfEpisodeScheduleLoader loader;
  DateTime? next;
  var history = <int>[];
  BmfEpisodeScheduleLoader newLoader() =>
      BmfEpisodeScheduleLoader(cache: cache, now: () => cache.now);

  setUp(() {
    cache = _Cache();
    loader = newLoader();
    history.clear();
    next = null;
  });

  BmfSubjectData subjectData({int? total, DateTime? start}) {
    var begin = (start ?? DateTime.utc(2000)).toIso8601String();
    return BmfSubjectData(
      totalEpisodes: total,
      episodes: const [],
      schedules: [
        BangumiDataItem(
          title: '测试',
          titleTranslate: BangumiDataItemTitleTranslate(zh: []),
          type: 'tv',
          lang: 'ja',
          officialSite: '',
          begin: begin,
          broadcast: 'R/$begin/P7D',
          end: '',
          comment: null,
          sites: [],
        ),
      ],
    );
  }

  Future<List<BangumiEpisode>?> load(
    _Repository repository, {
    String source = 'test',
    bool Function()? isCurrent,
    DateTime? at,
    BmfSubjectData? data,
  }) async {
    if (at != null) cache.now = at;
    List<BangumiEpisode>? result;
    void publish(BmfSubjectData value) {
      if (value.episodes!.isEmpty) return;
      result = value.episodes;
      history.add(result!.length);
    }

    next = await loader.loadAll(
      subjects: {634587: data ?? subjectData()},
      source: source,
      repository: repository,
      isCurrent: isCurrent ?? () => true,
      onCached: (subjects) => publish(subjects[634587]!),
      onUpdated: (_, value) => publish(value),
    );
    return result;
  }

  test('在播和未开播跨日、跨加载器复用 3 天缓存，隔离接口来源', () async {
    var repository = _Repository(12);
    var start = cache.now;
    expect(await load(repository), hasLength(12));
    expect(repository.requests, [(offset: 0, limit: 100)]);
    loader = newLoader();
    cache.now = start.add(const Duration(hours: 71));
    var future = subjectData(start: DateTime.utc(2027), total: 12);
    expect(await load(repository, data: future), hasLength(12));
    expect(repository.requests, hasLength(1));
    expect(next, start.add(const Duration(days: 3)));
    cache.now = next!;
    await load(repository, data: future);
    expect(repository.requests, hasLength(2));
    expect(cache.values, hasLength(1));
    await load(repository, source: 'another-mirror');
    expect(repository.requests, hasLength(3));
  });

  test('只有确认完结才延长至 30 天，缺少下一话仍按 3 天刷新', () async {
    var repository = _Repository(12);
    var start = cache.now;
    await load(repository, data: subjectData(total: 13));
    expect(next, start.add(const Duration(days: 3)));
    cache.now = start.add(const Duration(days: 29));
    await load(repository, data: subjectData(total: 12));
    expect(repository.requests, hasLength(1));
    expect(next, start.add(const Duration(days: 30)));
    await load(repository, at: next, data: subjectData(total: 12));
    expect(repository.requests, hasLength(2));
    expect(next, start.add(const Duration(days: 60)));
  });

  test('过期数据先展示，失败或空响应保留原记录，重试成功才替换', () async {
    await load(_Repository(11));
    var original = cache.values.values.single;
    cache.now = cache.now.add(const Duration(days: 4));
    loader = newLoader();
    history.clear();
    var failed = _Repository(12)..failAt = 0;
    expect(await load(failed), hasLength(11));
    expect(cache.values.values.single, same(original));
    expect(next, cache.now.add(const Duration(minutes: 10)));
    expect(await load(_Repository(0), at: next), hasLength(11));
    expect(cache.values.values.single, same(original));
    var repository = _Repository(12)..gate = Completer<void>();
    var pending = load(repository, at: next);
    await Future<void>.delayed(Duration.zero);
    expect(history, [11, 11, 11]);
    expect(cache.values.values.single, same(original));
    repository.gate!.complete();
    expect(await pending, hasLength(12));
    expect(history, [11, 11, 11, 12]);
    expect(cache.values.values.single.timestamp, cache.now);
    expect(next, cache.now.add(const Duration(days: 3)));
  });

  test('读取旧版最近的日期键，沿用写入时间，刷新后优先读取固定键', () async {
    await load(_Repository(9));
    var key = cache.values.keys.single;
    cache.values['${key}_2026-12-22T00:00:00.000Z'] = cache.values.remove(key)!;
    var old = cache.values.values.single;
    cache.values['${key}_2026-12-23T00:00:00.000Z'] = CacheEntry(
      data: {'episodes': (old.data['episodes'] as List).take(8).toList()},
      timestamp: old.timestamp,
    );
    var repository = _Repository(12);
    cache.now = cache.now.add(const Duration(days: 1));
    expect(await load(repository), hasLength(8));
    expect(repository.requests, isEmpty);
    expect(next, old.timestamp.add(const Duration(days: 3)));
    expect(await load(repository, at: next), hasLength(12));
    expect(await load(repository), hasLength(12));
    expect(repository.requests, hasLength(1));
  });

  test('先展示整批缓存，其他条目到期不会让失败的请求提前重试', () async {
    await load(_Repository(11));
    var key = cache.values.keys.single;
    var original = cache.values[key]!;
    cache.values[key.replaceFirst('634587', '2')] = CacheEntry(
      data: original.data,
      timestamp: cache.now.add(const Duration(minutes: 4)),
    );
    cache.now = cache.now.add(const Duration(days: 3));
    var start = cache.now;
    var remote = _Repository(12)..failAt = 0;
    var updates = <int>[];
    Future<DateTime?> refresh() => loader.loadAll(
      subjects: {634587: subjectData(), 2: subjectData()},
      source: 'test',
      repository: remote,
      isCurrent: () => true,
      onCached: (items) {
        expect(remote.requests, isEmpty);
        expect(items[634587]!.episodes, hasLength(11));
        expect(items[2]!.episodes, hasLength(11));
      },
      onUpdated: (id, _) => updates.add(id),
    );
    expect(await refresh(), start.add(const Duration(minutes: 4)));
    expect(remote.requests, hasLength(1));
    remote = _Repository(12);
    cache.now = start.add(const Duration(minutes: 4));
    expect(await refresh(), start.add(const Duration(minutes: 10)));
    expect(updates, [2]);
    expect(remote.requests, hasLength(1));
  });

  test('千集已播条目只读取首页和末页，不拉完中间分页', () async {
    var repository = _Repository(1000);
    var result = (await load(repository))!;
    expect(repository.requests, [
      (offset: 0, limit: 100),
      (offset: 900, limit: 100),
    ]);
    expect(result, hasLength(101));
    expect(result.map((episode) => episode.ep), containsAll([1, 999, 1000]));
  });

  test('登记了千集未来章节时二分定位当前附近，保留跨页的下一话', () async {
    var repository = _Repository(1000);
    var result = (await load(
      repository,
      at: DateTime.utc(2000).add(const Duration(days: 499 * 7)),
    ))!;
    expect(repository.requests.length, lessThanOrEqualTo(7));
    expect(
      result.map((episode) => episode.ep),
      containsAll([1, 499, 500, 501]),
    );
    expect(result.length, lessThanOrEqualTo(201));
    expect(
      repository.requests.every((request) => request.limit == 100),
      isTrue,
    );
  });

  test('并发加载共用请求；来源变化时不发布、不写缓存', () async {
    var repository = _Repository(12)..gate = Completer<void>();
    var current = true;
    var first = load(repository, isCurrent: () => current);
    var second = load(repository, isCurrent: () => current);
    await Future<void>.delayed(Duration.zero);
    expect(repository.requests, hasLength(1));
    current = false;
    repository.gate!.complete();
    expect(await first, isNull);
    expect(await second, isNull);
    expect(cache.values, isEmpty);
  });

  test('末页请求失败不缓存残缺结果，下一次可重试', () async {
    var repository = _Repository(1000)..failAt = 900;
    expect(await load(repository), isNull);
    expect(cache.values, isEmpty);
    repository.failAt = null;
    expect(await load(repository, at: next), isNotNull);
    expect(cache.values, hasLength(1));
  });

  test('重复章节不能伪装成完整分页', () async {
    var repository = _Repository(12)..duplicatePage = true;
    expect(await load(repository), isNull);
    expect(cache.values, isEmpty);
  });
}

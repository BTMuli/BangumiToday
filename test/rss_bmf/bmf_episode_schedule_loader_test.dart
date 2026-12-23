// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/cache/cache_manager.dart';
import 'package:bangumi_today/domain/repositories/bangumi_repository.dart';
import 'package:bangumi_today/models/app/response.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_episode.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_index.dart';
import 'package:bangumi_today/pages/rss_bmf/bmf_episode_schedule_loader.dart';
import 'bmf_episode_fixture.dart';

class _Cache extends Fake implements BTCacheManager {
  final values = <String, Map<String, dynamic>>{};
  Duration? lastMaxAge;

  @override
  Future<T?> getJson<T>(
    String key, {
    required T Function(Map<String, dynamic>) fromJson,
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    lastMaxAge = maxAge;
    var json = values[key];
    return json == null ? null : fromJson(json);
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
    values[key] = toJson(data);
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

  setUp(() {
    cache = _Cache();
    loader = BmfEpisodeScheduleLoader(cache: cache);
  });

  Future<List<BangumiEpisode>?> load(
    _Repository repository, {
    String source = 'test',
    bool Function()? isCurrent,
    DateTime? at,
  }) => loader.load(
    subject: 634587,
    source: source,
    repository: repository,
    isCurrent: isCurrent ?? () => true,
    at: at ?? DateTime.utc(2026, 12, 23),
  );

  test('普通番剧只请求一页，6小时缓存跨加载器复用且隔离接口来源', () async {
    var repository = _Repository(12);
    expect(await load(repository), hasLength(12));
    expect(repository.requests, [(offset: 0, limit: 100)]);
    loader = BmfEpisodeScheduleLoader(cache: cache);
    expect(await load(repository), hasLength(12));
    expect(repository.requests, hasLength(1));
    expect(cache.lastMaxAge, const Duration(hours: 6));
    await load(repository, source: 'another-mirror');
    expect(repository.requests, hasLength(2));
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
    expect(identical(first, second), isTrue);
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
    expect(await load(repository), isNotNull);
    expect(cache.values, hasLength(1));
  });

  test('重复章节不能伪装成完整分页', () async {
    var repository = _Repository(12)..duplicatePage = true;
    expect(await load(repository), isNull);
    expect(cache.values, isEmpty);
  });
}

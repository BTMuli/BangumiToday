// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/cache/cache_manager.dart';
import 'package:bangumi_today/domain/repositories/bangumi_repository.dart';
import 'package:bangumi_today/models/app/response.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model.dart';
import 'package:bangumi_today/pages/bangumi_calendar/bangumi_calendar_data.dart';
import 'package:bangumi_today/pages/bangumi_calendar/bangumi_calendar_enrich.dart';

import '../collections/collection_fixture.dart';

class _Cache extends Fake implements BTCacheManager {
  final values = <String, Map<String, dynamic>>{};

  @override
  Future<T?> getJson<T>(
    String key, {
    required T Function(Map<String, dynamic>) fromJson,
    Duration? maxAge,
    bool checkMemory = true,
    bool checkDisk = true,
  }) async {
    var value = values[key];
    return value == null ? null : fromJson(Map.of(value));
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

  @override
  Future<void> delete(String key) async => values.remove(key);
}

BangumiSubject _subject() {
  var json = collectionFixture(id: 42).subject.toJson()
    ..addAll({
      'summary': '',
      'nsfw': false,
      'locked': false,
      'platform': 'TV',
      'infobox': <Object?>[],
      'total_episodes': 12,
      'rating': {'total': 0, 'count': <String, int>{}, 'score': 0},
      'collection': <String, Object?>{},
    });
  return BangumiSubject.fromJson(json);
}

class _Repository extends Fake implements BTBangumiRepository {
  int code = 666;
  int reads = 0;
  bool throwsSocketError = false;
  Completer<void>? gate;
  final started = Completer<void>();

  @override
  Future<BTResponse<BangumiSubject>> getSubjectDetail(String id) async {
    reads++;
    if (!started.isCompleted) started.complete();
    await gate?.future;
    if (throwsSocketError) throw const SocketException('Connection refused');
    return code == 0
        ? BTResponse.success(data: _subject())
        : BTResponse.error(code: code, message: 'expected failure', data: null);
  }
}

void main() {
  late _Cache cache;
  late _Repository repository;
  late BangumiCalendarEnricher enricher;
  late Map<int, BangumiCalendarSubject> filled;

  setUp(() {
    cache = _Cache();
    repository = _Repository();
    enricher = BangumiCalendarEnricher(cache: cache);
    filled = {};
  });

  Future<void> fetch({bool retry = false, bool Function()? isActive}) =>
      enricher.fetchMissing(
        ids: [42],
        repository: repository,
        onFilled: filled.addAll,
        retryFailures: retry,
        isActive: isActive,
      );

  test('普通网络失败后自动补全仍冷却，手动刷新立即重试并恢复展示', () async {
    await fetch();
    expect(repository.reads, 1);
    expect(filled, isEmpty);
    repository.code = 0;
    await fetch();
    expect(repository.reads, 1);
    var day = [
      BangumiCalendarItem(
        subject: enricher.toCalendarSubject(_subject()).subject,
        airClock: null,
        episode: null,
      ),
    ];
    expect(BangumiCalendarData.filterItems(day, enrich: filled), isEmpty);
    await fetch(retry: true);
    expect(repository.reads, 2);
    expect(BangumiCalendarData.filterItems(day, enrich: filled), hasLength(1));
    expect(cache.values.containsKey(CacheKeys.subjectMiss(42)), false);
  });

  test('429 限流不会被手动刷新绕过', () async {
    repository.code = 429;
    await fetch();
    expect(cache.values[CacheKeys.subjectMiss(42)]?['rateLimited'], true);
    repository.code = 0;
    await fetch(retry: true);
    expect(repository.reads, 1);
    expect(filled, isEmpty);
  });

  test('已有普通失败标记也可通过手动刷新重试', () async {
    cache.values[CacheKeys.subjectMiss(42)] = {'at': '2026-12-01T20:00:00'};
    repository.code = 0;
    await fetch(retry: true);
    expect(repository.reads, 1);
    expect(filled.keys, [42]);
  });

  test('抛出的连接拒绝异常也允许手动刷新恢复', () async {
    repository.throwsSocketError = true;
    await fetch();
    expect(cache.values[CacheKeys.subjectMiss(42)]?['rateLimited'], false);
    repository.throwsSocketError = false;
    repository.code = 0;
    await fetch(retry: true);
    expect(repository.reads, 2);
    expect(filled.keys, [42]);
  });

  test('同时重试同一条目仍复用一个在途请求', () async {
    repository.code = 0;
    repository.gate = Completer<void>();
    var first = fetch(retry: true);
    await repository.started.future;
    var second = fetch(retry: true);
    repository.gate!.complete();
    await Future.wait([first, second]);
    expect(repository.reads, 1);
    expect(filled.keys, [42]);
  });

  test('失效的数据轮次不会因手动重试而继续发请求', () async {
    repository.code = 0;
    await fetch(retry: true, isActive: () => false);
    expect(repository.reads, 0);
    expect(filled, isEmpty);
  });
}

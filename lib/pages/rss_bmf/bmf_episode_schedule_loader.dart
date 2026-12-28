// Project imports:
import '../../core/cache/cache_manager.dart';
import '../../core/logging/log_tool.dart';
import '../../core/utils/async_pool.dart';
import '../../domain/repositories/bangumi_repository.dart';
import '../../models/bangumi/bangumi_model_episode.dart';
import '../../models/bangumi/bangumi_model_index.dart';
import 'bmf_subject_data.dart';

/// 按日期定位当前附近的章节分页，分钟级放送更新只读内存。
class BmfEpisodeScheduleLoader {
  BmfEpisodeScheduleLoader({BTCacheManager? cache, DateTime Function()? now})
    : _cache = cache ?? BTCacheManager.instance,
      _now = now ?? DateTime.now;

  static const retryDelay = Duration(minutes: 10);
  static const _activeAge = Duration(days: 3);
  static const _completedAge = Duration(days: 30);
  final BTCacheManager _cache;
  final DateTime Function() _now;
  final _pending = <String, Future<List<BangumiEpisode>?>>{};
  final _retryAt = <String, DateTime>{};

  Duration _refreshInterval(BmfSubjectData data, DateTime now) {
    var last = data.broadcastAt(at: now, upcoming: false);
    if (last != null &&
        data.canConfirmCompletion(last) &&
        data.broadcastAt(at: now, upcoming: true) == null) {
      return _completedAge;
    }
    return _activeAge;
  }

  static List<BangumiEpisode> _decode(Map<String, dynamic> json) => [
    for (var item in json['episodes'] as List)
      BangumiEpisode.fromJson(Map<String, dynamic>.from(item as Map)),
  ];

  /// 先一次性展示所有本地记录，再限流刷新到期的条目。返回最早刷新时间。
  Future<DateTime?> loadAll({
    required Map<int, BmfSubjectData> subjects,
    required String source,
    required BTBangumiRepository repository,
    required bool Function() isCurrent,
    required void Function(Map<int, BmfSubjectData>) onCached,
    required void Function(int, BmfSubjectData) onUpdated,
  }) async {
    DateTime? next;
    void schedule(DateTime time) {
      if (next == null || time.isBefore(next!)) next = time;
    }

    var now = _now();
    _retryAt.removeWhere((_, time) => !time.isAfter(now));
    var local = Map.of(subjects);
    var due = <int>[];
    var prefix = 'bmf_main_episode_schedule_v1_${source}_';
    Set<String>? legacyKeys;
    for (var entry in subjects.entries) {
      if (!isCurrent()) return null;
      if (entry.value.schedules.isEmpty) continue;
      var key = '$prefix${entry.key}';
      var cached = await _cache.getJsonEntry(key, fromJson: _decode);
      if (cached == null) {
        // 旧版按日本日期分键，沿用最近的有效记录及其原始写入时间。
        legacyKeys ??= await _cache.keysWithPrefix(prefix);
        var keys = legacyKeys.where((k) => k.startsWith('${key}_')).toList()
          ..sort();
        for (var oldKey in keys.reversed) {
          cached = await _cache.getJsonEntry(oldKey, fromJson: _decode);
          if (cached != null) break;
        }
      }
      if (cached != null) {
        var data = entry.value.withEpisodes(cached.data);
        local[entry.key] = data;
        var expires = cached.timestamp.add(_refreshInterval(data, now));
        if (expires.isAfter(now)) {
          schedule(expires);
          continue;
        }
      }
      // 其他条目先到期时，仍遵守本条目的重试时间。
      var retry = _retryAt[key];
      if (retry != null) {
        schedule(retry);
      } else {
        due.add(entry.key);
      }
    }
    if (!isCurrent()) return null;
    onCached(local);
    await forEachConcurrent(
      due,
      maxConcurrent: 3,
      action: (subject) async {
        if (!isCurrent()) return;
        var key = '$prefix$subject';
        var episodes = await (_pending[key] ??=
            _refresh(key, subject, repository, isCurrent).whenComplete(() {
              _pending.remove(key);
            }));
        if (!isCurrent()) return;
        var fetchedAt = _now();
        if (episodes == null || episodes.isEmpty) {
          // 空响应不能覆盖已有放送记录。
          var noEpisodes =
              episodes != null && (local[subject]!.episodes?.isEmpty ?? true);
          var retry = fetchedAt.add(noEpisodes ? _activeAge : retryDelay);
          _retryAt[key] = retry;
          schedule(retry);
          return;
        }
        var data = local[subject]!.withEpisodes(episodes);
        schedule(fetchedAt.add(_refreshInterval(data, fetchedAt)));
        onUpdated(subject, data);
      },
    );
    return next;
  }

  Future<List<BangumiEpisode>?> _refresh(
    String key,
    int subject,
    BTBangumiRepository repository,
    bool Function() isCurrent,
  ) async {
    try {
      var japan = _now().toUtc().add(const Duration(hours: 9));
      var day = DateTime.utc(japan.year, japan.month, japan.day);
      Future<BangumiPageT<BangumiEpisode>> read(int offset, int limit) async {
        var response = await repository.getBroadcastEpisodePage(
          subject,
          limit: limit,
          offset: offset,
        );
        if (!isCurrent()) throw StateError('章节来源已变化');
        var page = response.data;
        if (response.code != 0 || page == null || page.offset != offset) {
          throw StateError('章节分页读取失败');
        }
        if (page.data.map((episode) => episode.id).toSet().length !=
            page.data.length) {
          throw StateError('章节分页出现重复记录');
        }
        return page;
      }

      // 首话用于对齐各地区档期；不必读取首季到当前的全部章节。
      const pageSize = 100;
      var first = await read(0, pageSize);
      var total = first.total;
      if (total == 0) return [];
      if (first.data.length != total.clamp(0, pageSize)) return null;
      var pages = <int, List<BangumiEpisode>>{0: first.data};
      Future<List<BangumiEpisode>> pageAt(int index) async {
        var known = pages[index];
        if (known != null) return known;
        var page = await read(index * pageSize, pageSize);
        var expected = (total - index * pageSize).clamp(0, pageSize);
        if (page.total != total || page.data.length != expected) {
          throw StateError('章节分页已变化或不完整');
        }
        return pages[index] = page.data;
      }

      DateTime dateOf(BangumiEpisode episode) {
        var value = episode.airDate;
        if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
          throw StateError('章节放送日期未知');
        }
        var date = DateTime.parse('${value}T00:00:00Z');
        if (date.toIso8601String().substring(0, 10) != value) {
          throw StateError('章节放送日期无效');
        }
        return date;
      }

      var lastIndex = (total - 1) ~/ pageSize;
      var last = await pageAt(lastIndex);
      var selected = lastIndex;
      if (dateOf(last.first).isAfter(day)) {
        // 登记了大量未来章节时，按日期二分定位，不线性拉取所有分页。
        var low = 0;
        var high = lastIndex;
        while (low < high) {
          var middle = (low + high) ~/ 2;
          var page = await pageAt(middle);
          if (dateOf(page.last).isBefore(day)) {
            low = middle + 1;
          } else {
            high = middle;
          }
        }
        selected = low;
      }
      var current = await pageAt(selected);
      var nearby = <BangumiEpisode>[
        ...current,
        if (selected > 0 && !dateOf(current.first).isBefore(day))
          ...await pageAt(selected - 1),
        // 多保留后一页，缓存有效期内跨过分页边界也能找到下一话。
        if (selected < lastIndex) ...await pageAt(selected + 1),
      ];
      var episodes = {
        for (var episode in [first.data.first, ...nearby]) episode.id: episode,
      }.values.toList();
      if (!isCurrent()) return null;
      await _cache.setJson<List<BangumiEpisode>>(
        key,
        episodes,
        toJson: (items) => {
          'episodes': [for (var item in items) item.toJson()],
        },
        fromJson: _decode,
      );
      return isCurrent() ? episodes : null;
    } catch (error) {
      BTLogTool.warn(
        'Failed to load BMF episode schedule for $subject: $error',
      );
      return null;
    }
  }
}

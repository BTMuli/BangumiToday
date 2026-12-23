// Project imports:
import '../../core/cache/cache_manager.dart';
import '../../core/logging/log_tool.dart';
import '../../domain/repositories/bangumi_repository.dart';
import '../../models/bangumi/bangumi_model_episode.dart';
import '../../models/bangumi/bangumi_model_index.dart';

/// 按日期定位当前附近的章节分页，分钟级放送更新只读内存。
class BmfEpisodeScheduleLoader {
  BmfEpisodeScheduleLoader({BTCacheManager? cache})
    : _cache = cache ?? BTCacheManager.instance;

  static const maxAge = Duration(hours: 6);
  final BTCacheManager _cache;
  final _pending = <String, Future<List<BangumiEpisode>?>>{};

  Future<List<BangumiEpisode>?> load({
    required int subject,
    required String source,
    required BTBangumiRepository repository,
    required bool Function() isCurrent,
    DateTime? at,
  }) {
    var now = at ?? DateTime.now();
    var japan = now.toUtc().add(const Duration(hours: 9));
    var day = DateTime.utc(japan.year, japan.month, japan.day);
    var key =
        'bmf_main_episode_schedule_v1_${source}_${subject}_'
        '${day.toIso8601String()}';
    return _pending[key] ??= _load(key, subject, repository, isCurrent, day)
        .whenComplete(() {
          _pending.remove(key);
        });
  }

  Future<List<BangumiEpisode>?> _load(
    String key,
    int subject,
    BTBangumiRepository repository,
    bool Function() isCurrent,
    DateTime day,
  ) async {
    try {
      var cached = await _cache.getJson<List<BangumiEpisode>>(
        key,
        fromJson: (json) => [
          for (var item in json['episodes'] as List)
            BangumiEpisode.fromJson(Map<String, dynamic>.from(item as Map)),
        ],
        maxAge: maxAge,
      );
      if (!isCurrent()) return null;
      if (cached != null) return cached;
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
      await _cache.setJson<List<BangumiEpisode>>(
        key,
        episodes,
        toJson: (items) => {
          'episodes': [for (var item in items) item.toJson()],
        },
        fromJson: (json) => [
          for (var item in json['episodes'] as List)
            BangumiEpisode.fromJson(Map<String, dynamic>.from(item as Map)),
        ],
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

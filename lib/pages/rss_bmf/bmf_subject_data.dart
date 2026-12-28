// Project imports:
import '../../core/utils/bangumi_utils.dart';
import '../../models/bangumi/bangumi_data_model.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model_episode.dart';

/// 工作台复用本地条目详情，章节日期由批量章节列表补齐。
class BmfSubjectData {
  final String? imageUrl;
  final String? airDate;
  final List<String> names;
  final List<BangumiDataItem> schedules;
  final int? totalEpisodes;
  final List<BangumiEpisode>? episodes;

  const BmfSubjectData({
    this.imageUrl,
    this.airDate,
    this.names = const [],
    this.schedules = const [],
    this.totalEpisodes,
    this.episodes,
  });

  factory BmfSubjectData.fromSources({
    required List<String?> covers,
    required List<String?> dates,
    required List<String?> names,
    List<BangumiDataItem> schedules = const [],
    int? totalEpisodes,
    List<BangumiEpisode>? episodes,
  }) {
    Iterable<String> texts(List<String?> values) =>
        values.whereType<String>().map((value) => value.trim()).where(_hasText);
    return BmfSubjectData(
      imageUrl: texts(covers).firstOrNull,
      airDate: texts(dates).firstOrNull,
      names: texts(names).toSet().toList(),
      schedules: schedules,
      totalEpisodes: totalEpisodes,
      episodes: episodes,
    );
  }

  static bool _hasText(String value) => value.trim().isNotEmpty;

  BmfSubjectData withEpisodes(List<BangumiEpisode> value) => BmfSubjectData(
    imageUrl: imageUrl,
    airDate: airDate,
    names: names,
    schedules: schedules,
    totalEpisodes: totalEpisodes,
    episodes: value,
  );

  /// 章节日期决定话数和停播周，BangumiData 提供各档期的放送时刻。
  BmfBroadcast? broadcastAt({
    required DateTime at,
    required bool upcoming,
    bool nightMode = false,
  }) {
    BmfBroadcast? result;
    for (var item in schedules) {
      if (episodes != null) {
        for (var broadcast in _episodeBroadcastsFor(
          item,
          upcoming,
          nightMode,
        )) {
          if (upcoming
              ? broadcast.time.isBefore(at)
              : broadcast.time.isAfter(at)) {
            continue;
          }
          if (result == null ||
              (upcoming
                  ? broadcast.time.isBefore(result.time)
                  : broadcast.time.isAfter(result.time))) {
            result = broadcast;
          }
        }
        continue;
      }
      var broadcast = _broadcastFor(
        item,
        at: at,
        upcoming: upcoming,
        nightMode: nightMode,
      );
      if (broadcast == null) continue;
      if (result == null ||
          (upcoming
              ? broadcast.time.isBefore(result.time)
              : broadcast.time.isAfter(result.time))) {
        result = broadcast;
      }
    }
    return result;
  }

  /// 章节列表只代表当前已登记内容，不等于已公布的全季话数。
  bool canConfirmCompletion(BmfBroadcast last) {
    if (episodes == null) return true;
    var total = totalEpisodes;
    if (total != null && total > 0 && last.episode == total) return true;
    return schedules.isNotEmpty &&
        schedules.every((item) {
          var end = DateTime.tryParse(item.end);
          return end != null && !end.isAfter(last.time);
        });
  }

  Iterable<BmfBroadcast> _episodeBroadcastsFor(
    BangumiDataItem item,
    bool upcoming,
    bool nightMode,
  ) sync* {
    var main =
        episodes!
            .where((episode) => episode.type == BangumiEpType.main)
            .toList()
          ..sort((a, b) => a.ep.compareTo(b.ep));
    var first = main.where((episode) => episode.ep == 1).firstOrNull;
    var firstDate = _episodeDate(first?.airDate);
    var begin = DateTime.tryParse(item.begin);
    var anchor = parseBangumiBroadcastStart(item.broadcast) ?? begin;
    if (firstDate == null || anchor == null) return;
    begin ??= anchor;
    // 章节是日本的放送日期。以首话为基准平移，保留各地区档期的时差；
    // 不让系统时区或修仙模式改变实际的放送时刻。
    DateTime japanDate(DateTime time) {
      var japan = time.toUtc().add(const Duration(hours: 9));
      return DateTime.utc(japan.year, japan.month, japan.day);
    }

    var anchorOffset = japanDate(anchor).difference(japanDate(begin)).inDays;
    var end = DateTime.tryParse(item.end);
    for (var episode in main) {
      var date = _episodeDate(episode.airDate);
      if (date == null || episode.ep <= 0 || episode.ep != episode.ep.round()) {
        continue;
      }
      var days = date.difference(firstDate).inDays - anchorOffset;
      var time = anchor.add(Duration(days: days));
      if (time.isBefore(begin) || time.isBefore(anchor)) continue;
      if (end != null && time.isAfter(end)) continue;
      yield BmfBroadcast(
        time: time,
        episode: episode.ep.toInt(),
        upcoming: upcoming,
        nightMode: nightMode,
        usesEpisodeDates: true,
      );
    }
  }

  static DateTime? _episodeDate(String? value) {
    if (value == null || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
      return null;
    }
    var date = DateTime.tryParse('${value}T00:00:00Z');
    return date?.toIso8601String().substring(0, 10) == value ? date : null;
  }

  BmfBroadcast? _broadcastFor(
    BangumiDataItem item, {
    required DateTime at,
    required bool upcoming,
    required bool nightMode,
  }) {
    var slot = bangumiAirSlot(
      begin: item.begin,
      broadcast: item.broadcast,
      end: item.end,
      at: at,
      upcoming: upcoming,
      totalEpisodes: totalEpisodes,
      nightMode: nightMode,
    );
    if (slot == null) return null;
    return BmfBroadcast(
      time: slot.time,
      episode: bangumiEpisodeOnAir(
        firstAir: slot.firstAir,
        period: slot.period,
        day: bangumiCalendarStart(at: slot.time, nightMode: nightMode),
        total: totalEpisodes,
      )!,
      upcoming: upcoming,
      nightMode: nightMode,
    );
  }
}

class BmfBroadcast {
  final DateTime time;
  final int episode;
  final bool upcoming;
  final bool nightMode;
  final bool usesEpisodeDates;

  const BmfBroadcast({
    required this.time,
    required this.episode,
    required this.upcoming,
    this.nightMode = false,
    this.usesEpisodeDates = false,
  });

  String get label {
    var date = bangumiCalendarDate(at: time, nightMode: nightMode);
    var clock = formatBangumiAirClock(time, nightMode: nightMode);
    return '${upcoming ? '将播' : '已播'} '
        '${date.month}/${date.day} $clock · 第$episode话';
  }

  String get tooltip {
    var date = bangumiCalendarDate(at: time, nightMode: nightMode);
    var source = usesEpisodeDates
        ? '根据 Bangumi 正片章节日期与 BangumiData 放送时刻'
        : '根据本地 BangumiData 排期推算';
    return '${upcoming ? '即将一话' : '最近一话'}放送：'
        '${date.year}/${date.month}/${date.day} '
        '${formatBangumiAirClock(time, nightMode: nightMode)} · 第$episode话\n'
        '$source'
        '${nightMode ? '；修仙模式下 24:00–29:59 表示次日凌晨' : '，使用本地时间'}';
  }
}

// Project imports:
import '../../core/utils/bangumi_utils.dart';
import '../../models/bangumi/bangumi_data_model.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model_legacy.dart';
import '../../models/bangumi/request_subject.dart';

/// 日历补全结果，同时保留展示字段与成人向标记。
typedef BangumiCalendarSubject = ({
  BangumiLegacySubjectSmall subject,
  bool nsfw,
});

/// 首页日历条目：bgm 条目 + 本地时间的放送时刻
class BangumiCalendarItem {
  /// bgm 条目，供卡片展示与条目详情跳转
  final BangumiLegacySubjectSmall subject;

  /// 放送时刻（本地时间 `HH:mm`），无法解析时为 null
  final String? airClock;

  /// 该档期当天放送的话数，无法推算时为 null
  final int? episode;

  /// 本地收藏里是否标记为看过
  final bool watched;

  /// 是否在 BMF 订阅列表里
  final bool inBmf;

  /// 构造函数
  const BangumiCalendarItem({
    required this.subject,
    required this.airClock,
    required this.episode,
    this.watched = false,
    this.inBmf = false,
  });
}

/// 首页日历数据组装
///
/// 以本地 bangumi-data 为主：条目集合、星期归属与放送时刻由它决定；
/// bgm 按 subject id 补全展示字段与成人向标记，并核对明确的首播年份笔误。
class BangumiCalendarData {
  BangumiCalendarData._();

  /// 组装一周日历，索引 0=周一 ... 6=周日，按本地放送日归属。
  ///
  /// [items] 为本地 bangumi-data 在七天窗口内的候选条目；[siteMeta] 为站点
  /// 元数据，用于拼条目链接；[enrich] 为 bgm 条目（按 subject id 索引），
  /// 缺失时仅生成候选条目，确认成人向标记后才能展示；
  /// [finishedIds] 为已确认放完的条目，直接不排进日历。
  ///
  /// 缺少 bgm subject id、放送时刻无法解析的条目会被丢弃：它们既无法
  /// 打开条目详情，也无法放进某一天的排期。
  static List<List<BangumiCalendarItem>> buildDays({
    required List<BangumiDataItem> items,
    required Map<String, BangumiDataSite> siteMeta,
    required Map<int, BangumiCalendarSubject> enrich,
    Set<int> watchedIds = const {},
    Set<int> bmfIds = const {},
    Set<int> finishedIds = const {},
    DateTime? at,
    bool nightMode = false,
  }) {
    var days = List.generate(7, (_) => <BangumiCalendarItem>[]);
    var dayStarts = _dayStarts(at: at, nightMode: nightMode);
    var seen = <int>{};
    for (var item in items) {
      var id = subjectIdOf(item);
      if (id == null || finishedIds.contains(id)) continue;
      var detail = enrich[id];
      if (detail?.nsfw ?? false) continue;
      var bgm = detail?.subject;
      var schedule = _resolveSchedule(item, bgm);
      if (schedule == null) continue;
      var (firstAir: firstAir, anchor: anchor, lastAir: lastAir) = schedule;
      var weekday = bangumiCalendarDate(
        at: anchor,
        nightMode: nightMode,
      ).weekday;
      var day = dayStarts[weekday]!;
      var period =
          parseBangumiBroadcastPeriod(item.broadcast) ??
          const Duration(days: 7);
      var total = _totalEpisodes(bgm);
      // bangumi-data 的 end 常滞后；有总话数时按当季排期推末播，避免已完结
      // 仍按空 end 每周回流。长期番用 broadcast 锚点，不会被 begin 误伤。
      lastAir ??= _projectedLastAir(
        firstAir: firstAir,
        anchor: anchor,
        period: period,
        total: total,
        nightMode: nightMode,
      );
      if (!bangumiAirsOnDay(
            firstAir: firstAir,
            scheduleStart: anchor,
            day: day,
            lastAir: lastAir,
          ) ||
          !seen.add(id)) {
        continue;
      }
      // 星期与时刻按当季排期，话数从首播日期（放送日期）算起
      days[weekday - 1].add(
        BangumiCalendarItem(
          subject: _buildSubject(
            item: item,
            id: id,
            weekday: weekday,
            siteMeta: siteMeta,
            bgm: bgm,
            airDate: DateTime.tryParse(item.begin) == null
                ? ''
                : formatBangumiAirDate(firstAir.toIso8601String()),
          ),
          airClock: formatBangumiAirClock(anchor, nightMode: nightMode),
          episode: bangumiEpisodeOnAir(
            firstAir: firstAir,
            period: period,
            day: day,
            total: total,
          ),
          watched: watchedIds.contains(id),
          inBmf: bmfIds.contains(id),
        ),
      );
    }
    for (var day in days) {
      day.sort(compareItem);
    }
    return days;
  }

  /// 每个星期在滚动窗口里的起始时刻（1=周一 ... 7=周日）。
  ///
  /// 窗口与星期归属都按系统本地日期计算，与卡片显示的放送时刻保持一致。
  static Map<int, DateTime> _dayStarts({DateTime? at, bool nightMode = false}) {
    var now = at ?? DateTime.now();
    var start = bangumiCalendarDate(at: now, nightMode: nightMode);
    return {
      for (var weekday = 1; weekday <= 7; weekday++)
        weekday: bangumiCalendarStart(
          at: now,
          offset: (weekday - start.weekday + 7) % 7,
          nightMode: nightMode,
        ),
    };
  }

  /// 只修正能够由同一条目首播日期证实的一年笔误。日本首播日按 JST
  /// 对照，避免 UTC 跨日误判；begin 与 broadcast 必须是同一首播时刻，
  /// 因而不会改动多年后重播、长期番的当前季度锚点或正常跨年排期。
  static ({DateTime firstAir, DateTime anchor, DateTime? lastAir})?
  _resolveSchedule(BangumiDataItem item, BangumiLegacySubjectSmall? bgm) {
    var begin = DateTime.tryParse(item.begin);
    var anchor = parseBangumiBroadcastStart(item.broadcast) ?? begin;
    if (anchor == null) return null;
    var firstAir = begin ?? anchor;
    var lastAir = DateTime.tryParse(item.end);
    var date = bgm?.airDate ?? '';
    if (item.lang != 'ja' ||
        begin == null ||
        !firstAir.isAtSameMomentAs(anchor) ||
        !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date)) {
      return (firstAir: firstAir, anchor: anchor, lastAir: lastAir);
    }
    var official = DateTime.tryParse('${date}T00:00:00Z');
    var japan = firstAir.toUtc().add(const Duration(hours: 9));
    if (official == null ||
        official.toIso8601String().substring(0, 10) != date ||
        official.year != japan.year + 1 ||
        official.month != japan.month ||
        official.day != japan.day) {
      return (firstAir: firstAir, anchor: anchor, lastAir: lastAir);
    }
    // 保留排期的日本时分秒而不是将首播时刻改成零点。修正后的星期与
    // 本地放送日、末播推算、话数必须从同一个校正后的时间轴派生。
    var corrected = DateTime.utc(
      official.year,
      official.month,
      official.day,
      japan.hour,
      japan.minute,
      japan.second,
      japan.millisecond,
      japan.microsecond,
    ).subtract(const Duration(hours: 9));
    var shift = corrected.difference(firstAir);
    if (lastAir != null &&
        !lastAir.isBefore(firstAir) &&
        lastAir.isBefore(corrected)) {
      lastAir = lastAir.add(shift);
    }
    return (firstAir: corrected, anchor: corrected, lastAir: lastAir);
  }

  /// 该档期已知总话数，缺失或为 0 时返回 null。
  static int? _totalEpisodes(BangumiLegacySubjectSmall? bgm) {
    if (bgm == null) return null;
    var total = bgm.epsCount ?? 0;
    if (total <= 0) total = bgm.eps ?? 0;
    return total > 0 ? total : null;
  }

  /// 按当季排期推算末播时刻；总话数未知时返回 null。
  ///
  /// 与 [bangumiAirSlot] 一致：以 broadcast 锚点所在话数为起点，避免长期番
  /// 的 `begin` 把末播推到多年前。
  static DateTime? _projectedLastAir({
    required DateTime firstAir,
    required DateTime anchor,
    required Duration period,
    required int? total,
    required bool nightMode,
  }) {
    if (total == null || total <= 0) return null;
    var firstEpisode = bangumiEpisodeOnAir(
      firstAir: firstAir,
      period: period,
      day: bangumiCalendarStart(at: anchor, nightMode: nightMode),
    );
    if (firstEpisode == null || firstEpisode > total) return null;
    return anchor.add(period * (total - firstEpisode));
  }

  /// 待确认是否已放完的条目：id -> 放送周期。
  ///
  /// bangumi-data 的 `end` 更新滞后，季度刚完结的作品常常还是空值，于是会一直
  /// 留在日历里。这里先筛出可疑项：排期已经放完 bgm 登记的最后一话，且落后
  /// 不超过 [maxLag] 个周期（落后太多说明该条目长期停播，话数推算不可信，
  /// 不要动它）。筛出来的再用 bgm 章节数据确认，见 `BangumiCalendarEnricher.confirmFinished`。
  ///
  /// [weekday] 只统计这一天要展示的条目（1=周一 ... 7=周日），为空则统计全部；
  /// 首页按分组准备数据时只确认该分组里的条目。
  static Map<int, Duration> pendingFinished({
    required List<BangumiDataItem> items,
    required Map<int, BangumiCalendarSubject> enrich,
    int? weekday,
    int maxLag = 8,
    DateTime? at,
    bool nightMode = false,
  }) {
    var pending = <int, Duration>{};
    var today = bangumiCalendarStart(at: at, nightMode: nightMode);
    for (var item in items) {
      var id = subjectIdOf(item);
      if (id == null) continue;
      var detail = enrich[id];
      if (detail?.nsfw ?? false) continue;
      var total = _totalEpisodes(detail?.subject);
      if (total == null) continue;
      if (DateTime.tryParse(item.begin) == null) continue;
      var schedule = _resolveSchedule(item, detail?.subject);
      if (schedule == null) continue;
      var firstAir = schedule.firstAir;
      var anchor = schedule.anchor;
      if (weekday != null) {
        if (bangumiCalendarDate(at: anchor, nightMode: nightMode).weekday !=
            weekday) {
          continue;
        }
      }
      var period =
          parseBangumiBroadcastPeriod(item.broadcast) ??
          const Duration(days: 7);
      var finalAir = _projectedLastAir(
        firstAir: firstAir,
        anchor: anchor,
        period: period,
        total: total,
        nightMode: nightMode,
      );
      if (finalAir == null || !finalAir.isBefore(today)) continue;
      var lag = today.difference(finalAir).inSeconds / period.inSeconds;
      if (lag > maxLag) continue;
      pending[id] = period;
    }
    return pending;
  }

  /// 用 bgm 日历兜底：本地 bangumi-data 为空（首次安装或尚未同步）时，
  /// 沿用 bgm 的星期分组；成人向标记仍需由条目详情补全，放送时刻未知。
  static List<List<BangumiCalendarItem>> buildDaysFromRemote(
    List<BangumiCalendarRespData> remote, {
    Map<int, BangumiCalendarSubject> enrich = const {},
    Set<int> watchedIds = const {},
    Set<int> bmfIds = const {},
  }) {
    var days = List.generate(7, (_) => <BangumiCalendarItem>[]);
    for (var data in remote) {
      var index = data.weekday.id - 1;
      if (index < 0 || index > 6) continue;
      for (var item in data.items) {
        var detail = enrich[item.id];
        if (detail?.nsfw ?? false) continue;
        days[index].add(
          BangumiCalendarItem(
            subject: detail?.subject ?? item,
            airClock: null,
            episode: null,
            watched: watchedIds.contains(item.id),
            inBmf: bmfIds.contains(item.id),
          ),
        );
      }
    }
    for (var day in days) {
      day.sort(compareItem);
    }
    return days;
  }

  /// 首页仅展示已确认非成人向的条目，未知标记或详情请求失败时也不展示。
  ///
  /// 准备详情时将 [onlyVerified] 设为 false，保留待确认条目以便补全；
  /// 已知成人向条目始终排除，即使它在收藏或订阅列表中。
  /// [collectedIds] 非空时显示收藏与 BMF 订阅的并集。
  static List<BangumiCalendarItem> filterItems(
    List<BangumiCalendarItem> day, {
    required Map<int, BangumiCalendarSubject> enrich,
    Set<int>? collectedIds,
    bool onlyVerified = true,
  }) {
    return [
      for (var item in day)
        if (!(enrich[item.subject.id]?.nsfw ?? onlyVerified) &&
            (collectedIds == null ||
                collectedIds.contains(item.subject.id) ||
                item.inBmf))
          item,
    ];
  }

  /// 按放送时刻排序：看过的排该天最后，再看时刻未知的，同刻按 subject id。
  static int compareItem(BangumiCalendarItem a, BangumiCalendarItem b) {
    if (a.watched != b.watched) return a.watched ? 1 : -1;
    var left = a.airClock;
    var right = b.airClock;
    if (left != right) {
      if (left == null) return 1;
      if (right == null) return -1;
      var result = left.compareTo(right);
      if (result != 0) return result;
    }
    return a.subject.id.compareTo(b.subject.id);
  }

  /// 取条目在 bgm 的 subject id（bangumi-data 的 `bangumi` 站点 id）。
  static int? subjectIdOf(BangumiDataItem item) {
    for (var site in item.sites) {
      if (site.site != 'bangumi') continue;
      var id = int.tryParse(site.id ?? '');
      if (id != null) return id;
    }
    return null;
  }

  /// 把 bangumi-data 条目转成卡片所需的 bgm 条目结构。
  ///
  /// 使用同一校正后的首播日期，避免卡片日期与话数不一致。
  static BangumiLegacySubjectSmall _buildSubject({
    required BangumiDataItem item,
    required int id,
    required int weekday,
    required Map<String, BangumiDataSite> siteMeta,
    required BangumiLegacySubjectSmall? bgm,
    required String airDate,
  }) {
    var nameCn = _titleTranslate(item.titleTranslate);
    if (nameCn.isEmpty) nameCn = bgm?.nameCn ?? '';
    return BangumiLegacySubjectSmall(
      id: id,
      url: _subjectUrl(siteMeta, id),
      type: BangumiLegacySubjectType.anime,
      name: item.title,
      nameCn: nameCn,
      summary: bgm?.summary ?? '',
      airDate: airDate,
      airWeekday: weekday,
      images: bgm?.images,
      eps: bgm?.eps,
      epsCount: bgm?.epsCount,
      rating: bgm?.rating,
      rank: bgm?.rank,
      collection: bgm?.collection,
    );
  }

  /// 取 bangumi-data 的简体中文标题。
  static String _titleTranslate(BangumiDataItemTitleTranslate translate) {
    for (var title in translate.zh ?? const <String>[]) {
      if (title.isNotEmpty) return title;
    }
    return '';
  }

  /// 按 bangumi-data 站点模板拼条目链接。
  static String _subjectUrl(Map<String, BangumiDataSite> siteMeta, int id) {
    var template = siteMeta['bangumi']?.urlTemplate ?? '';
    if (template.isEmpty) return 'https://bangumi.tv/subject/$id';
    return template.replaceAll('{{id}}', '$id');
  }
}

// Project imports:
import '../../models/database/app_bmf_model.dart';
import 'bmf_subject_data.dart';

enum BmfConfigurationFilter { all, updates, incomplete }

enum BmfAssociationFilter {
  all('全部关联'),
  complete('RSS + 本地目录'),
  rssOnly('仅 RSS'),
  directoryOnly('仅本地目录'),
  unconfigured('尚未配置'),
  missingRss('缺少 RSS'),
  missingDirectory('缺少目录');

  const BmfAssociationFilter(this.label);
  final String label;
}

enum BmfUpdateFilter {
  all('全部更新方式'),
  automatic('自动更新 RSS'),
  manual('手动更新 RSS');

  const BmfUpdateFilter(this.label);
  final String label;
}

enum BmfBroadcastFilter {
  all('全部放送状态'),
  airing('仍在放送'),
  completed('已完结'),
  upcoming('尚未开播'),
  unknown('排期未知');

  const BmfBroadcastFilter(this.label);
  final String label;
}

enum BmfSortOrder {
  attention('待处理优先'),
  recentEpisode('最近一话放送'),
  nextEpisode('即将一话放送'),
  airDate('首播从新到旧'),
  rssPublished('最近资源发布'),
  title('标题 A → Z'),
  added('最近添加关联');

  const BmfSortOrder(this.label);
  final String label;

  String get description => switch (this) {
    attention => '待处理更新置顶，其次为 RSS 有资源、RSS 暂无资源、未关联 RSS；组内按季度及最近资源发布排列',
    recentEpisode => '按最近已放送一话的时间从新到旧排列，缺少排期的条目置后',
    nextEpisode => '按接下来一话的放送时间从近到远排列，暂无后续排期的条目置后',
    airDate => '只按首播日期排列，日期未知的条目置后',
    rssPublished => '只按 RSS 资源发布时间排列，没有发布记录的条目置后',
    title => '按显示标题排列，同名条目保持固定顺序',
    added => '按本地关联的创建顺序排列',
  };
}

class BmfFilterStats {
  final int total;
  final int updates;
  final int incomplete;

  const BmfFilterStats({this.total = 0, this.updates = 0, this.incomplete = 0});
}

class BmfQuarter {
  final int year;
  final int quarter;

  const BmfQuarter(this.year, this.quarter);

  static const all = BmfQuarter(0, 0);
  static const unknown = BmfQuarter(-1, 0);

  /// 季末最后一周提前首播的新番归入下一季，12 月末跨年。
  factory BmfQuarter.fromDate(DateTime date) {
    var seasonDate = date.month % 3 == 0 && date.day >= 25
        ? DateTime(date.year, date.month + 1)
        : date;
    return BmfQuarter(seasonDate.year, ((seasonDate.month - 1) ~/ 3) + 1);
  }

  /// 当前季度按日历计算，提前首播不会提前切换「本季」。
  factory BmfQuarter.current({DateTime? now}) {
    var date = now ?? DateTime.now();
    return BmfQuarter(date.year, ((date.month - 1) ~/ 3) + 1);
  }

  String get label => switch (this) {
    all => '全部季度',
    unknown => '首播日期未知',
    _ => '$year 年 ${(quarter - 1) * 3 + 1} 月番',
  };

  int get index => year * 4 + quarter;

  @override
  bool operator ==(Object other) =>
      other is BmfQuarter && other.year == year && other.quarter == quarter;

  @override
  int get hashCode => Object.hash(year, quarter);
}

/// 配置、季度、搜索先组合，再统计快捷筛选数量；排序使用独立的数据维度。
class BmfFilterModel {
  BmfFilterModel({DateTime? now}) {
    selectCurrentQuarter(now: now);
  }

  List<AppBmfModel> filteredList = [];
  BmfFilterStats filterStats = const BmfFilterStats();
  int totalCount = 0;
  BmfConfigurationFilter configurationFilter = BmfConfigurationFilter.all;
  BmfAssociationFilter associationFilter = BmfAssociationFilter.all;
  BmfUpdateFilter updateFilter = BmfUpdateFilter.all;
  BmfBroadcastFilter broadcastFilter = BmfBroadcastFilter.all;

  /// null 表示全选，空集合表示未选任何项。
  Set<int>? _selectedYears;
  Set<int>? _selectedSeasons;
  Set<int>? get selectedYears => _selectedYears;
  Set<int>? get selectedSeasons => _selectedSeasons;
  BmfQuarter? _currentQuarter;
  BmfQuarter? get currentQuarter => _currentQuarter;
  BmfSortOrder sortOrder = BmfSortOrder.attention;
  List<int> yearOptions = [];
  String searchQuery = '';
  final Map<int, BmfSubjectData> subjectData = {};
  final Map<int, int> pendingCounts = {};
  final Map<int, int> rssItemCounts = {};
  final Map<int, DateTime> latestUpdateTimes = {};
  final Map<int, BmfBroadcast> recentBroadcasts = {};
  final Map<int, BmfBroadcast> nextBroadcasts = {};
  bool nightMode = false;

  /// 其他排序默认显示下一话，已经播完的条目显示最近一话。
  BmfBroadcast? broadcastFor(AppBmfModel item) => switch (sortOrder) {
    BmfSortOrder.recentEpisode => recentBroadcasts[item.subject],
    BmfSortOrder.nextEpisode => nextBroadcasts[item.subject],
    _ => nextBroadcasts[item.subject] ?? recentBroadcasts[item.subject],
  };

  /// 已有放送记录且所有排期均因末播日期或总话数结束，才确认完结。
  BmfBroadcast? completedBroadcastFor(AppBmfModel item) {
    if (nextBroadcasts.containsKey(item.subject)) return null;
    var recent = recentBroadcasts[item.subject];
    return recent != null &&
            (subjectData[item.subject]?.canConfirmCompletion(recent) ?? false)
        ? recent
        : null;
  }

  static bool hasRss(AppBmfModel item) => item.rss?.trim().isNotEmpty ?? false;

  static bool hasDirectory(AppBmfModel item) =>
      item.download?.trim().isNotEmpty ?? false;

  String titleFor(AppBmfModel item) {
    var title = item.title?.trim();
    if (title != null && title.isNotEmpty) return title;
    return subjectData[item.subject]?.names.firstOrNull ?? '未命名番剧';
  }

  String? airDateFor(AppBmfModel item) {
    return parseAirDate(item.airDate) != null
        ? item.airDate
        : subjectData[item.subject]?.airDate;
  }

  /// 不把不完整/非法日期自动纠正到另一个月或另一个季度。
  static DateTime? parseAirDate(String? value) {
    var match = RegExp(
      r'^(\d{4})-(\d{2})(?:-(\d{2}))?$',
    ).firstMatch(value?.trim() ?? '');
    if (match == null) return null;
    var year = int.parse(match[1]!);
    var month = int.parse(match[2]!);
    var day = int.parse(match[3] ?? '1');
    if (year < 1 || month < 1 || month > 12 || day < 1) return null;
    var date = DateTime(year, month, day);
    return date.month == month && date.day == day ? date : null;
  }

  BmfQuarter quarterFor(AppBmfModel item) {
    var date = parseAirDate(airDateFor(item));
    return date == null ? BmfQuarter.unknown : BmfQuarter.fromDate(date);
  }

  bool get hasActiveFilters =>
      configurationFilter != BmfConfigurationFilter.all ||
      associationFilter != BmfAssociationFilter.all ||
      updateFilter != BmfUpdateFilter.all ||
      broadcastFilter != BmfBroadcastFilter.all ||
      selectedYears != null ||
      selectedSeasons != null ||
      searchQuery.trim().isNotEmpty;

  bool get hasOnlyUnknownYear =>
      selectedYears?.length == 1 &&
      selectedYears!.contains(BmfQuarter.unknown.year);

  void selectYears(Set<int>? years) {
    _currentQuarter = null;
    _selectedYears = years == null ? null : Set.of(years);
    if (hasOnlyUnknownYear) _selectedSeasons = null;
  }

  void selectSeasons(Set<int>? seasons) {
    _currentQuarter = null;
    _selectedSeasons = seasons == null ? null : Set.of(seasons);
  }

  void selectCurrentQuarter({DateTime? now}) {
    var current = BmfQuarter.current(now: now);
    _currentQuarter = current;
    _selectedYears = {current.year};
    _selectedSeasons = {current.quarter};
  }

  void resetFilters() {
    configurationFilter = BmfConfigurationFilter.all;
    associationFilter = BmfAssociationFilter.all;
    updateFilter = BmfUpdateFilter.all;
    broadcastFilter = BmfBroadcastFilter.all;
    _currentQuarter = null;
    _selectedYears = null;
    _selectedSeasons = null;
    searchQuery = '';
  }

  bool _matchesPeriod(AppBmfModel item) {
    var premiere = quarterFor(item);
    if ((_selectedYears?.contains(premiere.year) ?? true) &&
        (_selectedSeasons?.contains(premiere.quarter) ?? true)) {
      return true;
    }
    // 仅「只看本季」纳入跨季番。季末提前首播仍归下一季，续播按实际日期。
    var current = _currentQuarter;
    if (current == null || premiere.index > current.index) return false;
    bool inQuarter(BmfBroadcast? broadcast) =>
        broadcast != null &&
        BmfQuarter.current(now: broadcast.time.toLocal()) == current;
    return inQuarter(recentBroadcasts[item.subject]) ||
        inQuarter(nextBroadcasts[item.subject]);
  }

  void applyFilter(List<AppBmfModel> bmfList, {DateTime? now}) {
    totalCount = bmfList.length;
    var at = now ?? DateTime.now();
    recentBroadcasts.clear();
    nextBroadcasts.clear();
    for (var item in bmfList) {
      var data = subjectData[item.subject];
      var recent = data?.broadcastAt(
        at: at,
        upcoming: false,
        nightMode: nightMode,
      );
      var next = data?.broadcastAt(
        at: at,
        upcoming: true,
        nightMode: nightMode,
      );
      if (recent != null) recentBroadcasts[item.subject] = recent;
      if (next != null) nextBroadcasts[item.subject] = next;
    }
    var today = DateTime(at.year, at.month, at.day);
    var current = BmfQuarter.current(now: at);
    if (_currentQuarter != null && _currentQuarter != current) {
      selectCurrentQuarter(now: at);
    }
    var years = bmfList.map((item) => quarterFor(item).year).toSet()
      ..add(current.year);
    // 保留当前选择，让删除最后一条结果后的筛选仍可清除。
    years.addAll(selectedYears ?? const {});
    yearOptions = years.toList()..sort((a, b) => b.compareTo(a));

    var queries = searchQuery.trim().toLowerCase().split(RegExp(r'\s+'));
    var scoped = bmfList.where((item) {
      if (!_matchesPeriod(item)) return false;
      var searchText = [
        titleFor(item),
        item.subject.toString(),
        ...?subjectData[item.subject]?.names,
      ].join(' ').toLowerCase();
      if (!queries.every(searchText.contains)) return false;
      var rss = hasRss(item);
      var directory = hasDirectory(item);
      var matchesAssociation = switch (associationFilter) {
        BmfAssociationFilter.all => true,
        BmfAssociationFilter.complete => rss && directory,
        BmfAssociationFilter.rssOnly => rss && !directory,
        BmfAssociationFilter.directoryOnly => !rss && directory,
        BmfAssociationFilter.unconfigured => !rss && !directory,
        BmfAssociationFilter.missingRss => !rss,
        BmfAssociationFilter.missingDirectory => !directory,
      };
      var matchesUpdate = switch (updateFilter) {
        BmfUpdateFilter.all => true,
        BmfUpdateFilter.automatic => rss && item.autoUpdate,
        BmfUpdateFilter.manual => rss && !item.autoUpdate,
      };
      var hasRecentBroadcast = recentBroadcasts.containsKey(item.subject);
      var hasNextBroadcast = nextBroadcasts.containsKey(item.subject);
      var matchesBroadcast = switch (broadcastFilter) {
        BmfBroadcastFilter.all => true,
        BmfBroadcastFilter.airing => hasRecentBroadcast && hasNextBroadcast,
        BmfBroadcastFilter.completed => hasRecentBroadcast && !hasNextBroadcast,
        BmfBroadcastFilter.upcoming => !hasRecentBroadcast && hasNextBroadcast,
        BmfBroadcastFilter.unknown => !hasRecentBroadcast && !hasNextBroadcast,
      };
      return matchesAssociation && matchesUpdate && matchesBroadcast;
    }).toList();

    bool hasUpdates(AppBmfModel item) =>
        hasRss(item) && (pendingCounts[item.subject] ?? 0) > 0;
    bool incomplete(AppBmfModel item) => !hasRss(item) || !hasDirectory(item);
    filterStats = BmfFilterStats(
      total: scoped.length,
      updates: scoped.where(hasUpdates).length,
      incomplete: scoped.where(incomplete).length,
    );
    filteredList = scoped.where((item) {
      return switch (configurationFilter) {
        BmfConfigurationFilter.all => true,
        BmfConfigurationFilter.updates => hasUpdates(item),
        BmfConfigurationFilter.incomplete => incomplete(item),
      };
    }).toList()..sort((a, b) => _compare(a, b, current, today));
  }

  int _compare(
    AppBmfModel a,
    AppBmfModel b,
    BmfQuarter current,
    DateTime today,
  ) {
    var result = 0;
    switch (sortOrder) {
      case BmfSortOrder.recentEpisode:
        result = _compareDates(
          recentBroadcasts[a.subject]?.time,
          recentBroadcasts[b.subject]?.time,
        );
      case BmfSortOrder.nextEpisode:
        var aTime = nextBroadcasts[a.subject]?.time;
        var bTime = nextBroadcasts[b.subject]?.time;
        result = aTime == null
            ? (bTime == null ? 0 : 1)
            : bTime == null
            ? -1
            : aTime.compareTo(bTime);
      case BmfSortOrder.attention:
        int resourcePriority(AppBmfModel item) {
          if (!hasRss(item)) return 3;
          if ((pendingCounts[item.subject] ?? 0) > 0) return 0;
          return (rssItemCounts[item.subject] ?? 0) > 0 ? 1 : 2;
        }
        result = resourcePriority(a).compareTo(resourcePriority(b));
        if (result != 0) return result;
        var aQuarter = quarterFor(a);
        var bQuarter = quarterFor(b);
        var aDate = parseAirDate(airDateFor(a));
        var bDate = parseAirDate(airDateFor(b));
        int priority(BmfQuarter quarter, DateTime? date) => date == null
            ? 3
            : date.isAfter(today)
            ? 1
            : quarter == current
            ? 0
            : 2;
        var aPriority = priority(aQuarter, aDate);
        var bPriority = priority(bQuarter, bDate);
        result = aPriority.compareTo(bPriority);
        if (result != 0) return result;
        if (aPriority == 1) {
          result = aDate!.compareTo(bDate!);
          break;
        }
        result = bQuarter.index.compareTo(aQuarter.index);
        if (result != 0) return result;
        result = _compareDates(
          hasRss(a) ? latestUpdateTimes[a.subject] : null,
          hasRss(b) ? latestUpdateTimes[b.subject] : null,
        );
        if (result != 0) return result;
        result = _compareDates(aDate, bDate);
      case BmfSortOrder.airDate:
        result = _compareDates(
          parseAirDate(airDateFor(a)),
          parseAirDate(airDateFor(b)),
        );
      case BmfSortOrder.rssPublished:
        result = _compareDates(
          hasRss(a) ? latestUpdateTimes[a.subject] : null,
          hasRss(b) ? latestUpdateTimes[b.subject] : null,
        );
      case BmfSortOrder.added:
        result = b.id.compareTo(a.id);
      case BmfSortOrder.title:
        break;
    }
    if (result != 0) return result;
    result = titleFor(a).toLowerCase().compareTo(titleFor(b).toLowerCase());
    return result != 0 ? result : a.subject.compareTo(b.subject);
  }

  static int _compareDates(DateTime? a, DateTime? b) {
    if (a == null) return b == null ? 0 : 1;
    return b == null ? -1 : b.compareTo(a);
  }
}

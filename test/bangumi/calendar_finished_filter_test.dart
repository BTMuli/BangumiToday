// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/bangumi/bangumi_data_model.dart';
import 'package:bangumi_today/models/bangumi/bangumi_enum.dart';
import 'package:bangumi_today/models/bangumi/bangumi_model_legacy.dart';
import 'package:bangumi_today/pages/bangumi_calendar/bangumi_calendar_data.dart';

BangumiDataItem _item({
  required int id,
  required DateTime begin,
  DateTime? broadcast,
  String end = '',
  String period = 'P7D',
}) {
  var start = broadcast ?? begin;
  return BangumiDataItem(
    title: 'subject-$id',
    titleTranslate: BangumiDataItemTitleTranslate(zh: ['条目$id']),
    type: 'tv',
    lang: 'ja',
    officialSite: '',
    begin: begin.toUtc().toIso8601String(),
    broadcast: 'R/${start.toUtc().toIso8601String()}/$period',
    end: end,
    comment: null,
    sites: [
      BangumiDataItemSite(
        site: 'bangumi',
        id: '$id',
        begin: null,
        broadcast: null,
      ),
    ],
  );
}

BangumiCalendarSubject _enrich(
  int id, {
  required int total,
  String airDate = '',
}) {
  return (
    nsfw: false,
    subject: BangumiLegacySubjectSmall(
      id: id,
      url: 'https://bangumi.tv/subject/$id',
      type: BangumiLegacySubjectType.anime,
      name: 'subject-$id',
      nameCn: '条目$id',
      summary: '',
      airDate: airDate,
      airWeekday: 1,
      images: null,
      eps: total,
      epsCount: total,
      rating: null,
      rank: null,
      collection: null,
    ),
  );
}

void main() {
  test('end 为空但总话数已放完时，不再进入本周日历', () {
    // 2026-07-07 周二首播，12 话每周，末播约 9/22；观察日 11/5 应已结束。
    var begin = DateTime.utc(2026, 7, 7, 13);
    var days = BangumiCalendarData.buildDays(
      items: [_item(id: 1001, begin: begin)],
      siteMeta: const {},
      enrich: {1001: _enrich(1001, total: 12)},
      at: DateTime(2026, 11, 5, 15),
    );

    expect(days.every((day) => day.isEmpty), isTrue);
  });

  test('2027年首播年份笔误不显示假第52话，校正后三部作品从第1话开始', () {
    var cases = [
      (705345, DateTime.utc(2026, 1, 10, 14, 45), '2027-01-10', 0),
      (619074, DateTime.utc(2026, 1, 7, 16, 23), '2027-01-08', 0),
      (598013, DateTime.utc(2026, 1, 7, 13, 30), '2027-01-07', 12),
    ];
    var items = [
      for (var (id, begin, _, _) in cases) _item(id: id, begin: begin),
    ];
    var enrich = {
      for (var (id, _, date, total) in cases)
        id: _enrich(id, total: total, airDate: date),
    };
    var before = BangumiCalendarData.buildDays(
      items: items,
      siteMeta: const {},
      enrich: enrich,
      at: DateTime(2026, 12, 30, 12),
    );
    expect(before.expand((day) => day), isEmpty);
    for (var (id, begin, _, _) in cases) {
      var corrected = DateTime.utc(
        begin.year + 1,
        begin.month,
        begin.day,
        begin.hour,
        begin.minute,
      );
      var first = BangumiCalendarData.buildDays(
        items: items,
        siteMeta: const {},
        enrich: enrich,
        at: corrected.toLocal(),
      );
      var entry = first[corrected.toLocal().weekday - 1].singleWhere(
        (item) => item.subject.id == id,
      );
      expect(entry.episode, 1);
      expect(
        entry.subject.airDate,
        corrected.toLocal().toIso8601String().substring(0, 10),
      );
      var next = BangumiCalendarData.buildDays(
        items: items,
        siteMeta: const {},
        enrich: enrich,
        at: corrected.add(const Duration(days: 7)).toLocal(),
      );
      expect(
        next
            .expand((day) => day)
            .singleWhere((item) => item.subject.id == id)
            .episode,
        2,
      );
    }
    expect(
      BangumiCalendarData.pendingFinished(
        items: items,
        enrich: enrich,
        at: DateTime(2027, 1, 10, 12),
      ),
      isEmpty,
    );
  });

  test('日本日期正常跨年、重播与长期番锚点不被年份校正改写', () {
    var crossYear = DateTime.utc(2026, 12, 31, 16, 30);
    var rerun = DateTime.utc(2026, 10, 7, 13);
    var older = DateTime.utc(2026, 1, 10, 14, 45);
    var season = DateTime.utc(2027, 1, 10, 14, 45);
    for (var (item, detail, at) in [
      (
        _item(id: 101, begin: crossYear),
        _enrich(101, total: 12, airDate: '2027-01-01'),
        crossYear,
      ),
      (
        _item(id: 102, begin: rerun),
        _enrich(102, total: 12, airDate: '2022-07-25'),
        rerun,
      ),
      (
        _item(id: 103, begin: older, broadcast: season),
        _enrich(103, total: 100, airDate: '2027-01-10'),
        season,
      ),
    ]) {
      var days = BangumiCalendarData.buildDays(
        items: [item],
        siteMeta: const {},
        enrich: {detail.subject.id: detail},
        at: at.toLocal(),
      );
      var entry = days.expand((day) => day).single;
      expect(
        entry.subject.airDate,
        DateTime.parse(item.begin).toLocal().toIso8601String().substring(0, 10),
      );
    }
  });

  test('无有效 begin 时不以 broadcast 冒充首播日期', () {
    var anchor = DateTime.utc(2027, 1, 10, 14, 45);
    var item = _item(id: 111, begin: anchor)..begin = 'invalid';
    var days = BangumiCalendarData.buildDays(
      items: [item],
      siteMeta: const {},
      enrich: {111: _enrich(111, total: 0)},
      at: anchor.toLocal(),
    );
    expect(days.expand((day) => day).single.subject.airDate, isEmpty);
  });

  test('当季仍在放送时保留在对应星期', () {
    var begin = DateTime.utc(2026, 10, 7, 13);
    var days = BangumiCalendarData.buildDays(
      items: [_item(id: 1002, begin: begin)],
      siteMeta: const {},
      enrich: {1002: _enrich(1002, total: 12)},
      at: DateTime(2026, 11, 5, 15),
    );

    expect(
      days.expand((day) => day).map((item) => item.subject.id),
      contains(1002),
    );
  });

  test('长期番按 broadcast 锚点推末播，不被多年前的 begin 误杀', () {
    var begin = DateTime.utc(2020, 1, 7, 13);
    // 本季新锚点：总话数按当季续算，避免 begin 把末播推到多年前
    var season = DateTime.utc(2026, 10, 7, 13);
    var days = BangumiCalendarData.buildDays(
      items: [_item(id: 1003, begin: begin, broadcast: season)],
      siteMeta: const {},
      enrich: {1003: _enrich(1003, total: 360)},
      at: DateTime(2026, 11, 5, 15),
    );

    expect(
      days.expand((day) => day).map((item) => item.subject.id),
      contains(1003),
    );
  });
}

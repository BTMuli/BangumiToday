// Dart imports:
import 'dart:io';

// Package imports:
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive_ce.dart';

// Project imports:
import 'package:bangumi_today/core/platform_capabilities.dart';
import 'package:bangumi_today/models/hive/nav_model.dart';
import 'package:bangumi_today/store/nav_store.dart';

void main() {
  late Directory workspace;
  late ProviderContainer container;
  setUp(() async {
    var root = await Directory(
      'temp/download-navigation-test',
    ).create(recursive: true);
    workspace = await root.createTemp('case-');
    Hive.init(workspace.path);
    if (!Hive.isAdapterRegistered(0)) {
      Hive.registerAdapter(BtmAppNavItemAdapter());
    }
    var box = await Hive.openBox<BtmAppNavHive>('nav');
    await box.put('42', const BtmAppNavHive(title: '已有条目', subjectId: 42));
    container = ProviderContainer();
  });
  tearDown(() async {
    container.dispose();
    await Hive.close();
    await workspace.delete(recursive: true);
  });

  test('恢复导航按条目编号排序，仅删除超额记录，不重写已有条目', () async {
    var box = Hive.box<BtmAppNavHive>('nav');
    const last = BTNavNotifier.maxDynamicItems + 2;
    await box.putAll({
      for (var id = last; id > 0; id--)
        '$id': BtmAppNavHive(title: ' 条目 $id ', subjectId: id),
    });
    var events = <BoxEvent>[];
    var subscription = box.watch().listen(events.add);
    var initial = container.read(navStoreProvider);
    await box.flush();
    await subscription.cancel();
    expect(events.where((event) => !event.deleted), isEmpty);
    expect(box.length, BTNavNotifier.maxDynamicItems);
    expect(initial.navItems.first.title, '条目 3');
    expect(initial.navItems.last.subjectId, last);
    expect(initial.aliveKeys, ['const_0']);

    // 访问最早的条目后，下一次淘汰应跳过它。
    var notifier = container.read(navStoreProvider.notifier);
    notifier.goIndex(initial.topNavCount);
    notifier.addNavItemB(subject: last + 1);
    expect(box.containsKey('3'), isTrue);
    expect(box.containsKey('4'), isFalse);
    expect(container.read(navStoreProvider).navItems.last.subjectId, last + 1);
  });

  test('批量关闭只发布最终状态，保留选中页和设置页的位置', () {
    var notifier = container.read(navStoreProvider.notifier);
    notifier.addNavItemB(subject: 43);
    notifier.addNavItemB(subject: 44);
    notifier.addNavItemB(subject: 43);
    var changes = <BTNavState>[];
    container.listen(navStoreProvider, (_, next) => changes.add(next));
    notifier.removeNavItemOthers('subjectDetail_43');
    var kept = changes.single;
    expect(kept.navItems.single.subjectId, 43);
    expect(kept.curIndex, kept.topNavCount);
    expect(kept.aliveKeys, ['const_0', 'subjectDetail_43']);
    expect(Hive.box<BtmAppNavHive>('nav').keys, ['43']);

    notifier.goToSettings();
    notifier.removeAllNavItems();
    var last = changes.last;
    expect(last.navItems, isEmpty);
    expect(last.pageKeyForIndex(last.curIndex), BTNavNotifier.settingsPageKey);
  });

  test('下载、播放入口、持久条目与设置页的索引不重叠', () {
    var notifier = container.read(navStoreProvider.notifier);
    var initial = container.read(navStoreProvider);
    var count =
        3 + (supportsDownloadEngine ? 1 : 0) + (supportsPlaybackWindow ? 0 : 1);
    expect(initial.topNavCount, count);
    if (supportsPlaybackWindow) expect(initial.topNavCount, 4);
    expect(initial.navItems.single.subjectId, 42);
    expect(initial.pageKeyForIndex(count), 'subjectDetail_42');
    expect(notifier.goToDownload(), supportsDownloadEngine);
    if (supportsDownloadEngine) expect(notifier.curIndex, 2);
    if (!supportsPlaybackWindow) {
      notifier.goToPlayback();
      expect(notifier.curIndex, count - 1);
      expect(
        container.read(navStoreProvider).pageKeyForIndex(count - 1),
        'const_${count - 1}',
      );
    } else {
      var beforePlayback = notifier.curIndex;
      notifier.goToPlayback();
      expect(notifier.curIndex, beforePlayback);
      expect(container.read(navStoreProvider).playbackIndex, -1);
    }
    notifier.goToSettings();
    expect(notifier.curIndex, count + 1);
    expect(
      container.read(navStoreProvider).pageKeyForIndex(notifier.curIndex),
      BTNavNotifier.settingsPageKey,
    );
  });

  test('新增和关闭动态条目不改变播放入口和原有页面键', () {
    var notifier = container.read(navStoreProvider.notifier);
    var count = container.read(navStoreProvider).topNavCount;
    notifier.addNavItemB(subject: 99, paneTitle: '新增条目');
    expect(notifier.curIndex, count + 1);
    notifier.removeNavItem(
      '新增条目',
      type: BtmAppNavItemType.subject,
      param: 'subjectDetail_99',
    );
    var state = container.read(navStoreProvider);
    expect(state.topNavCount, count);
    expect(state.navItems.length, 1);
    expect(state.pageKeyForIndex(count), 'subjectDetail_42');
    expect(state.playbackIndex, supportsPlaybackWindow ? -1 : count - 1);
  });
}

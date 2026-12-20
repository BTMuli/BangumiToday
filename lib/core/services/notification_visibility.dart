// Flutter imports:
import 'package:flutter/widgets.dart';

/// 系统通知对应的页面内容。没有对应内容的通知（如操作失败）始终保留。
sealed class BTNotificationTarget {
  const BTNotificationTarget();
}

class CalendarUpdate extends BTNotificationTarget {
  const CalendarUpdate();
}

class DownloadCompletion extends BTNotificationTarget {
  const DownloadCompletion(this.taskId);

  final String taskId;
}

class RssUpdate extends BTNotificationTarget {
  const RssUpdate(this.subscriptionIds);

  final Set<int> subscriptionIds;

  /// 共用 feed 的多个订阅可能合并成一条通知，不能漏掉其他来源。
  bool onlyFor(int? id) =>
      subscriptionIds.length == 1 && subscriptionIds.contains(id);
}

/// 仅当前台页面已呈现对应内容时，才省略系统提醒。
abstract final class BTNotificationVisibility {
  static final _visible = <bool Function(BTNotificationTarget)>{};

  static void setVisible(
    bool Function(BTNotificationTarget) displays, {
    required bool visible,
  }) {
    if (visible) {
      _visible.add(displays);
    } else {
      _visible.remove(displays);
    }
  }

  static bool covers(BTNotificationTarget? target) =>
      target != null &&
      _visible.isNotEmpty &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      _visible.any((displays) => displays(target));
}

/// 主导航和内层页签均通过 TickerMode 隐藏保活页面。
mixin BTNotificationView<T extends StatefulWidget> on State<T> {
  bool displaysNotification(BTNotificationTarget target);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    BTNotificationVisibility.setVisible(
      displaysNotification,
      visible: TickerMode.valuesOf(context).enabled,
    );
  }

  @override
  void dispose() {
    BTNotificationVisibility.setVisible(displaysNotification, visible: false);
    super.dispose();
  }
}

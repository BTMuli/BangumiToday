// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Package imports:
import 'package:local_notifier/local_notifier.dart';

// Project imports:
import '../logging/log_tool.dart';
import 'notification_visibility.dart';

typedef BTNotificationAction = ({String label, VoidCallback onClick});
typedef _QueuedNotification = ({
  LocalNotification notification,
  BTNotificationTarget? target,
  Future<void> Function()? prepare,
});

/// 通知队列
class BTNotifierQueue extends ChangeNotifier {
  BTNotifierQueue._();

  static final BTNotifierQueue _instance = BTNotifierQueue._();

  /// 获取实例
  factory BTNotifierQueue() => _instance;

  final List<_QueuedNotification> _notifications = [];
  bool _showing = false;

  /// 定时器
  Timer? _timer;

  /// 初始化
  Future<void> initTimer() async {
    _timer = Timer.periodic(const Duration(seconds: 5), (timer) async {
      if (_showing) return;
      _showing = true;
      try {
        while (_notifications.isNotEmpty) {
          var entry = _notifications.removeAt(0);
          if (await _showIfNeeded(entry)) break;
          // LocalNotification 构造时就注册了监听，跳过展示时需要解绑。
          localNotifier.removeListener(entry.notification);
        }
      } catch (error) {
        BTLogTool.error('显示系统通知失败：$error');
      } finally {
        if (_notifications.isEmpty) timer.cancel();
        _showing = false;
        notifyListeners();
      }
    });
  }

  /// 排队和加载下载操作期间都可能切换页面。
  Future<bool> _showIfNeeded(_QueuedNotification entry) async {
    if (BTNotificationVisibility.covers(entry.target)) return false;
    if (entry.prepare != null) {
      await entry.prepare!().catchError((Object error) {
        BTLogTool.warn('加载通知操作失败：$error');
      });
      if (BTNotificationVisibility.covers(entry.target)) return false;
    }
    await entry.notification.show();
    return true;
  }

  /// 添加通知
  Future<void> add(
    LocalNotification notification, {
    BTNotificationTarget? target,
    Future<void> Function()? prepare,
  }) async {
    _notifications.add((
      notification: notification,
      target: target,
      prepare: prepare,
    ));
    if (_timer == null || !_timer!.isActive) {
      await initTimer();
    }
    notifyListeners();
  }

  /// 获取通知
  List<LocalNotification> get notifications =>
      _notifications.map((entry) => entry.notification).toList();
}

/// 应用通知工具，负责调用系统通知服务
class BTNotifierTool {
  BTNotifierTool._();

  /// 初始化
  static Future<void> init() async {
    await localNotifier.setup(appName: 'BangumiToday');
  }

  /// 通知队列
  static final _notifications = BTNotifierQueue();

  /// 创建通知
  /// 必需的是 title 和 body
  /// 在出队时加载操作，避免排队期间文件或关联条目发生变化。
  static Future<void> showMini({
    required String title,
    required String body,
    BTNotificationTarget? target,
    void Function()? onClick,
    Future<List<BTNotificationAction>> Function()? loadActions,
  }) async {
    if (BTNotificationVisibility.covers(target)) return;
    var notification = LocalNotification(title: title, body: body);
    notification.onClick = onClick;
    Future<void> prepare() async {
      var actions = await loadActions!();
      notification.actions = [
        for (var action in actions) LocalNotificationAction(text: action.label),
      ];
      notification.onClick ??= actions.firstOrNull?.onClick;
      notification.onClickAction = (index) {
        if (index >= 0 && index < actions.length) actions[index].onClick();
      };
    }

    await _notifications.add(
      notification,
      target: target,
      prepare: loadActions == null ? null : prepare,
    );
  }
}

// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Package imports:
import 'package:local_notifier/local_notifier.dart';

// Project imports:
import '../logging/log_tool.dart';

typedef BTNotificationAction = ({String label, VoidCallback onClick});
typedef _QueuedNotification = ({
  LocalNotification notification,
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
      if (_notifications.isEmpty) {
        timer.cancel();
        return;
      }
      _showing = true;
      var entry = _notifications.first;
      try {
        await entry.prepare?.call().catchError((Object error) {
          BTLogTool.warn('加载通知操作失败：$error');
        });
        await entry.notification.show();
      } catch (error) {
        BTLogTool.error('显示系统通知失败：$error');
      } finally {
        _notifications.removeAt(0);
        _showing = false;
        notifyListeners();
      }
    });
  }

  /// 添加通知
  Future<void> add(
    LocalNotification notification, {
    Future<void> Function()? prepare,
  }) async {
    _notifications.add((notification: notification, prepare: prepare));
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
    void Function()? onClick,
    Future<List<BTNotificationAction>> Function()? loadActions,
  }) async {
    var notification = LocalNotification(title: title, body: body);
    notification.onClick = onClick;
    Future<void> prepare() async {
      if (loadActions == null) return;
      var actions = await loadActions();
      notification.actions = [
        for (var action in actions) LocalNotificationAction(text: action.label),
      ];
      notification.onClick ??= actions.firstOrNull?.onClick;
      notification.onClickAction = (index) {
        if (index >= 0 && index < actions.length) actions[index].onClick();
      };
    }

    await _notifications.add(notification, prepare: prepare);
  }
}

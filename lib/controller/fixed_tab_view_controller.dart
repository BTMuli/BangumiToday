// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

/// 固定业务标签的顺序，避免拖动后改变各索引对应的页面。
class FixedTabViewController extends TabViewController {
  FixedTabViewController({super.initialTabs});

  // fluent_ui 4.18 起即使未提供 onReorder，也会调用控制器的 move。
  @override
  void move(int oldIndex, int newIndex) {}
}

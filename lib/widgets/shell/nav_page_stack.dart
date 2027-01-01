// Flutter imports:
import 'package:flutter/rendering.dart';

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

/// 按稳定 page key 保活的导航内容栈。
///
/// Fluent `NavigationView` 默认用 `selected` 索引起 `AnimatedSwitcher`，
/// 切页或前面的侧边项被删除导致索引前移时都会拆掉旧页面。此组件把已访问
/// 页面留在树里，只切换可见性。
class NavPageEntry {
  const NavPageEntry({required this.pageKey, required this.body});

  final String pageKey;
  final Widget body;
}

class NavPageStack extends StatelessWidget {
  const NavPageStack({
    super.key,
    required this.selectedKey,
    required this.pages,
  });

  final String selectedKey;
  final List<NavPageEntry> pages;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        for (var page in pages)
          _PageOffstage(
            key: ValueKey(page.pageKey),
            offstage: page.pageKey != selectedKey,
            child: TickerMode(
              enabled: page.pageKey == selectedKey,
              child: page.body,
            ),
          ),
      ],
    );
  }
}

/// 调整窗口大小时，隐藏页仍按上次显示的尺寸处理自身更新。
/// 再次显示时由 Offstage 在绘制前按当前窗口尺寸布局。
class _PageOffstage extends Offstage {
  const _PageOffstage({
    required super.key,
    required super.offstage,
    required super.child,
  });

  @override
  RenderOffstage createRenderObject(BuildContext context) =>
      _RenderPageOffstage(offstage: offstage);
}

class _RenderPageOffstage extends RenderOffstage {
  _RenderPageOffstage({required super.offstage});

  BoxConstraints? _pageConstraints;

  @override
  void performLayout() {
    if (offstage) {
      // 仍调用 layout，让 Flutter 处理脏节点并跳过约束未变的干净子树。
      child?.layout(_pageConstraints ??= constraints);
      return;
    }
    _pageConstraints = constraints;
    super.performLayout();
  }
}

// Flutter imports:
import 'package:flutter/widgets.dart';

// Package imports:
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 桌面窗口失焦时仍可见。隐藏后 Flutter 可能停帧，不能依赖下一次 build 停表。
final windowVisibleProvider = NotifierProvider<_WindowVisible, bool>(
  _WindowVisible.new,
);

class _WindowVisible extends Notifier<bool> {
  @override
  bool build() {
    bool visible(AppLifecycleState? value) => switch (value) {
      AppLifecycleState.hidden ||
      AppLifecycleState.paused ||
      AppLifecycleState.detached => false,
      _ => true,
    };
    var listener = AppLifecycleListener(
      onStateChange: (value) => state = visible(value),
    );
    ref.onDispose(listener.dispose);
    return visible(WidgetsBinding.instance.lifecycleState);
  }
}

/// 只控制页面展示所需的工作，下载和订阅服务独立于页面生命周期。
mixin BTPageActivity<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  bool _onstage = false;
  bool _active = false;
  bool get pageActive => _active;

  @override
  void initState() {
    super.initState();
    ref.listenManual(windowVisibleProvider, (_, visible) {
      if (mounted) _syncActivity(visible);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _onstage = isPageOnstage(context);
    _syncActivity(ref.read(windowVisibleProvider));
  }

  bool isPageOnstage(BuildContext context) =>
      TickerMode.valuesOf(context).enabled;

  void _syncActivity(bool visible) {
    var active = visible && _onstage;
    if (active == _active) return;
    _active = active;
    onPageActivityChanged(active);
  }

  void onPageActivityChanged(bool active);
}

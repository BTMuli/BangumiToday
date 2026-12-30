// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

/// 显式声明的快捷键；普通控件不参与键盘导航或激活。
class BTKeyboardShortcuts extends CallbackShortcuts {
  const BTKeyboardShortcuts({
    super.key,
    required super.bindings,
    required super.child,
  });
}

/// 保留文字输入和显式快捷键，拦截组件库内置的键盘导航。
class BTKeyboardPolicy extends StatefulWidget {
  const BTKeyboardPolicy({super.key, required this.child});

  final Widget child;

  @override
  State<BTKeyboardPolicy> createState() => _BTKeyboardPolicyState();
}

class _BTKeyboardPolicyState extends State<BTKeyboardPolicy> {
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addEarlyKeyEventHandler(_onKeyEvent);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onKeyEvent);
    super.dispose();
  }

  KeyEventResult _onKeyEvent(KeyEvent event) {
    var focusContext = FocusManager.instance.primaryFocus?.context;
    if (focusContext == null) return KeyEventResult.handled;

    // 输入、光标移动、选区及复制粘贴仍由 EditableText 处理。
    // Tab 不再把焦点移到按钮、列表或其他输入框。
    var editing = focusContext.findAncestorStateOfType<EditableTextState>();
    if (editing != null) {
      return event.logicalKey == LogicalKeyboardKey.tab
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }

    // SelectionArea 中是 SelectableRegion，而不是 EditableText。
    // 仅放行当前选区自己的文本快捷键；区内按钮等子焦点仍遵守普通控件策略。
    if (_isSelectionShortcut(event) && _isSelectionRegionFocus(focusContext)) {
      return KeyEventResult.ignored;
    }

    // 在普通控件收到事件之前执行最近一层显式快捷键，避免空格/回车
    // 被获得焦点的按钮抢先用于激活。弹窗没有声明时不会穿透到底层页面。
    var handled = false;
    focusContext.visitAncestorElements((element) {
      var shortcuts = element.widget;
      if (shortcuts is! BTKeyboardShortcuts) return true;
      var callbacks = [
        for (var binding in shortcuts.bindings.entries)
          if (binding.key.accepts(event, HardwareKeyboard.instance))
            binding.value,
      ];
      for (var callback in callbacks) {
        callback();
      }
      handled = callbacks.isNotEmpty;
      return !handled;
    });
    return KeyEventResult.handled;
  }

  bool _isSelectionShortcut(KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return false;
    var keyboard = HardwareKeyboard.instance;
    var key = event.logicalKey;
    var ctrl = keyboard.isControlPressed;
    var meta = keyboard.isMetaPressed;
    var alt = keyboard.isAltPressed;
    if (!keyboard.isShiftPressed) {
      return !alt &&
          (ctrl != meta) &&
          (key == LogicalKeyboardKey.keyA ||
              key == LogicalKeyboardKey.keyC ||
              (ctrl && key == LogicalKeyboardKey.insert));
    }
    // 只允许 Shift 组合扩展文本选区，不放行单独方向键或其他导航键。
    if ((ctrl && meta) || (alt && (ctrl || meta))) return false;
    return switch (key) {
      LogicalKeyboardKey.arrowLeft || LogicalKeyboardKey.arrowRight => true,
      LogicalKeyboardKey.arrowUp ||
      LogicalKeyboardKey.arrowDown => !ctrl && !alt,
      LogicalKeyboardKey.home || LogicalKeyboardKey.end => !alt && !meta,
      _ => false,
    };
  }

  bool _isSelectionRegionFocus(BuildContext context) {
    var isRegion = false;
    context.visitAncestorElements((element) {
      if (element.widget is SelectableRegion) {
        isRegion = true;
        return false;
      }
      // 内部按钮、链接等控件具有自己的 Focus 时，不继承选区快捷键。
      return element.widget is! Focus;
    });
    return isRegion;
  }

  @override
  Widget build(BuildContext context) => FocusTheme(
    data: const FocusThemeData(
      primaryBorder: BorderSide.none,
      secondaryBorder: BorderSide.none,
      glowFactor: 0,
    ),
    child: ExcludeFocusTraversal(child: widget.child),
  );
}

// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

/// Read-only text with the app's Fluent selection menu.
class BTSelectableText extends SelectableText {
  const BTSelectableText(
    super.data, {
    super.key,
    super.focusNode,
    super.style,
    super.textAlign,
    super.textDirection,
    super.minLines,
    super.maxLines,
    super.onTap,
    super.contextMenuBuilder = _editableTextMenu,
  });

  const BTSelectableText.rich(
    super.textSpan, {
    super.key,
    super.focusNode,
    super.style,
    super.textAlign,
    super.textDirection,
    super.minLines,
    super.maxLines,
    super.onTap,
    super.contextMenuBuilder = _editableTextMenu,
  }) : super.rich();
}

/// Selectable rich content, including paragraphs containing WidgetSpan.
class BTSelectionArea extends SelectionArea {
  const BTSelectionArea({
    super.key,
    super.focusNode,
    super.onSelectionChanged,
    super.contextMenuBuilder = _selectionRegionMenu,
    required super.child,
  });
}

Widget _editableTextMenu(BuildContext context, EditableTextState state) =>
    _selectionToolbar(
      context,
      state.contextMenuButtonItems,
      state.contextMenuAnchors,
    );

Widget _selectionRegionMenu(
  BuildContext context,
  SelectableRegionState state,
) => _selectionToolbar(
  context,
  state.contextMenuButtonItems,
  state.contextMenuAnchors,
);

// Match the app's regular Fluent context menus. The selection overlay owns
// dismissal, so use FlyoutListTile directly rather than a MenuFlyout route
// that may pop the Navigator when an action is clicked.
Widget _selectionToolbar(
  BuildContext context,
  List<ContextMenuButtonItem> items,
  TextSelectionToolbarAnchors anchors,
) {
  if (items.isEmpty) return const SizedBox.shrink();
  var theme = FluentTheme.of(context);
  const screenMargin = 4.0;
  var top = MediaQuery.paddingOf(context).top + screenMargin;
  return Padding(
    padding: EdgeInsets.fromLTRB(screenMargin, top, screenMargin, screenMargin),
    child: CustomSingleChildLayout(
      delegate: DesktopTextSelectionToolbarLayoutDelegate(
        anchor: anchors.primaryAnchor - Offset(screenMargin, top),
      ),
      child: DisableAcrylic(
        child: IntrinsicWidth(
          child: FlyoutContent(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var item in items)
                    _selectionMenuItem(context, theme, item),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

Widget _selectionMenuItem(
  BuildContext context,
  FluentThemeData theme,
  ContextMenuButtonItem item,
) {
  var label =
      item.label ??
      switch (item.type) {
        ContextMenuButtonType.copy => '复制',
        ContextMenuButtonType.cut => '剪切',
        ContextMenuButtonType.paste => '粘贴',
        ContextMenuButtonType.selectAll => '全选',
        ContextMenuButtonType.delete => '删除',
        ContextMenuButtonType.lookUp => '查询',
        ContextMenuButtonType.searchWeb => '搜索',
        ContextMenuButtonType.share => '分享',
        ContextMenuButtonType.liveTextInput => '实时文本输入',
        ContextMenuButtonType.custom => '',
      };
  var icon = item.type == ContextMenuButtonType.selectAll
      ? FluentIcons.select_all
      : WindowsTextSelectionToolbar.contextMenuTypeToIcon(item.type);
  var shortcut = WindowsTextSelectionToolbar.contextMenuTypeToShortcut(
    item.type,
    context,
  );
  return FlyoutListTile(
    margin: const EdgeInsets.symmetric(vertical: 1),
    showSelectedIndicator: false,
    icon: Icon(
      icon,
      color: item.onPressed == null ? null : theme.accentColor,
      size: 16,
    ),
    text: Text(label),
    trailing: shortcut == null || shortcut.isEmpty
        ? null
        : Text(
            shortcut,
            style: TextStyle(
              color: theme.resources.textFillColorSecondary,
              fontSize: 12,
              height: 1,
            ),
          ),
    onPressed: item.onPressed,
  );
}

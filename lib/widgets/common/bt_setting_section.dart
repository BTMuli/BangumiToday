// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

// Project imports:
import '../../core/theme/bt_theme.dart';

/// 设置页分区 Sliver，须放在 CustomScrollView 的 slivers 中。
///
/// 展开时标题吸顶，并在分区末尾随内容退出，避免遮挡下一个分区。
class BTSettingSection extends StatefulWidget {
  /// 分区图标
  final IconData icon;

  /// 分区标题
  final String title;

  /// 分区副标题
  final String? subtitle;

  /// 标题右侧额外控件
  final Widget? trailing;

  /// 是否默认展开
  final bool initiallyExpanded;

  /// 分区内容
  final List<Widget> children;

  /// 构造函数
  const BTSettingSection({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.initiallyExpanded = true,
    this.children = const [],
  });

  @override
  State<BTSettingSection> createState() => _BTSettingSectionState();
}

class _BTSettingSectionState extends State<BTSettingSection> {
  late bool _expanded = widget.initiallyExpanded;
  bool _hovered = false;

  void _toggle() {
    setState(() => _expanded = !_expanded);
  }

  @override
  Widget build(BuildContext context) {
    var accent = FluentTheme.of(context).accentColor;
    var isDark = FluentTheme.of(context).brightness == Brightness.dark;
    var reduceMotion = MediaQuery.disableAnimationsOf(context);
    var fastDuration = reduceMotion
        ? Duration.zero
        : BTTheme.animationDurationFast;
    var normalDuration = reduceMotion
        ? Duration.zero
        : BTTheme.animationDurationNormal;

    var background = isDark ? const Color(0xFF3C3C3C) : Colors.white;
    var borderColor = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.12);
    var headerRadius = BorderRadius.vertical(
      top: Radius.circular(BTRadius.large),
      bottom: Radius.circular(_expanded ? 0 : BTRadius.large),
    );
    // 不透明背景防止滚动内容透过吸顶标题，标题高度随文字缩放自然变化。
    var header = DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: headerRadius,
        border: Border.all(color: borderColor),
      ),
      child: MouseRegion(
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: Stack(
          children: [
            // HoverButton 会合并其子树语义，因此右侧操作单独放在上层。
            Positioned.fill(
              child: Semantics(
                button: true,
                expanded: _expanded,
                label: widget.title,
                value: widget.subtitle,
                child: HoverButton(
                  cursor: SystemMouseCursors.click,
                  onPressed: _toggle,
                  builder: (context, states) => AnimatedContainer(
                    duration: fastDuration,
                    curve: BTTheme.animationCurve,
                    decoration: BoxDecoration(
                      color: _hovered
                          ? accent.withValues(alpha: 0.05)
                          : Colors.transparent,
                      borderRadius: headerRadius,
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  IgnorePointer(
                    child: ExcludeSemantics(
                      child: AnimatedContainer(
                        duration: fastDuration,
                        curve: BTTheme.animationCurve,
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [
                              _hovered ? accent.lighter : accent,
                              accent.darker,
                            ],
                          ),
                          borderRadius: BTRadius.mediumBR,
                          boxShadow: [
                            BoxShadow(
                              color: accent.withValues(alpha: 0.25),
                              blurRadius: 8,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Icon(widget.icon, size: 19, color: Colors.white),
                      ),
                    ),
                  ),
                  SizedBox(width: 12),
                  Expanded(
                    child: IgnorePointer(
                      child: ExcludeSemantics(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.title,
                              style: BTTypography.bodyStrong(
                                context,
                              ).copyWith(fontSize: 15),
                            ),
                            if (widget.subtitle != null) ...[
                              SizedBox(height: 2),
                              Text(
                                widget.subtitle!,
                                style: BTTypography.caption(context),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (widget.trailing != null) ...[
                    widget.trailing!,
                    SizedBox(width: 8),
                  ],
                  IgnorePointer(
                    child: ExcludeSemantics(
                      child: AnimatedRotation(
                        turns: _expanded ? 0.5 : 0,
                        duration: fastDuration,
                        curve: BTTheme.animationCurve,
                        child: Icon(
                          FluentIcons.chevron_down,
                          size: 16,
                          color: _hovered
                              ? accent
                              : BTColors.textSecondary(context),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    // 裁切整个分组，避免吸顶时正文和卡片底色从标题两侧圆角露出。
    return SliverClipRRect(
      borderRadius: BTRadius.largeBR,
      sliver: DecoratedSliver(
        decoration: BoxDecoration(
          color: background,
          borderRadius: BTRadius.largeBR,
          border: Border.all(color: borderColor),
          boxShadow: BTTheme.shadow(context, level: BTShadowLevel.subtle),
        ),
        sliver: SliverMainAxisGroup(
          slivers: [
            if (_expanded)
              PinnedHeaderSliver(child: header)
            else
              SliverToBoxAdapter(child: header),
            SliverToBoxAdapter(
              child: ClipRect(
                child: AnimatedSize(
                  duration: normalDuration,
                  curve: BTTheme.animationCurve,
                  alignment: Alignment.topCenter,
                  child: _expanded
                      ? Padding(
                          padding: EdgeInsets.fromLTRB(16, 6, 16, 16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: widget.children,
                          ),
                        )
                      : const SizedBox(width: double.infinity),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 设置项之间的分隔线
class BTSettingDivider extends StatelessWidget {
  /// 构造函数
  const BTSettingDivider({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 8),
      child: Divider(
        style: DividerThemeData(
          thickness: 1,
          horizontalMargin: EdgeInsets.zero,
          decoration: BoxDecoration(color: BTColors.divider(context)),
        ),
      ),
    );
  }
}

/// 设置分组标题
class BTSettingGroupTitle extends StatelessWidget {
  /// 标题文本
  final String text;

  /// 构造函数
  const BTSettingGroupTitle(this.text, {super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(top: 12, bottom: 6),
      child: Text(
        text,
        style: BTTypography.bodyStrong(
          context,
        ).copyWith(fontSize: 13, color: FluentTheme.of(context).accentColor),
      ),
    );
  }
}

/// 设置页提示条
class BTSettingHint extends StatelessWidget {
  /// 提示图标
  final IconData icon;

  /// 提示文本
  final String message;

  /// 强调色，默认取主题强调色
  final Color? color;

  /// 构造函数
  const BTSettingHint({
    super.key,
    required this.icon,
    required this.message,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    var tint = color ?? FluentTheme.of(context).accentColor;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.08),
        borderRadius: BTRadius.mediumBR,
        border: Border.all(color: tint.withValues(alpha: 0.18)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: tint),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 13,
                height: 1.5,
                color: BTColors.textSecondary(context),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

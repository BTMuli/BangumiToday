// Package imports:
import 'package:fluent_ui/fluent_ui.dart';

// Project imports:
import '../../core/theme/bt_theme.dart';
import 'bt_card.dart';

/// 设置页分区卡片
///
/// 统一设置页各分区的视觉样式：圆角卡片 + 强调色图标 + 可折叠内容。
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

class _BTSettingSectionState extends State<BTSettingSection>
    with AutomaticKeepAliveClientMixin {
  late bool _expanded = widget.initiallyExpanded;
  bool _hovered = false;

  /// 保持展开状态，滚动出可视区域再回来时不重置
  @override
  bool get wantKeepAlive => true;

  void _toggle() {
    setState(() => _expanded = !_expanded);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    var accent = FluentTheme.of(context).accentColor;
    var isDark = FluentTheme.of(context).brightness == Brightness.dark;
    var reduceMotion = MediaQuery.disableAnimationsOf(context);
    var fastDuration = reduceMotion
        ? Duration.zero
        : BTTheme.animationDurationFast;
    var normalDuration = reduceMotion
        ? Duration.zero
        : BTTheme.animationDurationNormal;

    return BTCard(
      useAcrylic: true,
      // 深色模式用略亮深灰、浅色模式用近白半透明底，确保与页面背景保持区分
      backgroundColor: isDark
          ? const Color(0xFF3C3C3C).withValues(alpha: 0.8)
          : Colors.white.withValues(alpha: 0.95),
      borderColor: isDark ? null : Colors.black.withValues(alpha: 0.12),
      useShadow: true,
      shadowLevel: BTShadowLevel.subtle,
      padding: EdgeInsets.zero,
      borderRadius: BTRadius.large,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          MouseRegion(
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
                      builder: (context, states) => FocusBorder(
                        focused: states.isFocused,
                        child: AnimatedContainer(
                          duration: fastDuration,
                          curve: BTTheme.animationCurve,
                          decoration: BoxDecoration(
                            color: _hovered || states.isFocused
                                ? accent.withValues(alpha: 0.05)
                                : Colors.transparent,
                            borderRadius: BorderRadius.vertical(
                              top: Radius.circular(BTRadius.large),
                            ),
                          ),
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
                            child: Icon(
                              widget.icon,
                              size: 19,
                              color: Colors.white,
                            ),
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
          ClipRect(
            child: AnimatedSize(
              duration: normalDuration,
              curve: BTTheme.animationCurve,
              alignment: Alignment.topCenter,
              child: _expanded
                  ? Container(
                      padding: EdgeInsets.fromLTRB(16, 6, 16, 16),
                      decoration: BoxDecoration(
                        border: Border(
                          top: BorderSide(color: BTColors.divider(context)),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: widget.children,
                      ),
                    )
                  : const SizedBox(width: double.infinity),
            ),
          ),
        ],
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

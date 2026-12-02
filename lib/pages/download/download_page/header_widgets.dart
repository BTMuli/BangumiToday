part of '../download_page.dart';

class _DownloadHeader extends StatelessWidget {
  const _DownloadHeader({
    required this.title,
    required this.commandBar,
    required this.toolbar,
  });

  final Widget title;
  final Widget commandBar;
  final Widget toolbar;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: BTColors.surfaceTertiary(context),
      child: DownloadRateBackground(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 24,
                runSpacing: 12,
                children: [
                  DefaultTextStyle.merge(
                    style: FluentTheme.of(context).typography.title,
                    child: title,
                  ),
                  commandBar,
                ],
              ),
            ),
            toolbar,
          ],
        ),
      ),
    );
  }
}

class _PageTitle extends StatelessWidget {
  const _PageTitle({required this.activeCount, required this.stoppedCount});

  final int activeCount;
  final int stoppedCount;

  @override
  Widget build(BuildContext context) {
    var total = activeCount + stoppedCount;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: FluentTheme.of(context).accentColor.withValues(alpha: 0.14),
            borderRadius: BTRadius.mediumBR,
          ),
          child: Icon(
            FluentIcons.cloud_download,
            size: 19,
            color: FluentTheme.of(context).accentColor,
          ),
        ),
        SizedBox(width: 12),
        Flexible(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('下载管理', style: BTTypography.titleLarge(context)),
              Text(
                total == 0
                    ? '管理 BT 下载任务'
                    : '进行中 $activeCount · 已停止 $stoppedCount',
                style: BTTypography.caption(context),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DownloadSearchBox extends StatelessWidget {
  const _DownloadSearchBox({
    required this.controller,
    required this.query,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final String query;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 200,
      child: TextBox(
        controller: controller,
        placeholder: '搜索标题',
        prefix: const Padding(
          padding: EdgeInsets.only(left: 9),
          child: Icon(FluentIcons.search, size: 14),
        ),
        suffix: query.trim().isEmpty
            ? null
            : Tooltip(
                message: '清除搜索',
                child: IconButton(
                  icon: const Icon(FluentIcons.clear, size: 12),
                  onPressed: onClear,
                ),
              ),
        onChanged: onChanged,
      ),
    );
  }
}

class _DownloadGraphToggle extends ConsumerWidget {
  const _DownloadGraphToggle();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var visible = ref.watch(downloadRateGraphsVisibleProvider);
    var label = visible ? '隐藏速度曲线' : '显示速度曲线';
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Semantics(
        label: label,
        toggled: visible,
        child: IconButton(
          icon: Icon(
            FluentIcons.line_chart,
            size: 16,
            color: visible
                ? DownloadRateBackground.downloadColor(context)
                : BTColors.textSecondary(context),
          ),
          onPressed: () =>
              ref.read(downloadRateGraphsVisibleProvider.notifier).toggle(),
        ),
      ),
    );
  }
}

class _DownloadToolbar extends StatelessWidget {
  const _DownloadToolbar({required this.leading, required this.controls});

  final Widget leading;
  final Widget controls;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: BTColors.divider(context))),
      ),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 16,
        runSpacing: 8,
        children: [leading, controls],
      ),
    );
  }
}

class _DownloadSortControl extends StatelessWidget {
  const _DownloadSortControl({
    required this.field,
    required this.descending,
    required this.enabled,
    required this.onSort,
  });

  final DownloadTaskSortField field;
  final bool descending;
  final bool enabled;
  final ValueChanged<DownloadTaskSortField> onSort;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 4,
      runSpacing: 4,
      children: [
        Padding(
          padding: const EdgeInsets.only(right: 4),
          child: Text('排序', style: BTTypography.caption(context)),
        ),
        _buildButton(
          context,
          DownloadTaskSortField.downloadRate,
          FluentIcons.download,
        ),
        _buildButton(
          context,
          DownloadTaskSortField.uploadRate,
          FluentIcons.upload,
        ),
        _buildButton(
          context,
          DownloadTaskSortField.remainingTime,
          FluentIcons.timer,
        ),
      ],
    );
  }

  Widget _buildButton(
    BuildContext context,
    DownloadTaskSortField value,
    IconData icon,
  ) {
    var theme = FluentTheme.of(context);
    var selected = field == value;
    var direction = descending ? '降序' : '升序';
    var nextAction = selected
        ? descending == value.defaultDescending
              ? '切换${descending ? '升序' : '降序'}'
              : '恢复默认排序'
        : '按${value.defaultDescending ? '降序' : '升序'}排序';
    var tooltip = enabled
        ? selected
              ? '${value.label} · 当前$direction，点击$nextAction'
              : '${value.label} · 点击$nextAction'
        : '${value.label} · 仅进行中任务支持排序';
    return Semantics(
      label: tooltip,
      selected: selected && enabled,
      child: Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: SizedBox.square(
          dimension: 36,
          child: IconButton(
            onPressed: enabled ? () => onSort(value) : null,
            style: ButtonStyle(
              padding: const WidgetStatePropertyAll(EdgeInsets.all(4)),
              backgroundColor: WidgetStateProperty.resolveWith((states) {
                if (selected && enabled) {
                  return theme.accentColor.withValues(
                    alpha: states.isPressed ? 0.22 : 0.12,
                  );
                }
                if (states.isPressed) {
                  return theme.resources.subtleFillColorTertiary;
                }
                if (states.isHovered) {
                  return theme.resources.subtleFillColorSecondary;
                }
                return Colors.transparent;
              }),
              foregroundColor: WidgetStateProperty.resolveWith((states) {
                if (states.isDisabled) {
                  return theme.resources.textFillColorDisabled;
                }
                return selected
                    ? theme.accentColor
                    : theme.resources.textFillColorPrimary;
              }),
              shape: WidgetStatePropertyAll(
                RoundedRectangleBorder(borderRadius: BTRadius.smallBR),
              ),
            ),
            icon: ExcludeSemantics(
              child: SizedBox(
                width: 28,
                height: 16,
                child: Row(
                  children: [
                    Icon(icon, size: 16),
                    const SizedBox(width: 4),
                    Icon(
                      selected && enabled
                          ? descending
                                ? FluentIcons.chevron_down
                                : FluentIcons.chevron_up
                          : FluentIcons.remove,
                      size: 8,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EngineStatus extends StatelessWidget {
  const _EngineStatus({required this.state, this.onEnable});

  final BtEngineClientState state;
  final VoidCallback? onEnable;

  @override
  Widget build(BuildContext context) {
    var (label, color) = switch (state) {
      BtEngineClientState.ready => ('引擎已连接', BTColors.successLight(context)),
      BtEngineClientState.starting => ('引擎启动中', BTColors.warningLight(context)),
      BtEngineClientState.stopping => ('引擎关闭中', BTColors.warningLight(context)),
      BtEngineClientState.failed => ('引擎异常', BTColors.errorLight(context)),
      BtEngineClientState.stopped => ('引擎未开启', BTColors.textTertiary(context)),
    };
    var tappable =
        state == BtEngineClientState.stopped ||
        state == BtEngineClientState.failed;
    const padding = EdgeInsets.symmetric(horizontal: 11, vertical: 7);
    var border = BorderSide(color: color.withValues(alpha: 0.22));
    var content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (state == BtEngineClientState.starting ||
            state == BtEngineClientState.stopping)
          SizedBox.square(dimension: 7, child: ProgressRing(strokeWidth: 2))
        else
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 5),
              ],
            ),
          ),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            tappable ? '$label · 点击开启' : label,
            style: BTTypography.caption(context).copyWith(color: color),
          ),
        ),
      ],
    );
    if (!tappable) {
      return Container(
        padding: padding,
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.1),
          borderRadius: BTRadius.roundBR,
          border: Border.fromBorderSide(border),
        ),
        child: content,
      );
    }
    return Tooltip(
      message: state == BtEngineClientState.failed ? '点击重新开启下载引擎' : '点击开启下载引擎',
      excludeFromSemantics: true,
      child: Button(
        onPressed: onEnable,
        style: ButtonStyle(
          padding: const WidgetStatePropertyAll(padding),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            return color.withValues(
              alpha: states.isPressed
                  ? 0.2
                  : states.isHovered
                  ? 0.15
                  : 0.1,
            );
          }),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(
              borderRadius: BTRadius.roundBR,
              side: border,
            ),
          ),
        ),
        child: content,
      ),
    );
  }
}

class _TotalRates extends StatelessWidget {
  const _TotalRates({required this.downloadRate, required this.uploadRate});

  final int downloadRate;
  final int uploadRate;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 5, vertical: 4),
      decoration: BoxDecoration(
        color: BTColors.surfaceSecondary(context),
        borderRadius: BTRadius.mediumBR,
        border: Border.all(color: BTColors.divider(context)),
      ),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 4,
        children: [
          _RateItem(
            icon: FluentIcons.download,
            color: DownloadRateBackground.downloadColor(context),
            value: '${BTFileTool.formatSize(downloadRate)}/s',
          ),
          _RateItem(
            icon: FluentIcons.upload,
            color: BTColors.successLight(context),
            value: '${BTFileTool.formatSize(uploadRate)}/s',
          ),
        ],
      ),
    );
  }
}

class _RateItem extends StatelessWidget {
  const _RateItem({
    required this.icon,
    required this.color,
    required this.value,
  });

  final IconData icon;
  final Color color;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: color),
          SizedBox(width: 6),
          Flexible(
            child: Text(
              value,
              style: BTTypography.caption(
                context,
              ).copyWith(color: BTColors.textPrimary(context)),
            ),
          ),
        ],
      ),
    );
  }
}

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({
    required this.count,
    required this.onSelectAll,
    required this.onClear,
    required this.onDelete,
    required this.onPause,
    required this.onResume,
    required this.onStop,
    required this.onCancel,
  });

  final int count;
  final VoidCallback? onSelectAll;
  final VoidCallback? onClear;
  final Future<void> Function()? onDelete;
  final VoidCallback? onCancel;
  final VoidCallback? onPause;
  final VoidCallback? onResume;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    var accent = FluentTheme.of(context).accentColor;
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 5, vertical: 4),
      decoration: BoxDecoration(
        color: BTColors.surfaceSecondary(context),
        borderRadius: BTRadius.mediumBR,
        border: Border.all(color: BTColors.divider(context)),
      ),
      child: Semantics(
        container: true,
        label: '已选 $count 项',
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 2,
          runSpacing: 4,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(horizontal: 8),
              child: ExcludeSemantics(
                child: Text(
                  '$count',
                  style: BTTypography.caption(context).copyWith(
                    color: count == 0
                        ? BTColors.textSecondary(context)
                        : accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            _selectionAction(
              message: '全选',
              enabled: onSelectAll != null,
              icon: FluentIcons.select_all,
              color: onSelectAll == null
                  ? BTColors.textTertiary(context)
                  : null,
              onPressed: onSelectAll,
            ),
            _selectionAction(
              message: '清除选择',
              enabled: onClear != null,
              icon: FluentIcons.clear_selection,
              color: onClear == null ? BTColors.textTertiary(context) : null,
              onPressed: onClear,
            ),
            _selectionAction(
              message: '删除所选',
              enabled: onDelete != null,
              icon: FluentIcons.delete,
              color: onDelete == null
                  ? BTColors.textTertiary(context)
                  : BTColors.errorLight(context),
              onPressed: onDelete,
            ),
            _selectionAction(
              message: '批量暂停',
              enabled: onPause != null,
              icon: FluentIcons.pause,
              onPressed: onPause,
            ),
            _selectionAction(
              message: '批量恢复',
              enabled: onResume != null,
              icon: FluentIcons.play,
              onPressed: onResume,
            ),
            _selectionAction(
              message: '批量停止（保留数据，可恢复）',
              enabled: onStop != null,
              icon: FluentIcons.stop,
              onPressed: onStop,
            ),
            _selectionAction(
              message: '退出选择',
              enabled: onCancel != null,
              icon: FluentIcons.cancel,
              onPressed: onCancel,
            ),
          ],
        ),
      ),
    );
  }

  Widget _selectionAction({
    required String message,
    required bool enabled,
    required IconData icon,
    Color? color,
    VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: message,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        enabled: enabled,
        label: message,
        child: SizedBox.square(
          dimension: 32,
          child: IconButton(
            icon: Icon(icon, size: 16, color: color),
            onPressed: onPressed,
          ),
        ),
      ),
    );
  }
}

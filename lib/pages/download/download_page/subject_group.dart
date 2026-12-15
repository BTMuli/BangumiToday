part of '../download_page.dart';

class _DownloadSubjectGroup extends StatelessWidget {
  const _DownloadSubjectGroup({
    required this.tabIndex,
    required this.group,
    required this.selectionMode,
    required this.selectedIds,
    required this.onToggleSelect,
    required this.onToggleGroupSelect,
  });

  final int tabIndex;
  final DownloadTaskGroup group;
  final bool selectionMode;
  final Set<String> selectedIds;
  final ValueChanged<String> onToggleSelect;
  final ValueChanged<Iterable<String>> onToggleGroupSelect;

  @override
  Widget build(BuildContext context) {
    var tasks = group.tasks;
    var selectedCount = tasks
        .where((task) => selectedIds.contains(task.id))
        .length;
    var indices = {
      for (var index = 0; index < tasks.length; index++) tasks[index].id: index,
    };
    var surface = BTColors.surfacePrimary(context);
    var side = BorderSide(
      color: selectedCount > 0
          ? FluentTheme.of(context).accentColor
          : BTColors.divider(context),
    );
    var radius = Radius.circular(BTRadius.large);
    var divider = Container(height: 1, color: BTColors.divider(context));

    Widget header({required bool loadSubject}) => PinnedHeaderSliver(
      child: RepaintBoundary(
        // 圆角外侧也要遮住滚过的任务、状态色条和速率图。
        child: ColoredBox(
          color: BTColors.surfaceSecondary(context),
          child: Container(
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: surface,
              borderRadius: BorderRadius.vertical(top: radius),
              border: Border(top: side, left: side, right: side),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _DownloadSubjectHeader(
                  tabIndex: tabIndex,
                  group: group,
                  expanded: true,
                  loadSubject: loadSubject,
                  selectedCount: selectedCount,
                  onToggleGroupSelect: selectionMode
                      ? onToggleGroupSelect
                      : null,
                ),
                divider,
              ],
            ),
          ),
        ),
      ),
    );

    // 视口会布局所有分组，进入缓存范围后再加载条目详情和封面。
    late var visibleHeader = header(loadSubject: true);
    late var deferredHeader = header(loadSubject: false);
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BTRadius.largeBR,
        border: Border.fromBorderSide(side),
        boxShadow: BTTheme.shadow(context, level: BTShadowLevel.subtle),
      ),
      // 标题随组尾退出时也要裁切，避免盖住卡片两侧的下圆角。
      sliver: SliverClipRRect(
        borderRadius: BorderRadius.vertical(bottom: radius),
        clipOverlap: ClipOverlapBehavior.none,
        sliver: SliverMainAxisGroup(
          slivers: [
            SliverLayoutBuilder(
              builder: (_, constraints) => constraints.remainingCacheExtent > 0
                  ? visibleHeader
                  : deferredHeader,
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(1, 0, 1, 1),
              sliver: SliverList.separated(
                itemCount: tasks.length,
                findItemIndexCallback: (key) =>
                    indices[(key as ValueKey<String>).value],
                separatorBuilder: (_, _) => divider,
                itemBuilder: (_, index) {
                  var id = tasks[index].id;
                  return _DownloadTaskTile(
                    key: ValueKey(id),
                    taskId: id,
                    grouped: true,
                    selectionMode: selectionMode,
                    selected: selectedIds.contains(id),
                    onSelect: () => onToggleSelect(id),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DownloadSubjectHeader extends ConsumerWidget {
  const _DownloadSubjectHeader({
    required this.tabIndex,
    required this.group,
    required this.expanded,
    this.loadSubject = true,
    this.selectedCount = 0,
    this.onToggleGroupSelect,
  });

  final int tabIndex;
  final DownloadTaskGroup group;
  final bool expanded;
  final bool loadSubject;
  final int selectedCount;
  final ValueChanged<Iterable<String>>? onToggleGroupSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var tasks = group.tasks;
    var subjectId = group.subjectId!;
    var subject = loadSubject
        ? ref.watch(downloadSubjectDetailsProvider(subjectId)).value
        : null;
    var title = subject == null
        ? '条目 #$subjectId'
        : subject.nameCn.isNotEmpty
        ? subject.nameCn
        : subject.name;
    var rates = ref.watch(
      btDownloadStoreProvider.select((state) {
        var downloadRate = 0;
        var uploadRate = 0;
        for (var task in tasks) {
          var current = state.tasksById[task.id];
          downloadRate += current?.downloadRate ?? 0;
          uploadRate += current?.uploadRate ?? 0;
        }
        return (downloadRate, uploadRate);
      }),
    );
    var accentColor = FluentTheme.of(context).accentColor;
    var selectionMode = onToggleGroupSelect != null;

    void openSubject() {
      ref
          .read(navStoreProvider.notifier)
          .addNavItemB(
            subject: subjectId,
            paneTitle: subject == null ? null : title,
            type: '动画',
          );
    }

    void toggleSelection() {
      onToggleGroupSelect!(tasks.map((task) => task.id));
    }

    return HoverButton(
      semanticLabel: selectionMode
          ? '选择 $title 的全部任务'
          : '$title，${expanded ? '收起任务' : '展开任务'}',
      onPressed: selectionMode
          ? toggleSelection
          : () => ref
                .read(downloadCollapsedSubjectsProvider(tabIndex).notifier)
                .toggle(subjectId),
      builder: (context, states) => DownloadRateBackground(
        taskIds: [for (var task in tasks) task.id],
        child: AnimatedContainer(
          duration: BTTheme.animationDurationFast,
          color: states.isHovered || states.isFocused
              ? accentColor.withValues(alpha: 0.05)
              : Colors.transparent,
          padding: const EdgeInsets.fromLTRB(20, 14, 14, 14),
          child: Row(
            children: [
              if (selectionMode) ...[
                Checkbox(
                  checked: selectedCount == 0
                      ? false
                      : selectedCount == tasks.length
                      ? true
                      : null,
                  onChanged: (_) => toggleSelection(),
                ),
                const SizedBox(width: 4),
              ],
              _TaskCover(
                url: subject?.images.common,
                state: tasks.first.state,
                color: accentColor,
                linked: true,
                onPressed: selectionMode ? toggleSelection : openSubject,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: '打开条目：$title',
                      child: HyperlinkButton(
                        onPressed: selectionMode
                            ? toggleSelection
                            : openSubject,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: BTTypography.bodyStrong(context),
                              ),
                            ),
                            const SizedBox(width: 6),
                            const Icon(
                              FluentIcons.open_in_new_window,
                              size: 11,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 14,
                      runSpacing: 4,
                      children: [
                        Text(
                          '${tasks.length} 个任务',
                          style: BTTypography.caption(context),
                        ),
                        Text(
                          '下载 ${BTFileTool.formatSize(rates.$1)}/s',
                          style: BTTypography.caption(context).copyWith(
                            color: DownloadRateBackground.downloadColor(
                              context,
                            ),
                          ),
                        ),
                        Text(
                          '上传 ${BTFileTool.formatSize(rates.$2)}/s',
                          style: BTTypography.caption(
                            context,
                          ).copyWith(color: BTColors.successLight(context)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              if (!selectionMode) ...[
                const SizedBox(width: 8),
                Tooltip(
                  message: expanded ? '收起任务' : '展开任务',
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Icon(
                      expanded
                          ? FluentIcons.chevron_up
                          : FluentIcons.chevron_down,
                      size: 14,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

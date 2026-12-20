// Dart imports:
import 'dart:async';

// Package imports:
import 'package:cached_network_image/cached_network_image.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

// Project imports:
import '../../core/services/bt_engine_client.dart';
import '../../core/services/file_service.dart';
import '../../core/services/notification_visibility.dart';
import '../../core/theme/bt_theme.dart';
import '../../providers/download_list_providers.dart';
import '../../providers/download_subject_providers.dart';
import '../../store/bt_download_store.dart';
import '../../store/nav_store.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_engine_switch.dart';
import '../../ui/bt_infobar.dart';
import '../../widgets/common/bt_buttons.dart';
import '../../widgets/common/bt_card.dart';
import '../../widgets/common/bt_drawer.dart';
import '../../widgets/download/download_drop_target.dart';
import '../../widgets/download/manual_download_dialog.dart';
import 'download_rate_background.dart';
import 'download_settings_drawer.dart';
import 'download_task_details.dart';
import 'download_task_helpers.dart';
import 'download_task_play_button.dart';
import 'download_task_subject_dialog.dart';

part 'download_page/empty_states.dart';
part 'download_page/header_widgets.dart';
part 'download_page/removal_dialog.dart';
part 'download_page/subject_group.dart';
part 'download_page/task_card.dart';

/// 驱动速率/剩余时间排序的采样时钟；成员变化不依赖此时钟。
final _downloadRateSortTickerProvider =
    NotifierProvider.autoDispose<_DownloadRateSortTicker, int>(
      _DownloadRateSortTicker.new,
    );

class _DownloadRateSortTicker extends Notifier<int> {
  Timer? _timer;

  @override
  int build() {
    _timer?.cancel();
    _timer = Timer.periodic(downloadRateSortSampleInterval, (_) {
      state++;
    });
    ref.onDispose(() {
      _timer?.cancel();
      _timer = null;
    });
    return 0;
  }
}

/// 成员或状态变化立即重排；速率键最多按 [downloadRateSortSampleInterval] 采样。
final _sortedDownloadIdsProvider = Provider.autoDispose
    .family<
      DownloadTaskOrder,
      ({DownloadTaskSortField field, bool descending})
    >((ref, key) {
      ref.watch(
        btDownloadStoreProvider.select(
          (state) => DownloadTaskMembership(state.activeTasks),
        ),
      );
      if (key.field != DownloadTaskSortField.defaultOrder) {
        ref.watch(_downloadRateSortTickerProvider);
      }
      var values = DownloadTaskSortValues(
        ref.read(btDownloadStoreProvider).activeTasks,
        key.field,
      );
      return DownloadTaskOrder(values.sortedIds(descending: key.descending));
    });

class DownloadPage extends ConsumerStatefulWidget {
  const DownloadPage({super.key});

  @override
  ConsumerState<DownloadPage> createState() => _DownloadPageState();
}

class _DownloadPageState extends ConsumerState<DownloadPage>
    with BTNotificationView {
  List<BtTaskListEntry> _displayedTasks = const [];

  @override
  bool displaysNotification(BTNotificationTarget target) =>
      target is DownloadCompletion &&
      _displayedTasks.any((entry) => entry.id == target.taskId);

  final TextEditingController _searchController = TextEditingController();
  var _tabIndex = 0;
  var _searchQuery = '';
  var _sortField = DownloadTaskSortField.defaultOrder;
  var _sortDescending = false;
  var _selecting = false;
  var _batchBusy = false;
  final Set<String> _selectedIds = {};

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(
      btDownloadStoreProvider.select(
        (store) => Object.hashAll(store.tasks.map((task) => task.id)),
      ),
      (_, _) {
        _pruneSelection(ref.read(btDownloadStoreProvider));
      },
    );
    var tasks = ref.watch(
      btDownloadStoreProvider.select(
        (store) => _tabIndex == 0 ? store.activeEntries : store.stoppedEntries,
      ),
    );
    var currentTasks = _filterDownloadEntries(tasks, _searchQuery);
    _displayedTasks = currentTasks;
    var availableActions = ref.watch(
      btDownloadStoreProvider.select(
        (store) => (
          _hasBatchTargets(store, BtBatchAction.pause),
          _hasBatchTargets(store, BtBatchAction.resume),
          _hasBatchTargets(store, BtBatchAction.stop),
        ),
      ),
    );
    // Watch only eligibility changes, not unrelated store notifications.
    bool canAct(BtBatchAction action) {
      return !_batchBusy &&
          switch (action) {
            BtBatchAction.pause => availableActions.$1,
            BtBatchAction.resume => availableActions.$2,
            BtBatchAction.stop => availableActions.$3,
          };
    }

    return ScaffoldPage(
      padding: EdgeInsets.zero,
      header: _DownloadHeader(
        title: Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const _DownloadPageTitle(),
            if (_selecting)
              _SelectionBar(
                count: _selectedIds.length,
                onPause: canAct(BtBatchAction.pause)
                    ? () => _batchAct(BtBatchAction.pause)
                    : null,
                onResume: canAct(BtBatchAction.resume)
                    ? () => _batchAct(BtBatchAction.resume)
                    : null,
                onStop: canAct(BtBatchAction.stop)
                    ? () => _batchAct(BtBatchAction.stop)
                    : null,
                onSelectAll: currentTasks.isEmpty || _batchBusy
                    ? null
                    : () => setState(() {
                        _selectedIds
                          ..clear()
                          ..addAll(currentTasks.map((task) => task.id));
                      }),
                onClear: _selectedIds.isEmpty || _batchBusy
                    ? null
                    : () => setState(_selectedIds.clear),
                onDelete: _selectedIds.isEmpty || _batchBusy
                    ? null
                    : _confirmBatchDelete,
                onCancel: _batchBusy ? null : _exitSelection,
              )
            else
              Tooltip(
                message: '批量选择',
                child: Semantics(
                  button: true,
                  enabled: currentTasks.isNotEmpty,
                  label: '批量选择',
                  child: IconButton(
                    icon: const Icon(
                      FluentIcons.check_list,
                      size: 16,
                      semanticLabel: '批量选择',
                    ),
                    onPressed: currentTasks.isEmpty
                        ? null
                        : () => setState(() {
                            _selecting = true;
                            _selectedIds.clear();
                          }),
                  ),
                ),
              ),
            Tooltip(
              message: '手动添加',
              child: IconButton(
                icon: const Icon(FluentIcons.add, size: 16),
                onPressed: () => showManualDownloadDialog(context, ref),
              ),
            ),
            Tooltip(
              message: '下载设置',
              child: IconButton(
                icon: const Icon(FluentIcons.settings, size: 16),
                onPressed: () => showDownloadSettingsDrawer(context),
              ),
            ),
          ],
        ),
        commandBar: Wrap(
          spacing: 6,
          runSpacing: 6,
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const _DownloadRates(),
            _DownloadEngineStatus(onEnable: () => _enableEngine(context)),
          ],
        ),
        toolbar: _DownloadToolbar(
          leading: Wrap(
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _DownloadSortControl(
                field: _sortField,
                descending: _sortDescending,
                enabled: _tabIndex == 0,
                onSort: _changeSort,
              ),
              _DownloadSearchBox(
                controller: _searchController,
                query: _searchQuery,
                onChanged: (value) => setState(() => _searchQuery = value),
                onClear: () {
                  _searchController.clear();
                  setState(() => _searchQuery = '');
                },
              ),
            ],
          ),
          controls: Wrap(
            spacing: 4,
            runSpacing: 8,
            alignment: WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const _DownloadGraphToggle(),
              _DownloadTabControl(
                tabIndex: _tabIndex,
                onChanged: (index) => setState(() => _tabIndex = index),
              ),
              _DownloadRefreshButton(onRefresh: () => _refresh(context)),
            ],
          ),
        ),
      ),
      content: DownloadDropTarget(
        child: ColoredBox(
          color: BTColors.surfaceSecondary(context),
          child: _DownloadTaskPane(
            tabIndex: _tabIndex,
            searchQuery: _searchQuery,
            sortField: _sortField,
            sortDescending: _sortDescending,
            selecting: _selecting,
            selectedIds: _selectedIds,
            onToggleSelect: _toggleSelect,
            onToggleGroupSelect: _toggleGroupSelect,
          ),
        ),
      ),
    );
  }

  void _changeSort(DownloadTaskSortField field) {
    setState(() {
      if (_sortField != field) {
        _sortField = field;
        _sortDescending = field.defaultDescending;
      } else if (_sortDescending == field.defaultDescending) {
        _sortDescending = !_sortDescending;
      } else {
        _sortField = DownloadTaskSortField.defaultOrder;
        _sortDescending = false;
      }
    });
  }

  void _pruneSelection(BtDownloadState store) {
    if (_selectedIds.isEmpty) return;
    var knownIds = store.tasks.map((task) => task.id).toSet();
    var stale = _selectedIds.difference(knownIds);
    if (stale.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {
        _selectedIds.removeAll(stale);
        if (_selectedIds.isEmpty) _selecting = false;
      });
    });
  }

  Future<void> _refresh(BuildContext context) async {
    try {
      await ref.read(btDownloadStoreProvider.notifier).refresh();
      if (context.mounted) {
        await BtInfobar.success(context, '下载任务已刷新');
      }
    } catch (error) {
      if (context.mounted) await BtInfobar.error(context, error.toString());
    }
  }

  Future<void> _enableEngine(BuildContext context) async {
    await enableDownloadEngine(ref, context);
  }

  void _exitSelection() {
    setState(() {
      _selecting = false;
      _selectedIds.clear();
    });
  }

  void _toggleSelect(String id) {
    if (_batchBusy) return;
    setState(() {
      if (!_selectedIds.remove(id)) _selectedIds.add(id);
    });
  }

  void _toggleGroupSelect(Iterable<String> taskIds) {
    if (_batchBusy) return;
    var ids = taskIds.toSet();
    setState(() {
      if (ids.every(_selectedIds.contains)) {
        _selectedIds.removeAll(ids);
      } else {
        _selectedIds.addAll(ids);
      }
    });
  }

  bool _hasBatchTargets(BtDownloadState store, BtBatchAction action) =>
      _selecting &&
      store.tasks.any(
        (task) =>
            _selectedIds.contains(task.id) && store.canBatchAct(task, action),
      );

  Future<void> _batchAct(BtBatchAction action) async {
    if (_batchBusy) return;
    var ids = _selectedIds.toList();
    setState(() => _batchBusy = true);
    try {
      var count = await ref
          .read(btDownloadStoreProvider.notifier)
          .batchAct(ids, action);
      var label = switch (action) {
        BtBatchAction.pause => '暂停',
        BtBatchAction.resume => '恢复',
        BtBatchAction.stop => '停止',
      };
      if (!mounted) return;
      _exitSelection();
      await BtInfobar.success(context, '已$label $count 个任务');
    } catch (error) {
      if (mounted) await BtInfobar.error(context, error.toString());
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }

  Future<void> _confirmBatchDelete() async {
    var selectedTasks = ref
        .read(btDownloadStoreProvider)
        .tasks
        .where((task) => _selectedIds.contains(task.id))
        .toList();
    if (selectedTasks.isEmpty) return;
    var targets = selectedTasks.map((task) => task.id).toList();
    var removal = await _showDownloadRemovalDialog(
      context,
      tasks: selectedTasks,
    );
    if (removal == null || !mounted) return;
    var deleteData = removal == _DownloadRemoval.deleteFiles;
    setState(() => _batchBusy = true);
    try {
      await ref
          .read(btDownloadStoreProvider.notifier)
          .removeAll(targets, deleteData: deleteData);
      if (!mounted) return;
      _exitSelection();
      await BtInfobar.success(
        context,
        deleteData
            ? '已删除 ${targets.length} 个任务及其下载文件'
            : '已删除 ${targets.length} 个任务，下载文件已保留',
      );
    } catch (error) {
      if (mounted) await BtInfobar.error(context, error.toString());
    } finally {
      if (mounted) setState(() => _batchBusy = false);
    }
  }
}

class _DownloadPageTitle extends ConsumerWidget {
  const _DownloadPageTitle();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var activeCount = ref.watch(
      btDownloadStoreProvider.select((store) => store.activeTasks.length),
    );
    var stoppedCount = ref.watch(
      btDownloadStoreProvider.select((store) => store.stoppedTasks.length),
    );
    return _PageTitle(activeCount: activeCount, stoppedCount: stoppedCount);
  }
}

class _DownloadRates extends ConsumerWidget {
  const _DownloadRates();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var rates = ref.watch(
      btDownloadStoreProvider.select(
        (store) => (store.totalDownloadRate, store.totalUploadRate),
      ),
    );
    return _TotalRates(downloadRate: rates.$1, uploadRate: rates.$2);
  }
}

class _DownloadTabControl extends ConsumerWidget {
  const _DownloadTabControl({required this.tabIndex, required this.onChanged});

  final int tabIndex;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var activeCount = ref.watch(
      btDownloadStoreProvider.select((store) => store.activeTasks.length),
    );
    var stoppedCount = ref.watch(
      btDownloadStoreProvider.select((store) => store.stoppedTasks.length),
    );
    return BTSegmentedControl(
      compact: true,
      selectedIndex: tabIndex,
      options: ['进行中 $activeCount', '已停止 $stoppedCount'],
      onChanged: onChanged,
    );
  }
}

class _DownloadEngineStatus extends ConsumerWidget {
  const _DownloadEngineStatus({this.onEnable});

  final VoidCallback? onEnable;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var state = ref.watch(
      btDownloadStoreProvider.select((store) => store.engineState),
    );
    return _EngineStatus(state: state, onEnable: onEnable);
  }
}

class _DownloadRefreshButton extends ConsumerWidget {
  const _DownloadRefreshButton({required this.onRefresh});

  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var refreshing = ref.watch(
      btDownloadStoreProvider.select((store) => store.refreshing),
    );
    return Tooltip(
      message: '刷新任务',
      child: IconButton(
        icon: refreshing
            ? const SizedBox.square(
                dimension: 16,
                child: ProgressRing(strokeWidth: 2),
              )
            : const Icon(FluentIcons.refresh, size: 16),
        onPressed: refreshing ? null : onRefresh,
      ),
    );
  }
}

class _DownloadTaskPane extends ConsumerWidget {
  const _DownloadTaskPane({
    required this.tabIndex,
    required this.searchQuery,
    required this.sortField,
    required this.sortDescending,
    required this.selecting,
    required this.selectedIds,
    required this.onToggleSelect,
    required this.onToggleGroupSelect,
  });

  final int tabIndex;
  final String searchQuery;
  final DownloadTaskSortField sortField;
  final bool sortDescending;
  final bool selecting;
  final Set<String> selectedIds;
  final ValueChanged<String> onToggleSelect;
  final ValueChanged<Iterable<String>> onToggleGroupSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var tasks = ref.watch(
      btDownloadStoreProvider.select(
        (store) => tabIndex == 0 ? store.activeEntries : store.stoppedEntries,
      ),
    );
    var filteredEntries = _filterDownloadEntries(tasks, searchQuery);
    if (tasks.isEmpty) {
      return tabIndex == 0 ? const _EmptyDownloads() : const _EmptyStopped();
    }
    if (filteredEntries.isEmpty) {
      return _EmptySearchResults(query: searchQuery.trim());
    }
    Iterable<String> taskIds = filteredEntries.map((task) => task.id);
    if (tabIndex == 0 && sortField != DownloadTaskSortField.defaultOrder) {
      var visible = taskIds.toSet();
      taskIds = ref
          .watch(
            _sortedDownloadIdsProvider((
              field: sortField,
              descending: sortDescending,
            )),
          )
          .ids
          .where(visible.contains);
    }
    var byId = ref.read(btDownloadStoreProvider).tasksById;
    var filteredTasks = [for (var id in taskIds) byId[id]!];
    var subjectIds = {
      for (var task in filteredTasks)
        task.id: ref.watch(
          downloadTaskSubjectProvider((
            taskId: task.id,
            savePath: task.savePath,
          )),
        ),
    };
    var groups = groupDownloadTasks(filteredTasks, subjectIds);
    // 批量选择只临时展开，不改变用户记录的折叠状态。
    var collapsed = selecting
        ? const <int>{}
        : ref.watch(downloadCollapsedSubjectsProvider(tabIndex));
    var slivers = <Widget>[];
    var start = 0;
    for (var index = 0; index < groups.length; index++) {
      var group = groups[index];
      if (group.subjectId == null || collapsed.contains(group.subjectId)) {
        continue;
      }
      if (start < index) slivers.add(_cardList(groups.sublist(start, index)));
      slivers.add(
        SliverPadding(
          key: ValueKey(group.key),
          padding: const EdgeInsets.only(top: 14),
          sliver: _DownloadSubjectGroup(
            tabIndex: tabIndex,
            group: group,
            selectionMode: selecting,
            selectedIds: selectedIds,
            onToggleSelect: onToggleSelect,
            onToggleGroupSelect: onToggleGroupSelect,
          ),
        ),
      );
      start = index + 1;
    }
    if (start < groups.length) slivers.add(_cardList(groups.sublist(start)));
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          sliver: SliverMainAxisGroup(slivers: slivers),
        ),
      ],
    );
  }

  // 未关联任务和折叠分组无需吸顶，连续卡片仍按需构建。
  Widget _cardList(List<DownloadTaskGroup> groups) {
    var itemIndices = {
      for (var index = 0; index < groups.length; index++)
        groups[index].key: index,
    };
    return SliverList.builder(
      itemCount: groups.length,
      findChildIndexCallback: (key) =>
          itemIndices[(key as ValueKey<String>).value],
      itemBuilder: (context, index) {
        var group = groups[index];
        var task = group.tasks.first;
        return Padding(
          key: ValueKey(group.key),
          padding: const EdgeInsets.only(top: 14),
          child: group.subjectId == null
              ? _DownloadTaskTile(
                  taskId: task.id,
                  selectionMode: selecting,
                  selected: selectedIds.contains(task.id),
                  onSelect: () => onToggleSelect(task.id),
                )
              : BTCard(
                  padding: EdgeInsets.zero,
                  useAcrylic: false,
                  useReveal: false,
                  shadowLevel: BTShadowLevel.subtle,
                  child: ClipRRect(
                    borderRadius: BTRadius.largeBR,
                    child: _DownloadSubjectHeader(
                      tabIndex: tabIndex,
                      group: group,
                      expanded: false,
                    ),
                  ),
                ),
        );
      },
    );
  }
}

List<BtTaskListEntry> _filterDownloadEntries(
  List<BtTaskListEntry> tasks,
  String query,
) {
  var normalizedQuery = query.trim().toLowerCase();
  if (normalizedQuery.isEmpty) return tasks;
  return tasks
      .where((task) => task.title.toLowerCase().contains(normalizedQuery))
      .toList();
}

String _taskTitle(BtTaskSnapshot task) {
  return task.displayName.isNotEmpty
      ? task.displayName
      : task.displayInfoHash ?? task.id;
}

class _DownloadTaskTile extends ConsumerWidget {
  const _DownloadTaskTile({
    super.key,
    required this.taskId,
    required this.selectionMode,
    required this.selected,
    required this.onSelect,
    this.grouped = false,
  });

  final String taskId;
  final bool selectionMode;
  final bool selected;
  final VoidCallback onSelect;
  final bool grouped;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    var task = ref.watch(
      btDownloadStoreProvider.select((store) => store.tasksById[taskId]),
    );
    var busy = ref.watch(
      btDownloadStoreProvider.select((store) => store.isTaskBusy(taskId)),
    );
    if (task == null) return const SizedBox.shrink();
    return _DownloadTaskCard(
      task: task,
      busy: busy,
      grouped: grouped,
      selectionMode: selectionMode,
      selected: selected,
      onSelect: onSelect,
      onAction: (action) async {
        try {
          await action(ref.read(btDownloadStoreProvider.notifier));
        } catch (error) {
          if (context.mounted) {
            await BtInfobar.error(context, error.toString());
          }
        }
      },
    );
  }
}

Color _taskStateColor(BuildContext context, String state) {
  return switch (state) {
    'downloading' => FluentTheme.of(context).accentColor,
    'seeding' || 'completed' => BTColors.successLight(context),
    'metadata' => BTColors.info,
    'checking' || 'queued' => BTColors.warningLight(context),
    'error' => BTColors.errorLight(context),
    _ => BTColors.textTertiary(context),
  };
}

IconData _taskStateIcon(String state) {
  return switch (state) {
    'downloading' => FluentIcons.download,
    'seeding' => FluentIcons.upload,
    'completed' => FluentIcons.check_mark,
    'paused' => FluentIcons.pause,
    'stopped' => FluentIcons.stop,
    'error' => FluentIcons.error,
    'metadata' || 'checking' => FluentIcons.processing,
    _ => FluentIcons.clock,
  };
}

String _etaLabel(BtTaskSnapshot task) {
  var seconds = downloadTaskRemainingSeconds(task);
  return seconds == null ? '—' : formatDownloadDuration(seconds);
}

String _seedStopReasonLabel(String reason) {
  return switch (reason) {
    'disabled' => '未启用做种',
    'uploadDisabled' => '已停止上传',
    'ratio' => '达到分享率',
    'time' => '达到时间限制',
    'constrained' => '按流量计费或节能模式',
    _ => reason,
  };
}

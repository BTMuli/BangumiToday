part of '../bmf_expander.dart';

class BmfFileExpander extends ConsumerStatefulWidget {
  final String downloadDir;
  final int subject;
  final double maxHeight;
  final Future<void> Function()? onDelete;
  final bool contentScrollable;
  final bool expandable;
  final bool embedded;
  final bool showEmbeddedTitle;
  final ScrollController? contentScrollController;
  final Widget? toolbar;

  const BmfFileExpander({
    super.key,
    required this.downloadDir,
    required this.subject,
    required this.maxHeight,
    this.onDelete,
    this.contentScrollable = true,
    this.expandable = true,
    this.embedded = false,
    this.showEmbeddedTitle = false,
    this.contentScrollController,
    this.toolbar,
  });

  @override
  ConsumerState<BmfFileExpander> createState() => _BmfFileExpanderState();
}

class _BmfFileExpanderState extends ConsumerState<BmfFileExpander>
    with BTPageActivity {
  final BTFileTool fileTool = BTFileTool();
  List<String> files = [];
  SubjectLocalFileFilter _fileFilter = SubjectLocalFileFilter.video;
  bool _sortDescending = false;
  final Map<String, int> _fileSizes = {};
  final Map<String, List<BtTaskFileDetail>> _taskFileDetails = {};
  final Map<String, DateTime> _taskFileDetailsFetchedAt = {};
  Timer? _fileTimer;
  int _refreshGeneration = 0;
  bool _refreshingFiles = false;
  bool _refreshFilesQueued = false;
  DateTime? _lastStoreRefreshAt;
  bool _storeRefreshScheduled = false;
  static const _minStoreRefreshInterval = Duration(seconds: 1);
  static const _fileDetailsMinInterval = Duration(seconds: 1);
  BtDirDownloadState? _dirState;
  List<BtTaskSnapshot> _dirTasks = const [];

  @override
  void onPageActivityChanged(bool active) {
    if (!active) {
      _refreshGeneration++;
      _refreshFilesQueued = false;
      _fileTimer?.cancel();
      _fileTimer = null;
      return;
    }
    _taskFileDetailsFetchedAt.clear();
    _dirTasks = _tasksForDir(ref.read(btDownloadStoreProvider.notifier).tasks);
    Future.microtask(refreshFiles);
  }

  @override
  void didUpdateWidget(BmfFileExpander oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.downloadDir != widget.downloadDir) {
      _refreshGeneration++;
      files.clear();
      _fileSizes.clear();
      _taskFileDetails.clear();
      _taskFileDetailsFetchedAt.clear();
      _dirTasks = _tasksForDir(
        ref.read(btDownloadStoreProvider.notifier).tasks,
      );
      Future.microtask(refreshFiles);
    }
  }

  @override
  void dispose() {
    _refreshGeneration++;
    _fileTimer?.cancel();
    super.dispose();
  }

  Future<void> refreshFiles() async {
    if (!mounted || !pageActive) return;
    if (_refreshingFiles) {
      _refreshFilesQueued = true;
      return;
    }
    _refreshingFiles = true;
    var generation = ++_refreshGeneration;
    var downloadDir = widget.downloadDir;
    try {
      var filesGet = await fileTool.getFileNames(downloadDir, recursive: true);
      if (!mounted || generation != _refreshGeneration) return;
      filesGet.sort(PlaybackPaths.naturalCompare);
      var fileSizesGet = <String, int>{};
      for (var file in filesGet) {
        var size = fileTool.getFileSize(path.join(downloadDir, file));
        if (size >= 0) fileSizesGet[file] = size;
      }
      await _refreshTaskFileDetails(downloadDir, generation);
      if (!mounted || generation != _refreshGeneration) return;
      _syncFileTimer(_tasksForDir(ref.read(btDownloadStoreProvider).tasks));
      setState(() {
        files = _sortDescending ? filesGet.reversed.toList() : filesGet;
        _fileSizes
          ..clear()
          ..addAll(fileSizesGet);
      });
    } finally {
      _refreshingFiles = false;
      if (_refreshFilesQueued && mounted) {
        _refreshFilesQueued = false;
        unawaited(refreshFiles());
      }
    }
  }

  void _syncFileTimer(List<BtTaskSnapshot> tasks) {
    // 暂停、失败的任务仍计入未完成数，但不会产生新的文件。
    var writing = tasks.any(
      (task) =>
          !isTaskAvailable(task) &&
          !const {'paused', 'stopped', 'error'}.contains(task.state),
    );
    if (writing) {
      _fileTimer ??= Timer.periodic(
        const Duration(seconds: 5),
        (_) => unawaited(refreshFiles()),
      );
    } else {
      _fileTimer?.cancel();
      _fileTimer = null;
    }
  }

  void _toggleFileOrder() {
    setState(() {
      _sortDescending = !_sortDescending;
      files = files.reversed.toList();
    });
  }

  void _changeFileFilter(SubjectLocalFileFilter filter) {
    setState(() => _fileFilter = filter);
    var controller = widget.contentScrollController;
    if (controller != null && controller.hasClients) controller.jumpTo(0);
  }

  /// 刷新该目录下引擎任务的文件详情缓存。
  ///
  /// 文件详情同时提供单文件完成状态和单文件进度；限制拉取频率，避免
  /// 引擎快照高频更新时重复请求同一任务的文件列表。
  Future<void> _refreshTaskFileDetails(
    String downloadDir,
    int generation,
  ) async {
    var store = ref.read(btDownloadStoreProvider.notifier);
    var normalizedDir = path.normalize(downloadDir).toLowerCase();
    var matchedIds = <String>{};
    var refreshIds = <String>[];
    for (var task in store.tasks) {
      if (path.normalize(task.savePath).toLowerCase() != normalizedDir) {
        continue;
      }
      matchedIds.add(task.id);
      // 完成状态转换时也刷新，避免一直使用最后一次未完成的字节快照。
      refreshIds.add(task.id);
    }
    _taskFileDetails.removeWhere((id, _) => !matchedIds.contains(id));
    _taskFileDetailsFetchedAt.removeWhere((id, _) => !matchedIds.contains(id));
    for (var id in refreshIds) {
      if (!mounted || generation != _refreshGeneration) return;
      var lastFetchedAt = _taskFileDetailsFetchedAt[id];
      if (lastFetchedAt != null &&
          DateTime.now().difference(lastFetchedAt) < _fileDetailsMinInterval) {
        continue;
      }
      try {
        var details = <BtTaskFileDetail>[];
        var offset = 0;
        while (true) {
          var result = await ref
              .read(btDownloadStoreProvider.notifier)
              .taskFiles(id, offset: offset);
          if (!mounted || generation != _refreshGeneration) return;
          details.addAll(result.files);
          if (!result.truncated) break;
          var next = result.nextOffset;
          if (next == null || next <= offset) {
            throw StateError('下载文件列表分页未就绪');
          }
          offset = next;
        }
        _taskFileDetails[id] = details;
        _taskFileDetailsFetchedAt[id] = DateTime.now();
      } catch (error) {
        if (!mounted || generation != _refreshGeneration) return;
        _taskFileDetails.remove(id);
        _taskFileDetailsFetchedAt.remove(id);
        BTLogTool.warn('刷新 BMF 下载任务文件详情失败: $error');
      }
    }
  }

  List<BtTaskSnapshot> _tasksForDir(List<BtTaskSnapshot> tasks) {
    var normalizedDir = path.normalize(widget.downloadDir).toLowerCase();
    return [
      for (var task in tasks)
        if (path.normalize(task.savePath).toLowerCase() == normalizedDir) task,
    ];
  }

  /// store 通知后安排一次状态刷新（新任务出现时立即拉取文件详情）。
  void _scheduleRefresh(List<BtTaskSnapshot> tasks) {
    if (!pageActive) return;
    var dirTasks = _tasksForDir(tasks);
    if (BtDownloadStore.sameTaskSnapshots(_dirTasks, dirTasks)) return;
    var phaseChanged =
        _dirTasks.length != dirTasks.length ||
        dirTasks.indexed.any((entry) {
          var (index, task) = entry;
          var old = _dirTasks[index];
          return old.id != task.id || old.state != task.state;
        });
    _dirTasks = dirTasks;
    if (phaseChanged) {
      _taskFileDetailsFetchedAt.clear();
      unawaited(refreshFiles());
      return;
    }
    if (_refreshingFiles) return;
    var now = DateTime.now();
    if (_lastStoreRefreshAt != null &&
        now.difference(_lastStoreRefreshAt!) < _minStoreRefreshInterval) {
      return;
    }
    _lastStoreRefreshAt = now;
    if (_storeRefreshScheduled) return;
    _storeRefreshScheduled = true;
    unawaited(
      Future<void>.microtask(() async {
        _storeRefreshScheduled = false;
        if (!mounted || !pageActive) return;
        await _refreshStoreState();
      }),
    );
  }

  /// 响应 store 通知：刷新文件详情，让 BMF 文件级进度跟随引擎更新。
  ///
  /// 字节变化只更新文件进度，成员或阶段改变时才立即重扫目录。
  Future<void> _refreshStoreState() async {
    if (_refreshingFiles) return;
    var generation = ++_refreshGeneration;
    await _refreshTaskFileDetails(widget.downloadDir, generation);
    if (!mounted || generation != _refreshGeneration) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // 只在当前目录的任务变化时刷新，使用通知携带的新快照。
    if (pageActive) {
      ref.listen(
        btDownloadStoreProvider.select((store) => store.tasks),
        (_, tasks) => _scheduleRefresh(tasks),
      );
    }
    var accentColor = FluentTheme.of(context).accentColor;
    _dirState = computeDirDownloadState(
      dir: widget.downloadDir,
      tasks: ref.read(btDownloadStoreProvider).tasks,
      fileDetailsByTaskId: _taskFileDetails,
      dirFileNames: files,
    );
    var visibleFiles = widget.embedded
        ? files.where(_fileFilter.includes).toList()
        : files;
    var header = Row(
      children: [
        Expanded(
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (widget.embedded) ...[
                LocalFileFilterToggle(
                  value: _fileFilter,
                  onChanged: _changeFileFilter,
                ),
                Text(
                  widget.showEmbeddedTitle
                      ? '本地文件 · ${visibleFiles.length} 个'
                      : '${visibleFiles.length} 个文件',
                  style: BTTypography.caption(context),
                ),
              ] else ...[
                Text('下载目录', style: BTTypography.subtitle(context)),
                if (files.isNotEmpty) _buildCountBadge(context, files.length),
              ],
              if (_dirState?.hasIncompleteFiles == true)
                _buildDownloadingBadge(
                  context,
                  '${_dirState!.incompleteFileCount} 个下载中',
                )
              else if (_dirState?.hasActiveTasks == true)
                _buildDownloadingBadge(
                  context,
                  '${_dirState!.activeTaskCount} 个任务下载中',
                ),
              Tooltip(
                message: widget.downloadDir.isEmpty
                    ? '未设置下载目录'
                    : widget.downloadDir,
                child: Icon(
                  FluentIcons.info,
                  size: 14,
                  color: BTColors.textTertiary(context),
                ),
              ),
            ],
          ),
        ),
        Tooltip(
          message: _sortDescending ? '文件名倒序，点击切换为正序' : '文件名正序，点击切换为倒序',
          child: IconButton(
            icon: BtIcon(
              _sortDescending
                  ? MdiIcons.sortDescending
                  : MdiIcons.sortAscending,
              size: 14,
            ),
            onPressed: _toggleFileOrder,
          ),
        ),
        if (widget.onDelete != null)
          Tooltip(
            message: '删除目录',
            child: IconButton(
              icon: BtIcon(
                FluentIcons.delete,
                size: 14,
                color: FluentTheme.of(context).accentColor,
              ),
              onPressed: () async {
                var confirm = await showConfirm(
                  context,
                  title: '删除下载目录',
                  content: '确定删除该下载目录配置吗？',
                );
                if (!confirm) return;
                await widget.onDelete!();
              },
            ),
          ),
        Tooltip(
          message: '刷新文件',
          child: IconButton(
            icon: BtIcon(FluentIcons.refresh, size: 14),
            onPressed: () async {
              if (widget.downloadDir.isEmpty) {
                await BtInfobar.error(context, '请先设置下载目录');
                return;
              }
              await refreshFiles();
              if (context.mounted) await BtInfobar.success(context, '刷新文件成功');
            },
          ),
        ),
        Tooltip(
          message: '打开目录',
          child: IconButton(
            icon: BtIcon(FluentIcons.folder, size: 14),
            onPressed: () async {
              if (widget.downloadDir.isEmpty) {
                await BtInfobar.error(context, '请先设置下载目录');
                return;
              }
              await fileTool.openDir(widget.downloadDir);
            },
          ),
        ),
      ],
    );

    if (!widget.expandable) {
      if (widget.embedded) {
        return _buildEmbeddedResourcePanel(
          context,
          header: header,
          sliver: visibleFiles.isEmpty
              ? SliverToBoxAdapter(child: _buildEmptyFiles())
              : SliverList.builder(
                  itemCount: visibleFiles.length,
                  itemBuilder: (context, index) =>
                      buildFileItem(context, visibleFiles[index]),
                ),
          controller: widget.contentScrollController,
          toolbar: widget.toolbar,
        );
      }
      return _buildFixedResourcePanel(
        context,
        leading: Icon(FluentIcons.folder_open, size: 18, color: accentColor),
        header: header,
        content: buildContent(),
        controller: widget.contentScrollController,
      );
    }

    return Expander(
      leading: Icon(FluentIcons.folder_open, size: 18, color: accentColor),
      header: header,
      content: buildContent(),
    );
  }
}

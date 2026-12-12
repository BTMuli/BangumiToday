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

class _BmfFileExpanderState extends ConsumerState<BmfFileExpander> {
  final BTFileTool fileTool = BTFileTool();
  late BtDownloadState _downloadStore;
  List<String> files = [];
  SubjectLocalFileFilter _fileFilter = SubjectLocalFileFilter.video;
  bool _sortDescending = false;
  final Map<String, int> _fileSizes = {};
  final Map<String, List<BtTaskFileDetail>> _taskFileDetails = {};
  final Map<String, DateTime> _taskFileDetailsFetchedAt = {};
  final Set<String> _knownTaskIds = {};
  late Timer timerFiles;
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
  void initState() {
    super.initState();
    _dirTasks = _tasksForDir(ref.read(btDownloadStoreProvider.notifier).tasks);
    _knownTaskIds.addAll(_dirTasks.map((task) => task.id));
    timerFiles = getTimerFiles();
    Future.microtask(refreshFiles);
  }

  @override
  void didUpdateWidget(BmfFileExpander oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.downloadDir != widget.downloadDir) {
      _refreshGeneration++;
      files.clear();
      _fileSizes.clear();
      _dirTasks = _tasksForDir(
        ref.read(btDownloadStoreProvider.notifier).tasks,
      );
      _knownTaskIds
        ..clear()
        ..addAll(_dirTasks.map((task) => task.id));
      Future.microtask(refreshFiles);
    }
  }

  @override
  void dispose() {
    _refreshGeneration++;
    timerFiles.cancel();
    super.dispose();
  }

  Timer getTimerFiles() {
    return Timer.periodic(
      const Duration(seconds: 5),
      (timer) async => await refreshFiles(),
    );
  }

  Future<void> refreshFiles() async {
    if (_refreshingFiles) {
      _refreshFilesQueued = true;
      return;
    }
    _refreshingFiles = true;
    var generation = ++_refreshGeneration;
    var downloadDir = widget.downloadDir;
    try {
      var filesGet = await fileTool.getFileNames(downloadDir, recursive: true);
      filesGet.sort(PlaybackPaths.naturalCompare);
      if (!mounted || generation != _refreshGeneration) return;
      var fileSizesGet = <String, int>{};
      for (var file in filesGet) {
        var size = fileTool.getFileSize(path.join(downloadDir, file));
        if (size >= 0) fileSizesGet[file] = size;
      }
      await _refreshTaskFileDetails(downloadDir, generation);
      if (!mounted || generation != _refreshGeneration) return;
      var store = ref.read(btDownloadStoreProvider.notifier);
      var dirState = computeDirDownloadState(
        dir: downloadDir,
        tasks: store.tasks,
        fileDetailsByTaskId: _taskFileDetails,
        dirFileNames: filesGet,
      );
      if (dirState.hasActiveTasks) {
        if (!timerFiles.isActive) timerFiles = getTimerFiles();
      } else if (timerFiles.isActive) {
        timerFiles.cancel();
      }
      if (!mounted || generation != _refreshGeneration) return;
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
  void _scheduleRefresh() {
    var dirTasks = _tasksForDir(_downloadStore.tasks);
    if (BtDownloadStore.sameTaskSnapshots(_dirTasks, dirTasks)) return;
    _dirTasks = dirTasks;
    var currentIds = dirTasks.map((task) => task.id).toSet();
    var hasNewTask = !_knownTaskIds.containsAll(currentIds);
    var now = DateTime.now();
    if (!hasNewTask &&
        _lastStoreRefreshAt != null &&
        now.difference(_lastStoreRefreshAt!) < _minStoreRefreshInterval) {
      return;
    }
    _lastStoreRefreshAt = now;
    if (_storeRefreshScheduled) return;
    _storeRefreshScheduled = true;
    unawaited(
      Future<void>.microtask(() async {
        _storeRefreshScheduled = false;
        if (!mounted) return;
        await _refreshStoreState();
      }),
    );
  }

  /// 响应 store 通知：刷新文件详情，让 BMF 文件级进度跟随引擎更新。
  ///
  /// 常规快照更新不重复扫描目录；新任务出现时才走完整目录扫描，
  /// 用于发现磁盘上的新文件。
  Future<void> _refreshStoreState() async {
    var generation = ++_refreshGeneration;
    var store = ref.read(btDownloadStoreProvider.notifier);
    var currentIds = _tasksForDir(store.tasks).map((task) => task.id).toSet();
    // 新任务出现在当前集合中，但不在已知集合中。
    var hasNewTask = !_knownTaskIds.containsAll(currentIds);
    _knownTaskIds
      ..clear()
      ..addAll(currentIds);
    if (!mounted || generation != _refreshGeneration) return;
    if (hasNewTask) {
      await refreshFiles();
      return;
    }
    await _refreshTaskFileDetails(widget.downloadDir, generation);
    if (!mounted || generation != _refreshGeneration) return;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    _downloadStore = ref.watch(btDownloadStoreProvider);
    // 引擎快照按字节刷新，这里只监听任务 id 与阶段状态，避免每帧重建；
    // 状态转换时刷新文件详情，让 BMF 文件级进度跟上。
    ref.listen<List<(String, String)>>(
      btDownloadStoreProvider.select(
        (store) => [for (var task in store.tasks) (task.id, task.state)],
      ),
      (_, _) {
        if (mounted) _scheduleRefresh();
      },
    );
    var accentColor = FluentTheme.of(context).accentColor;
    _dirState = computeDirDownloadState(
      dir: widget.downloadDir,
      tasks: _downloadStore.tasks,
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

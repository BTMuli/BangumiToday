part of '../download_task_details.dart';

class _FilesTab extends ConsumerStatefulWidget {
  const _FilesTab({
    required this.files,
    required this.indices,
    required this.downloadRates,
    required this.offset,
    required this.selecting,
    required this.onSelectionBusyChanged,
    required this.truncated,
    required this.totalFiles,
    required this.task,
    required this.taskId,
    required this.loading,
    this.error,
    this.onRetry,
    super.key,
  });

  final List<BtTaskFileDetail> files;
  final List<int> indices;
  final Map<int, int?> downloadRates;
  final int offset;
  final bool selecting;
  final ValueChanged<bool> onSelectionBusyChanged;
  final bool truncated;
  final int totalFiles;
  final BtTaskSnapshot task;
  final String taskId;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;

  @override
  ConsumerState<_FilesTab> createState() => _FilesTabState();
}

class _FilesTabState extends ConsumerState<_FilesTab> {
  // 类型列需容纳表头文字、排序图标和按钮内边距。
  static const _columnFlexes = [6, 2, 2, 3, 2];

  late List<BtTaskFileDetail> _files;
  final Set<int> _busyIndices = {};
  var _sortIndex = -1;
  var _ascending = true;

  @override
  void initState() {
    super.initState();
    _files = List.of(widget.files);
  }

  @override
  void didUpdateWidget(covariant _FilesTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.id != widget.task.id ||
        (_busyIndices.isEmpty && !identical(oldWidget.files, widget.files))) {
      _files = List.of(widget.files);
    }
  }

  bool get _canEdit {
    var state = widget.task.state;
    return widget.task.sourceKind != 'http' &&
        state != 'completed' &&
        state != 'seeding';
  }

  void _toggleSort(int index) {
    setState(() {
      if (_sortIndex == index) {
        _ascending = !_ascending;
      } else {
        _sortIndex = index;
        // 进度、大小和下载速度优先展示较大值；文件名和类型按正序排列。
        _ascending = index < 2;
      }
    });
  }

  List<_IndexedFile> _sortedFiles() {
    var files = [
      for (var index = 0; index < _files.length; index++)
        if (!_files[index].isPadding)
          _IndexedFile(index: index, file: _files[index]),
    ];
    if (_sortIndex == -1) return files;
    files.sort((a, b) {
      var result = switch (_sortIndex) {
        0 => _compareText(_fileName(a.file.path), _fileName(b.file.path)),
        1 => _compareText(_extension(a.file), _extension(b.file)),
        2 => a.file.progress.compareTo(b.file.progress),
        4 => (_downloadRate(a) ?? -1).compareTo(_downloadRate(b) ?? -1),
        _ => a.file.size.compareTo(b.file.size),
      };
      if (result == 0) result = a.index.compareTo(b.index);
      return _ascending ? result : -result;
    });
    return files;
  }

  int? _downloadRate(_IndexedFile entry) {
    if (widget.task.state != 'downloading' ||
        entry.file.isSkipped ||
        (entry.file.size > 0 && entry.file.completedBytes >= entry.file.size)) {
      return 0;
    }
    return widget.downloadRates[widget.indices[entry.index]];
  }

  static int _compareText(String a, String b) =>
      a.toLowerCase().compareTo(b.toLowerCase());

  static String _extension(BtTaskFileDetail file) {
    var extension = path.extension(file.path);
    return extension.isEmpty ? '' : extension.substring(1).toLowerCase();
  }

  void _replacePriorities(Map<int, int> changes) {
    for (var entry in changes.entries) {
      var file = _files[entry.key];
      _files[entry.key] = BtTaskFileDetail(
        path: file.path,
        size: file.size,
        completedBytes: file.completedBytes,
        priority: entry.value,
        paddingFile: file.paddingFile,
      );
    }
  }

  Future<void> _applyPriorities(Map<int, int> changes) async {
    if (changes.isEmpty || !mounted || widget.selecting) return;
    var taskId = widget.taskId;
    var previous = <int, int>{
      for (var index in changes.keys) index: _files[index].priority,
    };
    setState(() {
      _busyIndices.addAll(changes.keys);
      _replacePriorities(changes);
    });
    widget.onSelectionBusyChanged(true);
    try {
      var applied = await ref
          .read(btDownloadStoreProvider.notifier)
          .setFilePriorities(taskId, {
            for (var entry in changes.entries)
              widget.indices[entry.key]: entry.value,
          });
      if (!mounted) return;
      setState(() {
        if (widget.indices.every((index) => index < applied.length)) {
          _files = [
            for (var i = 0; i < _files.length; i++)
              BtTaskFileDetail(
                path: _files[i].path,
                size: _files[i].size,
                completedBytes: _files[i].completedBytes,
                priority: applied[widget.indices[i]],
                paddingFile: _files[i].paddingFile,
              ),
          ];
        }
        _busyIndices.removeAll(changes.keys);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _replacePriorities(previous);
        _busyIndices.removeAll(changes.keys);
      });
      unawaited(BtInfobar.error(context, '文件选择更新失败：$error'));
    } finally {
      if (mounted) widget.onSelectionBusyChanged(_busyIndices.isNotEmpty);
    }
  }

  void _toggleFile(int index, bool include) {
    unawaited(_applyPriorities({index: include ? 4 : 0}));
  }

  @override
  Widget build(BuildContext context) {
    var error = widget.error;
    if (error != null && _files.isEmpty) {
      return _DetailTabError(error: error, onRetry: widget.onRetry);
    }
    if (_files.isEmpty && widget.loading) {
      return const Center(child: ProgressRing());
    }
    if (_files.isEmpty) {
      return const _DetailEmptyState(
        icon: FluentIcons.folder,
        title: '等待文件信息',
        description: '元数据就绪后会显示文件列表与独立进度',
      );
    }
    var files = _sortedFiles();
    if (files.isEmpty) {
      return const _DetailEmptyState(
        icon: FluentIcons.folder,
        title: '暂无可展示文件',
        description: '元数据中没有可下载的文件',
      );
    }
    var selectedCount = _files
        .where((file) => !file.isPadding && !file.isSkipped)
        .length;
    var footerParts = <String>[
      if (widget.truncated || widget.offset > 0)
        '本页 ${files.length} / 共 ${widget.totalFiles} 个文件',
      '本页已选下载 $selectedCount 个',
      if (!_canEdit) '下载完成后不可修改文件选择',
      if (error != null) '刷新失败，正在显示上次结果',
    ];
    return Column(
      children: [
        Expanded(
          child: _TableShell(
            // 翻页只重置表格的滚动与焦点，排序状态继续由当前 Tab 保留。
            key: ValueKey(widget.offset),
            footer: footerParts.isEmpty ? null : footerParts.join(' · '),
            header: _TableHeader(
              columns: ['文件名', '类型', '进度', '已完成 / 大小', '下载速度'],
              flexes: _columnFlexes,
              sortIndex: _sortIndex,
              ascending: _ascending,
              onSort: _toggleSort,
            ),
            itemCount: files.length,
            itemBuilder: (context, index) {
              var entry = files[index];
              var file = entry.file;
              var fileIndex = entry.index;
              var downloadRate = _downloadRate(entry);
              var extension = path.extension(file.path);
              var progress = (file.progress * 100).clamp(0, 100).toDouble();
              return _TableRow(
                flexes: _columnFlexes,
                columns: [
                  Row(
                    children: [
                      if (_canEdit)
                        Padding(
                          padding: EdgeInsets.only(right: 4),
                          child: Checkbox(
                            checked: !file.isSkipped,
                            onChanged:
                                widget.selecting ||
                                    _busyIndices.contains(fileIndex)
                                ? null
                                : (value) =>
                                      _toggleFile(fileIndex, value ?? true),
                            semanticLabel: '下载 ${file.path}',
                          ),
                        ),
                      Icon(
                        FluentIcons.document,
                        size: 14,
                        color: FluentTheme.of(context).accentColor,
                      ),
                      SizedBox(width: 8),
                      Expanded(
                        child: Tooltip(
                          message: file.path,
                          child: Text(
                            _fileName(file.path),
                            softWrap: true,
                            maxLines: 2,
                            overflow: TextOverflow.clip,
                          ),
                        ),
                      ),
                      if (PlaybackPaths.isVideo(file.path))
                        Tooltip(
                          message: '应用内播放',
                          child: IconButton(
                            icon: const Icon(FluentIcons.play, size: 14),
                            onPressed:
                                file.size > 0 &&
                                    file.completedBytes >= file.size &&
                                    !file.isSkipped &&
                                    widget.task.state != 'checking'
                                ? () async {
                                    try {
                                      var local = PlaybackPaths.resolveTaskPath(
                                        widget.task.savePath,
                                        file.path,
                                      );
                                      await openLocalPlayback(
                                        context,
                                        ref,
                                        local,
                                      );
                                      if (context.mounted &&
                                          ref.read(navStoreProvider).curIndex ==
                                              ref
                                                  .read(navStoreProvider)
                                                  .playbackIndex) {
                                        Navigator.of(context).pop();
                                      }
                                    } catch (error) {
                                      if (context.mounted) {
                                        await BtInfobar.error(
                                          context,
                                          error.toString(),
                                        );
                                      }
                                    }
                                  }
                                : null,
                          ),
                        ),
                    ],
                  ),
                  Text(
                    extension.isEmpty
                        ? '—'
                        : extension.substring(1).toUpperCase(),
                  ),
                  Padding(
                    padding: EdgeInsets.only(right: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${progress.toStringAsFixed(1)}%',
                          style: BTTypography.caption(context),
                        ),
                        SizedBox(height: 4),
                        ProgressBar(value: progress, strokeWidth: 4),
                      ],
                    ),
                  ),
                  Text(
                    '${BTFileTool.formatSize(file.completedBytes)} / '
                    '${BTFileTool.formatSize(file.size)}',
                  ),
                  Tooltip(
                    message:
                        '按相邻两次刷新的已完成字节数估算；'
                        'BT 分片完成时更新，速度可能波动',
                    child: Text(
                      downloadRate == null
                          ? '—'
                          : '${BTFileTool.formatSize(downloadRate)}/s',
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  static String _fileName(String value) {
    var name = path.basename(value);
    if (name == '.' || name.isEmpty) return value.isEmpty ? '未知文件' : value;
    return name;
  }
}

class _IndexedFile {
  const _IndexedFile({required this.index, required this.file});

  final int index;
  final BtTaskFileDetail file;
}

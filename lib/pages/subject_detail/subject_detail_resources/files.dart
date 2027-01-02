part of '../subject_detail_resources.dart';

extension _ResourceFiles on _SubjectDetailResourcesState {
  void _applyFiles(SubjectLocalFiles snapshot) {
    _files = snapshot.entriesFor(
      widget.subjectId,
      ref.watch(subjectEpisodeLinksProvider(widget.subjectId)),
    );
    _fileStateUnknown = snapshot.stateUnknown;
    _dirState = snapshot.downloadState;
  }

  Future<void> _refreshFiles() async {
    try {
      await ref
          .read(subjectLocalFilesProvider(widget.subjectId).notifier)
          .refresh();
    } catch (error) {
      BTLogTool.warn('读取详情页下载目录失败：${error.runtimeType}');
    }
  }

  Future<void> _deleteFile(
    String directory,
    String file,
    bool incomplete,
  ) async {
    var confirmed = await showConfirm(
      context,
      title: '删除文件',
      content: incomplete
          ? '该文件尚未下载完成，删除可能中断下载任务。确定删除 $file 吗？'
          : '确定删除 $file 吗？',
    );
    if (!confirmed || !mounted) return;
    var success = await _fileTool.deleteFile(
      PlaybackPaths.resolveTaskPath(directory, file),
    );
    if (!mounted) return;
    if (success) {
      await _refreshFiles();
    } else {
      await BtInfobar.error(context, '删除文件失败');
    }
  }

  Future<void> _unlinkVideo(PlaybackEpisodeLink link) async {
    var confirmed = await showConfirmAction(
      context,
      title: '解除视频关联',
      content: '确定解除此视频与当前条目的关联吗？原文件将保留。\n${link.filePath}',
      confirmText: '解除关联',
    );
    if (!mounted || !confirmed) return;
    await ref.read(playbackEpisodeLinksProvider).remove(link);
  }

  Widget _buildFiles() {
    var directory = _bmf.download;
    var hasDirectory = directory != null && directory.isNotEmpty;
    if (!hasDirectory &&
        _files.isEmpty &&
        !_refreshingFiles &&
        _fileError == null) {
      return _emptyState(
        '尚未设置下载目录',
        description: '关联后可在「RSS & BMF」工作台统一管理。',
        action: () => _run(_chooseDirectory),
        label: '选择目录',
      );
    }
    var visibleFiles = _files
        .where((file) => _fileFilter.includes(file.label))
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasDirectory) ...[
                BTSelectableText(
                  directory,
                  style: BTTypography.caption(context),
                ),
                const SizedBox(height: 8),
              ],
              Wrap(
                spacing: 6,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  LocalFileFilterToggle(
                    value: _fileFilter,
                    onChanged: (filter) => _update(() => _fileFilter = filter),
                  ),
                  _iconAction(
                    '刷新文件',
                    FluentIcons.refresh,
                    _refreshingFiles ? null : _refreshFiles,
                  ),
                  if (hasDirectory) ...[
                    _iconAction(
                      '打开下载目录',
                      FluentIcons.folder_open,
                      () => _run(() async {
                        var result = await _fileTool.openDir(directory);
                        if (!mounted) return;
                        switch (result) {
                          case DirectoryOpenResult.opened:
                            break;
                          case DirectoryOpenResult.notFound:
                            await BtInfobar.error(context, '下载目录不存在');
                          case DirectoryOpenResult.failed:
                            await BtInfobar.error(context, '打开下载目录失败');
                        }
                      }),
                    ),
                    _iconAction(
                      '移除下载目录',
                      FluentIcons.delete,
                      _busy ? null : () => _run(_removeDirectory),
                    ),
                  ],
                  if (_dirState?.hasIncompleteFiles == true)
                    _badge('${_dirState!.incompleteFileCount} 个文件未完成'),
                  if (_dirState?.hasActiveTasks == true)
                    _badge('${_dirState!.activeTaskCount} 个未完成任务'),
                  if (_refreshingFiles)
                    const SizedBox.square(
                      dimension: 16,
                      child: ProgressRing(strokeWidth: 2),
                    ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          child: _fileError != null
              ? _emptyState(_fileError!, action: _refreshFiles, label: '重试')
              : _files.isEmpty
              ? _emptyState(_refreshingFiles ? '正在读取本地文件…' : '下载目录中暂无文件')
              : visibleFiles.isEmpty
              ? _emptyState('没有${_fileFilter.label}文件')
              : ListView.separated(
                  key: PageStorageKey((
                    widget.subjectId,
                    directory,
                    _fileFilter,
                  )),
                  primary: false,
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  itemCount: visibleFiles.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, index) =>
                      _buildFile(directory, visibleFiles[index]),
                ),
        ),
      ],
    );
  }

  Widget _buildFile(String? directory, SubjectLocalFile entry) {
    var file = entry.label;
    var external = entry.externalLink;
    var state = external == null ? _dirState?.stateFor(file) : null;
    var unknown = external == null && _fileStateUnknown;
    var incomplete =
        state?.isIncomplete == true || unknown || entry.unavailable;
    var video = PlaybackPaths.isVideo(file);
    var filePath =
        external?.filePath ?? PlaybackPaths.resolveTaskPath(directory!, file);
    var links = video ? ref.watch(playbackEpisodeLinkSnapshotProvider) : null;
    var linked = links?.value?[PlaybackItem.pathKey(filePath)];
    var chapters = video
        ? ref.watch(subjectFileEpisodesProvider(widget.subjectId))
        : null;
    var rules = video ? ref.watch(playbackEpisodeRuleSnapshotProvider) : null;
    var match = video
        ? resolvePlaybackEpisodeFile(
            subject: widget.subjectId,
            file: filePath,
            episodes: (chapters?.value ?? []).map(episodeMarkChapter),
            manualLink: linked,
            rules: ref.watch(subjectEpisodeRulesProvider(widget.subjectId)),
          )
        : null;
    var chapter = chapters?.value
        ?.where((episode) => episode.id == match?.chapter?.id)
        .firstOrNull;
    var matchLabel = switch (match?.source) {
      PlaybackEpisodeMatchSource.manual => external == null ? '手动修正' : '外部关联',
      PlaybackEpisodeMatchSource.rule => '规则匹配',
      _ => '自动匹配',
    };
    return BmfFileItem(
      file: file,
      backgroundColor: SubjectDetailColors.card(context),
      fileSize: entry.size,
      state: state,
      stateUnknown: unknown,
      spacious: true,
      subtitle: !video
          ? null
          : Text(
              entry.unavailable
                  ? '关联视频暂不可播放，请检查文件和下载状态'
                  : chapters?.isLoading == true ||
                        links?.isLoading == true ||
                        rules?.isLoading == true
                  ? '正在匹配章节…'
                  : chapters?.hasError == true ||
                        links?.hasError == true ||
                        rules?.hasError == true
                  ? '章节或关联数据加载失败，请重试'
                  : chapter != null
                  ? '$matchLabel：${subjectFileEpisodeLabel(chapter)}'
                  : match?.reason ?? '未能自动匹配，可手动修正',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: BTTypography.caption(context),
            ),
      actions: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (video)
            _iconAction(
              '查看章节匹配或手动修正',
              FluentIcons.link,
              () => showSubjectFileEpisodes(
                context,
                subject: widget.subjectId,
                filePath: filePath,
                external: external != null,
              ),
            ),
          if (video && !incomplete) ...[
            _iconAction(
              '应用内播放',
              FluentIcons.play,
              () => openLocalPlayback(
                context,
                ref,
                filePath,
                subject: widget.subjectId,
              ),
            ),
            _iconAction(
              '使用外部播放器打开',
              FluentIcons.open_file,
              () => _run(() async {
                await launchUrlString(Uri.file(filePath).toString());
              }),
            ),
          ],
          if (external != null)
            _iconAction(
              '解除关联并保留文件',
              MdiIcons.linkOff,
              _busy ? null : () => _run(() => _unlinkVideo(external)),
            )
          else if (directory != null)
            _iconAction(
              '删除文件',
              FluentIcons.delete,
              _busy
                  ? null
                  : () => _run(() => _deleteFile(directory, file, incomplete)),
            ),
        ],
      ),
    );
  }
}

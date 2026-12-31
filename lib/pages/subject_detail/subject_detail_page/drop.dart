part of '../subject_detail_page.dart';

extension _SubjectDetailDrop on _SubjectDetailPageState {
  // 详情页会保活，等待章节时可能已切到别的页面。
  bool _dropActive(int subject) =>
      data?.id == subject &&
      _episodeId == null &&
      _reviewEntryId == null &&
      TickerMode.valuesOf(context).enabled &&
      ModalRoute.of(context)?.isCurrent != false;

  Future<void> _associateDrop(
    BangumiSubject subject,
    List<String> paths,
  ) async {
    var files = {
      for (var file in paths) PlaybackItem.pathKey(file): file,
    }.values;
    if (files.length == 1 && await Directory(files.single).exists()) {
      if (mounted && _dropActive(subject.id)) {
        await _setDroppedDirectory(subject, files.single);
      }
      return;
    }
    if (!mounted || !_dropActive(subject.id)) return;
    if (files.isEmpty || !files.every(PlaybackPaths.isVideo)) {
      await BtInfobar.warn(context, '请拖入视频文件或单个下载目录');
      return;
    }
    for (var file in files) {
      var exists = await File(file).exists();
      if (!mounted || !_dropActive(subject.id)) return;
      if (!exists) {
        await BtInfobar.warn(context, '视频文件不可用：$file');
        return;
      }
    }
    var chapters = await loadPlaybackEpisodes(
      ref.read(bangumiRepositoryProvider),
      subject.id,
      isCurrent: () => mounted && _dropActive(subject.id),
    );
    if (!mounted || !_dropActive(subject.id)) return;
    var directories = PlaybackDownloadDirectories(
      await ref.read(bmfRepositoryProvider).readAll(),
    );
    if (!mounted || !_dropActive(subject.id)) return;
    var result = await linkDroppedVideos(
      subject: subject.id,
      files: files,
      episodes: chapters.map(episodeMarkChapter),
      storage: ref.read(playbackEpisodeLinksProvider),
      directories: directories,
      confirmReassign: (owner, videos) async {
        if (!mounted || !_dropActive(subject.id)) return false;
        return confirmDirectoryReassignment(context, owner, videos);
      },
    );
    var matched = result.matched;
    for (var file in result.pending) {
      if (!mounted || !_dropActive(subject.id)) return;
      var saved = await showSubjectFileEpisodes(
        context,
        subject: subject.id,
        filePath: file,
        fromDrop: true,
      );
      if (saved == null) break;
      if (saved) matched++;
    }
    if (matched > 0 && mounted && _dropActive(subject.id)) {
      unawaited(BtInfobar.success(context, '已关联 $matched 个视频'));
    }
  }

  Future<void> _setDroppedDirectory(
    BangumiSubject subject,
    String directory,
  ) async {
    var repo = ref.read(bmfRepositoryProvider);
    var previous = (await repo.read(subject.id))?.download;
    if (!mounted || !_dropActive(subject.id)) return;
    if (previous != null &&
        previous.isNotEmpty &&
        PlaybackItem.pathKey(previous) != PlaybackItem.pathKey(directory)) {
      var confirmed = await showConfirmAction(
        context,
        title: '更换下载目录',
        content: '将下载目录从\n$previous\n更换为\n$directory\n原目录中的文件会保留。',
        confirmText: '更换目录',
      );
      if (!confirmed || !mounted || !_dropActive(subject.id)) return;
    }
    var saved = await setSubjectDownloadDirectory(
      context,
      repo,
      AppBmfModel(
        subject: subject.id,
        title: subject.nameCn.isEmpty ? subject.name : subject.nameCn,
        airDate: subject.date,
      ),
      directory,
    );
    if (saved && mounted && _dropActive(subject.id)) {
      unawaited(BtInfobar.success(context, '已设置下载目录，目录中的视频将自动匹配剧集'));
    }
  }
}

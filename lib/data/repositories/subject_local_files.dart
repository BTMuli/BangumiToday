// Dart imports:
import 'dart:io';

// Package imports:
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/errors/playback_unavailable.dart';
import '../../core/logging/log_tool.dart';
import '../../core/services/bt_engine/protocol.dart';
import '../../core/services/bt_lan/smb_download_progress.dart';
import '../../core/services/file_service.dart';
import '../../core/utils/playback_paths.dart';
import '../../domain/repositories/playback_episode_links.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_item.dart';
import '../../store/bt_dir_download_state.dart';
import 'playback_library_impl.dart';

/// 只有扫描下载目录得到的相对路径可用于任务状态查询和文件删除。
class SubjectLocalFile {
  const SubjectLocalFile.inDirectory(String file, this.size)
    : relativePath = file,
      externalLink = null;

  const SubjectLocalFile.linked(PlaybackEpisodeLink link, this.size)
    : externalLink = link,
      relativePath = null;

  final String? relativePath;
  final PlaybackEpisodeLink? externalLink;
  final int? size;

  String get label => relativePath ?? externalLink!.filePath;
  bool get unavailable => externalLink != null && size == null;
}

/// One directory/task snapshot shared by the file list and playback actions.
class SubjectLocalFiles {
  const SubjectLocalFiles({
    this.directory,
    this.files = const [],
    this.sizes = const {},
    this.downloadState,
    this.stateUnknown = false,
    this.hasSmbProgress = false,
    this.playable = const [],
  });

  final String? directory;
  final List<String> files;
  final Map<String, int> sizes;
  final BtDirDownloadState? downloadState;
  final bool stateUnknown;
  final bool hasSmbProgress;
  final List<PlaybackItem> playable;

  /// 播放候选还包含最近播放记录，只有明确关联的目录外视频进入本地文件列表。
  List<SubjectLocalFile> entriesFor(
    int subject,
    Iterable<PlaybackEpisodeLink> links,
  ) {
    var root = directory == null ? null : PlaybackItem.pathKey(directory!);
    var external = <String, PlaybackEpisodeLink>{};
    for (var link in links) {
      if (link.subject != subject || link.excluded) continue;
      if (root != null && path.isWithin(root, link.key)) continue;
      external[link.key] = link;
    }
    var ready = {
      for (var item in playable)
        if (item.subject == subject && external.containsKey(item.key))
          item.key: item.sizeBytes,
    };
    var outside = external.values.toList()
      ..sort((a, b) => PlaybackPaths.naturalCompare(a.filePath, b.filePath));
    return [
      for (var file in files) SubjectLocalFile.inDirectory(file, sizes[file]),
      for (var link in outside) SubjectLocalFile.linked(link, ready[link.key]),
    ];
  }
}

Future<SubjectLocalFiles> loadSubjectLocalFiles({
  required int subject,
  required String? directory,
  required Iterable<String> extraFiles,
  required List<BtTaskSnapshot> tasks,
  required Future<BtTaskFilesResult> Function(String id, int offset) taskFiles,
  required PlaybackEpisodeLinks links,
}) async {
  var files = directory == null
      ? <String>[]
      : await BTFileTool().getFileNames(directory, recursive: true);
  var sidecars = files.where(isSmbProgressArtifact).toList();
  files.removeWhere(isSmbProgressArtifact);
  files.sort(PlaybackPaths.naturalCompare);
  var sizes = <String, int>{};
  for (var file in files) {
    var stat = await FileStat.stat(
      PlaybackPaths.resolveTaskPath(directory!, file),
    );
    if (stat.type == FileSystemEntityType.file) sizes[file] = stat.size;
  }
  var pages = <(String, int), Future<BtTaskFilesResult>>{};
  Future<BtTaskFilesResult> readPage(String id, int offset) async {
    try {
      return await (pages[(id, offset)] ??= taskFiles(id, offset));
    } catch (_) {
      throw const PlaybackUnavailable('下载文件状态尚未就绪');
    }
  }

  var details = <String, List<BtTaskFileDetail>>{};
  for (var task in tasks) {
    try {
      var entries = <BtTaskFileDetail>[];
      var offset = 0;
      while (true) {
        var page = await readPage(task.id, offset);
        entries.addAll(page.files);
        if (!page.truncated) break;
        var next = page.nextOffset;
        if (next == null || next <= offset) {
          throw const PlaybackUnavailable('下载文件列表分页尚未就绪');
        }
        offset = next;
      }
      details[task.id] = entries;
    } on PlaybackUnavailable {
      BTLogTool.warn('刷新详情页文件下载状态失败');
    }
  }
  var local = directory == null
      ? null
      : computeDirDownloadState(
          dir: directory,
          tasks: tasks,
          fileDetailsByTaskId: details,
          dirFileNames: files,
        );
  var verifiedSizes = <String, int>{};
  if (local != null) {
    for (var file in files) {
      var state = local.stateFor(file);
      var size = sizes[file];
      if (state?.isComplete == true &&
          size != null &&
          state?.fileSize == size) {
        verifiedSizes[file] = size;
      }
    }
  }
  var remote = directory == null || sidecars.isEmpty
      ? <String, BtFileDownloadState>{}
      : await readSmbProgress(
          directory,
          sidecars,
          verifiedSizes: verifiedSizes,
        );
  var library = PlaybackLibraryImpl(
    tasks: () => tasks,
    taskFiles: readPage,
    links: links,
    episodes: (_) async => [],
  );
  var playable = await library.discoverFiles(
    [
      for (var file in files) PlaybackPaths.resolveTaskPath(directory!, file),
      ...extraFiles,
    ],
    subject: subject,
    taskFiles: details,
    remoteRoot: directory,
    remoteProgress: {
      if (directory != null)
        for (var entry in remote.entries)
          PlaybackItem.pathKey(path.join(directory, entry.key)).toLowerCase():
              entry.value,
    },
  );
  var root = directory == null ? null : PlaybackItem.pathKey(directory);
  return SubjectLocalFiles(
    directory: directory,
    files: files,
    sizes: sizes,
    downloadState: local == null
        ? null
        : withSmbProgress(local, remote, files, verifiedSizes: verifiedSizes),
    hasSmbProgress: sidecars.isNotEmpty,
    stateUnknown: tasks.any(
      (task) =>
          root != null &&
          !details.containsKey(task.id) &&
          (PlaybackItem.pathKey(task.savePath) == root ||
              path.isWithin(root, PlaybackItem.pathKey(task.savePath)) ||
              path.isWithin(PlaybackItem.pathKey(task.savePath), root)),
    ),
    playable: playable,
  );
}

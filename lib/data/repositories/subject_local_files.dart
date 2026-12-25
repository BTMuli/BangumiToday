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
import '../../models/playback/playback_item.dart';
import '../../store/bt_dir_download_state.dart';
import 'playback_library_impl.dart';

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

// Dart imports:
import 'dart:io';

// Project imports:
import '../errors/playback_unavailable.dart';
import '../logging/log_tool.dart';
import '../utils/playback_paths.dart';
import 'bt_engine/protocol.dart';

enum DownloadCompletionAction {
  subject('查看条目'),
  directory('打开目录'),
  play('直接播放');

  const DownloadCompletionAction(this.label);
  final String label;
}

/// 第一项也是点击通知正文时执行的操作。
Future<List<DownloadCompletionAction>> downloadCompletionActions({
  required String savePath,
  required bool hasSubject,
  required Future<String> Function() findVideo,
}) async {
  var actions = [if (hasSubject) DownloadCompletionAction.subject];
  if (savePath.isEmpty || !await Directory(savePath).exists()) return actions;
  if (!hasSubject) actions.add(DownloadCompletionAction.directory);
  try {
    await findVideo();
    actions.add(DownloadCompletionAction.play);
  } on PlaybackUnavailable {
    // 非视频任务或文件已移除，保留条目或目录入口。
  } catch (error) {
    BTLogTool.warn('读取下载完成通知的视频信息失败：$error');
  }
  return actions;
}

/// 从指定任务中选择首个已完成且仍在磁盘上的视频，不扫描其他下载任务。
Future<String> firstCompletedDownloadVideo({
  required BtTaskSnapshot task,
  required Future<BtTaskFilesResult> Function(int offset) readFiles,
}) async {
  if (task.state == 'checking') {
    throw const PlaybackUnavailable('下载任务正在校验，请稍后播放');
  }
  var files = <BtTaskFileDetail>[];
  var offset = 0;
  while (true) {
    var page = await readFiles(offset);
    files.addAll(
      page.files.where(
        (file) =>
            !file.isPadding &&
            !file.isSkipped &&
            file.size > 0 &&
            file.completedBytes >= file.size &&
            PlaybackPaths.isVideo(file.path),
      ),
    );
    if (!page.truncated) break;
    var next = page.nextOffset;
    if (next == null || next <= offset) {
      throw const PlaybackUnavailable('下载文件列表尚未就绪');
    }
    offset = next;
  }
  files.sort((a, b) => PlaybackPaths.episodeCompare(a.path, b.path));
  for (var file in files) {
    var filePath = PlaybackPaths.resolveTaskPath(task.savePath, file.path);
    var stat = await File(filePath).stat();
    if (stat.type == FileSystemEntityType.file && stat.size >= file.size) {
      return filePath;
    }
  }
  throw const PlaybackUnavailable('该下载任务没有可播放的已完成视频');
}

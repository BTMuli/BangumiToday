// Dart imports:
import 'dart:io';

// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/services/bt_engine/protocol.dart';
import 'package:bangumi_today/core/services/download_playback.dart';

void main() {
  late Directory dir;
  late BtTaskSnapshot task;

  setUp(() async {
    var root = await Directory('temp').create();
    dir = await root.createTemp('download-completion-');
    addTearDown(() => dir.delete(recursive: true));
    task = BtTaskSnapshot.fromJson({
      'id': 'task',
      'state': 'completed',
      'sourceKind': 'torrent',
      'manual': false,
      'uploadEnabled': false,
      'savePath': dir.absolute.path,
      'displayName': '标题.mkv',
      'downloadMilliseconds': 0,
      'checkingProgress': 0,
    });
  });

  Future<File> write(String name, int size) =>
      File(path.join(dir.path, name)).writeAsBytes(List.filled(size, 0));

  Future<List<DownloadCompletionAction>> actions(
    List<BtTaskFileDetail> files, {
    bool hasSubject = false,
  }) => downloadCompletionActions(
    savePath: task.savePath,
    hasSubject: hasSubject,
    findVideo: () => firstCompletedDownloadVideo(
      task: task,
      readFiles: (offset) async => BtTaskFilesResult(
        files: [files[offset]],
        truncated: offset + 1 < files.length,
        totalFiles: files.length,
        offset: offset,
        totalContentFiles: files.where((file) => !file.isPadding).length,
        nextOffset: offset + 1 < files.length ? offset + 1 : null,
      ),
    ),
  );

  const subtitle = BtTaskFileDetail(path: '01.ass', size: 4, completedBytes: 4);
  const video = BtTaskFileDetail(path: '01.MKV', size: 4, completedBytes: 4);

  test('按任务文件而非标题或目录内的其他视频决定是否显示播放', () async {
    await write(subtitle.path, 4);
    await write(video.path, 4);
    expect(await actions([subtitle]), [DownloadCompletionAction.directory]);
    expect(await actions([subtitle], hasSubject: true), [
      DownloadCompletionAction.subject,
    ]);
    expect(await actions([subtitle, video]), [
      DownloadCompletionAction.directory,
      DownloadCompletionAction.play,
    ]);
    expect(await actions([subtitle, video], hasSubject: true), [
      DownloadCompletionAction.subject,
      DownloadCompletionAction.play,
    ]);
  });

  test('跳过、填充、未完成、空文件和磁盘缺失或截断的视频均不可播放', () async {
    await write('skip.mp4', 4);
    await write('pad.mp4', 4);
    await write('partial.mp4', 4);
    await write('empty.mp4', 0);
    await write(video.path, 3);
    expect(
      await actions(const [
        BtTaskFileDetail(
          path: 'skip.mp4',
          size: 4,
          completedBytes: 4,
          priority: 0,
        ),
        BtTaskFileDetail(
          path: 'pad.mp4',
          size: 4,
          completedBytes: 4,
          paddingFile: true,
        ),
        BtTaskFileDetail(path: 'partial.mp4', size: 4, completedBytes: 3),
        BtTaskFileDetail(path: 'empty.mp4', size: 0, completedBytes: 0),
        BtTaskFileDetail(path: 'missing.mp4', size: 4, completedBytes: 4),
        video,
      ]),
      [DownloadCompletionAction.directory],
    );
  });

  test('引擎无法读取清单时仍提供可用入口', () async {
    expect(
      await downloadCompletionActions(
        savePath: task.savePath,
        hasSubject: true,
        findVideo: () async =>
            throw const BtEngineClientException('unavailable'),
      ),
      [DownloadCompletionAction.subject],
    );
  });

  test('目录已移除时不显示打开目录和播放', () async {
    var queried = false;
    for (var linked in [true, false]) {
      expect(
        await downloadCompletionActions(
          savePath: path.join(dir.path, 'missing'),
          hasSubject: linked,
          findVideo: () async {
            queried = true;
            return video.path;
          },
        ),
        [if (linked) DownloadCompletionAction.subject],
      );
    }
    expect(queried, isFalse);
  });
}

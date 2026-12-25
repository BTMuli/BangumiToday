// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/errors/playback_unavailable.dart';
import 'package:bangumi_today/core/services/bt_engine/protocol.dart';
import 'package:bangumi_today/core/services/bt_lan/smb_download_progress.dart';
import 'package:bangumi_today/data/repositories/playback_library_impl.dart';
import 'package:bangumi_today/data/repositories/subject_local_files.dart';
import 'package:bangumi_today/domain/repositories/playback_episode_links.dart';
import 'package:bangumi_today/models/playback/playback_episode_link.dart';
import 'package:bangumi_today/store/bt_dir_download_state.dart';

class _Links extends Fake implements PlaybackEpisodeLinks {
  @override
  Future<Map<String, PlaybackEpisodeLink>> readAll() async => {};
}

BtTaskSnapshot _task(String directory, String state) =>
    BtTaskSnapshot.fromJson({
      'id': 'my-task',
      'state': state,
      'sourceKind': 'torrent',
      'manual': true,
      'uploadEnabled': false,
      'savePath': directory,
      'totalBytes': 332,
      'downloadedBytes': 157,
      'downloadMilliseconds': 0,
      'checkingProgress': 0,
    });

void main() {
  test(
    'SMB writer and reader share precise bytes, then clear on completion',
    () async {
      var dir = await Directory.systemTemp.createTemp('bt-smb-progress-');
      addTearDown(() => dir.delete(recursive: true));
      var nested = await Directory(path.join(dir.path, 'Season')).create();
      await File(
        path.join(nested.path, 'Episode 10.mp4'),
      ).writeAsBytes(List.filled(332, 0));
      var engineAvailable = true;
      var publisher = SmbProgressPublisher(
        roots: () async => [dir.path],
        writerId: () async => 'local-app',
        taskFiles: (id, offset) async {
          if (!engineAvailable) throw StateError('completed handle removed');
          return const BtTaskFilesResult(
            files: [
              BtTaskFileDetail(
                path: 'Season/Episode 10.mp4',
                size: 332,
                completedBytes: 157,
              ),
              BtTaskFileDetail(
                path: '../evil.mp4',
                size: 10,
                completedBytes: 3,
              ),
            ],
            truncated: false,
            totalFiles: 2,
            offset: 0,
            totalContentFiles: 2,
          );
        },
      );

      Future<List<String>> sidecars() async => (await nested
          .list(followLinks: false)
          .where((file) => isSmbProgressArtifact(file.path))
          .map((file) => path.relative(file.path, from: dir.path))
          .toList());

      await publisher.publish([_task(dir.path, 'downloading')]);
      var markers = await sidecars();
      expect(markers, hasLength(1));
      var raw = await File(path.join(dir.path, markers.single)).readAsString();
      expect(raw, isNot(contains(dir.path)));
      expect(raw, isNot(contains('evil')));
      var visible = path.join('Season', 'Episode 10.mp4');
      var states = await readSmbProgress(dir.path, markers);
      var combined = withSmbProgress(
        const BtDirDownloadState(
          byName: {},
          activeTaskCount: 0,
          incompleteFileCount: 0,
        ),
        states,
        [visible],
      );
      expect(combined.stateFor(visible)?.progress, closeTo(157 / 332, 0.0001));
      expect(combined.incompleteFileCount, 1);
      expect(remoteFileIncomplete(states, visible), isTrue);
      Future<SubjectLocalFiles> readViewer() => loadSubjectLocalFiles(
        subject: 1,
        directory: dir.path,
        extraFiles: [path.join(dir.path, visible)],
        tasks: [],
        taskFiles: (_, _) async => throw StateError('viewer has no local task'),
        links: _Links(),
      );
      var viewer = await readViewer();
      expect(viewer.files, [visible]);
      expect(viewer.playable, isEmpty);
      expect(
        viewer.downloadState?.stateFor(visible)?.progress,
        closeTo(157 / 332, 0.0001),
      );

      await publisher.publish([_task(dir.path, 'paused')]);
      expect(await sidecars(), markers);
      states = await readSmbProgress(dir.path, markers);
      expect(
        withSmbProgress(combined, states, [
          visible,
        ]).stateFor(visible)?.isIncomplete,
        isTrue,
      );
      var expired = DateTime.now().add(smbProgressFreshness * 2);
      var stale = await readSmbProgress(dir.path, markers, now: expired);
      var expiredState = stale.values.single;
      expect(expiredState.statusLabel, '远端进度未知');
      expect(expiredState.progress, isNull);
      expect(remoteFileIncomplete(stale, visible), isTrue);

      engineAvailable = false;
      await publisher.publish([_task(dir.path, 'completed')]);
      expect(await sidecars(), isEmpty);
      expect((await readViewer()).playable, hasLength(1));
      expect(
        await File(path.join(nested.path, 'Episode 10.mp4')).length(),
        332,
      );
    },
  );

  test(
    'sidecars cannot mark an arbitrary path or claim remote completion',
    () async {
      var dir = await Directory.systemTemp.createTemp('bt-smb-progress-wire-');
      addTearDown(() => dir.delete(recursive: true));
      var name = '.bangumi-today-progress-${'a' * 32}.json';
      await File(path.join(dir.path, name)).writeAsString(
        jsonEncode({
          'version': 1,
          'updated': DateTime.now().millisecondsSinceEpoch,
          'files': [
            ['../escape.mp4', 1, 2, 'downloading'],
            ['ok.mp4', 4, 4, 'checking'],
            ['forged.mp4', 4, 4, 'completed'],
          ],
        }),
      );
      var states = await readSmbProgress(dir.path, [name]);
      expect(states.keys, ['ok.mp4']);
      expect(states.values.single.isIncomplete, isTrue);
    },
  );

  test('上级任务的核验结果清理旧远端记录并恢复播放', () async {
    var dir = await Directory.systemTemp.createTemp('bt-smb-verified-');
    addTearDown(() => dir.delete(recursive: true));
    var nested = await Directory(
      path.join(dir.path, 'Pack', 'TV'),
    ).create(recursive: true);
    var video = await File(
      path.join(nested.path, 'Episode 08.mp4'),
    ).writeAsBytes(List.filled(332, 0));
    var marker = File(
      path.join(nested.path, '.bangumi-today-progress-${'b' * 32}.json'),
    );
    Future<void> writeMarker(
      DateTime updated, {
      int total = 332,
      bool mixed = false,
    }) async {
      await marker.writeAsString(
        jsonEncode({
          'version': 1,
          'updated': updated.millisecondsSinceEpoch,
          'files': [
            ['Episode 08.mp4', 157, total, 'downloading'],
            if (mixed) ['Other.mp4', 0, 332, 'skipped'],
          ],
        }),
      );
    }

    var stale = DateTime.now().subtract(smbProgressFreshness * 2);
    var currentTask = _task(dir.path, 'completed');
    var detail = BtTaskFileDetail(
      path: path.join('Pack', 'TV', 'Episode 08.mp4'),
      size: 332,
      completedBytes: 332,
    );
    Future<BtTaskFilesResult> taskFiles(String id, int offset) async =>
        BtTaskFilesResult(
          files: [detail],
          truncated: false,
          totalFiles: 1,
          offset: offset,
          totalContentFiles: 1,
        );
    var library = PlaybackLibraryImpl(
      tasks: () => [currentTask],
      taskFiles: taskFiles,
      links: _Links(),
      episodes: (_) async => [],
    );
    Future<SubjectLocalFiles> viewer() => loadSubjectLocalFiles(
      subject: 1,
      directory: nested.path,
      extraFiles: [],
      tasks: [currentTask],
      taskFiles: taskFiles,
      links: _Links(),
    );

    await writeMarker(stale);
    await library.ensureReady(video.path);
    expect((await library.discover(nested.path)).single.filePath, video.path);
    var result = await viewer();
    expect(
      result.downloadState?.stateFor('Episode 08.mp4')?.isComplete,
      isTrue,
    );
    expect(result.downloadState?.incompleteFileCount, 0);
    expect(result.playable, hasLength(1));
    expect(await marker.exists(), isFalse);

    // Fresh reports, mismatched sizes and unverified files remain blocked.
    await writeMarker(DateTime.now());
    await expectLater(
      library.ensureReady(video.path),
      throwsA(isA<PlaybackUnavailable>()),
    );
    expect((await viewer()).playable, isEmpty);
    expect(await marker.exists(), isTrue);

    await writeMarker(stale, total: 333);
    expect((await viewer()).playable, isEmpty);
    expect((await viewer()).downloadState?.incompleteFileCount, 1);
    expect(await marker.exists(), isTrue);

    await writeMarker(stale, mixed: true);
    var mixed = await viewer();
    expect(mixed.playable, hasLength(1));
    expect(await marker.exists(), isTrue);
    var unverified = PlaybackLibraryImpl(
      tasks: () => [],
      taskFiles: taskFiles,
      links: _Links(),
      episodes: (_) async => [],
    );
    await expectLater(
      unverified.ensureReady(video.path),
      throwsA(isA<PlaybackUnavailable>()),
    );
  });

  test('完成任务发布时清理不同写入者的过期进度记录', () async {
    var dir = await Directory.systemTemp.createTemp('bt-smb-reconcile-');
    addTearDown(() => dir.delete(recursive: true));
    await File(
      path.join(dir.path, 'Episode 08.mp4'),
    ).writeAsBytes(List.filled(332, 0));
    var marker = File(
      path.join(dir.path, '.bangumi-today-progress-${'c' * 32}.json'),
    );
    await marker.writeAsString(
      jsonEncode({
        'version': 1,
        'updated': DateTime.now()
            .subtract(smbProgressFreshness * 2)
            .millisecondsSinceEpoch,
        'files': [
          ['Episode 08.mp4', 157, 332, 'downloading'],
        ],
      }),
    );
    var publisher = SmbProgressPublisher(
      roots: () async => [dir.path],
      writerId: () async => 'new-writer',
      taskFiles: (_, _) async => const BtTaskFilesResult(
        files: [
          BtTaskFileDetail(
            path: 'Episode 08.mp4',
            size: 332,
            completedBytes: 332,
          ),
        ],
        truncated: false,
        totalFiles: 1,
        offset: 0,
        totalContentFiles: 1,
      ),
    );
    await publisher.publish([_task(dir.path, 'completed')]);
    expect(await marker.exists(), isFalse);
  });

  test('发布进行中收到完成事件时不会丢弃清理', () async {
    var dir = await Directory.systemTemp.createTemp('bt-smb-pending-');
    addTearDown(() => dir.delete(recursive: true));
    var started = Completer<void>();
    var release = Completer<void>();
    var calls = 0;
    var publisher = SmbProgressPublisher(
      roots: () async => [dir.path],
      writerId: () async => 'local-app',
      taskFiles: (_, _) async {
        calls++;
        if (calls == 1) {
          started.complete();
          await release.future;
        }
        return BtTaskFilesResult(
          files: [
            BtTaskFileDetail(
              path: 'Episode.mp4',
              size: 332,
              completedBytes: calls == 1 ? 157 : 332,
            ),
          ],
          truncated: false,
          totalFiles: 1,
          offset: 0,
          totalContentFiles: 1,
        );
      },
    );
    var publishing = publisher.publish([_task(dir.path, 'downloading')]);
    await started.future;
    await publisher.publish([_task(dir.path, 'completed')]);
    release.complete();
    await publishing;
    expect(calls, 2);
    expect(
      await dir
          .list()
          .where((file) => isSmbProgressArtifact(file.path))
          .toList(),
      isEmpty,
    );
  });

  test('关闭共享后任务完成仍清理本机旧记录', () async {
    var dir = await Directory.systemTemp.createTemp('bt-smb-disabled-');
    addTearDown(() => dir.delete(recursive: true));
    var enabled = true;
    var complete = false;
    var publisher = SmbProgressPublisher(
      roots: () async => enabled ? [dir.path] : [],
      cleanupRoots: () async => [dir.path],
      writerId: () async => 'local-app',
      taskFiles: (_, _) async => BtTaskFilesResult(
        files: [
          BtTaskFileDetail(
            path: 'Episode.mp4',
            size: 332,
            completedBytes: complete ? 332 : 157,
          ),
        ],
        truncated: false,
        totalFiles: 1,
        offset: 0,
        totalContentFiles: 1,
      ),
    );
    await publisher.publish([_task(dir.path, 'downloading')]);
    expect(
      await dir
          .list()
          .where((file) => isSmbProgressArtifact(file.path))
          .toList(),
      hasLength(1),
    );
    enabled = false;
    complete = true;
    await publisher.publish([_task(dir.path, 'completed')]);
    expect(
      await dir
          .list()
          .where((file) => isSmbProgressArtifact(file.path))
          .toList(),
      isEmpty,
    );
    complete = false;
    await publisher.publish([_task(dir.path, 'downloading')]);
    expect(
      await dir
          .list()
          .where((file) => isSmbProgressArtifact(file.path))
          .toList(),
      isEmpty,
    );
  });
}

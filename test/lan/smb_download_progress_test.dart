// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/services/bt_engine/protocol.dart';
import 'package:bangumi_today/core/services/bt_lan/smb_download_progress.dart';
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
}

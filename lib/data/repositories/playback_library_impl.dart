// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/errors/playback_unavailable.dart';
import '../../core/services/bt_engine/protocol.dart';
import '../../core/services/bt_lan/smb_download_progress.dart';
import '../../core/utils/episode_num_extractor.dart';
import '../../core/utils/playback_episode_files.dart';
import '../../core/utils/playback_paths.dart';
import '../../domain/repositories/episode_mark_gateway.dart';
import '../../domain/repositories/playback_episode_links.dart';
import '../../domain/repositories/playback_library.dart';
import '../../models/playback/playback_item.dart';
import '../../store/bt_dir_download_state.dart';

/// 基于下载引擎任务快照的本地资源实现。
///
/// 不把预分配的磁盘空间当作已下载数据：文件必须存在、非空，
/// 且在有对应任务时匹配的文件已完成下载和校验。
class PlaybackLibraryImpl implements PlaybackLibrary {
  PlaybackLibraryImpl({
    required this.tasks,
    required this.taskFiles,
    required this.links,
    required this.episodes,
    this.knownEpisodes,
  });

  final PlaybackEpisodeLinks links;
  final Future<List<EpisodeMarkEpisode>> Function(int subject) episodes;
  final List<EpisodeMarkEpisode>? Function(int subject)? knownEpisodes;

  final _chapterLists = <int, Future<List<EpisodeMarkEpisode>>>{};

  Future<List<EpisodeMarkEpisode>> _chapters(int subject) async {
    // The playlist's complete progress snapshot already includes chapter
    // metadata. Prefer it, including updates from an explicit progress refresh.
    var known = knownEpisodes?.call(subject);
    if (known != null) return known;
    var pending = _chapterLists.putIfAbsent(
      subject,
      () => Future<List<EpisodeMarkEpisode>>.sync(() => episodes(subject)),
    );
    try {
      return await pending;
    } catch (_) {
      // Retry failures without evicting a newer load after a directory refresh.
      if (identical(_chapterLists[subject], pending)) {
        unawaited(_chapterLists.remove(subject));
      }
      rethrow;
    }
  }

  @override
  Future<Map<String, List<double>?>> subtitleEpisodeNumbers(
    List<PlaybackItem> items,
  ) async {
    var manual = await links.readAll();
    var rules = await links.readRules();
    var groups = <int, List<PlaybackItem>>{};
    for (var item in items) {
      var subject = item.subject ?? manual[item.key]?.subject;
      if (subject != null) groups.putIfAbsent(subject, () => []).add(item);
    }
    var result = <String, List<double>?>{};
    for (var entry in groups.entries) {
      var chapters = await _chapters(entry.key);
      for (var item in entry.value) {
        var match = resolvePlaybackEpisodeFile(
          subject: entry.key,
          file: item.filePath,
          episodes: chapters,
          manualLink: manual[item.key],
          rules: rules,
        );
        var chapter = match.chapter;
        if (chapter == null && match.allowsFilenameFallback) continue;
        // Integer specials must not collide with normal episode numbers.
        var withinSubject = chapter?.withinSubject;
        result[item.key] =
            chapter != null &&
                (chapter.type == 0 ||
                    (chapter.type == 1 &&
                        chapter.sort != chapter.sort.truncateToDouble()))
            ? {
                chapter.sort,
                if (chapter.type == 0 &&
                    withinSubject != null &&
                    withinSubject.isFinite &&
                    withinSubject > 0)
                  withinSubject,
              }.toList()
            : null;
      }
    }
    return result;
  }

  @override
  Future<void> prepareNextEpisode(
    List<PlaybackItem> items,
    int currentIndex,
  ) async {
    if (currentIndex < 0 || currentIndex >= items.length) return;
    var subject = items[currentIndex].subject;
    if (subject == null) return;
    await _chapters(subject);
  }

  @override
  Future<int?> nextEpisodeIndex(
    List<PlaybackItem> items,
    int currentIndex,
  ) async {
    if (currentIndex < 0 || currentIndex >= items.length) return null;
    var current = items[currentIndex];
    var subject = current.subject;
    var manual = await links.readAll();
    var rules = await links.readRules();
    var link = manual[current.key];
    if (link != null && (link.subject != subject || link.excluded)) return null;
    if (link == null &&
        !rules.any(
          (rule) => rule.subject == subject && rule.appliesTo(current.filePath),
        )) {
      var evidence =
          extractPlaybackSpecialNumber(current.filePath) ??
          extractEpisodeNumber(current.filePath);
      if (evidence.kind != EpisodeNumberKind.single &&
          evidence.kind != EpisodeNumberKind.unknown) {
        return null;
      }
    }
    var chapters = subject == null
        ? const <EpisodeMarkEpisode>[]
        : await _chapters(subject);
    return nextPlaybackEpisodeIndex(
      items: items,
      currentIndex: currentIndex,
      episodes: chapters,
      manualLinks: await links.readAll(),
      rules: await links.readRules(),
    );
  }

  /// 当前引擎任务快照读取器。
  final List<BtTaskSnapshot> Function() tasks;

  /// 任务文件详情分页读取器。
  final Future<BtTaskFilesResult> Function(String id, int offset) taskFiles;

  Future<List<BtTaskFileDetail>> _allFiles(String id) async {
    var result = <BtTaskFileDetail>[];
    var offset = 0;
    while (true) {
      var page = await taskFiles(id, offset);
      result.addAll(page.files);
      if (!page.truncated) return result;
      var next = page.nextOffset;
      if (next == null || next <= offset) {
        throw const PlaybackUnavailable('下载文件列表尚未就绪');
      }
      offset = next;
    }
  }

  Future<Map<String, BtFileDownloadState>> _remoteProgress(
    String parent,
  ) async {
    if (!await Directory(parent).exists()) return {};
    var markers = await Directory(parent)
        .list(followLinks: false)
        .where((file) => file is File && isSmbProgressArtifact(file.path))
        .map((file) => path.basename(file.path))
        .take(256)
        .toList();
    return readSmbProgress(parent, markers);
  }

  @override
  Future<void> ensureReady(String filePath) async {
    var parent = path.dirname(path.absolute(filePath));
    var states = await _remoteProgress(parent);
    await _ensureReady(
      filePath,
      {},
      remote: states[path.basename(filePath).toLowerCase()],
    );
  }

  Future<int> _ensureReady(
    String filePath,
    Map<String, List<BtTaskFileDetail>> cachedFiles, {
    BtFileDownloadState? remote,
  }) async {
    if (!PlaybackPaths.isVideo(filePath)) {
      throw const PlaybackUnavailable('请选择支持的视频文件');
    }
    var file = File(filePath);
    if (!await file.exists()) {
      throw const PlaybackUnavailable('视频文件不存在，请刷新下载目录');
    }
    var length = await file.length();
    if (length <= 0) {
      throw const PlaybackUnavailable('视频文件尚未下载完成');
    }
    var key = PlaybackItem.pathKey(filePath);
    var locallyVerified = false;
    for (var task in List<BtTaskSnapshot>.of(tasks())) {
      // 已完成的手动种子任务只保留历史，重启后没有可查询文件的 handle。
      // 它们不再跟踪磁盘文件；HTTP 任务仍保留文件信息，需要继续校验。
      var archived =
          task.manual && task.state == 'completed' && task.sourceKind != 'http';
      if (archived && remote?.isStaleRemote != true) continue;
      var root = PlaybackItem.pathKey(task.savePath);
      if (!path.isWithin(root, key)) continue;
      List<BtTaskFileDetail> files;
      try {
        files = cachedFiles[task.id] ??= await _allFiles(task.id);
      } catch (_) {
        if (archived) continue;
        rethrow;
      }
      if (files.isEmpty) {
        if (archived) continue;
        throw const PlaybackUnavailable('等待下载任务的文件信息');
      }
      for (var entry in files) {
        if (entry.path.isEmpty) continue;
        var resolved = PlaybackPaths.resolveTaskPath(task.savePath, entry.path);
        if (PlaybackItem.pathKey(resolved) != key) continue;
        if (entry.isPadding ||
            task.state == 'checking' ||
            entry.isSkipped ||
            entry.size <= 0 ||
            length < entry.size ||
            entry.completedBytes < entry.size) {
          throw const PlaybackUnavailable('视频文件尚未完成下载或校验');
        }
        if (length == entry.size && entry.size == remote?.fileSize) {
          locallyVerified = true;
        }
      }
    }
    if (remote?.isIncomplete == true &&
        !(remote!.isStaleRemote && locallyVerified)) {
      throw const PlaybackUnavailable('远端下载文件尚未确认完成');
    }
    return length;
  }

  @override
  Future<List<PlaybackItem>> discover(String dir, {int? subject}) async {
    var directory = Directory(dir);
    if (!await directory.exists()) return [];
    var files = await directory
        .list(recursive: true, followLinks: false)
        .where((entity) => entity is File)
        .map((entity) => entity.path)
        .toList();
    return discoverFiles(files, subject: subject);
  }

  /// Reuse a directory listing and task details already loaded by the caller.
  Future<List<PlaybackItem>> discoverFiles(
    Iterable<String> files, {
    int? subject,
    Map<String, List<BtTaskFileDetail>> taskFiles = const {},
    Map<String, BtFileDownloadState>? remoteProgress,
    String? remoteRoot,
  }) async {
    _chapterLists.clear();
    var linked = await links.readAll();
    var items = <PlaybackItem>[];
    var cachedFiles = Map<String, List<BtTaskFileDetail>>.of(taskFiles);
    var seen = <String>{};
    var remoteByParent = <String, Map<String, BtFileDownloadState>>{};
    for (var file in files) {
      if (!PlaybackPaths.isVideo(file) ||
          !seen.add(PlaybackItem.pathKey(file))) {
        continue;
      }
      try {
        var parent = path.dirname(path.absolute(file));
        var inKnownDirectory =
            remoteProgress != null &&
            remoteRoot != null &&
            path.isWithin(path.absolute(remoteRoot), path.absolute(file));
        var remote = !inKnownDirectory
            ? (remoteByParent[parent] ??= await _remoteProgress(parent))[path
                  .basename(file)
                  .toLowerCase()]
            : remoteProgress[PlaybackItem.pathKey(file).toLowerCase()];
        var size = await _ensureReady(file, cachedFiles, remote: remote);
        items.add(
          PlaybackItem(
            filePath: path.absolute(file),
            title: path.basename(file),
            subject: linked[PlaybackItem.pathKey(file)]?.subject ?? subject,
            sizeBytes: size,
          ),
        );
      } on PlaybackUnavailable {
        // Pending downloads are omitted until a subsequent refresh.
      }
    }
    items.sort((a, b) => PlaybackPaths.episodeCompare(a.filePath, b.filePath));
    return items;
  }
}

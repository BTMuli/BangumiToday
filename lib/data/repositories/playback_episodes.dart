// Project imports:
import '../../core/utils/playback_episode_files.dart';
import '../../domain/repositories/bangumi_repository.dart';
import '../../domain/repositories/episode_mark_gateway.dart';
import '../../domain/repositories/playback_episode_links.dart';
import '../../models/bangumi/bangumi_model.dart';
import '../../models/database/app_bmf_model.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_item.dart';
import 'playback_subjects_impl.dart';

/// Unlike a directory scan, an explicit drop must survive outside the download
/// root. Persist only new matches and return unresolved files in drop order.
Future<({int matched, List<String> pending})> linkDroppedVideos({
  required int subject,
  required Iterable<String> files,
  required Iterable<EpisodeMarkEpisode> episodes,
  required PlaybackEpisodeLinks storage,
  required PlaybackDownloadDirectories directories,
  required Future<bool> Function(AppBmfModel owner, List<String> files)
  confirmReassign,
}) async {
  var (links, rules) = await (storage.readAll(), storage.readRules()).wait;
  var matched = resolvePlaybackEpisodeFiles(
    subject: subject,
    files: files,
    episodes: episodes,
    manualLinks: links,
    rules: rules,
  );
  var additions = <PlaybackEpisodeLink>[];
  var conflicts = <AppBmfModel, List<PlaybackEpisodeLink>>{};
  for (var link in matched.values) {
    if (links.containsKey(link.key)) continue;
    var owner = directories.ownerOf(link.filePath);
    if (owner == null || owner.subject == subject) {
      additions.add(link);
    } else {
      conflicts.putIfAbsent(owner, () => []).add(link);
    }
  }
  // 拒绝跨条目关联的文件不再进入手动选集，也不计入成功数。
  var count = matched.length;
  for (var entry in conflicts.entries) {
    var files = [for (var link in entry.value) link.filePath];
    if (await confirmReassign(entry.key, files)) {
      additions.addAll(entry.value);
    } else {
      count -= entry.value.length;
    }
  }
  await storage.addMissing(additions);
  var pending = [
    for (var file in files)
      if (!matched.containsKey(PlaybackItem.pathKey(file))) file,
  ];
  return (matched: count, pending: pending);
}

/// Matching needs the complete chapter list, including missing local episodes.
Future<List<BangumiEpisode>> loadPlaybackEpisodes(
  BTBangumiRepository repository,
  int subject, {
  bool Function()? isCurrent,
}) async {
  try {
    var episodes = <BangumiEpisode>[];
    var ids = <int>{};
    int? total;
    while (true) {
      var response = await repository.getEpisodeList(
        subject,
        limit: 100,
        offset: episodes.length,
      );
      if (isCurrent != null && !isCurrent()) return const [];
      var page = response.data;
      if (response.code != 0 || page == null) {
        throw StateError('获取章节失败：${response.message}');
      }
      if (page.offset != episodes.length ||
          page.total < episodes.length ||
          (total != null && total != page.total)) {
        throw StateError('章节分页已变化，请重试');
      }
      total = page.total;
      for (var episode in page.data) {
        if (!ids.add(episode.id)) throw StateError('章节分页重复，请重试');
        episodes.add(episode);
      }
      if (episodes.length == total) return episodes;
      if (page.data.isEmpty || episodes.length > total) {
        throw StateError('章节列表未完整返回，请重试');
      }
    }
  } catch (_) {
    // 分页总数或边界变化时，重试必须重新读取整份列表。
    repository.invalidateEpisodeList(subject);
    rethrow;
  }
}

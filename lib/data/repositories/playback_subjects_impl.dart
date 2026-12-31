// Package imports:
import 'package:path/path.dart' as path;

// Project imports:
import '../../domain/repositories/bmf_repository.dart';
import '../../domain/repositories/playback_episode_links.dart';
import '../../domain/repositories/playback_subjects.dart';
import '../../models/database/app_bmf_model.dart';
import '../../models/playback/playback_item.dart';

/// 按路径分段向上查找，嵌套下载目录优先归属最近的条目。
class PlaybackDownloadDirectories {
  PlaybackDownloadDirectories(Iterable<AppBmfModel> models) {
    for (var model in models) {
      var directory = model.download;
      if (directory == null || directory.isEmpty) continue;
      _roots.putIfAbsent(PlaybackItem.pathKey(directory), () => model);
    }
  }

  final _roots = <String, AppBmfModel>{};

  AppBmfModel? ownerOf(String filePath) {
    var directory = path.dirname(PlaybackItem.pathKey(filePath));
    while (true) {
      var owner = _roots[directory];
      if (owner != null) return owner;
      var parent = path.dirname(directory);
      if (parent == directory) return null;
      directory = parent;
    }
  }
}

/// 优先使用文件章节关联，否则取匹配到的最长 BMF 下载目录。
class BmfPlaybackSubjectResolver implements PlaybackSubjectResolver {
  BmfPlaybackSubjectResolver(this._bmf, this._links);

  final BmfRepository _bmf;
  final PlaybackEpisodeLinks _links;

  @override
  Future<String> directoryForFile(String filePath, {int? subject}) async {
    var resolved = subject ?? await subjectForFile(filePath);
    var association = resolved == null ? null : await _bmf.read(resolved);
    var root = association?.download;
    if (root != null &&
        root.isNotEmpty &&
        path.isWithin(
          PlaybackItem.pathKey(root),
          PlaybackItem.pathKey(filePath),
        )) {
      return path.normalize(path.absolute(root));
    }
    return path.dirname(filePath);
  }

  @override
  Future<int?> subjectForFile(String filePath) async {
    var key = PlaybackItem.pathKey(filePath);
    var linked = (await _links.readAll())[key];
    if (linked != null) return linked.subject;
    var directories = PlaybackDownloadDirectories(await _bmf.readAll());
    return directories.ownerOf(filePath)?.subject;
  }
}

// Dart imports:
import 'dart:async';

// Project imports:
import '../../core/services/playback_window_protocol.dart';
import '../../domain/repositories/playback_cover.dart';
import '../../domain/repositories/playback_history.dart';
import '../../domain/repositories/playback_library.dart';
import '../../domain/repositories/playback_settings.dart';
import '../../domain/repositories/playback_subjects.dart';
import '../../models/playback/playback_item.dart';

typedef PlaybackWindowCall =
    Future<Object?> Function(String method, Map<String, Object?> body);

class RemotePlaybackLibrary implements PlaybackLibrary {
  RemotePlaybackLibrary(this.call);
  final PlaybackWindowCall call;
  @override
  Future<void> ensureReady(String filePath) async {
    await call('library.ready', {'filePath': filePath});
  }

  @override
  Future<List<PlaybackItem>> discover(String directory, {int? subject}) async {
    var result = await call('library.discover', {
      'directory': directory,
      'subject': subject,
    });
    return (result as List)
        .map((item) => decodePlaybackItem(item, includeSize: true))
        .toList();
  }

  @override
  Future<Map<String, List<double>?>> subtitleEpisodeNumbers(
    List<PlaybackItem> items,
  ) async {
    var result = playbackMap(
      await call('library.subtitleEpisodeNumbers', {
        'items': [for (var item in items) item.toRow()],
      }),
    );
    return result.map(
      (key, value) => MapEntry(
        key,
        value == null
            ? null
            : [for (var number in value as List) (number as num).toDouble()],
      ),
    );
  }

  @override
  Future<void> prepareNextEpisode(
    List<PlaybackItem> items,
    int currentIndex,
  ) async {
    await call('library.prepareNextEpisode', {
      'items': [for (var item in items) item.toRow()],
      'index': currentIndex,
    });
  }

  @override
  Future<int?> nextEpisodeIndex(
    List<PlaybackItem> items,
    int currentIndex,
  ) async {
    var result = await call('library.nextEpisode', {
      'items': [for (var item in items) item.toRow()],
      'index': currentIndex,
    });
    if (result == null) return null;
    return playbackInt({'index': result}, 'index');
  }
}

class RemotePlaybackHistory implements PlaybackHistoryStore {
  RemotePlaybackHistory(this.call);
  final PlaybackWindowCall call;
  @override
  Future<PlaybackItem?> read(String filePath) async {
    var result = await call('history.read', {'filePath': filePath});
    return result == null ? null : decodePlaybackItem(result);
  }

  @override
  Future<List<PlaybackItem>> readAll() async {
    var result = await call('history.all', {});
    return (result as List).map(decodePlaybackItem).toList();
  }

  @override
  Future<void> write(PlaybackItem item) async {
    await call('history.write', {'item': item.toRow()});
  }

  @override
  Future<void> delete(String filePath) async {
    await call('history.delete', {'filePath': filePath});
  }
}

class RemotePlaybackSettings implements PlaybackSettingsStore {
  RemotePlaybackSettings(this.call);
  final PlaybackWindowCall call;
  @override
  Future<String?> read(String key) async {
    return await call('settings.read', {'key': key}) as String?;
  }

  @override
  Future<void> write(String key, String value) async {
    await call('settings.write', {'key': key, 'value': value});
  }
}

class RemotePlaybackSubjects implements PlaybackSubjectResolver {
  RemotePlaybackSubjects(this.call);
  final PlaybackWindowCall call;

  @override
  Future<String> directoryForFile(String filePath, {int? subject}) async {
    var result = await call('subjects.directory', {
      'filePath': filePath,
      'subject': subject,
    });
    return playbackString({'directory': result}, 'directory');
  }

  @override
  Future<int?> subjectForFile(String filePath) async {
    return await call('subjects.resolve', {'filePath': filePath}) as int?;
  }
}

class RemotePlaybackCover implements PlaybackCoverResolver {
  RemotePlaybackCover(this.call);
  final PlaybackWindowCall call;
  final _cache = <int, Map<String, Object?>>{};
  final _pending = <int, Future<String?>>{};
  @override
  bool contains(int subject) => _cache.containsKey(subject);
  @override
  String? coverOf(int subject) => _cache[subject]?['url'] as String?;
  @override
  String? nameOf(int subject) => _cache[subject]?['name'] as String?;
  @override
  Future<String?> resolve(int subject) {
    if (contains(subject)) return Future.value(coverOf(subject));
    return _pending.putIfAbsent(subject, () async {
      try {
        var data = playbackMap(
          await call('cover.resolve', {'subject': subject}),
        );
        if (data['name'] != null) _cache[subject] = data;
        return coverOf(subject);
      } finally {
        // Removing returns this very Future; awaiting it would wait on itself.
        unawaited(_pending.remove(subject));
      }
    });
  }

  @override
  Future<bool> hydrate(int subject) async {
    if (contains(subject)) return true;
    var data = playbackMap(await call('cover.hydrate', {'subject': subject}));
    // 没命中时不能落进缓存：那会让真正播放时的解析以为条目已经拿到。
    if (data['name'] == null) return false;
    _cache[subject] = data;
    return true;
  }
}

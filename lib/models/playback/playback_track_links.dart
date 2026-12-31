// Dart imports:
import 'dart:convert';

// Package imports:
import 'package:media_kit/media_kit.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/utils/playback_episode_number.dart';
import 'playback_item.dart';

/// Directory rules describe both tracks. Only resolved pairs use mpv IDs.
class PlaybackTrackLinks {
  const PlaybackTrackLinks([this._rules = const {}]);

  static const prefix = 'playbackTrackLinks:';
  static String settingKey(PlaybackItem item) =>
      prefix + path.dirname(item.key);

  final Map<String, String> _rules;
  bool get isEmpty => _rules.isEmpty;

  factory PlaybackTrackLinks.parse(String? value) {
    if (value == null || value.isEmpty) return const PlaybackTrackLinks();
    var data = jsonDecode(value);
    if (data is! Map<String, dynamic> || data.values.any((v) => v is! String)) {
      throw const FormatException('无效的音轨字幕链接');
    }
    return PlaybackTrackLinks(Map<String, String>.from(data));
  }

  String encode() => jsonEncode(_rules);

  PlaybackTrackLinks update(
    PlaybackTrackKeys keys,
    String audioId,
    String? subtitleId,
  ) {
    var audio = keys.audio[audioId];
    var subtitle = keys.subtitles[subtitleId];
    if (audio == null || (subtitleId != null && subtitle == null)) {
      throw StateError('轨道已变化，请重新选择');
    }
    var rules = Map.of(_rules)..remove(audio);
    if (subtitle != null) {
      rules.removeWhere((_, value) => value == subtitle);
      rules[audio] = subtitle;
    }
    return PlaybackTrackLinks(rules);
  }

  Map<String, String> resolve(PlaybackTrackKeys keys) {
    var subtitles = {
      for (var entry in keys.subtitles.entries) entry.value: entry.key,
    };
    return {
      for (var audio in keys.audio.entries)
        if (subtitles[_rules[audio.value]] case String id) audio.key: id,
    };
  }
}

class PlaybackTrackKeys {
  PlaybackTrackKeys(
    PlaybackItem item,
    Tracks tracks,
    String? Function(String id) subtitlePath,
  ) {
    var stem = path.basenameWithoutExtension(item.filePath).toLowerCase();
    var episode = PlaybackEpisodeNumber.fromPath(item.filePath);
    String key(
      String? title,
      String? language,
      String? codec, {
      int? channels,
      bool external = false,
    }) {
      var name = (title ?? '').toLowerCase().trim();
      var tag = switch ((language ?? '').toLowerCase().trim().replaceAll(
        '_',
        '-',
      )) {
        'unknown' || 'und' || 'none' => '',
        'jpn' || 'jp' => 'ja',
        'eng' => 'en',
        'chi' || 'zho' => 'zh',
        'chs' || 'sc' => 'zh-hans',
        'cht' || 'tc' => 'zh-hant',
        var tag => tag,
      };
      if (external && name.startsWith(stem)) {
        name = name.substring(stem.length);
      } else if (episode != null) {
        // Only remove an episode label, never "Comment 1" or "5.1".
        var number = RegExp.escape(episode.label);
        name = name.replaceFirst(
          RegExp(
            r'(?:第\s*|(?:episode|ep|s\d+e)\s*|[\[【]| - |^)'
            '0*$number(?![0-9a-z]|\\.\\d)',
          ),
          '{episode}',
        );
      }
      name = name.replaceAll(
        RegExp(r'(?:audio[ ._-]*)?comment(?:ary|s)?(?![a-z])'),
        'comment',
      );
      if (name.isEmpty && tag.isEmpty) return '';
      return jsonEncode([name, tag, codec?.toLowerCase(), channels, external]);
    }

    for (var track in tracks.audio) {
      if (track.id == 'auto' || track.id == 'no') continue;
      audio[track.id] = key(
        track.title,
        track.language,
        track.codec,
        channels: track.channelscount ?? track.audiochannels,
      );
    }
    for (var track in tracks.subtitle) {
      if (track.id == 'auto' || track.id == 'no') continue;
      var file = subtitlePath(track.id);
      subtitles[track.id] = key(
        file == null ? track.title : path.basenameWithoutExtension(file),
        track.language,
        track.codec,
        external: file != null,
      );
    }
    // Indistinguishable tracks can only be pinned within their original file.
    void disambiguate(Map<String, String> keys, String Function(String) local) {
      var seen = <String>{};
      var duplicates = {
        for (var key in keys.values)
          if (!seen.add(key)) key,
      };
      keys.updateAll(
        (id, value) => duplicates.contains(value) || value.isEmpty
            ? jsonEncode([item.key, local(id), value])
            : value,
      );
    }

    disambiguate(audio, (id) => id);
    disambiguate(subtitles, (id) => subtitlePath(id) ?? id);
  }

  final audio = <String, String>{};
  final subtitles = <String, String>{};
}

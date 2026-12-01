// Package imports:
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

// Project imports:
import '../../core/services/episode_mark_service.dart';
import '../../core/utils/episode_num_extractor.dart';
import '../../core/utils/playback_episode_number.dart';
import '../../core/utils/playback_paths.dart';
import '../../data/repositories/episode_mark_gateway_impl.dart';
import '../../models/bangumi/bangumi_enum.dart';
import '../../models/bangumi/bangumi_model_episode.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_episode_rule.dart';
import '../../models/playback/playback_item.dart';
import '../../providers/playback_episode_link_providers.dart';
import '../../providers/subject_playback_providers.dart';
import '../../store/playback_store.dart';

final playbackLabelProvider = Provider.autoDispose
    .family<PlaybackLabel, PlaybackItem>((ref, item) {
      var subject = item.subject;
      var rules = subject == null
          ? const <PlaybackEpisodeRule>[]
          : ref.watch(subjectEpisodeRulesProvider(subject));
      var manual = ref
          .watch(playbackEpisodeLinkSnapshotProvider)
          .value?[item.key];
      var chapters =
          subject != null &&
              subject > 0 &&
              (manual == null ||
                  (manual.subject == subject && !manual.excluded))
          ? ref.watch(subjectFileEpisodesProvider(subject)).value
          : null;
      return PlaybackLabel.fromItem(
        item,
        rules: rules,
        manualLink: manual,
        chapters: chapters ?? const [],
      );
    });

/// Keep presentation order separate from the session's stable file indices.
/// Selection, navigation and scrolling all use this same projection.
final playbackPlaylistProvider = Provider.autoDispose<PlaybackPlaylist>((ref) {
  var items = ref.watch(
    playbackStoreProvider.select((store) => store.playlist),
  );
  return PlaybackPlaylist.fromItems(items, [
    for (var item in items) ref.watch(playbackLabelProvider(item)),
  ]);
});

class PlaybackPlaylist {
  PlaybackPlaylist.fromItems(
    List<PlaybackItem> items,
    List<PlaybackLabel> labels,
  ) : indices = List.generate(items.length, (index) => index) {
    // Seasonless labels share the episode order of the sole explicit season.
    var seasonsByType = <BangumiEpType?, Set<int>>{};
    for (var label in labels) {
      var season = label.number?.season;
      if (season != null) {
        seasonsByType.putIfAbsent(label.type, () => {}).add(season);
      }
    }
    indices.sort((a, b) {
      var typeOrder = (labels[a].type?.value ?? 7).compareTo(
        labels[b].type?.value ?? 7,
      );
      if (typeOrder != 0) return typeOrder;
      var left = labels[a].number;
      var right = labels[b].number;
      if (left != null && right != null) {
        var order = (seasonsByType[labels[a].type]?.length ?? 0) > 1
            ? left.compareTo(right)
            : left.number.compareTo(right.number);
        if (order != 0) return order;
      } else if (left != null || right != null) {
        return left != null ? -1 : 1;
      }
      var order = PlaybackPaths.naturalCompare(items[a].title, items[b].title);
      return order != 0
          ? order
          : PlaybackPaths.naturalCompare(items[a].filePath, items[b].filePath);
    });
    sections = [
      for (var type in [...BangumiEpType.values, null])
        if (indices.where((index) => labels[index].type == type).toList()
            case var grouped when grouped.isNotEmpty)
          PlaybackPlaylistSection(type: type, indices: grouped),
    ];
  }

  final List<int> indices;
  late final List<PlaybackPlaylistSection> sections;

  int positionOf(int index) => indices.indexOf(index);
}

class PlaybackPlaylistSection {
  const PlaybackPlaylistSection({required this.type, required this.indices});

  final BangumiEpType? type;
  final List<int> indices;

  String get title => switch (type) {
    BangumiEpType.main => '正篇',
    BangumiEpType.sp => '特别篇',
    BangumiEpType.op => 'OP',
    BangumiEpType.ed => 'ED',
    BangumiEpType.cm => '预告/宣传/广告',
    BangumiEpType.mad => 'MAD',
    BangumiEpType.other => '其他',
    null => '其他视频',
  };
}

/// Display labels only; the original filename remains available in tooltips.
class PlaybackLabel {
  const PlaybackLabel({
    required this.title,
    required this.details,
    this.episode,
    this.number,
    this.type,
  });

  final String title;
  final String details;
  final String? episode;
  final PlaybackEpisodeNumber? number;
  final BangumiEpType? type;
  String? get episodeNumber {
    var value = number?.label;
    if (value == null) return null;
    return switch (type) {
      BangumiEpType.sp => 'SP$value',
      BangumiEpType.op => 'OP$value',
      BangumiEpType.ed => 'ED$value',
      BangumiEpType.cm => 'CM$value',
      BangumiEpType.mad => 'MAD$value',
      BangumiEpType.other => '其他$value',
      _ => value,
    };
  }

  factory PlaybackLabel.fromItem(
    PlaybackItem item, {
    Iterable<PlaybackEpisodeRule> rules = const [],
    PlaybackEpisodeLink? manualLink,
    Iterable<BangumiEpisode> chapters = const [],
  }) {
    var label = PlaybackLabel.fromName(item.title, filePath: item.filePath);
    if (manualLink != null && manualLink.key == item.key) {
      var chapter = manualLink.subject == item.subject && !manualLink.excluded
          ? chapters
                .where((chapter) => chapter.id == manualLink.episode)
                .singleOrNull
          : null;
      var number = chapter?.sort;
      return label._withNumber(
        number != null && number.isFinite && number >= 0 ? number : null,
        type: chapter?.type,
      );
    }
    var applicable = rules.where(
      (rule) => rule.subject == item.subject && rule.appliesTo(item.filePath),
    );
    if (applicable.isEmpty) {
      var chapter = EpisodeMarkService.matchingEpisode(
        item,
        chapters.map(episodeMarkChapter),
      );
      return chapter == null ||
              (chapter.type == BangumiEpType.main.value && label.number != null)
          ? label
          : label._withNumber(
              chapter.sort,
              type: BangumiEpType.values.singleWhere(
                (type) => type.value == chapter.type,
              ),
            );
    }
    double? number;
    int? type;
    for (var rule in applicable) {
      var candidate = rule.numberFor(item.filePath);
      // Conflicting or invalid rules must not fall back to filename guessing.
      if (candidate == null ||
          (number != null && (number != candidate || type != rule.type))) {
        number = null;
        break;
      }
      number = candidate;
      type = rule.type;
    }
    return label._withNumber(
      number,
      type: BangumiEpType.values
          .where((candidate) => candidate.value == type)
          .singleOrNull,
    );
  }

  PlaybackLabel _withNumber(double? value, {BangumiEpType? type}) {
    var number = value == null
        ? null
        : PlaybackEpisodeNumber(number: value, start: 0);
    return PlaybackLabel(
      title: title,
      details: details,
      episode: number == null
          ? null
          : switch (type) {
              BangumiEpType.sp => '特别篇 ${number.label}',
              BangumiEpType.op => 'OP ${number.label}',
              BangumiEpType.ed => 'ED ${number.label}',
              BangumiEpType.cm => '预告/宣传/广告 ${number.label}',
              BangumiEpType.mad => 'MAD ${number.label}',
              BangumiEpType.other => '其他 ${number.label}',
              _ => '第 ${number.label} 集',
            },
      number: number,
      type: number == null ? null : type,
    );
  }

  factory PlaybackLabel.fromName(String name, {String? filePath}) {
    var base = path.basenameWithoutExtension(name);
    var extension = path.extension(name).replaceFirst('.', '').toUpperCase();
    var resolution = RegExp(
      r'(?<!\d)(2160|1080|720|480)[pi](?![a-z0-9])',
      caseSensitive: false,
    ).firstMatch(base)?.group(0)?.toUpperCase();
    var special = extractPlaybackSpecialNumber(filePath ?? name);
    var parsed = special != null
        ? PlaybackEpisodeNumber(number: special.number!, start: 0)
        : isPlaybackExtra(filePath ?? name)
        ? null
        : PlaybackEpisodeNumber.parse(base);
    var episode = parsed == null
        ? null
        : special != null
        ? '特别篇 ${parsed.label}'
        : [
            if (parsed.season != null) '第 ${parsed.season} 季',
            '第 ${parsed.label} 集',
          ].join(' · ');
    var title = base
        .replaceAll(RegExp(r'\[[^\]]*\]|【[^】]*】'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    var episodeMatch = PlaybackEpisodeNumber.parse(title);
    if (parsed != null &&
        episodeMatch != null &&
        episodeMatch.number == parsed.number &&
        episodeMatch.season == parsed.season) {
      title = title.substring(0, episodeMatch.start);
    }
    title = title.replaceAll(RegExp(r'[\s_.-]+$'), '').trim();
    if (title.isEmpty) title = base;
    return PlaybackLabel(
      title: title,
      episode: episode,
      number: parsed,
      type: parsed == null
          ? null
          : special != null
          ? BangumiEpType.sp
          : BangumiEpType.main,
      details: [?resolution, if (extension.isNotEmpty) extension].join(' · '),
    );
  }
}

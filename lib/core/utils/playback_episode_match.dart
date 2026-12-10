// Project imports:
import '../../domain/repositories/episode_mark_gateway.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_episode_rule.dart';
import '../../models/playback/playback_item.dart';
import 'episode_num_extractor.dart';

enum PlaybackEpisodeMatchSource { manual, rule, filename }

typedef PlaybackRuleTarget = ({int type, double number});

/// A resolved chapter or the reason we deliberately did not pick one.
class PlaybackEpisodeMatch {
  const PlaybackEpisodeMatch.matched(this.chapter, this.source)
    : reason = null,
      allowsFilenameFallback = false,
      ruleTarget = null;

  const PlaybackEpisodeMatch.unmatched(
    this.reason, {
    this.allowsFilenameFallback = false,
    this.ruleTarget,
  }) : chapter = null,
       source = null;

  final EpisodeMarkEpisode? chapter;
  final PlaybackEpisodeMatchSource? source;
  final String? reason;

  /// Subtitles may use raw numbering only when no candidate conflicts with it.
  final bool allowsFilenameFallback;

  /// For displaying a rule's mapped number before chapter metadata arrives.
  final PlaybackRuleTarget? ruleTarget;
}

String _numberLabel(double number) => number == number.truncateToDouble()
    ? number.toInt().toString()
    : number.toString();

PlaybackEpisodeMatch _singleChapter(
  Iterable<EpisodeMarkEpisode> chapters, {
  required PlaybackEpisodeMatchSource source,
  required String missing,
  required String ambiguous,
  bool allowsFilenameFallback = false,
}) {
  var candidates = chapters.toList();
  return switch (candidates.length) {
    0 => PlaybackEpisodeMatch.unmatched(
      missing,
      allowsFilenameFallback: allowsFilenameFallback,
    ),
    1 => PlaybackEpisodeMatch.matched(candidates.single, source),
    _ => PlaybackEpisodeMatch.unmatched(ambiguous),
  };
}

/// Manual correction, subject-scoped rule, then filename evidence.
PlaybackEpisodeMatch matchPlaybackEpisode(
  PlaybackItem item,
  Iterable<EpisodeMarkEpisode> episodes, {
  bool complete = true,
  PlaybackEpisodeLink? manualLink,
  int? episodeId,
  Iterable<PlaybackEpisodeRule> rules = const [],
}) {
  if ((item.subject ?? 0) <= 0) {
    return const PlaybackEpisodeMatch.unmatched(
      '文件未关联条目',
      allowsFilenameFallback: true,
    );
  }
  if (manualLink != null && manualLink.key == item.key) {
    if (manualLink.subject != item.subject) {
      return const PlaybackEpisodeMatch.unmatched('文件已关联其他条目');
    }
    if (manualLink.excluded) {
      return const PlaybackEpisodeMatch.unmatched('已手动设为不对应章节');
    }
    episodeId = manualLink.episode;
  }
  if (episodeId != null) {
    return _singleChapter(
      episodes.where((episode) => episode.id == episodeId),
      source: PlaybackEpisodeMatchSource.manual,
      missing: complete ? '手动关联的章节已不存在，请重新关联' : '章节列表尚未加载完整',
      ambiguous: '手动关联的章节数据重复，请刷新后重试',
    );
  }

  PlaybackRuleTarget? target;
  for (var rule in rules) {
    if (rule.subject != item.subject || !rule.appliesTo(item.filePath)) {
      continue;
    }
    var number = rule.numberFor(item.filePath);
    if (number == null) {
      return const PlaybackEpisodeMatch.unmatched('已命中规则，但未能提取有效集数');
    }
    var next = (type: rule.type, number: number);
    if (target != null && target != next) {
      return const PlaybackEpisodeMatch.unmatched('多条规则映射到不同章节，请检查规则');
    }
    target = next;
  }
  if (target case (type: var type, number: var number)) {
    if (!complete) {
      return PlaybackEpisodeMatch.unmatched(
        '已命中规则，等待完整章节列表',
        ruleTarget: target,
      );
    }
    return _singleChapter(
      episodes.where(
        (episode) =>
            episode.id > 0 && episode.type == type && episode.sort == number,
      ),
      source: PlaybackEpisodeMatchSource.rule,
      missing: '已命中规则，但目标章节不存在',
      ambiguous: '规则目标对应多个章节，请手动选择',
    );
  }

  var special = extractPlaybackSpecialNumber(item.filePath);
  if (special != null) {
    if (!complete) {
      return const PlaybackEpisodeMatch.unmatched('章节列表尚未加载完整');
    }
    return _singleChapter(
      episodes.where(
        (episode) =>
            episode.id > 0 &&
            episode.type == 1 &&
            episode.sort == special.number,
      ),
      source: PlaybackEpisodeMatchSource.filename,
      missing: '找不到文件名指定的特别篇',
      ambiguous: '多个特别篇同号，请手动选择',
    );
  }
  return _matchFilename(
    extractEpisodeNumber(item.filePath),
    episodes,
    complete,
  );
}

PlaybackEpisodeMatch _matchFilename(
  EpisodeNumberResult evidence,
  Iterable<EpisodeMarkEpisode> episodes,
  bool complete,
) {
  const source = PlaybackEpisodeMatchSource.filename;
  if (evidence.kind != EpisodeNumberKind.single &&
      evidence.kind != EpisodeNumberKind.unknown) {
    return PlaybackEpisodeMatch.unmatched(evidence.reason);
  }
  var number = evidence.number;
  var main = episodes.where((episode) => episode.type == 0).toList();
  var integers = main.where(
    (episode) =>
        episode.id > 0 &&
        episode.sort.isFinite &&
        episode.sort > 0 &&
        episode.sort == episode.sort.truncateToDouble(),
  );
  if (number == null) {
    // Unnumbered films may match only a complete, single-main-chapter list.
    var chapter = complete && main.length == 1 ? integers.singleOrNull : null;
    return chapter == null
        ? PlaybackEpisodeMatch.unmatched(
            evidence.reason,
            allowsFilenameFallback: true,
          )
        : PlaybackEpisodeMatch.matched(chapter, source);
  }

  var fractional = number != number.truncateToDouble();
  if (fractional && !complete) {
    return const PlaybackEpisodeMatch.unmatched('章节列表尚未加载完整');
  }
  if (!fractional && evidence.season != null) {
    var local = integers.where((episode) => episode.withinSubject == number);
    if (local.isNotEmpty) {
      return _singleChapter(
        local,
        source: source,
        missing: '找不到对应的本篇章节',
        ambiguous: '同一集号对应多个本篇章节，请手动选择',
      );
    }
  }

  var mainMatches = fractional
      ? main.where((episode) => episode.id > 0 && episode.sort == number)
      : integers.where(
          (episode) =>
              episode.sort == number || episode.withinSubject == number,
        );
  var specialMatches = episodes.where(
    (episode) => episode.id > 0 && episode.type == 1 && episode.sort == number,
  );
  // When both types match, a labeled episode may choose a unique main chapter.
  // Bare numbers and multiple main candidates must not break a tie.
  if (evidence.explicitEpisode && mainMatches.length == 1) {
    return PlaybackEpisodeMatch.matched(mainMatches.single, source);
  }
  if (!complete && specialMatches.isNotEmpty) {
    return const PlaybackEpisodeMatch.unmatched('章节列表尚未加载完整');
  }
  var label = _numberLabel(number);
  return _singleChapter(
    [...mainMatches, ...specialMatches],
    source: source,
    missing: '找不到集号 $label 对应的章节',
    ambiguous: mainMatches.isNotEmpty && specialMatches.isNotEmpty
        ? '集号 $label 同时对应本篇和特别篇，请手动选择'
        : '集号 $label 对应多个章节，请手动选择',
    allowsFilenameFallback: true,
  );
}

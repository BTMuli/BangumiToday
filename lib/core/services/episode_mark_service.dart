// Dart imports:
import 'dart:async';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../../domain/repositories/episode_mark_gateway.dart';
import '../../domain/repositories/playback_episode_links.dart';
import '../../models/playback/episode_mark_state.dart';
import '../../models/playback/playback_episode_link.dart';
import '../../models/playback/playback_episode_rule.dart';
import '../../models/playback/playback_item.dart';
import '../utils/episode_num_extractor.dart';

class EpisodeMarkCandidate {
  const EpisodeMarkCandidate({
    required this.item,
    required this.account,
    required this.episode,
    required this.number,
    this.linkedEpisode,
    this.ruleSignature,
  });

  final PlaybackItem item;
  final String account;
  final EpisodeMarkEpisode episode;
  final double number;
  final int? linkedEpisode;
  final String? ruleSignature;

  int get subject => item.subject!;
}

class EpisodeMarkResolution {
  const EpisodeMarkResolution({
    this.candidate,
    this.message,
    this.retryable = false,
    this.alreadyDone = false,
  });

  final EpisodeMarkCandidate? candidate;
  final String? message;
  final bool retryable;
  final bool alreadyDone;
}

enum EpisodeMarkWriteStatus { marked, alreadyDone, failed, expired }

class EpisodeMarkWriteResult {
  const EpisodeMarkWriteResult(this.status, {this.message});

  final EpisodeMarkWriteStatus status;
  final String? message;
}

/// Network work never joins the playback operation queue. Each explicit row
/// action resolves its own file and writes done without a confirmation dialog.
class EpisodeMarkService {
  EpisodeMarkService({
    required this.gateway,
    required this.accountSession,
    required this.links,
  }) {
    _linkSubscription = links.watchAll().listen(
      (value) {
        _links = value;
        _notifyProgress();
      },
      onError: (Object _) {
        // Explicit actions reread storage and report failures to the caller.
      },
    );
    _ruleSubscription = links.watchRules().listen((value) {
      _rules = value;
      _notifyProgress();
    }, onError: (Object _) {});
  }

  final EpisodeMarkGateway gateway;
  final String? Function() accountSession;
  final PlaybackEpisodeLinks links;
  late final StreamSubscription<Map<String, PlaybackEpisodeLink>>
  _linkSubscription;
  late final StreamSubscription<List<PlaybackEpisodeRule>> _ruleSubscription;
  Map<String, PlaybackEpisodeLink> _links = {};
  List<PlaybackEpisodeRule> _rules = [];
  final _pages = <String, Future<List<EpisodeMarkEpisode>>>{};
  final _writes = <String, Future<EpisodeMarkWriteResult>>{};
  final _progressChanges = StreamController<EpisodeMarkState>.broadcast();
  final _items = <String, PlaybackItem>{};
  final _progress = <int, Map<int, EpisodeMarkEpisode>>{};
  final _progressLoads = <int, Future<void>>{};
  final _loadedSubjects = <int>{};
  final _loadingSubjects = <int>{};
  final _episodeVersions = <int, Map<int, int>>{};
  int _progressVersion = 0;
  String? _progressAccount;
  bool _closed = false;

  Stream<EpisodeMarkState> get progressChanges => _progressChanges.stream;
  int get progressVersion => _progressVersion;

  bool _current(String account) => !_closed && accountSession() == account;

  /// Uses the same mapping for status and writes. Unnumbered files require
  /// a complete chapter list, rather than a partial progress observation.
  static EpisodeMarkEpisode? matchingEpisode(
    PlaybackItem item,
    Iterable<EpisodeMarkEpisode> episodes, {
    bool complete = true,
    int? episodeId,
    Iterable<PlaybackEpisodeRule> rules = const [],
  }) {
    if ((item.subject ?? 0) <= 0) return null;
    // Explicit links also support specials, fractional sorts and plain names.
    // A removed chapter must not silently fall back to filename inference.
    if (episodeId != null) {
      return episodes.where((episode) => episode.id == episodeId).singleOrNull;
    }
    var applicable = rules.where(
      (rule) => rule.subject == item.subject && rule.appliesTo(item.filePath),
    );
    EpisodeMarkEpisode? matched;
    for (var rule in applicable) {
      if (!complete) return null;
      var number = rule.numberFor(item.filePath);
      var chapter = number == null
          ? null
          : episodes
                .where(
                  (episode) =>
                      episode.id > 0 &&
                      episode.type == rule.type &&
                      episode.sort == number,
                )
                .singleOrNull;
      // Invalid, stale or conflicting rules must not trigger generic inference.
      if (chapter == null || (matched != null && matched.id != chapter.id)) {
        return null;
      }
      matched = chapter;
    }
    if (matched != null) return matched;
    var special = extractPlaybackSpecialNumber(item.filePath);
    if (special != null) {
      if (!complete) return null;
      return episodes
          .where(
            (episode) =>
                episode.id > 0 &&
                episode.type == 1 &&
                episode.sort == special.number,
          )
          .singleOrNull;
    }
    var evidence = extractEpisodeNumber(item.filePath);
    return _matchingEpisode(evidence, episodes, complete: complete);
  }

  String _ruleSignature(PlaybackItem item) => [
    for (var rule in _rules)
      if (rule.subject == item.subject && rule.appliesTo(item.filePath))
        '${rule.id}:${rule.pattern}:${rule.offset}:${rule.type}',
  ].join('\n');

  int? _linkedEpisode(PlaybackItem item) {
    var link = _links[item.key];
    return link?.subject == item.subject ? link?.episode : null;
  }

  bool _linkConflict(PlaybackItem item) {
    var link = _links[item.key];
    return link != null && link.subject != item.subject;
  }

  bool _excluded(PlaybackItem item) =>
      _links[item.key]?.subject == item.subject &&
      _links[item.key]?.excluded == true;

  static EpisodeMarkEpisode? _matchingEpisode(
    EpisodeNumberResult evidence,
    Iterable<EpisodeMarkEpisode> episodes, {
    bool complete = true,
  }) {
    if (evidence.kind != EpisodeNumberKind.single &&
        evidence.kind != EpisodeNumberKind.unknown) {
      return null;
    }
    var number = evidence.number;
    if (number != null && number != number.truncateToDouble()) {
      // Fractional broadcast numbers can belong to a main chapter or a recap
      // listed as a special. Never infer them from subject-relative numbering
      // or an incomplete list that could hide another chapter with this sort.
      if (!complete) return null;
      return episodes
          .where(
            (episode) =>
                episode.id > 0 &&
                (episode.type == 0 || episode.type == 1) &&
                episode.sort == number,
          )
          .singleOrNull;
    }
    var mainEpisodes = episodes.where((episode) => episode.type == 0).toList();
    var validEpisodes = mainEpisodes
        .where(
          (episode) =>
              episode.id > 0 &&
              episode.sort.isFinite &&
              episode.sort > 0 &&
              episode.sort == episode.sort.truncateToDouble(),
        )
        .toList();
    // Movies often have no filename episode marker. The associated subject
    // must have exactly one main chapter; never override an explicit number.
    if (evidence.kind == EpisodeNumberKind.unknown) {
      return complete && mainEpisodes.length == 1
          ? validEpisodes.singleOrNull
          : null;
    }
    // The associated subject already scopes the file to a season. S02E01
    // explicitly uses ep; ordinary release numbers can use either ep or sort.
    var localMatches = validEpisodes
        .where((episode) => episode.withinSubject == evidence.number)
        .toList();
    if (evidence.season != null && localMatches.isNotEmpty) {
      return localMatches.length == 1 ? localMatches.single : null;
    }
    var matches = validEpisodes
        .where(
          (episode) =>
              episode.sort == evidence.number ||
              episode.withinSubject == evidence.number,
        )
        .toList();
    // A special can continue the broadcast sequence (for example, episode 13
    // after 12 main chapters). Only its sort is evidence, never its local ep.
    // Require the complete list and reject collisions with main chapters.
    var specials = episodes.where(
      (episode) =>
          episode.id > 0 && episode.type == 1 && episode.sort == number,
    );
    if (!complete && specials.isNotEmpty) return null;
    matches.addAll(specials);
    return matches.length == 1 ? matches.single : null;
  }

  EpisodeMarkState get progressState {
    var checked = <String>{};
    var marked = <String>{};
    var loading = <String>{};
    for (var entry in _items.entries) {
      if (_linkConflict(entry.value) || _excluded(entry.value)) continue;
      var subject = entry.value.subject;
      if (_loadingSubjects.contains(subject)) loading.add(entry.key);
      var episode = matchingEpisode(
        entry.value,
        _progress[subject]?.values ?? const <EpisodeMarkEpisode>[],
        complete: _loadedSubjects.contains(subject),
        episodeId: _linkedEpisode(entry.value),
        rules: _rules,
      );
      if (episode?.done == null) continue;
      checked.add(entry.key);
      if (episode!.done!) marked.add(entry.key);
    }
    return EpisodeMarkState(
      account: _progressAccount,
      checked: Set.unmodifiable(checked),
      marked: Set.unmodifiable(marked),
      loading: Set.unmodifiable(loading),
    );
  }

  void resetProgress({bool preserveProgress = false}) {
    _progressAccount = accountSession();
    _items.clear();
    _progressLoads.clear();
    _loadingSubjects.clear();
    // A retired window invalidates in-flight work, but chapter knowledge still
    // belongs to the logged-in account and remains visible in the main window.
    if (!preserveProgress) {
      _progress.clear();
      _loadedSubjects.clear();
      _episodeVersions.clear();
    }
  }

  void _ensureProgressAccount() {
    if (_progressAccount != accountSession()) resetProgress();
  }

  void _notifyProgress() {
    if (!_closed) _progressChanges.add(progressState);
  }

  bool _hasProgress(int subject) =>
      _loadedSubjects.contains(subject) ||
      _items.values
          .where((item) => item.subject == subject)
          .every(
            (item) =>
                _linkConflict(item) ||
                _excluded(item) ||
                matchingEpisode(
                      item,
                      _progress[subject]?.values ??
                          const <EpisodeMarkEpisode>[],
                      complete: false,
                      episodeId: _linkedEpisode(item),
                      rules: _rules,
                    )?.done !=
                    null,
          );

  /// A complete progress response also supplies public chapter metadata.
  /// Partial details-page observations must never stand in for a full list.
  List<EpisodeMarkEpisode>? knownChapters(int subject) {
    _ensureProgressAccount();
    if (_closed || !_loadedSubjects.contains(subject)) return null;
    return List.unmodifiable(_progress[subject]!.values);
  }

  /// Reuse observed chapter states, including partial details-page updates.
  Map<int, bool> knownProgress(int subject) {
    _ensureProgressAccount();
    if (_closed) return const {};
    return Map.unmodifiable({
      for (var chapter in _progress[subject]?.values ?? <EpisodeMarkEpisode>[])
        if (chapter.done != null) chapter.id: chapter.done!,
    });
  }

  /// Share the playlist's initial progress load with automatic matching and
  /// explicit chapter marks. Public chapter loading remains available when
  /// logged out or uncollected.
  Future<List<EpisodeMarkEpisode>?> chaptersForPlayback(int subject) async {
    var known = knownChapters(subject);
    if (known != null) return known;
    var account = _progressAccount;
    if (_closed || account == null) return null;
    try {
      await _loadProgress(subject, account);
    } catch (_) {
      return null;
    }
    return knownChapters(subject);
  }

  /// Fetch each subject once for the whole playlist, independently of playback.
  Future<void> syncItems(
    Iterable<PlaybackItem> items, {
    bool refresh = false,
  }) async {
    _ensureProgressAccount();
    var account = _progressAccount;
    if (_closed || account == null) return;
    var linked = await links.readAll();
    var rules = await links.readRules();
    if (!_current(account)) return;
    _links = linked;
    _rules = rules;
    _items.clear();
    for (var item in items) {
      if ((item.subject ?? 0) > 0) {
        _items[EpisodeMarkState.itemKey(item)] = item;
      }
    }
    _notifyProgress();
    await Future.wait([
      for (var subject in _items.values.map((item) => item.subject!).toSet())
        if (refresh || !_hasProgress(subject)) _loadProgress(subject, account),
    ]);
  }

  Future<void> _loadProgress(int subject, String account) {
    var pending = _progressLoads[subject];
    if (pending != null) return pending;
    var version = _progressVersion;
    _loadingSubjects.add(subject);
    _notifyProgress();
    late Future<void> future;
    future = () async {
      try {
        var episodes = await _allEpisodes(
          subject,
          account,
          readPage: gateway.progress,
        );
        if (!_current(account)) return;
        // A query started before a chapter edit must not undo that newer edit.
        var newer = {
          for (var entry in (_progress[subject] ?? {}).entries)
            if ((_episodeVersions[subject]?[entry.key] ?? 0) > version)
              entry.key: entry.value,
        };
        _progress[subject] = {
          for (var episode in episodes) episode.id: episode,
          ...newer,
        };
        _loadedSubjects.add(subject);
      } finally {
        if (_current(account) && identical(_progressLoads[subject], future)) {
          // This is the current future: waiting for it would await itself.
          unawaited(_progressLoads.remove(subject));
          _loadingSubjects.remove(subject);
          _notifyProgress();
        }
      }
    }();
    _progressLoads[subject] = future;
    return future;
  }

  /// Details-page reads/edits publish the same authoritative chapter data.
  void observeProgress(
    int subject,
    Iterable<EpisodeMarkEpisode> episodes, {
    required String? account,
    int? since,
  }) {
    if (account == null || !_current(account)) return;
    _ensureProgressAccount();
    var progress = _progress.putIfAbsent(subject, () => {});
    var versions = _episodeVersions.putIfAbsent(subject, () => {});
    for (var episode in episodes) {
      if (episode.id <= 0 || episode.done == null) continue;
      if (since != null && (versions[episode.id] ?? 0) > since) continue;
      progress[episode.id] = episode;
      versions[episode.id] = ++_progressVersion;
    }
    _notifyProgress();
  }

  Future<EpisodeMarkWriteResult> mark(PlaybackItem item) async {
    _ensureProgressAccount();
    var account = accountSession();
    if (_closed || account == null) {
      return const EpisodeMarkWriteResult(
        EpisodeMarkWriteStatus.failed,
        message: '请先登录 Bangumi',
      );
    }
    _items[EpisodeMarkState.itemKey(item)] = item;
    var resolution = await prepare(item);
    if (!_current(account)) {
      return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
    }
    if (resolution.alreadyDone) {
      return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.alreadyDone);
    }
    var candidate = resolution.candidate;
    if (candidate == null) {
      return EpisodeMarkWriteResult(
        EpisodeMarkWriteStatus.failed,
        message: resolution.message ?? '无法匹配章节，请在条目章节页手动标记',
      );
    }
    return confirm(candidate);
  }

  Future<EpisodeMarkResolution> prepare(PlaybackItem item) async {
    var account = accountSession();
    if (_closed || account == null) {
      return const EpisodeMarkResolution(message: '请先登录 Bangumi');
    }
    var subject = item.subject;
    if (subject == null || subject <= 0) {
      return const EpisodeMarkResolution(message: '该文件没有关联条目');
    }
    try {
      _links = await links.readAll();
      _rules = await links.readRules();
      if (!_current(account)) return const EpisodeMarkResolution();
      if (_linkConflict(item)) {
        return const EpisodeMarkResolution(message: '文件已关联其他条目，请重新打开文件后标记');
      }
      if (_excluded(item)) {
        return const EpisodeMarkResolution(message: '该文件已设为不对应章节');
      }
      var linkedEpisode = _linkedEpisode(item);
      var evidence =
          extractPlaybackSpecialNumber(item.filePath) ??
          extractEpisodeNumber(item.filePath);
      if (linkedEpisode == null &&
          _ruleSignature(item).isEmpty &&
          evidence.kind != EpisodeNumberKind.single &&
          evidence.kind != EpisodeNumberKind.unknown) {
        return EpisodeMarkResolution(message: evidence.reason);
      }
      // Reuse the complete progress response already loaded for the playlist
      // instead of pulling the public chapter list for every mark.
      var episodes = await chaptersForPlayback(subject);
      if (episodes == null) {
        var key = '$account:$subject';
        var future = _pages.putIfAbsent(
          key,
          () => _allEpisodes(subject, account),
        );
        try {
          episodes = await future;
        } finally {
          if (identical(_pages[key], future)) await _pages.remove(key);
        }
      }
      if (!_current(account)) return const EpisodeMarkResolution();
      var ruleSignature = linkedEpisode == null ? _ruleSignature(item) : null;
      var episode = matchingEpisode(
        item,
        episodes,
        episodeId: linkedEpisode,
        rules: _rules,
      );
      if (episode == null) {
        return EpisodeMarkResolution(
          message: linkedEpisode != null
              ? '关联章节已不存在，请在条目详情重新关联文件'
              : evidence.kind == EpisodeNumberKind.unknown
              ? evidence.reason
              : '没有唯一匹配的章节，请手动选择',
        );
      }
      var done =
          _progress[subject]?[episode.id]?.done ??
          episode.done ??
          await gateway.isDone(episode.id);
      if (!_current(account)) return const EpisodeMarkResolution();
      observeProgress(subject, [episode.withDone(done)], account: account);
      if (done) return const EpisodeMarkResolution(alreadyDone: true);
      return EpisodeMarkResolution(
        candidate: EpisodeMarkCandidate(
          item: item,
          account: account,
          episode: episode,
          number: episode.sort,
          linkedEpisode: linkedEpisode,
          ruleSignature: ruleSignature,
        ),
      );
    } catch (error) {
      if (!_current(account)) return const EpisodeMarkResolution();
      return EpisodeMarkResolution(message: error.toString(), retryable: true);
    }
  }

  Future<List<EpisodeMarkEpisode>> _allEpisodes(
    int subject,
    String account, {
    Future<EpisodeMarkPage> Function(int, int)? readPage,
  }) async {
    var items = <EpisodeMarkEpisode>[];
    var ids = <int>{};
    var offset = 0;
    int? expectedTotal;
    while (_current(account)) {
      var page = await (readPage ?? gateway.episodes)(subject, offset);
      if (!_current(account)) throw const EpisodeMarkFailure('账户会话已变化');
      if (page.offset != offset ||
          page.total < 0 ||
          (expectedTotal != null && page.total != expectedTotal)) {
        throw const EpisodeMarkFailure('章节分页已变化，请重试');
      }
      expectedTotal = page.total;
      if (page.episodes.isEmpty) {
        if (offset == page.total) return items;
        throw const EpisodeMarkFailure('章节列表未完整返回，请重试');
      }
      for (var episode in page.episodes) {
        if (!ids.add(episode.id)) {
          throw const EpisodeMarkFailure('章节分页重复，请重试');
        }
        items.add(episode);
      }
      offset += page.episodes.length;
      if (offset == page.total) return items;
      if (offset > page.total) {
        throw const EpisodeMarkFailure('章节分页数量异常，请重试');
      }
    }
    throw const EpisodeMarkFailure('账户会话已变化');
  }

  Future<EpisodeMarkWriteResult> confirm(EpisodeMarkCandidate candidate) {
    var key =
        '${candidate.account}:${candidate.subject}:${candidate.episode.id}';
    var existing = _writes[key];
    if (existing != null) return existing;
    late Future<EpisodeMarkWriteResult> future;
    future = _confirm(candidate).whenComplete(() {
      if (identical(_writes[key], future)) _writes.remove(key);
    });
    _writes[key] = future;
    return future;
  }

  Future<EpisodeMarkWriteResult> _confirm(
    EpisodeMarkCandidate candidate,
  ) async {
    if (!_current(candidate.account)) {
      return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
    }
    try {
      // Reuse loaded progress. Setting done is idempotent; only the gateway's
      // recovery from an uncertain write needs a remote read-back.
      var done =
          knownProgress(candidate.subject)[candidate.episode.id] ??
          candidate.episode.done ??
          await gateway.isDone(candidate.episode.id);
      if (!_current(candidate.account)) {
        return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
      }
      _links = await links.readAll();
      _rules = await links.readRules();
      if (!_current(candidate.account) ||
          _linkConflict(candidate.item) ||
          _excluded(candidate.item) ||
          _linkedEpisode(candidate.item) != candidate.linkedEpisode ||
          (candidate.ruleSignature != null &&
              _ruleSignature(candidate.item) != candidate.ruleSignature)) {
        return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
      }
      if (!done) {
        await gateway.markDone(
          candidate.episode.id,
          authScope: () =>
              _current(candidate.account) &&
              !_linkConflict(candidate.item) &&
              !_excluded(candidate.item) &&
              _linkedEpisode(candidate.item) == candidate.linkedEpisode &&
              (candidate.ruleSignature == null ||
                  _ruleSignature(candidate.item) == candidate.ruleSignature),
        );
      }
      if (!_current(candidate.account)) {
        return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
      }
      observeProgress(candidate.subject, [
        candidate.episode.withDone(true),
      ], account: candidate.account);
      // Bangumi counts every non-none chapter collection in ep_status.
      // A complete progress snapshot supplies that count locally.
      // Partial observations must not overwrite the subject's total progress.
      String? warning;
      var chapters = knownChapters(candidate.subject);
      try {
        if (chapters != null &&
            chapters.every((chapter) => chapter.collected != null)) {
          await gateway.saveProgress(
            candidate.subject,
            chapters.where((chapter) => chapter.collected!).length,
            authScope: () => _current(candidate.account),
          );
        }
      } catch (error) {
        BTLogTool.warn(
          '章节 ${candidate.episode.id} 已标记看过，'
          '保存条目 ${candidate.subject} 本地收藏进度失败：$error',
        );
        warning = '已标记看过，本地进度同步失败，请刷新收藏';
      }
      if (!_current(candidate.account)) {
        return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
      }
      return EpisodeMarkWriteResult(
        done
            ? EpisodeMarkWriteStatus.alreadyDone
            : EpisodeMarkWriteStatus.marked,
        message: warning,
      );
    } catch (error) {
      if (!_current(candidate.account)) {
        return const EpisodeMarkWriteResult(EpisodeMarkWriteStatus.expired);
      }
      return EpisodeMarkWriteResult(
        EpisodeMarkWriteStatus.failed,
        message: error.toString(),
      );
    }
  }

  void close() {
    _closed = true;
    unawaited(_linkSubscription.cancel());
    unawaited(_ruleSubscription.cancel());
    _pages.clear();
    _progressLoads.clear();
    unawaited(_progressChanges.close());
  }
}

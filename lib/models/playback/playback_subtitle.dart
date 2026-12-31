// Project imports:
import 'playback_commentary.dart';

enum _SubtitleLanguage {
  simplified('简体中文'),
  traditional('繁体中文'),
  chinese('中文'),
  english('英语'),
  japanese('日语');

  const _SubtitleLanguage(this.label);

  final String label;
}

String _normalizeLanguage(String value) =>
    value.trim().toLowerCase().replaceAll('_', '-');

/// Fansubs also use sc/tc and chs/cht as language metadata.
_SubtitleLanguage? _subtitleLanguageCode(String value) {
  var code = _normalizeLanguage(value);
  switch (code) {
    case 'sc':
    case 'chs':
    case 'hans':
    case 'cn':
    case 'simplified':
      return _SubtitleLanguage.simplified;
    case 'tc':
    case 'cht':
    case 'hant':
    case 'tw':
    case 'hk':
    case 'traditional':
      return _SubtitleLanguage.traditional;
  }
  // Filenames and descriptive titles are not bare language codes.
  if (RegExp(r'^[a-z]{2,3}(?:-[a-z]{2,4}|-\d{3})*$').hasMatch(code)) {
    var tags = code.split('-');
    if (const ['zh', 'zho', 'chi', 'cmn', 'yue'].contains(tags.first)) {
      // Script is more specific than region (e.g. zh-Hant-CN).
      if (tags.any(const ['hans', 'chs', 'sc'].contains)) {
        return _SubtitleLanguage.simplified;
      }
      if (tags.any(const ['hant', 'cht', 'tc'].contains)) {
        return _SubtitleLanguage.traditional;
      }
      if (tags.any(const ['cn', 'sg'].contains)) {
        return _SubtitleLanguage.simplified;
      }
      if (tags.any(const ['tw', 'hk', 'mo'].contains)) {
        return _SubtitleLanguage.traditional;
      }
      return _SubtitleLanguage.chinese;
    }
    if (const ['en', 'eng'].contains(tags.first)) {
      return _SubtitleLanguage.english;
    }
    if (const ['ja', 'jpn', 'jp'].contains(tags.first)) {
      return _SubtitleLanguage.japanese;
    }
  }
  // Localized names such as 中文（简体） are also bare language labels.
  var chineseName = code.replaceAll(RegExp(r'\s+'), '');
  var script = RegExp(
    r'^中文(?:[（(]([简簡繁][体體])[）)]|([简簡繁][体體]))$',
  ).firstMatch(chineseName);
  if (script != null) {
    return (script[1] ?? script[2]!).startsWith('繁')
        ? _SubtitleLanguage.traditional
        : _SubtitleLanguage.simplified;
  }
  return switch (code) {
    '简体中文' ||
    '简体' ||
    '简中' ||
    '簡體中文' ||
    '簡體' ||
    '簡中' ||
    '简' ||
    '簡' => _SubtitleLanguage.simplified,
    '繁体中文' ||
    '繁体' ||
    '繁中' ||
    '繁體中文' ||
    '繁體' ||
    '繁' => _SubtitleLanguage.traditional,
    'chinese' || '中文' || '汉语' || '漢語' => _SubtitleLanguage.chinese,
    'english' || '英文' || '英语' || '英語' => _SubtitleLanguage.english,
    'japanese' || '日文' || '日语' || '日語' => _SubtitleLanguage.japanese,
    _ => null,
  };
}

_SubtitleLanguage? _subtitleTitleLanguage(String value) {
  var name = _normalizeLanguage(value);
  var bare = _subtitleLanguageCode(name);
  if (bare != null) return bare;
  bool named(String pattern) => RegExp(pattern).hasMatch(name);
  bool word(String pattern) => named('(^|[^a-z0-9])($pattern)([^a-z0-9]|\$)');
  var bilingual = r'(?:[+-]?(?:jp|jpn|ja|en|eng))?';
  if (named(r'[简簡]\s*(?:体|體|中|日|英)') ||
      word('hans|(?:chs|sc)$bilingual|gb|gbk|gb2312|simplified')) {
    return _SubtitleLanguage.simplified;
  }
  if (named(r'繁\s*(?:体|體|中|日|英)') ||
      word('hant|(?:cht|tc)$bilingual|big5|traditional')) {
    return _SubtitleLanguage.traditional;
  }
  var chineseCode = r'(?:zh|zho|chi|cmn|yue)-';
  if (word('$chineseCode(?:cn|sg)')) {
    return _SubtitleLanguage.simplified;
  }
  if (word('$chineseCode(?:tw|hk|mo)')) {
    return _SubtitleLanguage.traditional;
  }
  if (named('中文|中字|汉语|漢語|中[日英]|[日英]中') || word('chinese|chi|zho|zh|cmn|yue')) {
    return _SubtitleLanguage.chinese;
  }
  if (named('英文|英[语語]') || word('english|eng|en')) {
    return _SubtitleLanguage.english;
  }
  if (named('日文|日[语語]') || word('japanese|jpn|ja|jp')) {
    return _SubtitleLanguage.japanese;
  }
  return null;
}

_SubtitleLanguage? _subtitleLanguage({String? language, String? title}) {
  var code = _subtitleTitleLanguage(language ?? '');
  // Trust explicit script metadata; generic chi/zh needs the fansub title.
  if (code == _SubtitleLanguage.simplified ||
      code == _SubtitleLanguage.traditional) {
    return code;
  }
  var named = _subtitleTitleLanguage(title ?? '');
  if (named == _SubtitleLanguage.simplified ||
      named == _SubtitleLanguage.traditional) {
    return named;
  }
  if (code == _SubtitleLanguage.chinese || named == _SubtitleLanguage.chinese) {
    return _SubtitleLanguage.chinese;
  }
  return code ?? named;
}

/// Simplified, Traditional, unspecified Chinese, English, then Japanese.
int? playbackSubtitlePriority({String? language, String? title}) =>
    _subtitleLanguage(language: language, title: title)?.index;

typedef PlaybackSubtitleMetadata = ({
  String id,
  String? title,
  String? language,
  bool? isDefault,
});

/// mpv numbers each track type separately. An audio stream can share a
/// subtitle's ID, and neither ID is the position in the track list.
Map<String, String> playbackSubtitlePaths(Object? tracks) {
  if (tracks is! List) return const {};
  return {
    for (var track in tracks)
      if (track case {
        'type': 'sub',
        'id': int id,
        'external-filename': String file,
      } when file.trim().isNotEmpty)
        '$id': file,
  };
}

/// Match the programme or commentary before applying language preferences.
/// An explicit commentary number or group outranks an unqualified match.
String preferredPlaybackSubtitle(
  Iterable<PlaybackSubtitleMetadata> tracks, {
  String? audioId,
  String? audioTitle,
  Map<String, String> links = const {},
  Set<String> imported = const {},
}) {
  var audio = playbackCommentaryKey(audioTitle);
  var selected = 'no';
  int? priority;
  var selectedDefault = false;
  var selectedImported = false;
  String? importedFallback;
  for (var track in tracks) {
    if (track.id == 'auto' || track.id == 'no') continue;
    // An explicit link can correct a missing or misleading commentary label.
    if (links[audioId] == track.id) return track.id;
    if (links.containsValue(track.id)) continue;
    var subtitle = playbackCommentaryKey(track.title);
    if (audio != subtitle) {
      if (audio == null || subtitle == null) continue;
      if (audio.isNotEmpty && subtitle.isNotEmpty) continue;
    }
    var isImported = imported.contains(track.id);
    if (isImported) importedFallback ??= track.id;
    var candidate = playbackSubtitlePriority(
      language: track.language,
      title: track.title,
    );
    if (subtitle != null) {
      // A title such as "Comment" alone is a usable match without a lang tag.
      candidate ??= _SubtitleLanguage.values.length;
      if (subtitle.isEmpty && audio != subtitle) {
        candidate += _SubtitleLanguage.values.length + 1;
      }
    }
    var isDefault = track.isDefault ?? false;
    if (candidate != null &&
        (priority == null ||
            candidate < priority ||
            (candidate == priority &&
                ((isImported && !selectedImported) ||
                    (isImported == selectedImported &&
                        isDefault &&
                        !selectedDefault))))) {
      selected = track.id;
      priority = candidate;
      selectedDefault = isDefault;
      selectedImported = isImported;
    }
  }
  return priority == null ? importedFallback ?? selected : selected;
}

/// Put the language first, with filenames/descriptions on a separate line.
typedef PlaybackSubtitleLabel = ({String title, String? description});

PlaybackSubtitleLabel playbackSubtitleLabel(
  String id,
  String? title,
  String? language, {
  String? codec,
}) {
  if (id == 'auto') return (title: '自动选择', description: null);
  if (id == 'no') return (title: '关闭', description: null);
  var name = (title ?? '').trim();
  var format = (codec ?? '').trim().toLowerCase();
  var lowerName = name.toLowerCase();
  if (lowerName == format ||
      const {
        'ass',
        'ssa',
        'srt',
        'subrip',
        'vtt',
        'webvtt',
      }.contains(lowerName)) {
    if (format.isEmpty) format = lowerName;
    name = '';
  }
  var lang = (language ?? '').trim();
  var inferred = _subtitleLanguage(language: lang, title: name);
  var label = inferred?.label;
  if (label == null &&
      lang.isNotEmpty &&
      !const ['und', 'unknown', 'none'].contains(lang.toLowerCase())) {
    label = lang;
  }
  label ??= format.isEmpty ? '轨道 $id' : '轨道 $id（${format.toUpperCase()}）';
  var translatedName = _subtitleLanguageCode(name)?.label ?? name;
  return (
    title: label,
    description:
        name.isEmpty || translatedName.toLowerCase() == label.toLowerCase()
        ? null
        : name,
  );
}

extension PlaybackSubtitleLabelText on PlaybackSubtitleLabel {
  String get compact => [title, ?description].join(' · ');
}

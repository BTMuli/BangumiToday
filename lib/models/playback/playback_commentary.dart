final _commentary = RegExp(
  r'comment(?:ary|s)?(?![a-z])|解说|解說|评论|評論|讲评|講評|'
  r'コメンタリー|解説|副音声|副音聲',
  caseSensitive: false,
);

final _commentaryNumber = RegExp(
  r'^[\s._:#\-（(【\[]*(?:track|音轨|音軌)?[\s#]*(\d{1,2})(?!\d|\.\d)',
  caseSensitive: false,
);

/// Null denotes the main programme. An empty key denotes commentary
/// without an explicit number or participant group.
String? playbackCommentaryKey(String? title) {
  if (title == null) return null;
  var marker = _commentary.firstMatch(title);
  if (marker == null) return null;
  var number = _commentaryNumber.firstMatch(title.substring(marker.end));
  if (number != null) return int.parse(number[1]!).toString();
  var name = title.toLowerCase();
  if (RegExp(r'(?<![a-z])cast|声优|聲優|声優|演员|演員').hasMatch(name)) {
    return 'cast';
  }
  if (RegExp('staff|制作组|製作組').hasMatch(name)) return 'staff';
  if (RegExp('director|导演|導演|監督').hasMatch(name)) return 'director';
  return '';
}

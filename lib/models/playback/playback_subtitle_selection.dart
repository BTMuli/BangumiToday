// Dart imports:
import 'dart:math' as math;
import 'dart:typed_data';

typedef PlaybackSubtitleRegion = ({
  int left,
  int top,
  int right,
  int bottom,
  String text,
  int quarterTurns,
});

typedef _SubtitleBand = ({int left, int top, int right, int bottom, int count});

typedef _AssPosition = ({double? x, double? y, int quarterTurns, String text});

/// Bounds are measured in the paused mpv output texture, not estimated from
/// ASS font sizes or a fixed subtitle area. Right/bottom are exclusive.
class PlaybackSubtitleSelection {
  const PlaybackSubtitleSelection({
    required this.width,
    required this.height,
    required this.regions,
    this.independentRegions = false,
  });

  final int width;
  final int height;
  final List<PlaybackSubtitleRegion> regions;
  final bool independentRegions;

  PlaybackSubtitleRegion get bounds => (
    left: regions.map((r) => r.left).reduce(math.min),
    top: regions.map((r) => r.top).reduce(math.min),
    right: regions.map((r) => r.right).reduce(math.max),
    bottom: regions.map((r) => r.bottom).reduce(math.max),
    text: regions.map((r) => r.text).join('\n'),
    quarterTurns: 0,
  );

  /// Compare the same paused image rendered with and without subtitles.
  /// Explicit ASS positions disambiguate separate top/bottom or rotated
  /// left/right events. Without reliable metadata keep the conservative
  /// horizontal-only behavior rather than attaching the wrong text to pixels.
  static PlaybackSubtitleSelection? detect({
    required Uint8List withoutSubtitles,
    required Uint8List withSubtitles,
    required int width,
    required int height,
    required String text,
    String? assText,
    String? assFull,
    String? assHeader,
  }) {
    text = text.trim();
    if (text.isEmpty ||
        width < 1 ||
        height < 1 ||
        withoutSubtitles.length != width * height * 4 ||
        withSubtitles.length != withoutSubtitles.length) {
      return null;
    }
    var positions = _assPositions(text, assText, assFull, assHeader);
    var vertical = positions.where((p) => p.quarterTurns != 0).toList();
    var horizontal = positions.where((p) => p.quarterTurns == 0).toList();
    var scanColumns = vertical.isNotEmpty;
    var mixed = scanColumns && horizontal.isNotEmpty;
    var columns = <_SubtitleBand>[];
    var columnCount = scanColumns ? Int32List(width) : null;
    var columnTop = scanColumns
        ? (Int32List(width)..fillRange(0, width, height))
        : null;
    var columnBottom = scanColumns ? Int32List(width) : null;
    // In a mixed layout only the side strips associated with explicitly
    // positioned rotated events are scanned by column. Other pixels remain
    // in the row scan. Ambiguous or overlapping regions are rejected below.
    var columnMask = mixed ? Uint8List(width) : null;
    if (columnMask != null) {
      for (var x = 0; x < width; x++) {
        if (vertical.any((event) => (x / width - event.x!).abs() < 0.10)) {
          columnMask[x] = 1;
        }
      }
    }
    var bands = <_SubtitleBand>[];
    var minRowPixels = math.max(2, width ~/ 1000);
    var maxRowGap = math.max(2, height ~/ 270);
    var changed = 0;
    for (var y = 0; y < height; y++) {
      var left = width;
      var right = 0;
      var count = 0;
      for (var x = 0; x < width; x++) {
        var i = (y * width + x) * 4;
        if ((withoutSubtitles[i] - withSubtitles[i]).abs() < 16 &&
            (withoutSubtitles[i + 1] - withSubtitles[i + 1]).abs() < 16 &&
            (withoutSubtitles[i + 2] - withSubtitles[i + 2]).abs() < 16) {
          continue;
        }
        changed++;
        if (changed > width * height * 0.18) return null;
        if (columnCount != null && (columnMask == null || columnMask[x] != 0)) {
          columnCount[x]++;
          if (y < columnTop![x]) columnTop[x] = y;
          columnBottom![x] = y + 1;
        } else {
          left = math.min(left, x);
          right = x + 1;
          count++;
        }
      }
      if (count < minRowPixels) continue;
      if (bands.isEmpty || y - bands.last.bottom > maxRowGap) {
        bands.add((
          left: left,
          top: y,
          right: right,
          bottom: y + 1,
          count: count,
        ));
      } else {
        var previous = bands.removeLast();
        bands.add((
          left: math.min(left, previous.left),
          top: previous.top,
          right: math.max(right, previous.right),
          bottom: y + 1,
          count: previous.count + count,
        ));
      }
    }
    bands.removeWhere((r) => r.count < 16 || r.bottom - r.top < 2);

    if (columnCount != null) {
      var minColPixels = math.max(2, height ~/ 1000);
      var maxColGap = math.max(2, width ~/ 270);
      for (var x = 0; x < width; x++) {
        var count = columnCount[x];
        if (count < minColPixels) continue;
        var top = columnTop![x];
        var bottom = columnBottom![x];
        if (columns.isEmpty || x - columns.last.right > maxColGap) {
          columns.add((
            left: x,
            top: top,
            right: x + 1,
            bottom: bottom,
            count: count,
          ));
        } else {
          var previous = columns.removeLast();
          columns.add((
            left: previous.left,
            top: math.min(previous.top, top),
            right: x + 1,
            bottom: math.max(previous.bottom, bottom),
            count: previous.count + count,
          ));
        }
      }
      columns.removeWhere((r) => r.count < 16 || r.right - r.left < 2);
    }

    if (positions.isNotEmpty &&
        (scanColumns || positions.length > 1) &&
        horizontal.length == bands.length &&
        vertical.length == columns.length) {
      var regions = <PlaybackSubtitleRegion>[];
      horizontal.sort((a, b) => a.y!.compareTo(b.y!));
      vertical.sort((a, b) => a.x!.compareTo(b.x!));
      for (var i = 0; i < bands.length; i++) {
        var band = bands[i];
        var event = horizontal[i];
        if (band.bottom - band.top > height * 0.35 ||
            !_near(event.y! * height, band.top, band.bottom, height)) {
          return null;
        }
        regions.add(_region(band, event.text, 0));
      }
      for (var i = 0; i < columns.length; i++) {
        var column = columns[i];
        var event = vertical[i];
        if (column.right - column.left > width * 0.25 ||
            column.bottom - column.top < column.right - column.left ||
            !_near(event.x! * width, column.left, column.right, width)) {
          return null;
        }
        regions.add(_region(column, event.text, event.quarterTurns));
      }
      if (regions.isEmpty) return null;
      return PlaybackSubtitleSelection(
        width: width,
        height: height,
        regions: List.unmodifiable(regions),
        independentRegions: true,
      );
    }
    // Do not fall back to row bands after part of the image was attributed
    // to columns, as that would associate the remaining pixels with wrong text.
    if (scanColumns || bands.isEmpty) return null;

    var tallest = bands.map((r) => r.bottom - r.top).reduce(math.max);
    for (var i = 1; i < bands.length; i++) {
      if (bands[i].top - bands[i - 1].bottom >
          math.max(tallest, height ~/ 30)) {
        return null;
      }
    }
    var left = bands.map((r) => r.left).reduce(math.min);
    var right = bands.map((r) => r.right).reduce(math.max);
    var top = bands.first.top;
    var bottom = bands.last.bottom;
    if (bottom - top > height * 0.35 || right <= left) return null;

    var lines = text.split('\n');
    var regions = <PlaybackSubtitleRegion>[];
    if (lines.length == bands.length &&
        lines.every((line) => line.trim().isNotEmpty)) {
      for (var i = 0; i < bands.length; i++) {
        regions.add(_region(bands[i], lines[i], 0));
      }
    } else {
      // A logical ASS line can wrap into several rendered lines, or glyphs
      // can contain empty scan lines. Keep the actual union and original text.
      regions.add((
        left: left,
        top: top,
        right: right,
        bottom: bottom,
        text: text,
        quarterTurns: 0,
      ));
    }
    return PlaybackSubtitleSelection(
      width: width,
      height: height,
      regions: List.unmodifiable(regions),
    );
  }

  static bool _near(double anchor, int start, int end, int size) =>
      anchor >= start - size * 0.10 && anchor <= end + size * 0.10;

  static PlaybackSubtitleRegion _region(
    _SubtitleBand band,
    String text,
    int quarterTurns,
  ) => (
    left: band.left,
    top: band.top,
    right: band.right,
    bottom: band.bottom,
    text: text,
    quarterTurns: quarterTurns,
  );
}

/// mpv returns active ASS events in the same order for plain/ASS formats.
/// Only accept a one-to-one mapping of visible events and plain text lines.
List<_AssPosition> _assPositions(
  String text,
  String? assText,
  String? assFull,
  String? assHeader,
) {
  if (assText == null || assText.isEmpty) return [];
  var lines = text.split('\n');
  var events = assText.trim().split('\n');
  if (lines.length != events.length ||
      lines.any((line) => line.trim().isEmpty)) {
    return [];
  }
  var full = assFull?.trim().split('\n') ?? [];
  var styles = <String, int>{};
  var alignmentIndex = -1;
  var styleNameIndex = -1;
  var header = assHeader ?? '';
  for (var line in header.split('\n')) {
    if (line.startsWith('Format:')) {
      var fields = line
          .substring(7)
          .split(',')
          .map((f) => f.trim().toLowerCase())
          .toList();
      styleNameIndex = fields.indexOf('name');
      alignmentIndex = fields.indexOf('alignment');
    } else if (line.startsWith('Style:') &&
        alignmentIndex >= 0 &&
        styleNameIndex >= 0) {
      var fields = line.substring(6).split(',');
      if (fields.length > math.max(styleNameIndex, alignmentIndex)) {
        var alignment = int.tryParse(fields[alignmentIndex].trim());
        if (alignment != null) {
          styles[fields[styleNameIndex].trim()] = alignment;
        }
      }
    }
  }
  double? resolution(String axis) {
    var value = RegExp(
      '^PlayRes$axis:\\s*(\\d+(?:\\.\\d+)?)',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(header)?.group(1);
    return value == null ? null : double.tryParse(value);
  }

  var resX = resolution('X');
  var resY = resolution('Y');
  var positions = <_AssPosition>[];
  for (var i = 0; i < events.length; i++) {
    var event = events[i];
    // Animated positions or rotations cannot be mapped exactly from a single
    // static override. Leave those to the conservative fallback.
    if (event.contains(r'\move') || event.contains(r'\t(')) return [];
    var rotation = RegExp(r'\\frz([+-]?\d+(?:\.\d+)?)').firstMatch(event);
    var degrees = double.tryParse(rotation?.group(1) ?? '0') ?? 0;
    var normalizedRotation = degrees % 360;
    var quarterTurns = switch (normalizedRotation) {
      270.0 => 1,
      90.0 => 3,
      0.0 => 0,
      _ => -1,
    };
    if (quarterTurns == -1) return [];
    double? x;
    double? y;
    var pos = RegExp(
      r'\\pos\(\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)\s*\)',
    ).firstMatch(event);
    if (pos != null && resX != null && resY != null && resX > 0 && resY > 0) {
      x = double.parse(pos.group(1)!) / resX;
      y = double.parse(pos.group(2)!) / resY;
    } else if (quarterTurns == 0) {
      var alignment = int.tryParse(
        RegExp(r'\\an([1-9])').firstMatch(event)?.group(1) ?? '',
      );
      if (alignment == null && full.length == events.length) {
        var fields = full[i].split(',');
        if (fields.length >= 10) alignment = styles[fields[3].trim()];
      }
      if (alignment != null && alignment >= 1 && alignment <= 9) {
        x = ((alignment - 1) % 3) / 2;
        y = 1 - ((alignment - 1) ~/ 3) / 2;
      }
    }
    if ((quarterTurns == 0 && y == null) || (quarterTurns != 0 && x == null)) {
      return [];
    }
    positions.add((x: x, y: y, quarterTurns: quarterTurns, text: lines[i]));
  }
  // Overlapping events are not reliably distinguishable with a one-axis
  // projection; avoid swapping text between near-identical anchors.
  for (var i = 0; i < positions.length; i++) {
    for (var j = i + 1; j < positions.length; j++) {
      var a = positions[i];
      var b = positions[j];
      if (a.quarterTurns == 0 &&
          b.quarterTurns == 0 &&
          (a.y! - b.y!).abs() < 0.02) {
        return [];
      }
      if (a.quarterTurns != 0 &&
          b.quarterTurns != 0 &&
          (a.x! - b.x!).abs() < 0.02) {
        return [];
      }
    }
  }
  return positions;
}

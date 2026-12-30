// Dart imports:
import 'dart:typed_data';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/models/playback/playback_subtitle_selection.dart';

const width = 320;
const height = 180;

Uint8List frame() => Uint8List(width * height * 4);

void draw(Uint8List pixels, int left, int top, int right, int bottom) {
  for (var y = top; y < bottom; y++) {
    for (var x = left; x < right; x++) {
      var i = (y * width + x) * 4;
      pixels[i] = 255;
      pixels[i + 1] = 255;
      pixels[i + 2] = 255;
    }
  }
}

PlaybackSubtitleSelection? detect(
  Uint8List pixels, {
  String text = '字幕',
  String? assText,
  String? assFull,
  String? assHeader,
}) => PlaybackSubtitleSelection.detect(
  withoutSubtitles: frame(),
  withSubtitles: pixels,
  width: width,
  height: height,
  text: text,
  assText: assText,
  assFull: assFull,
  assHeader: assHeader,
);

void main() {
  test('single subtitle uses only rendered pixel bounds', () {
    var pixels = frame();
    draw(pixels, 92, 142, 228, 155);
    var result = detect(pixels)!;
    expect(result.bounds, (
      left: 92,
      top: 142,
      right: 228,
      bottom: 155,
      text: '字幕',
      quarterTurns: 0,
    ));
    expect(result.regions, hasLength(1));
  });

  test('two close lines retain individual bounds and original text', () {
    var pixels = frame();
    draw(pixels, 98, 124, 222, 137);
    draw(pixels, 80, 143, 240, 156);
    var result = detect(pixels, text: '第一行\n第二行')!;
    expect(result.regions.map((r) => r.text), ['第一行', '第二行']);
    expect(result.bounds, (
      left: 80,
      top: 124,
      right: 240,
      bottom: 156,
      text: '第一行\n第二行',
      quarterTurns: 0,
    ));
  });

  test('ignore padding alpha and minor dithering', () {
    var pixels = frame();
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] = 4;
      pixels[i + 3] = 255;
    }
    expect(detect(pixels), isNull);
    draw(pixels, 20, 45, 120, 53);
    expect(detect(pixels)!.bounds.left, 20);
  });

  test('reject unrelated frame changes and distant ASS blocks', () {
    var unrelated = frame();
    draw(unrelated, 0, 0, 320, 180);
    expect(detect(unrelated), isNull);
    var distant = frame();
    draw(distant, 20, 10, 150, 23);
    draw(distant, 30, 140, 160, 155);
    expect(detect(distant, text: '标牌\n字幕'), isNull);
  });

  test(
    'two rotated side events map by ASS position rather than event order',
    () {
      var pixels = frame();
      draw(pixels, 4, 8, 15, 42);
      draw(pixels, 4, 46, 15, 70);
      draw(pixels, 304, 7, 316, 100);
      var result = detect(
        pixels,
        text: '右側文字\n左側文字',
        assText:
            r'{\frz-90\pos(630,15)}right'
            '\n'
            r'{\frz-90\pos(30,15)}left',
        assHeader: 'PlayResX: 640\nPlayResY: 480',
      )!;
      expect(result.independentRegions, isTrue);
      expect(result.regions, [
        (left: 4, top: 8, right: 15, bottom: 70, text: '左側文字', quarterTurns: 1),
        (
          left: 304,
          top: 7,
          right: 316,
          bottom: 100,
          text: '右側文字',
          quarterTurns: 1,
        ),
      ]);
    },
  );

  test('separate top and bottom aligned events retain their own text', () {
    var pixels = frame();
    draw(pixels, 85, 9, 235, 20);
    draw(pixels, 70, 155, 250, 169);
    var result = detect(
      pixels,
      text: '底部\n顶部',
      assText:
          r'{\an2}bottom'
          '\n'
          r'{\an8}top',
    )!;
    expect(result.independentRegions, isTrue);
    expect(result.regions.map((r) => (r.top, r.text)), [
      (9, '顶部'),
      (155, '底部'),
    ]);
  });

  test('mixed side and top events use separate axes and rotation', () {
    var pixels = frame();
    draw(pixels, 6, 20, 16, 118);
    draw(pixels, 100, 7, 220, 20);
    var result = detect(
      pixels,
      text: '侧边\n顶部',
      assText:
          r'{\frz90\pos(25,100)}side'
          '\n'
          r'{\an8}top',
      assHeader: 'PlayResX: 640\nPlayResY: 480',
    )!;
    expect(result.independentRegions, isTrue);
    expect(result.regions.map((r) => (r.left, r.text, r.quarterTurns)), [
      (100, '顶部', 0),
      (6, '侧边', 3),
    ]);
  });

  test('reject unmatched positioned columns instead of inventing a box', () {
    var pixels = frame();
    draw(pixels, 4, 8, 15, 70);
    expect(
      detect(
        pixels,
        text: '一\n二',
        assText:
            r'{\frz-90\pos(30,15)}left'
            '\n'
            r'{\frz-90\pos(630,15)}right',
        assHeader: 'PlayResX: 640\nPlayResY: 480',
      ),
      isNull,
    );
  });

  test('reject blank text and invalid pixels', () {
    var pixels = frame();
    draw(pixels, 92, 142, 228, 155);
    expect(detect(pixels, text: '  '), isNull);
    expect(detect(Uint8List(2)), isNull);
  });
}

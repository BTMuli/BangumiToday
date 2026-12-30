// media_kit has no public library-path getter. Match its own screenshot worker
// so the isolate opens the exact same mpv binary as the owning NativePlayer.
// ignore_for_file: implementation_imports

// Dart imports:
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui;

// Flutter imports:
import 'package:flutter/foundation.dart';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart';
import 'package:media_kit/src/player/native/core/native_library.dart';

// Project imports:
import '../../models/playback/playback_subtitle_selection.dart';
import '../errors/playback_unavailable.dart';

abstract final class PlaybackScreenshot {
  static Future<Uint8List?> capture(
    Player player, {
    required bool rendered,
  }) async {
    if (!rendered) {
      return player.screenshot(
        format: 'image/png',
        includeLibassSubtitles: true,
      );
    }
    var native = player.platform as NativePlayer;
    // Hold media_kit's disposal lock until the worker copies mpv-owned data.
    var frame = await NativePlayer.lock.synchronized(() async {
      if (native.disposed) throw StateError('播放器已经关闭');
      await native.waitForPlayerInitialization;
      await native.waitForVideoControllerInitializationIfAttached;
      if (native.disposed || native.ctx == nullptr) {
        throw StateError('播放器已经关闭');
      }
      return compute(_renderedFrame, (native.ctx.address, NativeLibrary.path));
    });
    var image = await _decode(frame);
    try {
      var data = await image.toByteData(format: ui.ImageByteFormat.png);
      return data?.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  }

  /// One subtitle-only comparison on a stable paused frame; no changes to
  /// sub visibility, playback options or the displayed texture. The pixel
  /// comparison happens in the worker and returns only text and hit bounds.
  static Future<PlaybackSubtitleSelection?> subtitleSelection(
    Player player, {
    required int textureWidth,
    required int textureHeight,
  }) async {
    var native = player.platform;
    if (native is! NativePlayer || player.state.playing) return null;
    return NativePlayer.lock.synchronized(() async {
      if (native.disposed || player.state.playing) return null;
      await native.waitForPlayerInitialization;
      await native.waitForVideoControllerInitializationIfAttached;
      if (native.disposed || native.ctx == nullptr || player.state.playing) {
        return null;
      }
      return compute(_pausedSubtitleSelection, (
        native.ctx.address,
        NativeLibrary.path,
        textureWidth,
        textureHeight,
        Platform.isWindows,
      ));
    });
  }

  /// Decode a local frame without seeking or configuring the active player.
  /// The caller owns the returned image.
  static Future<ui.Image?> preview(String file, Duration time) async {
    var frame = await compute(_previewFrame, (NativeLibrary.path, file, time));
    return frame == null ? null : _decode(frame);
  }

  static Future<ui.Image> _decode(_ScreenshotFrame frame) async {
    var buffer = await ui.ImmutableBuffer.fromUint8List(frame.pixels);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: frame.width,
        height: frame.height,
        rowBytes: frame.width * 4,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      codec = await descriptor.instantiateCodec();
      return (await codec.getNextFrame()).image;
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }
}

typedef _ScreenshotFrame = ({int width, int height, Uint8List pixels});

/// Use a short-lived, silent software decoder. No output surface, temporary
/// files, user scripts, external tracks or playback shaders are needed.
_ScreenshotFrame? _previewFrame((String, String, Duration) request) =>
    using((arena) {
      var (library, file, time) = request;
      var dll = arena.using(DynamicLibrary.open(library), (lib) => lib.close());
      var api = mpv.MPV(dll);
      var handle = api.mpv_create();
      if (handle == nullptr) return null;
      arena.using(handle, api.mpv_terminate_destroy);
      Pointer<Int8> string(String value) =>
          value.toNativeUtf8(allocator: arena).cast();
      var options = {
        'config': 'no',
        'load-scripts': 'no',
        'vo': 'null',
        'audio': 'no',
        'sub': 'no',
        'sub-auto': 'no',
        'audio-file-auto': 'no',
        'hwdec': 'no',
        'vd-lavc-threads': '2',
        'pause': 'yes',
        'keep-open': 'yes',
        'start': (time.inMilliseconds / 1000).toString(),
        'vf': 'lavfi=[scale=320:180:force_original_aspect_ratio=decrease]',
      };
      for (var entry in options.entries) {
        var code = api.mpv_set_option_string(
          handle,
          string(entry.key),
          string(entry.value),
        );
        if (code < 0) return null;
      }
      if (api.mpv_initialize(handle) < 0) return null;
      var args = arena<Pointer<Int8>>(3);
      args[0] = string('loadfile');
      args[1] = string(file);
      if (api.mpv_command_async(handle, 1, args) < 0) return null;

      var watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < 3000) {
        var event = api.mpv_wait_event(handle, 0.1).ref;
        switch (event.event_id) {
          case mpv.mpv_event_id.MPV_EVENT_PLAYBACK_RESTART:
            return _readFrame(api, handle, 'video');
          case mpv.mpv_event_id.MPV_EVENT_END_FILE:
          case mpv.mpv_event_id.MPV_EVENT_SHUTDOWN:
            return null;
          case mpv.mpv_event_id.MPV_EVENT_COMMAND_REPLY:
            if (event.error < 0) return null;
        }
      }
      return null;
    });

/// Window screenshots use the active GPU shader chain at the output texture
/// size. Flutter controls and overlays are outside mpv and are not captured.
_ScreenshotFrame _renderedFrame((int, String) request) {
  var api = mpv.MPV(DynamicLibrary.open(request.$2));
  var handle = Pointer<mpv.mpv_handle>.fromAddress(request.$1);
  return _readFrame(api, handle, 'window');
}

PlaybackSubtitleSelection? _pausedSubtitleSelection(
  (int, String, int, int, bool) request,
) => using((arena) {
  var (address, library, width, height, scaled) = request;
  var dll = arena.using(DynamicLibrary.open(library), (lib) => lib.close());
  var api = mpv.MPV(dll);
  var handle = Pointer<mpv.mpv_handle>.fromAddress(address);
  String? property(String name) {
    var key = name.toNativeUtf8(allocator: arena).cast<Int8>();
    var value = api.mpv_get_property_string(handle, key);
    if (value == nullptr) return null;
    try {
      return value.cast<Utf8>().toDartString();
    } finally {
      api.mpv_free(value.cast<Void>());
    }
  }

  if (property('pause') != 'yes' || property('sub-visibility') != 'yes') {
    return null;
  }
  var time = property('time-pos');
  var sid = property('sid');
  var text = property('sub-text')?.trim() ?? '';
  if (text.isEmpty || sid == null || sid == 'no' || time == null) return null;
  // If multiple independently positioned tracks are active, the single
  // plain-text property does not identify which region corresponds to which.
  if ((property('secondary-sub-text') ?? '').trim().isNotEmpty) return null;
  // Query only the active ASS metadata; use real pixel bounds for hit testing.
  var assText = property('sub-text/ass');
  var assFull = assText == null ? null : property('sub-text/ass-full');
  var assHeader = assText == null ? null : property('sub-ass-extradata');
  // screenshot-raw accepts named choices, not combinations of flags.
  // On Windows, window includes scaled subtitles and OSD; media_kit disables
  // native OSD for this player. Reject an enabled OSD rather than mistaking
  // its pixels for subtitle glyphs. Older macOS uses video/subtitles.
  if (scaled && property('osd-level') != '0') return null;
  bool matchesTexture(_ScreenshotFrame frame) {
    if (frame.width == width && frame.height == height) return true;
    return scaled &&
        width > 0 &&
        height > 0 &&
        ((frame.width / frame.height) / (width / height) - 1).abs() < 0.005;
  }

  var without = _readFrame(
    api,
    handle,
    scaled ? 'scaled' : 'video',
    subtitleSnapshot: true,
  );
  if (property('pause') != 'yes' ||
      property('time-pos') != time ||
      property('sid') != sid ||
      property('sub-text')?.trim() != text) {
    return null;
  }
  if (!matchesTexture(without)) {
    throw PlaybackUnavailable(
      '字幕截图与纹理尺寸不匹配：'
      '${without.width}x${without.height} / ${width}x$height',
    );
  }
  var withSubtitles = _readFrame(
    api,
    handle,
    scaled ? 'window' : 'subtitles',
    subtitleSnapshot: true,
  );
  if (property('pause') != 'yes' ||
      property('time-pos') != time ||
      property('sid') != sid ||
      property('sub-text')?.trim() != text ||
      withSubtitles.width != without.width ||
      withSubtitles.height != without.height) {
    return null;
  }
  return PlaybackSubtitleSelection.detect(
    withoutSubtitles: without.pixels,
    withSubtitles: withSubtitles.pixels,
    width: without.width,
    height: without.height,
    text: text,
    assText: assText,
    assFull: assFull,
    assHeader: assHeader,
  );
});

_ScreenshotFrame _readFrame(
  mpv.MPV api,
  Pointer<mpv.mpv_handle> handle,
  String mode, {
  bool subtitleSnapshot = false,
}) {
  // Use default BGR0 for previews and subtitle comparisons, including on
  // older macOS mpv. The Windows rendered screenshot supports explicit RGBA.
  var preview = mode == 'video' && !subtitleSnapshot;
  var bgr = preview || subtitleSnapshot;
  var arguments = ['screenshot-raw', mode, if (!bgr) 'rgba'];
  var strings = arguments.map((value) => value.toNativeUtf8()).toList();
  var pointers = calloc<Pointer<Int8>>(arguments.length + 1);
  var result = calloc<mpv.mpv_node>();
  try {
    for (var i = 0; i < strings.length; i++) {
      pointers[i] = strings[i].cast();
    }
    var code = api.mpv_command_ret(handle, pointers, result);
    if (code < 0) {
      var message = api.mpv_error_string(code);
      var detail = message == nullptr
          ? '$code'
          : message.cast<Utf8>().toDartString();
      throw PlaybackUnavailable('无法截取超分画面：$detail');
    }
    if (result.ref.format != mpv.mpv_format.MPV_FORMAT_NODE_MAP) {
      throw const PlaybackUnavailable('当前没有可截取的超分画面');
    }
    var fields = <String, mpv.mpv_node>{};
    var list = result.ref.u.list.ref;
    for (var i = 0; i < list.num; i++) {
      fields[list.keys[i].cast<Utf8>().toDartString()] = list.values[i];
    }
    int integer(String key) {
      var value = fields[key];
      if (value?.format != mpv.mpv_format.MPV_FORMAT_INT64) {
        throw const FormatException('截图尺寸无效');
      }
      return value!.u.int64;
    }

    var width = integer('w');
    var height = integer('h');
    var stride = integer('stride');
    var format = fields['format'];
    var data = fields['data'];
    if (width <= 0 ||
        height <= 0 ||
        width * height > (preview ? 320 * 180 : 16777216) ||
        stride.abs() < width * 4 ||
        format?.format != mpv.mpv_format.MPV_FORMAT_STRING ||
        format!.u.string.cast<Utf8>().toDartString() !=
            (bgr ? 'bgr0' : 'rgba') ||
        data?.format != mpv.mpv_format.MPV_FORMAT_BYTE_ARRAY) {
      throw const FormatException('截图像素格式无效');
    }
    var bytes = data!.u.ba.ref;
    if (bytes.data == nullptr ||
        bytes.size < stride.abs() * (height - 1) + width * 4) {
      throw const FormatException('截图像素数据不完整');
    }
    var pixels = Uint8List(width * height * 4);
    var source = bytes.data.cast<Uint8>();
    for (var y = 0; y < height; y++) {
      pixels.setRange(
        y * width * 4,
        (y + 1) * width * 4,
        (source + y * stride).asTypedList(width * 4),
      );
    }
    if (preview) {
      for (var i = 0; i < pixels.length; i += 4) {
        var blue = pixels[i];
        pixels[i] = pixels[i + 2];
        pixels[i + 2] = blue;
        pixels[i + 3] = 255;
      }
    }
    return (width: width, height: height, pixels: pixels);
  } finally {
    api.mpv_free_node_contents(result);
    calloc.free(result);
    calloc.free(pointers);
    for (var value in strings) {
      calloc.free(value);
    }
  }
}

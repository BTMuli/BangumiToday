// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as path;
import 'package:win32/win32.dart';

// Project imports:
import '../../models/playback/playback_export.dart';
import '../../models/playback/playback_item.dart';
import '../../models/playback/playback_upscale.dart';
import '../logging/log_tool.dart';
import 'playback_assets.dart';
import 'playback_build_cancellation.dart';
import 'playback_tensorrt_resources.dart';

/// A dialog-scoped export, independent of the playback player and preferences.
class PlaybackVideoExport {
  bool _cancelled = false;
  bool _running = false;
  Pointer<Void> _job = nullptr;
  PlaybackBuildCancellation? _buildCancellation;
  void Function(Pointer<Void>)? _cancelNative;

  void cancel() {
    _cancelled = true;
    if (_job != nullptr) {
      // Native code records cancellation before signalling the build worker.
      _cancelNative!(_job);
    } else {
      _buildCancellation?.cancel();
    }
  }

  Future<bool> run({
    required String source,
    required String destination,
    required bool allowOverwrite,
    required PlaybackVideoSource video,
    required PlaybackUpscaleMode mode,
    required PlaybackExportResolution resolution,
    required double fps,
    required PlaybackTensorRtResources resources,
    required void Function(double seconds) onProgress,
  }) async {
    var clock = Stopwatch()..start();
    if (_running) throw StateError('已有导出任务正在进行');
    if (!Platform.isWindows) throw UnsupportedError('视频超分导出仅支持 Windows');
    if (PlaybackItem.pathKey(source) == PlaybackItem.pathKey(destination)) {
      throw ArgumentError('导出文件不能覆盖源视频');
    }
    var format = PlaybackExportFormat.fromExtension(
      path.extension(destination),
    );
    if (format == null) throw ArgumentError('请选择支持的视频格式');
    if (!fps.isFinite || fps <= 0 || fps > 240) {
      throw StateError('无法确定源视频帧率');
    }
    var size = playbackExportSize(video, mode, resolution);
    _cancelled = false;
    _running = true;
    var id = '$pid.${DateTime.now().microsecondsSinceEpoch}';
    var outcome = 'cancelled';
    var native = '';
    var seconds = 0.0;
    int? nativeStartUs, observedEndUs, outputBytes;
    Directory? staging;
    void Function(Pointer<Void>)? close;
    try {
      if (!allowOverwrite &&
          await FileSystemEntity.type(destination, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw StateError('目标文件已存在，请选择保存位置');
      }
      staging = await Directory(
        path.dirname(destination),
      ).createTemp('.bangumi-export-');
      var output = File(
        path.join(staging.path, 'video${path.extension(destination)}'),
      );
      var shaders = await PlaybackAnime4kAssets(
        path.join(
          PlaybackAssets.directory(
            executable: Platform.resolvedExecutable,
            operatingSystem: Platform.operatingSystem,
          ),
          'shaders',
          'anime4k',
          'v4.0.1',
        ),
      ).load(mode);
      var filter = '';
      if (mode.isJanai) {
        if (!resources.canEnable) throw StateError('请先在设置中安装 TensorRT 组件');
        var config = File(path.join(staging.path, 'animejanai.conf'));
        var bundled = File(
          path.join(
            path.dirname(Platform.resolvedExecutable),
            'animejanai.conf',
          ),
        );
        var text = (await bundled.readAsString())
            .split('\n')
            .where(
              (line) => !RegExp(
                r'^\s*(backend|trt_dir|engine_cache|'
                r'build_cancel_event|stats|offline)\s*=',
              ).hasMatch(line),
            )
            .map((line) {
              for (var key in ['runtime_dir', 'model_dir']) {
                if (line.startsWith('$key=')) {
                  var absolute = path.normalize(
                    path.join(
                      bundled.parent.path,
                      line.substring(key.length + 1).trim(),
                    ),
                  );
                  return '$key=$absolute';
                }
              }
              return line;
            })
            .join('\n');
        var cancellation = _buildCancellation = PlaybackBuildCancellation(
          'Local\\BangumiToday.Export.$id',
        );
        await config.writeAsString(
          '$text\nbackend=tensorrt\noffline=yes\n'
          'trt_dir=${resources.runtimeDirectory}\n'
          'engine_cache=${resources.engineDirectory}\n'
          'build_cancel_event=${cancellation.name}\n',
        );
        filter =
            'animejanai=slot=${mode.janaiSlot}:queue-depth=3:'
            'conf=%${utf8.encode(config.path).length}%${config.path}';
      }
      if (_cancelled) return false;
      var library = DynamicLibrary.open(
        path.join(
          path.dirname(Platform.resolvedExecutable),
          'media_kit_video_plugin.dll',
        ),
      );
      var start = library
          .lookupFunction<
            Pointer<Void> Function(Pointer<_ExportRequest>),
            Pointer<Void> Function(Pointer<_ExportRequest>)
          >('bt_video_export_start');
      var state = library
          .lookupFunction<
            Int32 Function(Pointer<Void>),
            int Function(Pointer<Void>)
          >('bt_video_export_state');
      var progress = library
          .lookupFunction<
            Double Function(Pointer<Void>),
            double Function(Pointer<Void>)
          >('bt_video_export_progress');
      var error = library
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>),
            Pointer<Utf8> Function(Pointer<Void>)
          >('bt_video_export_error');
      var stats = library
          .lookupFunction<
            Pointer<Utf8> Function(Pointer<Void>),
            Pointer<Utf8> Function(Pointer<Void>)
          >('bt_video_export_stats');
      _cancelNative = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('bt_video_export_cancel');
      close = library
          .lookupFunction<
            Void Function(Pointer<Void>),
            void Function(Pointer<Void>)
          >('bt_video_export_close');
      _job = using((arena) {
        var request = arena<_ExportRequest>();
        request.ref
          ..source = source.toNativeUtf8(allocator: arena)
          ..target = output.path.toNativeUtf8(allocator: arena)
          ..shaders = shaders.join(';').toNativeUtf8(allocator: arena)
          ..filter = filter.toNativeUtf8(allocator: arena)
          ..format = format.muxer.toNativeUtf8(allocator: arena)
          ..width = size.width
          ..height = size.height
          ..fps = fps
          ..buildCancelEvent = _buildCancellation?.handle ?? nullptr
          ..buildCancelName =
              _buildCancellation?.name.toNativeUtf16(allocator: arena) ??
              nullptr;
        nativeStartUs = clock.elapsedMicroseconds;
        return start(request);
      });
      if (_job == nullptr) throw StateError('无法启动视频导出');
      while (state(_job) == 0) {
        if (_cancelled) _cancelNative!(_job);
        onProgress(progress(_job));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      observedEndUs = clock.elapsedMicroseconds;
      native = stats(_job).toDartString();
      seconds = progress(_job);
      var terminal = state(_job);
      if (terminal == 3) {
        throw StateError('视频导出失败：${error(_job).toDartString()}');
      }
      if (_cancelled || terminal == 2) return false;
      if (terminal != 1) throw StateError('未知的视频导出状态');
      close(_job);
      _job = nullptr;
      outputBytes = await output.exists() ? await output.length() : 0;
      if (outputBytes == 0) {
        throw StateError('导出未生成视频文件');
      }
      if (_cancelled) return false;
      // Publish only finalized output. Use a non-replacing rename for the
      // automatic path in case another export created it in the meantime.
      if (allowOverwrite) {
        await output.rename(destination);
      } else {
        var result = using(
          (arena) => MoveFile(
            PCWSTR(output.absolute.path.toNativeUtf16(allocator: arena)),
            PCWSTR(path.absolute(destination).toNativeUtf16(allocator: arena)),
          ),
        );
        if (!result.value) {
          if (result.error == ERROR_FILE_EXISTS ||
              result.error == ERROR_ALREADY_EXISTS) {
            throw StateError('目标文件已存在，请选择保存位置');
          }
          throw FileSystemException(
            '无法保存导出文件',
            destination,
            OSError('MoveFile', result.error),
          );
        }
      }
      outcome = 'published';
      return true;
    } catch (_) {
      outcome = 'failed';
      rethrow;
    } finally {
      clock.stop();
      if (_job != nullptr) close?.call(_job);
      _job = nullptr;
      _buildCancellation?.dispose();
      _buildCancellation = null;
      _cancelNative = null;
      try {
        var totalUs = clock.elapsedMicroseconds;
        var realtime = outcome == 'published' && totalUs > 0
            ? (seconds * Duration.microsecondsPerSecond / totalUs)
                  .toStringAsFixed(3)
            : 'n/a';
        BTLogTool.info(
          '视频导出 id=$id outcome=$outcome mode=${mode.name} '
          'size=${size.width}x${size.height} fps=$fps '
          'totalUs=$totalUs nativeStartUs=$nativeStartUs '
          'observedEndUs=$observedEndUs outputBytes=$outputBytes '
          'realtime=$realtime $native',
        );
      } catch (_) {
        // Diagnostic I/O must not affect publication or the original error.
      } finally {
        _running = false;
        try {
          if (staging != null && await staging.exists()) {
            await staging.delete(recursive: true);
          }
        } on FileSystemException catch (error) {
          BTLogTool.warn('视频导出临时目录清理失败 id=$id $error');
        }
      }
    }
  }
}

final class _ExportRequest extends Struct {
  external Pointer<Utf8> source;
  external Pointer<Utf8> target;
  external Pointer<Utf8> shaders;
  external Pointer<Utf8> filter;
  external Pointer<Utf8> format;
  @Int32()
  external int width;
  @Int32()
  external int height;
  @Double()
  external double fps;
  external Pointer<Void> buildCancelEvent;
  external Pointer<Utf16> buildCancelName;
}

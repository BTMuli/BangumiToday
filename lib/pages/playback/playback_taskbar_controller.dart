// Dart imports:
import 'dart:async';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:windows_taskbar/windows_taskbar.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../../store/playback_store.dart';
import 'playback_label.dart';

/// 仅独立 Windows 播放器使用；任务栏进度与缩略图按钮各自按状态去重。
class PlaybackTaskbarController {
  PlaybackTaskbarController(this.store, this.container, this.canInteract) {
    _channel.setMethodCallHandler(_handle);
  }

  final PlaybackStore store;
  final ProviderContainer container;
  final bool Function() canInteract;
  static const _channel = MethodChannel('bangumi_today/playback_taskbar');
  Timer? _timer;
  Future<void>? _pending;
  bool _visible = false;
  bool _handling = false;
  bool _exporting = false;
  double? _exportFraction;
  int _shellRevision = 0;
  bool _controlsFailed = false;
  bool _progressFailed = false;
  (bool, bool, bool, bool, bool)? _controls;
  (int, int?)? _progress;

  void start() {
    if (_visible) return;
    _visible = true;
    _controls = null;
    _progress = null;
    _timer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => refresh(),
    );
    refresh();
  }

  void setExportProgress(bool running, double? fraction) {
    _exporting = running;
    _exportFraction = fraction;
    refresh();
  }

  void refresh() {
    if (!_visible || _pending != null) return;
    _pending = _publish()
        .catchError((Object error) {
          BTLogTool.warn('同步播放器任务栏失败：$error');
        })
        .whenComplete(() => _pending = null);
  }

  Future<void> _publish() async {
    var revision = _shellRevision;
    var player = store.player;
    var hasMedia = store.current != null && player != null;
    var playing = hasMedia && player.state.playing;
    var enabled =
        hasMedia &&
        canInteract() &&
        !_exporting &&
        !store.loading &&
        !store.isOpening &&
        !_handling;
    var playlist = hasMedia ? container.read(playbackPlaylistProvider) : null;
    var position = playlist?.positionOf(store.index) ?? -1;
    var controls = (
      hasMedia,
      playing,
      enabled,
      enabled && position > 0,
      enabled && position >= 0 && position + 1 < playlist!.indices.length,
    );
    try {
      if (_controls != controls) {
        await _channel.invokeMethod<void>('setControls', [
          controls.$1,
          controls.$2,
          controls.$3,
          controls.$4,
          controls.$5,
        ]);
        if (revision == _shellRevision) _controls = controls;
      }
      _controlsFailed = false;
    } catch (error) {
      if (!_controlsFailed) BTLogTool.warn('更新播放器缩略图按钮失败：$error');
      _controlsFailed = true;
    }
    // 导出优先占用播放窗体的任务栏进度；其结束后恢复正在播放的视频。
    var duration = store.duration.inMilliseconds;
    var fraction = _exporting
        ? _exportFraction
        : hasMedia && duration > 0
        ? store.position.inMilliseconds / duration
        : null;
    var mode = _exporting
        ? (fraction == null
              ? TaskbarProgressMode.indeterminate
              : TaskbarProgressMode.normal)
        : !hasMedia
        ? TaskbarProgressMode.noProgress
        : fraction == null
        ? TaskbarProgressMode.indeterminate
        : playing
        ? TaskbarProgressMode.normal
        : TaskbarProgressMode.paused;
    var units = fraction != null && fraction.isFinite
        ? (fraction.clamp(0.0, 1.0) * 1000).round()
        : null;
    var progress = (mode, units);
    try {
      if (_progress != progress) {
        if (_progress?.$1 != mode) await WindowsTaskbar.setProgressMode(mode);
        if (units != null) await WindowsTaskbar.setProgress(units, 1000);
        if (revision == _shellRevision) _progress = progress;
      }
      _progressFailed = false;
    } catch (error) {
      if (!_progressFailed) BTLogTool.warn('更新播放器任务栏进度失败：$error');
      _progressFailed = true;
    }
  }

  Future<void> _handle(MethodCall call) async {
    if (call.method == 'taskbarCreated') {
      _shellRevision++;
      _controls = null;
      _progress = null;
      refresh();
      return;
    }
    if (call.method != 'thumbnailCommand' ||
        !_visible ||
        _handling ||
        !canInteract() ||
        _exporting ||
        store.loading ||
        store.isOpening ||
        store.current == null) {
      return;
    }
    var player = store.player;
    if (player == null) return;
    _handling = true;
    try {
      var command = call.arguments as int;
      if (command == 1) {
        if (player.state.playing) {
          await store.pause();
        } else {
          await player.play();
        }
      } else if (command == 0 || command == 2) {
        var playlist = container.read(playbackPlaylistProvider);
        var index = playlist.positionOf(store.index);
        var target = index + (command == 0 ? -1 : 1);
        if (index >= 0 && target >= 0 && target < playlist.indices.length) {
          await store.jump(playlist.indices[target]);
        }
      }
    } catch (error) {
      BTLogTool.warn('执行缩略图播放命令失败：$error');
    } finally {
      _handling = false;
      refresh();
    }
  }

  Future<void> stop() async {
    if (!_visible) return;
    _visible = false;
    _timer?.cancel();
    _timer = null;
    await _pending;
    try {
      await _channel.invokeMethod<void>('setControls', [
        false,
        false,
        false,
        false,
        false,
      ]);
    } catch (error) {
      BTLogTool.warn('清理播放器缩略图按钮失败：$error');
    }
    try {
      await WindowsTaskbar.setProgressMode(TaskbarProgressMode.noProgress);
    } catch (error) {
      BTLogTool.warn('清理播放器任务栏进度失败：$error');
    }
  }

  Future<void> dispose() async {
    await stop();
    _channel.setMethodCallHandler(null);
  }
}

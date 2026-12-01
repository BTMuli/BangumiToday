// Dart imports:
import 'dart:async';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:window_manager/window_manager.dart';

// Project imports:
import '../logging/log_tool.dart';

/// macOS 的菜单和窗口关闭入口；与菜单栏图标是否创建成功相互独立。
class MacDesktopService with WindowListener {
  MacDesktopService._();

  static final instance = MacDesktopService._();
  static const channel = MethodChannel('ink.btmuli/desktop');

  bool _initialized = false;
  bool _exiting = false;
  bool _closing = false;
  late Future<bool> Function() _readKeepRunning;
  late Future<void> Function() _openSettings;
  late Future<bool> Function() _requestExit;

  Future<void> initialize({
    required Future<bool> Function() readKeepRunning,
    required Future<void> Function() openSettings,
    required Future<bool> Function() requestExit,
  }) async {
    if (!Platform.isMacOS || _initialized) return;
    _readKeepRunning = readKeepRunning;
    _openSettings = openSettings;
    _requestExit = requestExit;
    _exiting = false;
    channel.setMethodCallHandler(_handleCommand);
    windowManager.addListener(this);
    try {
      await windowManager.setPreventClose(true);
      _initialized = true;
      await channel.invokeMethod<void>('setReady', true);
    } catch (_) {
      _initialized = false;
      channel.setMethodCallHandler(null);
      windowManager.removeListener(this);
      await windowManager.setPreventClose(false);
      rethrow;
    }
  }

  Future<Object?> _handleCommand(MethodCall call) async {
    if (call.method != 'openSettings') throw MissingPluginException();
    if (!_initialized || _exiting) return false;
    await _openSettings();
    if (await windowManager.isMinimized()) await windowManager.restore();
    if (_exiting) return false;
    await windowManager.show();
    if (!_exiting) await windowManager.focus();
    return true;
  }

  @override
  void onWindowClose() {
    if (!_initialized || _exiting || _closing) return;
    unawaited(_handleClose());
  }

  Future<void> _handleClose() async {
    _closing = true;
    try {
      var keepRunning = true;
      try {
        keepRunning = await _readKeepRunning();
      } catch (error) {
        BTLogTool.warn('读取 macOS 后台运行设置失败，保留后台任务：$error');
      }
      if (_exiting) return;
      if (keepRunning) {
        await windowManager.hide();
      } else {
        await _requestExit();
      }
    } catch (error, stackTrace) {
      BTLogTool.error(['关闭 macOS 窗口失败', '$error', '$stackTrace']);
    } finally {
      _closing = false;
    }
  }

  Future<void> prepareForExit() async {
    if (!Platform.isMacOS || !_initialized) return;
    _exiting = true;
    await channel.invokeMethod<void>('prepareForExit');
  }

  Future<void> dispose() async {
    if (!Platform.isMacOS || !_initialized) return;
    _exiting = true;
    _initialized = false;
    windowManager.removeListener(this);
    channel.setMethodCallHandler(null);
    await channel.invokeMethod<void>('setReady', false);
    await windowManager.setPreventClose(false);
  }
}

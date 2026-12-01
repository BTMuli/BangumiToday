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
  Future<bool> Function()? _performExit;

  /// 在主引擎启动服务前绑定退出清理，不依赖窗口或菜单已准备完成。
  /// 子引擎不调用此入口；AppDelegate 始终向主引擎请求清理。
  void attachApplicationExit(Future<bool> Function() performExit) {
    if (!Platform.isMacOS) return;
    _performExit = performExit;
    channel.setMethodCallHandler(_handleCommand);
  }

  /// 由 AppDelegate 合并原生退出请求并等待主引擎的清理结果。
  /// 不走 Flutter 默认的终止处理器，它会被最后创建的子引擎替换。
  Future<bool> requestApplicationExit() async {
    if (!Platform.isMacOS) return false;
    return await channel.invokeMethod<bool>('requestApplicationExit') ?? false;
  }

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
      // 菜单初始化失败仍保留启动时绑定的应用退出入口。
      if (_performExit == null) channel.setMethodCallHandler(null);
      windowManager.removeListener(this);
      await windowManager.setPreventClose(false);
      rethrow;
    }
  }

  Future<Object?> _handleCommand(MethodCall call) async {
    if (call.method == 'requestApplicationExit') {
      return await _performExit?.call() ?? false;
    }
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

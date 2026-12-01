// Dart imports:
import 'dart:async';
import 'dart:io';

// Package imports:
import 'package:win32_registry/win32_registry.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../network/macos_system_proxy.dart';
import '../network/platform_system_proxy.dart';
import '../network/system_proxy.dart';
import '../platform_capabilities.dart';

typedef SystemProxyChanged = Future<void> Function(SystemProxyConfig config);

/// 监听平台系统代理，并在有效配置变化时通知应用。
class SystemProxyWatchService {
  SystemProxyWatchService._();

  static final SystemProxyWatchService instance = SystemProxyWatchService._();

  static const _internetSettingsPath =
      r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';
  static const _debounceDuration = Duration(milliseconds: 400);

  RegistryKey? _key;
  RegistryChangeMonitor? _monitor;
  StreamSubscription<RegistryChangeEvent>? _subscription;
  StreamSubscription<void>? _macSubscription;
  bool _started = false;
  int _generation = 0;
  Timer? _debounceTimer;
  Future<void> _refreshQueue = Future.value();
  SystemProxyChanged? _onChanged;
  SystemProxyConfig? _lastConfig;

  /// Windows 监听注册表，macOS 监听 SystemConfiguration 原生通知。
  Future<void> start({required SystemProxyChanged onChanged}) async {
    if (!supportsSystemProxy || _started) return;
    _started = true;
    var generation = ++_generation;
    _onChanged = onChanged;
    if (Platform.isMacOS) {
      try {
        _macSubscription = MacSystemProxy.changes.listen(
          (_) => _scheduleRefresh(),
          onError: (Object error, StackTrace stackTrace) {
            BTLogTool.error(['macOS 系统代理监听失败', error.toString()]);
          },
        );
        _refreshQueue = _refreshQueue.then((_) => _refresh(generation));
        await _refreshQueue;
      } catch (_) {
        await stop();
        rethrow;
      }
      return;
    }

    RegistryKey? key;
    RegistryChangeMonitor? monitor;
    StreamSubscription<RegistryChangeEvent>? subscription;
    try {
      key = CURRENT_USER.open(_internetSettingsPath);
      monitor = RegistryChangeMonitor(key);
      subscription = monitor.events.listen(
        (_) => _scheduleRefresh(),
        onError: (Object error, StackTrace stackTrace) {
          BTLogTool.error([
            'Windows 系统代理监听失败',
            error.toString(),
            stackTrace.toString(),
          ]);
        },
      );
      await monitor.start();
      if (!_started || generation != _generation) {
        await subscription.cancel();
        await monitor.close();
        key.close();
        return;
      }

      _key = key;
      _monitor = monitor;
      _subscription = subscription;
      _onChanged = onChanged;
      var config = await readSystemProxyConfig();
      if (_started && generation == _generation) _lastConfig = config;
    } catch (_) {
      await subscription?.cancel();
      if (monitor != null && !monitor.isClosed) await monitor.close();
      key?.close();
      _started = false;
      _onChanged = null;
      rethrow;
    }
  }

  void _scheduleRefresh() {
    if (!_started) return;
    var generation = _generation;
    _debounceTimer?.cancel();
    _debounceTimer = Timer(_debounceDuration, () {
      _refreshQueue = _refreshQueue.then((_) => _refresh(generation));
    });
  }

  Future<void> _refresh(int generation) async {
    if (!_started || generation != _generation) return;
    try {
      var config = await readSystemProxyConfig();
      if (!_started || generation != _generation) return;
      if (config == _lastConfig) return;

      await _onChanged?.call(config);
      if (_started && generation == _generation) _lastConfig = config;
      BTLogTool.info('系统代理配置已实时刷新');
    } catch (error, stackTrace) {
      BTLogTool.error(['刷新系统代理失败', error.toString(), stackTrace.toString()]);
    }
  }

  /// 停止监听并释放原生通知、注册表及事件句柄。
  Future<void> stop() async {
    _started = false;
    _generation++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    await _macSubscription?.cancel();
    _macSubscription = null;
    await _subscription?.cancel();
    _subscription = null;

    var monitor = _monitor;
    _monitor = null;
    if (monitor != null && !monitor.isClosed) await monitor.close();

    _key?.close();
    _key = null;
    _onChanged = null;
    _lastConfig = null;
    await _refreshQueue;
  }
}

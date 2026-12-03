// Dart imports:
import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:ui' as ui show Size;

// Flutter imports:
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:win32/win32.dart';
import 'package:window_manager/window_manager.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import 'macos_desktop_service.dart';
import 'windows_tray_resources.dart';

/// 在 Dart 所在线程上派发 Win32 消息。
///
/// `windows/runner` 显式让 Dart 跑在独立的 UI 线程上（避免原生模态对话框阻塞
/// 界面），而托盘图标的消息窗口是在 Dart 里创建的，于是它属于这个没有 Win32
/// 消息循环的线程。Shell 投递的图标鼠标消息只会由该线程的消息循环派发，没有
/// 循环就永远到不了 Dart（nativeapi 用 isolateLocal 回调，必须在本线程派发），
/// 表现就是托盘左右键都没反应。这里按帧频率手动取出并派发消息。
class _TrayMessagePump {
  /// 创建消息泵，预分配复用同一条消息结构。
  _TrayMessagePump() : _message = calloc<MSG>();

  final Pointer<MSG> _message;

  Timer? _timer;

  /// 启动消息泵；重复调用不会叠加定时器。
  void start() {
    _timer ??= Timer.periodic(const Duration(milliseconds: 16), (_) => _pump());
  }

  /// 停止消息泵并释放消息结构。
  void dispose() {
    _timer?.cancel();
    _timer = null;
    free(_message);
  }

  void _pump() {
    while (PeekMessage(_message, null, 0, 0, PM_REMOVE)) {
      TranslateMessage(_message);
      DispatchMessage(_message);
    }
  }
}

/// 托盘原生能力抽象。
abstract interface class BTTrayAdapter {
  /// 创建托盘图标，并注册图标事件与右键菜单。
  ///
  /// 只有图标、菜单和监听器全部就绪后才返回，失败时抛出异常。
  void initialize({
    required String iconPath,
    String? iconBase64,
    required String toolTip,
    required Menu menu,
    required void Function(TrayIconEvent event) onEvent,
  });

  /// 弹出托盘右键菜单。
  ///
  /// Windows 上是 `TrackPopupMenu` 的模态循环，会阻塞到菜单关闭。
  void popUpContextMenu();

  /// 销毁托盘图标。
  void destroy();
}

/// [tray_manager] 的默认适配器。
class _TrayManagerAdapter implements BTTrayAdapter {
  _TrayManagerAdapter(this._windowsResources);

  final WindowsTrayResources? _windowsResources;
  TrayIcon? _trayIcon;
  Image? _icon;
  ListenerId? _listenerId;

  @override
  void initialize({
    required String iconPath,
    String? iconBase64,
    required String toolTip,
    required Menu menu,
    required void Function(TrayIconEvent event) onEvent,
  }) {
    var trayIcon = TrayIcon.create();
    if (trayIcon == null) {
      throw StateError('创建系统托盘图标失败');
    }
    try {
      _trayIcon = trayIcon;
      _windowsResources?.rememberTrayIcon(trayIcon);
      var icon = iconBase64 == null
          ? ImageAsset.fromAsset(iconPath) ?? Image.fromFile(iconPath)
          : Image.fromBase64(iconBase64);
      if (icon == null) {
        throw ArgumentError.value(iconPath, 'iconPath', '无法加载托盘图标');
      }
      _icon = icon;
      _windowsResources?.rememberImage(icon);
      trayIcon
        ..icon = icon
        ..setTooltip(toolTip);
      if (!Platform.isWindows) trayIcon.setContextMenu(menu);
      if (Platform.isMacOS && iconBase64 != null) {
        trayIcon
          ..isIconTemplate = true
          ..iconSize = const ui.Size(18, 18);
      }
      _listenerId = trayIcon.addListener(onEvent);
      _windowsResources?.rememberTrayIcon(trayIcon, listener: _listenerId!);
      // 图标配置完成后再交给系统，避免托盘短暂显示默认图标。
      trayIcon.setVisible(true);
    } catch (_) {
      // 图标已经创建，后续任一环节失败都要把它收回去，避免留下无人
      // 销毁的托盘图标。
      _trayIcon = trayIcon;
      destroy();
      rethrow;
    }
  }

  @override
  void popUpContextMenu() {
    _trayIcon?.openContextMenu();
  }

  @override
  void destroy() {
    var trayIcon = _trayIcon;
    if (trayIcon != null) {
      var listenerId = _listenerId;
      if (listenerId != null) {
        trayIcon.removeListener(listenerId);
        _listenerId = null;
      }
      trayIcon.dispose();
      _trayIcon = null;
    }
    _icon?.dispose();
    _icon = null;
  }
}

/// 窗口原生能力抽象，便于在单元测试中替换 [windowManager]。
abstract interface class BTWindowAdapter {
  /// 注册窗口事件监听器。
  void addListener(WindowListener listener);

  /// 移除窗口事件监听器。
  void removeListener(WindowListener listener);

  /// 设置是否拦截原生关闭事件。
  Future<void> setPreventClose(bool value);

  /// 显示窗口并恢复最小化状态。
  Future<void> show();

  /// 聚焦窗口。
  Future<void> focus();

  /// 隐藏窗口。
  Future<void> hide();
}

/// [window_manager] 的默认适配器。
class _WindowManagerAdapter implements BTWindowAdapter {
  @override
  void addListener(WindowListener listener) =>
      windowManager.addListener(listener);

  @override
  void removeListener(WindowListener listener) {
    windowManager.removeListener(listener);
  }

  @override
  Future<void> setPreventClose(bool value) =>
      windowManager.setPreventClose(value);

  @override
  Future<void> show() => windowManager.show();

  @override
  Future<void> focus() => windowManager.focus();

  @override
  Future<void> hide() => windowManager.hide();
}

/// 桌面托盘与主窗口生命周期服务。
///
/// 托盘监听器只在本服务中注册，页面通过初始化时注入的回调完成导航，避免
/// 原生生命周期与 Flutter 页面互相持有。
class BTDesktopTrayService with WindowListener {
  /// 创建默认的桌面托盘服务。
  BTDesktopTrayService()
    : _window = _WindowManagerAdapter(),
      _isSupported = Platform.isWindows || Platform.isMacOS,
      _isWindows = Platform.isWindows,
      _now = DateTime.now,
      _doubleClickWindow = const Duration(milliseconds: 500);

  /// 全局服务实例。
  static final BTDesktopTrayService instance = BTDesktopTrayService();

  static const String showMainKey = 'show_main';
  static const String openBmfKey = 'open_bmf';
  static const String openDownloadKey = 'open_download';
  static const String exitAppKey = 'exit_app';

  static const _windowsMenu = MethodChannel('bangumi_today/tray_menu');

  final WindowsTrayResources? _windowsResources =
      kDebugMode && Platform.isWindows ? WindowsTrayResources() : null;
  late final BTTrayAdapter _tray = _TrayManagerAdapter(_windowsResources);
  final BTWindowAdapter _window;
  final bool _isSupported;
  final bool _isWindows;
  final DateTime Function() _now;
  final Duration _doubleClickWindow;

  Future<bool> Function()? _readMinimizeToTray;
  Future<void> Function()? _onOpenMain;
  Future<void> Function()? _onOpenBmf;
  Future<void> Function()? _onOpenDownload;
  Future<bool> Function()? _onExit;

  bool _initialized = false;
  bool _trayCreated = false;
  bool _listenersRegistered = false;
  bool _closePrevented = false;
  bool _windowActionInProgress = false;
  bool _closeActionInProgress = false;
  bool _exitRequested = false;
  DateTime? _lastLeftClick;
  DateTime? _ignoreClicksUntil;
  Menu? _menu;
  final _menuItems = <({MenuItem item, ListenerId listener})>[];
  Future<void>? _contextMenuFuture;
  _TrayMessagePump? _messagePump;

  /// 服务是否已完成托盘初始化。
  bool get isInitialized => _initialized;

  /// 初始化托盘、菜单和窗口关闭拦截。
  ///
  /// 只有图标、菜单和监听器全部准备成功后才启用窗口关闭拦截；初始化失败
  /// 会向上抛出，由启动流程记录并继续显示普通窗口。
  /// [onExit] 返回 false 表示退出取消，允许再次从托盘请求退出。
  Future<void> initialize({
    required Future<bool> Function() readMinimizeToTray,
    required Future<void> Function() onOpenMain,
    required Future<void> Function() onOpenBmf,
    Future<void> Function()? onOpenDownload,
    required Future<bool> Function() onExit,
    String windowsIconPath = 'assets/images/tray/tray_icon.ico',
    String macIconPath = 'assets/images/logo.png',
  }) async {
    if (!_isSupported || _initialized) return;
    if (_isWindows && onOpenDownload == null) {
      throw ArgumentError(
        'Windows tray requires a download navigation callback',
      );
    }

    _readMinimizeToTray = readMinimizeToTray;
    _onOpenMain = onOpenMain;
    _onOpenBmf = onOpenBmf;
    _onOpenDownload = onOpenDownload;
    _onExit = onExit;
    _lastLeftClick = null;
    _ignoreClicksUntil = null;
    _contextMenuFuture = null;
    _exitRequested = false;

    try {
      await _windowsResources?.recover();
      if (_isWindows) {
        // 热重启后关闭上一轮面板，再接管原生菜单事件。
        await _windowsMenu.invokeMethod<void>('hide');
        _windowsMenu.setMethodCallHandler((call) async {
          if (call.method == 'action') {
            _onTrayMenuItemClick(call.arguments as String);
          }
        });
      }
      _menu = _buildMenu();
      String? iconBase64;
      if (!_isWindows) {
        iconBase64 = await MacDesktopService.channel.invokeMethod<String>(
          'menuBarIcon',
        );
      }
      _tray.initialize(
        iconPath: _isWindows ? windowsIconPath : macIconPath,
        iconBase64: iconBase64,
        toolTip: 'BangumiToday',
        menu: _menu!,
        onEvent: _onTrayIconEvent,
      );
      _trayCreated = true;

      // macOS 的关闭语义由独立服务处理，即使菜单栏图标初始化失败也可从 Dock 恢复。
      if (_isWindows) {
        _window.addListener(this);
        _listenersRegistered = true;
        await _window.setPreventClose(true);
        _closePrevented = true;
      }
      _initialized = true;
      BTLogTool.info('系统托盘初始化完成');
      if (_isWindows) {
        _messagePump = _TrayMessagePump()..start();
      }
    } catch (error, stackTrace) {
      await _cleanupAfterFailedInitialize();
      BTLogTool.error(['系统托盘初始化失败', error.toString(), stackTrace.toString()]);
      rethrow;
    }
  }

  Menu _buildMenu() {
    var menu = Menu.create();
    if (menu == null) {
      throw StateError('创建系统托盘菜单失败');
    }
    _menu = menu;
    _windowsResources?.rememberMenu(menu);
    menu.addItem(_buildMenuItem(showMainKey, '打开主界面'));
    menu.addSeparator();
    menu.addItem(_buildMenuItem(openBmfKey, 'BMF'));
    if (_onOpenDownload != null) {
      menu.addItem(_buildMenuItem(openDownloadKey, '下载'));
    }
    menu.addSeparator();
    menu.addItem(_buildMenuItem(exitAppKey, '退出应用'));
    return menu;
  }

  /// 创建菜单项，点击后按 [key] 路由回本服务。
  MenuItem _buildMenuItem(String key, String label) {
    var item = MenuItem.createWithLabelAndType(label, MenuItemType.normal);
    if (item == null) {
      throw StateError('创建系统托盘菜单项 $label 失败');
    }
    ListenerId? listener;
    try {
      _windowsResources?.rememberMenuItem(item);
      listener = item.addListener((event) {
        if (event is MenuItemClickedEvent) _onTrayMenuItemClick(key);
      });
      _windowsResources?.rememberMenuItem(item, listener: listener);
      _menuItems.add((item: item, listener: listener));
      return item;
    } catch (_) {
      if (listener != null) item.removeListener(listener);
      item.dispose();
      rethrow;
    }
  }

  Future<void> _cleanupAfterFailedInitialize() async {
    await _disposeWindowsMenu();
    if (_listenersRegistered) {
      _window.removeListener(this);
      _listenersRegistered = false;
    }
    if (_closePrevented) {
      await _setPreventCloseSafely(false);
      _closePrevented = false;
    }
    if (_trayCreated) {
      await _destroyTraySafely();
      _trayCreated = false;
    }
    _destroyMenuSafely();
    _stopMessagePump();
    _windowsResources?.dispose();
  }

  /// 停止托盘操作，保留消息泵和窗口关闭拦截直到持久化清理完成。
  Future<void> prepareForExit() async {
    _exitRequested = true;
    await _waitForContextMenuToClose();
    if (_isWindows) await _windowsMenu.invokeMethod<void>('hide');
  }

  /// 注销监听器、关闭关闭拦截并销毁托盘图标。
  Future<void> dispose() async {
    await _waitForContextMenuToClose();
    await _disposeWindowsMenu();
    _lastLeftClick = null;
    _ignoreClicksUntil = null;
    _contextMenuFuture = null;
    _initialized = false;
    if (_listenersRegistered) {
      _window.removeListener(this);
      _listenersRegistered = false;
    }
    if (_closePrevented) {
      await _setPreventCloseSafely(false);
      _closePrevented = false;
    }
    if (_trayCreated) {
      await _destroyTraySafely();
      _trayCreated = false;
    }
    _destroyMenuSafely();
    _stopMessagePump();
    _windowsResources?.dispose();
  }

  Future<void> _disposeWindowsMenu() async {
    if (!_isWindows) return;
    try {
      await _windowsMenu.invokeMethod<void>('hide');
    } catch (error, stackTrace) {
      BTLogTool.warn(['关闭托盘面板失败', '$error', '$stackTrace']);
    } finally {
      _windowsMenu.setMethodCallHandler(null);
    }
  }

  void _destroyMenuSafely() {
    for (var entry in _menuItems) {
      try {
        entry.item.removeListener(entry.listener);
        entry.item.dispose();
      } catch (error, stackTrace) {
        BTLogTool.warn(['销毁托盘菜单项失败', '$error', '$stackTrace']);
      }
    }
    _menuItems.clear();
    try {
      _menu?.dispose();
    } catch (error, stackTrace) {
      BTLogTool.warn(['销毁托盘菜单失败', '$error', '$stackTrace']);
    }
    _menu = null;
  }

  Future<void> _setPreventCloseSafely(bool value) async {
    try {
      await _window.setPreventClose(value);
    } catch (error, stackTrace) {
      BTLogTool.warn([
        '设置窗口关闭拦截失败',
        value.toString(),
        error.toString(),
        stackTrace.toString(),
      ]);
    }
  }

  Future<void> _destroyTraySafely() async {
    try {
      _tray.destroy();
    } catch (error, stackTrace) {
      BTLogTool.warn(['销毁系统托盘失败', error.toString(), stackTrace.toString()]);
    }
  }

  void _stopMessagePump() {
    _messagePump?.dispose();
    _messagePump = null;
  }

  /// 处理托盘图标事件。
  ///
  /// 左右键单击都弹出菜单，左键双击打开主窗口。
  void _onTrayIconEvent(TrayIconEvent event) {
    switch (event) {
      case TrayIconClickedEvent():
        _onTrayIconClicked();
      case TrayIconDoubleClickedEvent():
        _onTrayIconDoubleClicked();
      case TrayIconRightClickedEvent():
        _onTrayIconRightClicked();
    }
  }

  /// 左键单击弹出菜单，两次单击落在 [_doubleClickWindow] 内视为双击。
  ///
  /// Windows 在原生双击事件之后还会补发一次单击事件，落在
  /// [_ignoreClicksUntil] 内的单击直接忽略，避免重复判定成双击。
  void _onTrayIconClicked() {
    if (!_initialized || _exitRequested) return;
    var now = _now();
    var ignoreClicksUntil = _ignoreClicksUntil;
    if (ignoreClicksUntil != null && !now.isAfter(ignoreClicksUntil)) return;
    _ignoreClicksUntil = null;
    var previous = _lastLeftClick;
    if (previous != null &&
        now.difference(previous) >= Duration.zero &&
        now.difference(previous) <= _doubleClickWindow) {
      _lastLeftClick = null;
      unawaited(_showMainWindow());
      return;
    }
    _lastLeftClick = now;
    _openContextMenu();
  }

  /// 左键双击：打开主窗口。
  ///
  /// macOS 只会送达该事件，Windows 上还会伴随两次单击事件。
  void _onTrayIconDoubleClicked() {
    if (!_initialized || _exitRequested) return;
    _lastLeftClick = null;
    _ignoreClicksUntil = _now().add(_doubleClickWindow);
    unawaited(_showMainWindow());
  }

  /// 右键单击：弹出托盘菜单。
  void _onTrayIconRightClicked() {
    if (!_initialized || _exitRequested) return;
    _lastLeftClick = null;
    _ignoreClicksUntil = null;
    _openContextMenu();
  }

  void _openContextMenu() {
    var menuFuture = _showContextMenu();
    _contextMenuFuture = menuFuture;
    unawaited(menuFuture);
  }

  Future<void> _showContextMenu() async {
    try {
      if (_isWindows) {
        await _windowsMenu.invokeMethod<void>('show');
      } else {
        _tray.popUpContextMenu();
      }
    } catch (error, stackTrace) {
      BTLogTool.warn(['打开系统托盘菜单失败', error.toString(), stackTrace.toString()]);
    }
  }

  void _onTrayMenuItemClick(String key) {
    if (!_initialized || _exitRequested) return;
    _lastLeftClick = null;
    _ignoreClicksUntil = null;
    switch (key) {
      case showMainKey:
        unawaited(_showMainWindow());
        return;
      case openBmfKey:
        unawaited(_openPage(_onOpenBmf));
        return;
      case openDownloadKey:
        unawaited(_openPage(_onOpenDownload));
        return;
      case exitAppKey:
        unawaited(_requestExit());
        return;
    }
  }

  Future<void> _openPage(Future<void> Function()? callback) async {
    if (callback == null || _windowActionInProgress) return;
    _windowActionInProgress = true;
    try {
      await callback();
      await _showWindow();
    } catch (error, stackTrace) {
      BTLogTool.error(['托盘导航失败', error.toString(), stackTrace.toString()]);
    } finally {
      _windowActionInProgress = false;
    }
  }

  Future<void> _showMainWindow() async {
    if (_windowActionInProgress) return;
    _windowActionInProgress = true;
    try {
      await _onOpenMain?.call();
      await _showWindow();
    } catch (error, stackTrace) {
      BTLogTool.error(['显示主窗口失败', error.toString(), stackTrace.toString()]);
    } finally {
      _windowActionInProgress = false;
    }
  }

  Future<void> _showWindow() async {
    // 单击已打开面板，双击恢复主窗口前先收起它，避免两个窗口同时显示。
    if (_isWindows) await _windowsMenu.invokeMethod<void>('hide');
    await _window.show();
    await _window.focus();
  }

  @override
  void onWindowClose() {
    if (!_initialized || _closeActionInProgress || _exitRequested) return;
    unawaited(_handleWindowClose());
  }

  Future<void> _handleWindowClose() async {
    if (_closeActionInProgress || _exitRequested) return;
    _closeActionInProgress = true;
    try {
      // 调试期间关闭窗口应真正退出，避免开发进程仍驻留在系统托盘中。
      if (kDebugMode) {
        await _requestExit();
        return;
      }

      var minimizeToTray = true;
      try {
        minimizeToTray = await _readMinimizeToTray!();
      } catch (error, stackTrace) {
        BTLogTool.warn([
          '读取关闭后最小化到托盘配置失败，按默认开启处理',
          error.toString(),
          stackTrace.toString(),
        ]);
      }
      if (minimizeToTray) {
        await _window.hide();
      } else {
        await _requestExit();
      }
    } catch (error, stackTrace) {
      BTLogTool.error(['处理窗口关闭事件失败', error.toString(), stackTrace.toString()]);
    } finally {
      _closeActionInProgress = false;
    }
  }

  Future<void> _requestExit() async {
    if (_exitRequested) return;
    _exitRequested = true;
    try {
      // tray_manager 在 Windows 上用 TrackPopupMenu 弹出菜单，该方法会卡住
      // 平台线程直到菜单关闭。菜单点击回调会在这段嵌套消息循环里送达，
      // 此时若立刻 hide/destroy 窗口或托盘，主窗体会无响应直到菜单返回。
      await _waitForContextMenuToClose();
      // main.dart hides the window after playback has saved and unmounted.
      // Hiding here can prevent the frames needed to detach the video surface.
      if (!await (_onExit?.call() ?? Future.value(false))) {
        _exitRequested = false;
      }
    } catch (error, stackTrace) {
      _exitRequested = false;
      BTLogTool.error(['退出应用失败', error.toString(), stackTrace.toString()]);
    }
  }

  Future<void> _waitForContextMenuToClose() async {
    var menuFuture = _contextMenuFuture;
    if (menuFuture == null) return;
    try {
      await menuFuture.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      BTLogTool.warn('等待系统托盘菜单关闭超时，继续退出');
    } catch (_) {}
  }
}

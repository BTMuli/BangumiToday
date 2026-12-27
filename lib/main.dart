// Dart imports:
import 'dart:async';
import 'dart:io';
import 'dart:ui';

// Flutter imports:
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// Package imports:
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:system_theme/system_theme.dart';
import 'package:window_manager/window_manager.dart';

// Project imports:
import 'app.dart';
import 'core/cache/cache_manager.dart';
import 'core/container.dart';
import 'core/logging/log_tool.dart';
import 'core/platform_capabilities.dart';
import 'core/services/app_data_retention_service.dart';
import 'core/services/app_link_service.dart';
import 'core/services/application_exit_coordinator.dart';
import 'core/services/bangumi_oauth_coordinator.dart';
import 'core/services/bangumi_token_service.dart';
import 'core/services/bmf_rss_service.dart';
import 'core/services/bt_engine_client.dart';
import 'core/services/bt_lan/lan_service.dart';
import 'core/services/desktop_tray_service.dart';
import 'core/services/download_service.dart';
import 'core/services/macos_desktop_service.dart';
import 'core/services/notification_service.dart';
import 'core/services/playback_shader_cache_service.dart';
import 'core/services/playback_tensorrt_precompile.dart';
import 'core/services/playback_window_service.dart';
import 'core/services/system_proxy_watch_service.dart';
import 'core/services/windows_app_protocol.dart';
import 'core/utils/window_effect.dart';
import 'database/app/app_config.dart';
import 'database/bt_hive.dart';
import 'database/bt_sqlite.dart';
import 'pages/playback/playback_window.dart';
import 'providers/bangumi_providers.dart';
import 'request/bangumi/bangumi_api.dart';
import 'request/core/client.dart';
import 'request/mikan/mikan_api.dart';
import 'store/bgm_user_hive.dart';
import 'store/bmf_store.dart';
import 'store/bt_download_store.dart';
import 'store/nav_store.dart';
import 'store/playback_store.dart';
import 'store/tracker_hive.dart';
import 'ui/bt_dialog.dart';
import 'widgets/shell/splash.dart';

final _applicationExit = ApplicationExitCoordinator(
  cleanup: _performApplicationExit,
  onCancelled: PlaybackTensorRtPrecompile.resumeAfterCancelledExit,
);
Timer? _rssStartupTimer;
Future<void>? _mainStartup;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 桌面端始终显示交互高亮，避免触摸事件后鼠标悬停背景消失。
  FocusManager.instance.highlightStrategy =
      FocusHighlightStrategy.alwaysTraditional;
  // 每个独立窗口都有自己的 Dart isolate，必须在分派入口前安装处理器。
  _configureErrorHandling();
  if (supportsPlaybackWindow) {
    var window = await WindowController.fromCurrentEngine();
    if (window.arguments.isNotEmpty) {
      await startPlaybackWindow(window);
      return;
    }
  }
  ApplicationExitCoordinator.bindMain(_applicationExit);
  MacDesktopService.instance.attachApplicationExit(_exitApplication);
  // 主服务初始化与退出清理不能同时操作存储或下载引擎。
  _mainStartup = _startMainApplication();
  await _mainStartup;
}

Future<void> _startMainApplication() async {
  AppLifecycleListener(
    onExitRequested: () async {
      return await _exitApplication()
          ? AppExitResponse.exit
          : AppExitResponse.cancel;
    },
  );

  await Future.wait([
    windowManager.ensureInitialized(),
    initializeWindowMaterial(),
    SystemTheme.accentColor.load(),
  ]);

  // 首帧前读取主题模式并应用窗口材质，让启动加载页与窗口背景在深浅主题下
  // 都与应用主题一致，避免启动阶段先出现白屏。
  var themeMode = ThemeMode.system;
  String? storageError;
  try {
    await BTLogTool.init();
    await BTSqlite.init();
    themeMode = await BtsAppConfig().readThemeMode();
    await applyWindowMaterial(dark: _resolveDark(themeMode));
  } catch (error, stackTrace) {
    _reportUnhandledError(error, stackTrace);
    if (!BTSqlite.isInitialized) storageError = error.toString();
  }

  WindowOptions windowOpts = const WindowOptions(
    title: kDebugMode ? 'BangumiToday[Dev]' : 'BangumiToday',
    size: Size(1280, 720),
    center: true,
  );
  await windowManager.waitUntilReadyToShow(
    (windowOpts),
    () async => await windowManager.show(),
  );

  _runApp(BTSplashScreen(errorMessage: storageError, themeMode: themeMode));
  if (storageError != null) return;

  try {
    await _initBackgroundServices();
    if (Platform.isWindows) {
      // Freeze the preferred backend before any settings or child Player
      // becomes available. Later preferences are for the next process.
      await globalContainer
          .read(playbackStoreProvider)
          .initializeRendererSelection();
    }
    if (supportsPlaybackWindow) {
      globalContainer.read(playbackWindowServiceProvider);
    }
    await _runOptionalService('macOS 桌面菜单', () async {
      await MacDesktopService.instance.initialize(
        readKeepRunning: BtsAppConfig().readMinimizeToTray,
        openSettings: () async {
          globalContainer.read(navStoreProvider.notifier).goToSettings();
        },
        requestExit: _requestApplicationExit,
      );
    });
    await _initDesktopTray();
    _runApp(const BTApp());
  } catch (error, stackTrace) {
    _reportUnhandledError(error, stackTrace);
    _runApp(
      BTSplashScreen(errorMessage: error.toString(), themeMode: themeMode),
    );
  }
}

Future<void> _initDesktopTray() async {
  await _runOptionalService('系统托盘', () async {
    await BTDesktopTrayService.instance.initialize(
      readMinimizeToTray: BtsAppConfig().readMinimizeToTray,
      onOpenMain: () async {},
      onOpenBmf: () async {
        globalContainer.read(navStoreProvider.notifier).goToBmf();
      },
      onOpenDownload: supportsDownloadEngine
          ? () async {
              globalContainer.read(navStoreProvider.notifier).goToDownload();
            }
          : null,
      onExit: _requestApplicationExit,
    );
  });
}

/// macOS 的显式退出由 AppDelegate 向主引擎请求清理，再批准原生终止。
Future<bool> _requestApplicationExit() async {
  if (!Platform.isMacOS) return _exitApplication();
  return MacDesktopService.instance.requestApplicationExit();
}

Future<bool> _exitApplication() => _applicationExit.request();

Future<bool> _performApplicationExit() async {
  try {
    await _mainStartup;
  } catch (error) {
    BTLogTool.warn('主窗口启动未完成，清理已创建的资源：$error');
  }
  var playbackWindow =
      supportsPlaybackWindow &&
          globalContainer.read(playbackWindowServiceProvider.exists)
      ? globalContainer.read(playbackWindowServiceProvider)
      : null;
  if (Platform.isWindows && playbackWindow != null) {
    var childPrecompiling = await playbackWindow.isTensorRtPrecompiling();
    if ((childPrecompiling || PlaybackTensorRtPrecompile.isRunning) &&
        !await _confirmExitDuringTensorRtPrecompile()) {
      return false;
    }
    await PlaybackTensorRtPrecompile.stopForExit();
  }

  // 先移除视频与控制条，使其取消流监听；隐藏窗口后可能不再绘制帧。
  var playbackReleased = await _runExitStep(
    '播放器',
    playbackWindow?.shutdown ??
        () async {
          if (globalContainer.read(playbackStoreProvider.exists)) {
            await globalContainer.read(playbackStoreProvider).shutdown();
          }
        },
    // 播放器为队列、存储、界面与原生释放分别控制退出预算。
    timeout: null,
  );
  if (!playbackReleased) {
    // Keep the database, channels and engines alive while the child still
    // owns accepted writes or native teardown. Destroying them can crash mpv.
    BTLogTool.error('播放器清理未完成，已取消应用退出');
    await _runExitStep('显示主窗口', () async {
      await windowManager.show();
      await windowManager.focus();
    });
    return false;
  }
  // 后台页面的 Riverpod 查询订阅可能处于暂停状态。先卸载 Consumer，
  // 再释放容器和数据库，避免 Drift 等待无法送达的 stream done 事件。
  var interfaceDetached = await _runExitStep('移除主界面', () async {
    runApp(
      ExcludeSemantics(
        excluding: Platform.isWindows,
        child: const SizedBox.shrink(),
      ),
    );
    // runApp 会安排 warm-up frame，已隐藏的窗口也能完成卸载。
    await WidgetsBinding.instance.endOfFrame;
  });
  if (!interfaceDetached) {
    _runApp(const BTApp());
    return false;
  }
  // 托盘导航会读取容器。退出期间停止交互，但保留消息泵和关闭拦截。
  await _runExitStep('停止托盘交互', BTDesktopTrayService.instance.prepareForExit);
  await _runExitStep(
    '停止 macOS 桌面交互',
    MacDesktopService.instance.prepareForExit,
  );
  // 主界面已卸载，随后停止仍可能访问 provider 或持久化数据的服务。
  await _runExitStep('隐藏主窗口', windowManager.hide);
  await _runExitStep('系统代理监听', SystemProxyWatchService.instance.stop);
  await _runExitStep('Shader 缓存维护', PlaybackShaderCacheService.instance.stop);
  await _runExitStep(
    '数据留存维护',
    AppDataRetentionService.instance.stop,
    timeout: null,
  );
  if (kDebugMode) {
    await _runExitStep('Windows 协议还原', restoreWindowsAppProtocol);
  }
  await _runExitStep('BMF RSS 服务', () async {
    _rssStartupTimer?.cancel();
    _rssStartupTimer = null;
    await BmfRssService.instance.stop();
  }, timeout: null);
  await _runExitStep('App Link 服务', AppLinkService.instance.dispose);
  await _runExitStep('局域网共享', BTLanService.instance.shutdown, timeout: null);
  await _runExitStep(
    'BT 下载引擎',
    BtEngineClient.instance.shutdown,
    // shutdown 自己控制完整的退出预算，并在超时后终止、回收进程。
    timeout: null,
  );
  await _runExitStep('网络客户端', () async {
    BtrClient.disposeAll();
  });
  await _runExitStep('账号存储', () async {
    if (globalContainer.read(bgmUserStoreProvider.exists)) {
      await globalContainer.read(bgmUserStoreProvider.notifier).settleWrites();
    }
  }, timeout: null);
  await _runExitStep('应用状态', () async {
    globalContainer.dispose();
  });
  // 容器销毁会取消所有查询订阅（包括暂停的订阅），随后才关闭 Drift。
  var sqliteClosed = await _runExitStep(
    'SQLite',
    BTSqlite.close,
    timeout: null,
  );
  var hiveClosed = await _runExitStep('Hive', BTHiveTool.close, timeout: null);
  if (Platform.isWindows && sqliteClosed && hiveClosed) {
    if (_applicationExit.restartRequested) {
      // Launch only a waiting helper after playback and persistence cleanup.
      // The helper cannot start the new app until this process has exited.
      await _runExitStep('准备应用重启', () async {
        await Process.start(Platform.resolvedExecutable, [
          '--bangumi-restart-wait',
          pid.toString(),
        ], mode: ProcessStartMode.detached);
      });
    }
    // Only arm after playback, downloads and storage have finished. A Dart
    // timer cannot interrupt a blocked FFI call or native engine destructor.
    await _runExitStep('原生退出超时保护', () async {
      await const MethodChannel(
        'bangumi_today/application_exit',
      ).invokeMethod<void>('armExitTimeout');
    });
  }
  await _runExitStep('系统托盘', BTDesktopTrayService.instance.dispose);
  if (Platform.isMacOS) {
    await _runExitStep('macOS 桌面菜单', MacDesktopService.instance.dispose);
    // AppDelegate 等待本次清理结果后批准终止；此处不再次请求退出。
  } else {
    await _runExitStep('主窗口', windowManager.destroy);
  }
  return true;
}

Future<bool> _confirmExitDuringTensorRtPrecompile() async {
  if (await windowManager.isMinimized()) await windowManager.restore();
  await windowManager.show();
  await windowManager.focus();
  var context = BTApp.navigatorKey.currentState?.overlay?.context;
  if (context == null || !context.mounted) return false;
  return showConfirmAction(
    context,
    title: 'TensorRT 正在预编译',
    content: '退出前需要停止预编译。已完成的引擎会保留，下次可以继续编译。',
    confirmText: '停止并退出',
    cancelText: '继续编译',
  );
}

Future<bool> _runExitStep(
  String name,
  Future<void> Function() action, {
  Duration? timeout = const Duration(seconds: 5),
}) async {
  var elapsed = Stopwatch()..start();
  BTLogTool.info('$name 退出清理开始');
  try {
    var step = action();
    await (timeout == null ? step : step.timeout(timeout));
    BTLogTool.info('$name 退出清理完成，耗时 ${elapsed.elapsedMilliseconds}ms');
    return true;
  } on TimeoutException {
    BTLogTool.warn('$name 退出清理超时');
  } catch (error, stackTrace) {
    BTLogTool.error(['$name 退出清理失败', error.toString(), stackTrace.toString()]);
  }
  return false;
}

/// 根据主题模式解析窗口深浅色
bool _resolveDark(ThemeMode mode) {
  return switch (mode) {
    ThemeMode.dark => true,
    ThemeMode.light => false,
    ThemeMode.system =>
      WidgetsBinding.instance.platformDispatcher.platformBrightness ==
          Brightness.dark,
  };
}

Future<void> _initBackgroundServices() async {
  // Log / SQLite 已在首帧 Splash 前完成，这里不再重复 await。
  unawaited(_runOptionalService('Windows 协议注册', registerWindowsAppProtocol));
  AppLinkService.instance.start();
  BangumiOAuthCoordinator.instance.attach();

  var appConfig = BtsAppConfig();
  var bangumiMirrors = await appConfig.readBangumiMirrors();
  BtrBangumiApi.setBaseUrl(bangumiMirrors.apiUrl);
  BtrBangumiApi.setUsePrivateApi(await appConfig.readBangumiUsePrivateApi());
  BtrBangumiApi.setSiteBaseUrl(bangumiMirrors.siteUrl);
  BtrBangumiApi.setImageBaseUrl(bangumiMirrors.imageUrl);
  BtrBangumiApi.setMirrorCatalog(bangumiMirrors.catalog);
  BtrMikanApi.setBaseUrl(await appConfig.readMikanUrl());
  await BtrClient.configureSystemProxy(
    await appConfig.readUseSystemProxy(),
    settings: await appConfig.readProxySettings(),
  );
  BgmUserHive.attach(globalContainer.read(bgmUserStoreProvider.notifier));
  // 进壳前只打开 nav；用户 / tracker 盒延到首帧后。
  await BTHiveTool.initNav();
  var trackerStore = globalContainer.read(trackerStoreProvider.notifier);
  var btDownloadConfig = await appConfig.readBtDownloadConfig();
  var useDownloadSystemProxy = await appConfig.readUseDownloadSystemProxy();
  var themeMode = await appConfig.readThemeMode();

  Future<void> prepareSatelliteStores() async {
    await BTHiveTool.initSatelliteBoxes();
    await trackerStore.init();
  }

  unawaited(_runOptionalService('Hive 卫星盒', prepareSatelliteStores));
  unawaited(
    _runOptionalService('Bangumi Token 预刷新', () async {
      await prepareSatelliteStores();
      await BangumiTokenService.instance.ensureFresh();
    }),
  );

  if (supportsSystemProxy) {
    unawaited(
      _runOptionalService('系统代理监听', () async {
        await SystemProxyWatchService.instance.start(
          onChanged: (proxy) async {
            BtrClient.refreshSystemProxy(proxy);
            if (!await appConfig.readUseDownloadSystemProxy()) return;
            if (!(await appConfig.readProxySettings()).useSystemProxy) {
              return;
            }

            var engine = BtEngineClient.instance;
            if (engine.isReady) {
              await engine.configureProxy(proxy.toEngineJson(enabled: true));
            }
          },
        );
      }),
    );
  }

  unawaited(
    Future.wait([
      _runOptionalService('下载服务', BTDownloadTool.init),
      _runOptionalService('通知服务', BTNotifierTool.init),
      if (supportsDownloadEngine && btDownloadConfig.engineEnabled)
        _runOptionalService('BT 下载引擎', () async {
          await prepareSatelliteStores();
          await BtEngineClient.instance.start(
            config: btDownloadConfig.toEngineJson(
              additionalTrackers: trackerStore.effectiveTrackers,
            ),
            proxy: await appConfig.buildDownloadProxyConfig(
              enabled: useDownloadSystemProxy,
            ),
          );
          // 引擎退出时任务会被标成暂停，启动时继续下载或做种未完成的任务。
          var resumed = await globalContainer
              .read(btDownloadStoreProvider.notifier)
              .resumeUnfinishedTasks();
          if (resumed > 0) {
            BTLogTool.info('启动时自动继续 $resumed 个下载或做种未完成的任务');
          }
        }),
    ]),
  );

  if (supportsDownloadEngine) {
    unawaited(
      _runOptionalService('Tracker 自动更新', () async {
        await prepareSatelliteStores();
        await trackerStore.checkUpdate();
      }),
    );
  }

  unawaited(_runOptionalService('应用缓存', BTCacheManager.instance.init));
  unawaited(
    _runOptionalService('数据留存维护', AppDataRetentionService.instance.start),
  );
  unawaited(
    _runOptionalService('Shader 缓存', PlaybackShaderCacheService.instance.start),
  );

  unawaited(
    _runOptionalService(
      '窗口特效',
      () => applyWindowMaterial(
        dark: switch (themeMode) {
          ThemeMode.dark => true,
          ThemeMode.light => false,
          ThemeMode.system =>
            PlatformDispatcher.instance.platformBrightness == Brightness.dark,
        },
      ),
    ),
  );

  // Let the first frame become interactive before the bulk RSS refresh.
  _rssStartupTimer = Timer(
    const Duration(seconds: 3),
    () => unawaited(
      _runOptionalService(
        'BMF RSS 服务',
        () => BmfRssService.instance.start(
          readCollectionEps: (subject) async {
            var collection = await globalContainer
                .read(bangumiRepositoryProvider)
                .getLocalCollection(subject);
            var total = collection?.subject.eps;
            return (total != null && total > 0) ? total : null;
          },
          onNotifyOpen: (subjects) {
            var navigation = globalContainer.read(
              bmfNavigationProvider.notifier,
            );
            if (subjects.length == 1) {
              navigation.selectSubject(subjects.single);
            } else {
              navigation.openPendingUpdates();
            }
            globalContainer.read(navStoreProvider.notifier).setCurIndex(1);
          },
        ),
      ),
    ),
  );
}

void _runApp(Widget child) {
  // 临时规避 Windows 可访问性语义树更新导致的引擎崩溃，包含启动页和所有弹窗。
  // 上游 workaround：https://github.com/flutter/flutter/issues/175041
  runApp(
    ExcludeSemantics(
      excluding: Platform.isWindows,
      child: UncontrolledProviderScope(
        container: globalContainer,
        child: child,
      ),
    ),
  );
}

Future<void> _runOptionalService(
  String name,
  Future<void> Function() initialize,
) async {
  try {
    await initialize();
  } catch (error, stackTrace) {
    BTLogTool.error(['$name 初始化失败', error.toString(), stackTrace.toString()]);
  }
}

void _configureErrorHandling() {
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    _reportUnhandledError(
      details.exception,
      details.stack ?? StackTrace.current,
    );
  };

  PlatformDispatcher.instance.onError = (error, stackTrace) {
    _reportUnhandledError(error, stackTrace);
    return true;
  };
}

void _reportUnhandledError(Object error, StackTrace stackTrace) {
  BTLogTool.error(['未处理异常', error.toString(), stackTrace.toString()]);
}

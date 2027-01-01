// Dart imports:
import 'dart:async';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:cached_network_image/cached_network_image.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:window_manager/window_manager.dart';

// Project imports:
import '../../controller/progress_controller.dart';
import '../../core/constants/app_constants.dart';
import '../../core/logging/log_tool.dart';
import '../../core/platform_capabilities.dart';
import '../../core/services/app_link_service.dart';
import '../../core/services/bangumi_oauth_coordinator.dart';
import '../../core/services/playback_window_service.dart';
import '../../core/utils/get_theme_label.dart';
import '../../models/bangumi/bangumi_oauth_model.dart';
import '../../models/hive/nav_model.dart';
import '../../pages/app_setting/app_setting_page.dart';
import '../../pages/bangumi_home/bangumi_home_page.dart';
import '../../pages/download/download_page.dart';
import '../../pages/playback/playback_actions.dart';
import '../../pages/playback/playback_page.dart';
import '../../pages/rss_bmf/rss_bmf_page.dart';
import '../../pages/user_collection/user_collection_page.dart';
import '../../providers/app_providers.dart';
import '../../request/bangumi/bangumi_api.dart';
import '../../request/bangumi/bangumi_oauth.dart';
import '../../ui/bt_dialog.dart';
import '../../ui/bt_infobar.dart';
import '../../ui/bt_oauth_notice.dart';
import 'macos_glass_surface.dart';
import 'nav_page_factory.dart';
import 'nav_page_stack.dart';

/// 应用导航
class NavWidget extends ConsumerStatefulWidget {
  /// 构造函数
  const NavWidget({super.key});

  @override
  ConsumerState<NavWidget> createState() => _NavWidgetState();
}

/// 导航状态
class _NavWidgetState extends ConsumerState<NavWidget>
    with AutomaticKeepAliveClientMixin {
  /// moreFlyoutController
  final FlyoutController flyoutMore = FlyoutController();

  // 路由描述在切页时保持不变，更新标题或替换搜索内容时会生成新实例。
  List<NavRouteDescriptor>? _routes;
  String? _imageMirror;
  var _paneItems = Map<NavRouteDescriptor, PaneItem>.identity();

  /// 认证相关客户端
  final BtrBangumiOauth apiOauth = BtrBangumiOauth();

  /// 应用链接订阅
  StreamSubscription<Uri>? _appLinkSubscription;

  bool _playbackErrorFramePending = false;
  bool _isLoggingIn = false;
  static const _taskbarChannel = MethodChannel('bangumi_today/main_taskbar');

  /// 进度条
  late ProgressController progress = ProgressController();

  /// 保存状态
  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();

    _appLinkSubscription = AppLinkService.instance.stream.listen(
      _handleAppLink,
    );
    if (Platform.isWindows) {
      _taskbarChannel.setMethodCallHandler(_handleTaskbarCommand);
      unawaited(_setTaskbarVisible(true));
    }
  }

  Future<void> _setTaskbarVisible(bool visible) async {
    try {
      await _taskbarChannel.invokeMethod<void>('setVisible', visible);
    } catch (error) {
      BTLogTool.warn('更新主窗口缩略图快捷按钮失败：$error');
    }
  }

  Future<void> _handleTaskbarCommand(MethodCall call) async {
    if (!mounted || call.method != 'thumbnailCommand') return;
    try {
      var command = call.arguments as int;
      var nav = ref.read(navStoreProvider.notifier);
      switch (command) {
        case 0:
          nav.goToBmf();
        case 1:
          nav.goToDownload();
        case 2:
          nav.goToSettings();
        default:
          return;
      }
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (error) {
      BTLogTool.warn('执行主窗口缩略图快捷操作失败：$error');
    }
  }

  void _handleAppLink(Uri uri) {
    if (uri.scheme.toLowerCase() == BTAppConstants.urlScheme &&
        uri.host.toLowerCase() == BTAppConstants.subjectPath) {
      var subjectId = uri.pathSegments.isNotEmpty
          ? uri.pathSegments.first
          : null;
      if (subjectId != null) {
        var id = int.tryParse(subjectId);
        if (id != null) {
          ref
              .read(navStoreProvider.notifier)
              .addNavItemB(type: '条目', subject: id);
        }
      }
    }
  }

  void _schedulePlaybackWindowError() {
    if (!supportsPlaybackWindow) return;
    var error = ref.watch(
      playbackWindowServiceProvider.select((service) => service.error),
    );
    if (error == null || _playbackErrorFramePending) return;
    _playbackErrorFramePending = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _playbackErrorFramePending = false;
      if (!mounted) return;
      var windows = ref.read(playbackWindowServiceProvider);
      var message = windows.error;
      if (message == null) return;
      windows.clearError();
      unawaited(BtInfobar.error(context, message));
    });
  }

  /// dispose
  @override
  void dispose() {
    if (Platform.isWindows) {
      _taskbarChannel.setMethodCallHandler(null);
      unawaited(_setTaskbarVisible(false));
    }
    if (_isLoggingIn) BangumiOAuthCoordinator.instance.cancel();
    apiOauth.client.dispose();
    _appLinkSubscription?.cancel();
    flyoutMore.dispose();
    super.dispose();
  }

  /// 展示设置flyout
  void showOptionsFlyout() {
    flyoutMore.showFlyout(
      placementMode: FlyoutPlacementMode.rightCenter,
      additionalOffset: 8,
      forceAvailableSpace: true,
      barrierDismissible: true,
      dismissOnPointerMoveAway: false,
      dismissWithEsc: true,
      builder: (context) => MenuFlyout(
        items: [
          if (supportsPlaybackWindow) buildPlaybackWindowItem(),
          buildResetWinItem(),
          buildPinWinItem(),
        ],
      ),
    );
  }

  /// 退出登录
  Future<void> logoutUser() async {
    await ref.read(bgmUserStoreProvider.notifier).deleteUser();
    if (mounted) {
      await BtInfobar.success(context, '已成功退出登录');
    }
  }

  /// 刷新用户信息
  Future<void> freshUserInfo() async {
    if (progress.isShow) {
      progress.update(title: '获取用户信息', text: '正在获取用户信息', progress: null);
    } else {
      progress = ProgressWidget.show(context, title: '获取用户信息');
    }
    if (ref.read(bgmUserStoreProvider).accessToken == null) {
      progress.end();
      if (mounted) await BtInfobar.error(context, '未找到访问令牌');
      return;
    }
    var userResp = await ref.read(bangumiRepositoryProvider).getUserInfo();
    if (userResp.code != 0 || userResp.data == null) {
      progress.end();
      if (mounted) await showRespErr(userResp, context);
      return;
    }
    await ref.read(bgmUserStoreProvider.notifier).updateUser(userResp.data!);
    if (!mounted) {
      progress.end();
      return;
    }
    var user = userResp.data!;
    progress.update(title: '获取用户信息成功', text: '用户信息：${user.nickname}');
    progress.end();
    await BtInfobar.success(context, '成功获取[${user.id}]${user.nickname}信息');
  }

  /// 认证用户
  Future<void> oauthUser() async {
    var coordinator = BangumiOAuthCoordinator.instance;
    if (_isLoggingIn || coordinator.isAuthorizing || progress.isShow) return;
    if (!await showBangumiLoginNotice(context)) return;
    if (!mounted) return;
    _isLoggingIn = true;
    var authProgress = ProgressWidget.show(
      context,
      title: '登录 Bangumi',
      text: '正在打开浏览器授权页面',
      onCancel: coordinator.cancel,
      cancelText: '取消授权',
    );
    progress = authProgress;
    try {
      var res = await coordinator.authorize(
        apiOauth,
        onProgress: (text) => authProgress.update(text: text),
      );
      if (!mounted || res.code == 499) return;
      if (res.code != 0 || res.data == null) {
        authProgress.end();
        await showRespErr(res, context);
        return;
      }
      authProgress.onCancel = null;
      authProgress.update(text: '保存授权信息');
      var at = res.data as BangumiOauthTokenGetData;
      await ref
          .read(bgmUserStoreProvider.notifier)
          .updateTokenSet(
            newSession: true,
            accessToken: at.accessToken,
            refreshToken: at.refreshToken,
            expiresIn: at.expiresIn,
          );
      if (mounted) await freshUserInfo();
    } catch (error) {
      BTLogTool.error('用户登录失败：$error');
      authProgress.end();
      if (mounted) await BtInfobar.error(context, '登录失败，请重试');
    } finally {
      authProgress.end();
      _isLoggingIn = false;
    }
  }

  /// 构建打开播放窗口项
  MenuFlyoutItem buildPlaybackWindowItem() {
    return MenuFlyoutItem(
      leading: const Icon(FluentIcons.play),
      text: const Text('打开播放窗口'),
      onPressed: _openPlaybackWindow,
    );
  }

  Future<void> _openPlaybackWindow() async {
    try {
      await ref.read(playbackWindowServiceProvider).open();
    } catch (error) {
      if (mounted) await reportPlaybackError(context, ref, error);
    }
  }

  /// 构建重置窗口大小项
  MenuFlyoutItem buildResetWinItem() {
    return MenuFlyoutItem(
      leading: const Icon(FluentIcons.reset_device),
      text: const Text('重置窗口大小'),
      onPressed: () async {
        var size = await windowManager.getSize();
        var target = const Size(1280, 720);
        if (size == target) {
          if (mounted) await BtInfobar.warn(context, '无需重置大小！');
          return;
        }
        await windowManager.setSize(target);
        if (mounted) await BtInfobar.success(context, '已成功重置窗口大小！');
      },
    );
  }

  /// 构建置顶窗口项
  MenuFlyoutItem buildPinWinItem() {
    return MenuFlyoutItem(
      leading: const Icon(FluentIcons.pinned_solid),
      text: const Text('窗口置顶/取消置顶'),
      onPressed: () async {
        var isAlwaysOnTop = await windowManager.isAlwaysOnTop();
        await windowManager.setAlwaysOnTop(!isAlwaysOnTop);
        var str = isAlwaysOnTop ? '取消置顶' : '置顶';
        if (mounted) await BtInfobar.success(context, '$str成功');
      },
    );
  }

  /// 构建主题模式项
  PaneItemAction buildThemeModeItem() {
    var config = getThemeModeConfig(ref.watch(themeModeProvider));
    return PaneItemAction(
      icon: Icon(config.icon),
      title: Text(config.label),
      onTap: () async {
        await ref.read(appStoreProvider.notifier).setThemeMode(config.next);
      },
    );
  }

  /// 获取常量项
  List<PaneItem> getConstItems() {
    var user = ref.watch(bgmUserStoreProvider.select((state) => state.user));
    if (user != null) {
      ref.watch(appStoreProvider.select((state) => state.bangumiMirrorCatalog));
    }
    return [
      PaneItem(
        icon: Image.asset('assets/images/platforms/bangumi-favicon.ico'),
        title: const Text('Bangumi-首页'),
        body: const BangumiHomePage(),
      ),
      PaneItem(
        icon: Image.asset('assets/images/logo.png', height: 16),
        title: const Text('RSS & BMF'),
        body: const RssBmfPage(),
      ),
      if (supportsDownloadEngine)
        PaneItem(
          icon: const Icon(FluentIcons.cloud_download),
          title: const Text('下载管理'),
          body: const DownloadPage(),
        ),
      user == null
          ? PaneItemAction(
              icon: const Icon(FluentIcons.account_management),
              title: const Text('未登录'),
              onTap: () async => oauthUser(),
            )
          : PaneItem(
              icon: CachedNetworkImage(
                imageUrl: BtrBangumiApi.rewriteUrl(user.avatar.small),
                width: 18,
                height: 18,
                placeholder: (_, _) => const ProgressRing(),
                errorWidget: (_, _, _) => const Icon(FluentIcons.error),
              ),
              title: Text(user.nickname),
              body: const UserCollectionPage(),
            ),
      if (!supportsPlaybackWindow)
        PaneItem(
          icon: const Icon(FluentIcons.play),
          title: const Text('播放'),
          body: const PlaybackPage(),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    ref.listen(navStoreProvider.select((store) => store.pageReleaseHint), (
      previous,
      next,
    ) {
      if (previous == null || next == previous) return;
      unawaited(BtInfobar.info(context, '较早打开的页面已释放'));
    });
    var store = ref.watch(navStoreProvider);
    var notifier = ref.read(navStoreProvider.notifier);
    var items = [
      ...getConstItems(),
      ..._dynamicPaneItems(store, notifier).values,
    ];
    _schedulePlaybackWindowError();
    // Fluent 只给页面编号；store 的固定位置也包含登录动作。
    var paneIndices = <int>[
      for (var i = 0; i < items.length; i++)
        if (items[i] is! PaneItemAction && items[i].body != null) i,
      items.length,
    ];
    var selected = paneIndices.indexOf(store.curIndex);
    if (selected < 0) {
      // 登出或热重载移除当前页后，回到首页并同步导航状态。
      selected = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(navStoreProvider).curIndex == store.curIndex) {
          ref.read(navStoreProvider.notifier).setCurIndex(paneIndices.first);
        }
      });
    }
    var selectedKey = store.pageKeyForIndex(paneIndices[selected]);
    var content = MacGlassSurface(
      role: MacGlassRole.sidebar,
      child: NavPageStack(
        key: const ValueKey('nav-page-stack'),
        selectedKey: selectedKey,
        pages: _stackPages(store, items, selectedKey),
      ),
    );
    return NavigationPaneTheme.merge(
      // 展开动画期间面板会短暂以紧凑宽度布局磁贴，图标列默认
      // 左右各 12 的内边距会把「图标 + 标题 + 关闭」行挤出溢出，
      // 收窄到 8 后两种宽度都能排下。
      data: const NavigationPaneThemeData(
        iconPadding: EdgeInsetsDirectional.symmetric(horizontal: 8),
      ),
      child: NavigationView(
        paneBodyBuilder: (_, _) => content,
        pane: NavigationPane(
          selected: selected,
          onChanged: (index) => ref
              .read(navStoreProvider.notifier)
              .setCurIndex(paneIndices[index]),
          displayMode: PaneDisplayMode.compact,
          items: items,
          footerItems: [
            _FlyoutPaneItemAction(
              controller: flyoutMore,
              icon: const Icon(FluentIcons.graph_symbol),
              title: const Text('更多设置'),
              onTap: showOptionsFlyout,
            ),
            buildThemeModeItem(),
            PaneItem(
              icon: const Icon(FluentIcons.settings),
              title: const Text('应用设置'),
              body: const SettingPage(),
            ),
          ],
        ),
      ),
    );
  }

  Map<NavRouteDescriptor, PaneItem> _dynamicPaneItems(
    BTNavState store,
    BTNavNotifier notifier,
  ) {
    var mirror = ref.watch(
      appStoreProvider.select((state) => state.bangumiImageUrl),
    );
    if (identical(_routes, store.navItems) && _imageMirror == mirror) {
      return _paneItems;
    }
    var items = Map<NavRouteDescriptor, PaneItem>.identity();
    for (var route in store.navItems) {
      var cached = _imageMirror == mirror ? _paneItems[route] : null;
      items[route] =
          cached ??
          buildNavPaneItem(
            route,
            actions: _closeActions(notifier, route),
            appBody: notifier.appPageBodyFor(route),
          );
    }
    _imageMirror = mirror;
    _routes = store.navItems;
    _paneItems = items;
    return items;
  }

  NavPageCloseActions _closeActions(
    BTNavNotifier notifier,
    NavRouteDescriptor route,
  ) {
    return NavPageCloseActions(
      onClose: () => notifier.removeNavItem(
        route.title,
        type: route.type,
        param: route.param,
      ),
      onCloseOthers: () => notifier.removeNavItemOthers(route.param),
      onCloseAll: notifier.removeAllNavItems,
    );
  }

  List<NavPageEntry> _stackPages(
    BTNavState store,
    List<PaneItem> items,
    String selectedKey,
  ) {
    var alive = store.aliveKeys;
    var entries = <NavPageEntry>[];
    for (var i = 0; i < items.length; i++) {
      var item = items[i];
      if (item is PaneItemAction || item.body == null) continue;
      var key = store.pageKeyForIndex(i);
      if (alive.contains(key) || key == selectedKey) {
        entries.add(NavPageEntry(pageKey: key, body: item.body!));
      }
    }
    const settingsKey = BTNavNotifier.settingsPageKey;
    if (alive.contains(settingsKey) || selectedKey == settingsKey) {
      entries.add(
        const NavPageEntry(pageKey: settingsKey, body: SettingPage()),
      );
    }
    return entries;
  }
}

/// 以完整导航按钮为锚点，避免 flyout 遮挡按钮边缘。
class _FlyoutPaneItemAction extends PaneItemAction {
  _FlyoutPaneItemAction({
    required this.controller,
    required super.icon,
    required super.title,
    required super.onTap,
  });

  final FlyoutController controller;

  @override
  Widget build({
    required BuildContext context,
    required bool selected,
    required VoidCallback? onPressed,
    required PaneDisplayMode? displayMode,
    required int itemIndex,
    bool? autofocus,
    bool showTextOnTop = true,
    int depth = 0,
  }) {
    return FlyoutTarget(
      controller: controller,
      child: super.build(
        context: context,
        selected: selected,
        onPressed: onPressed,
        displayMode: displayMode,
        itemIndex: itemIndex,
        autofocus: autofocus,
        showTextOnTop: showTextOnTop,
        depth: depth,
      ),
    );
  }
}

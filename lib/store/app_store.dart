// Package imports:
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:system_theme/system_theme.dart';

// Project imports:
import '../core/constants/app_constants.dart';
import '../core/logging/log_tool.dart';
import '../database/app/app_config.dart';
import '../models/app/bangumi_mirror.dart';
import '../models/app/proxy_settings.dart';
import '../models/app/rss_selection_behavior.dart';
import '../request/bangumi/bangumi_api.dart';
import '../request/core/client.dart';
import '../request/mikan/mikan_api.dart';
import 'bt_download_store.dart';

/// 应用状态提供者
final appStoreProvider = NotifierProvider<BTAppStore, BTAppSettings>(
  BTAppStore.new,
);

/// 启动页与主窗口使用同一次数据库读取，之后的主题切换由 appStore 管理。
final startupThemeProvider = FutureProvider<ThemeMode>((ref) async {
  try {
    return await BtsAppConfig().readThemeMode();
  } catch (error) {
    BTLogTool.warn('读取启动主题失败，跟随系统：$error');
    return ThemeMode.system;
  }
});

/// 应用设置状态：主题、镜像地址与开关。
///
/// 只保存可比较的配置值，SQLite 访问与客户端配置留在 [BTAppStore]。
class BTAppSettings {
  /// 构造函数
  const BTAppSettings({
    this.themeMode = ThemeMode.system,
    this.accentColor,
    this.mikanRss = BTAppConstants.defaultMikanMirror,
    this.bangumiUrl = BTAppConstants.defaultBangumiApiBaseUrl,
    this.bangumiUsePrivateApi = false,
    this.bangumiSiteUrl = BTAppConstants.defaultBangumiSiteBaseUrl,
    this.bangumiImageUrl = BTAppConstants.defaultBangumiImageBaseUrl,
    this.bangumiMirrorCatalog = const BangumiMirrorCatalog(),
    this.minimizeToTray = true,
    this.useSystemProxy = false,
    this.proxySettings = const ProxySettings(),
    this.rssSelectionBehavior = RssSelectionBehavior.replace,
    this.loaded = false,
  });

  /// 主题
  final ThemeMode themeMode;

  /// 主题色；为空表示使用系统主题色。
  final AccentColor? accentColor;

  /// MikanRss
  final String mikanRss;

  /// Bangumi API 镜像地址
  final String bangumiUrl;

  /// 非官方 API 是否采用新版接口；官方 API 始终采用新版接口。
  final bool bangumiUsePrivateApi;

  /// Bangumi 网页镜像地址。
  final String bangumiSiteUrl;

  /// Bangumi 图片镜像地址。
  final String bangumiImageUrl;

  final BangumiMirrorCatalog bangumiMirrorCatalog;

  String bangumiMirrorUrl(BangumiMirrorType type) => switch (type) {
    BangumiMirrorType.site => bangumiSiteUrl,
    BangumiMirrorType.api => bangumiUrl,
    BangumiMirrorType.image => bangumiImageUrl,
  };

  BTAppSettings withBangumiMirrorUrl(BangumiMirrorType type, String url) =>
      switch (type) {
        BangumiMirrorType.site => copyWith(bangumiSiteUrl: url),
        BangumiMirrorType.api => copyWith(bangumiUrl: url),
        BangumiMirrorType.image => copyWith(bangumiImageUrl: url),
      };

  /// 关闭主窗口后是否隐藏到系统托盘。
  final bool minimizeToTray;

  /// 是否启用应用代理；保留已有设置键，代理来源由 proxySettings 决定。
  final bool useSystemProxy;

  final ProxySettings proxySettings;

  /// 搜索选中 RSS 时默认替换全部已有源，或保留已有源并新增。
  final RssSelectionBehavior rssSelectionBehavior;

  /// 是否已从数据库读取完成。
  final bool loaded;

  /// 实际生效的主题色：系统主题模式下跟随系统。
  AccentColor get effectiveAccentColor {
    if (themeMode == ThemeMode.system) {
      return SystemTheme.accentColor.accent.toAccentColor();
    }
    return accentColor ?? Colors.blue.toAccentColor();
  }

  /// 拷贝
  BTAppSettings copyWith({
    ThemeMode? themeMode,
    AccentColor? accentColor,
    String? mikanRss,
    String? bangumiUrl,
    bool? bangumiUsePrivateApi,
    String? bangumiSiteUrl,
    String? bangumiImageUrl,
    BangumiMirrorCatalog? bangumiMirrorCatalog,
    bool? minimizeToTray,
    bool? useSystemProxy,
    ProxySettings? proxySettings,
    RssSelectionBehavior? rssSelectionBehavior,
    bool? loaded,
  }) {
    return BTAppSettings(
      themeMode: themeMode ?? this.themeMode,
      accentColor: accentColor ?? this.accentColor,
      mikanRss: mikanRss ?? this.mikanRss,
      bangumiUrl: bangumiUrl ?? this.bangumiUrl,
      bangumiUsePrivateApi: bangumiUsePrivateApi ?? this.bangumiUsePrivateApi,
      bangumiSiteUrl: bangumiSiteUrl ?? this.bangumiSiteUrl,
      bangumiImageUrl: bangumiImageUrl ?? this.bangumiImageUrl,
      bangumiMirrorCatalog: bangumiMirrorCatalog ?? this.bangumiMirrorCatalog,
      minimizeToTray: minimizeToTray ?? this.minimizeToTray,
      useSystemProxy: useSystemProxy ?? this.useSystemProxy,
      proxySettings: proxySettings ?? this.proxySettings,
      rssSelectionBehavior: rssSelectionBehavior ?? this.rssSelectionBehavior,
      loaded: loaded ?? this.loaded,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! BTAppSettings) return false;
    return themeMode == other.themeMode &&
        accentColor == other.accentColor &&
        mikanRss == other.mikanRss &&
        bangumiUrl == other.bangumiUrl &&
        bangumiUsePrivateApi == other.bangumiUsePrivateApi &&
        bangumiSiteUrl == other.bangumiSiteUrl &&
        bangumiImageUrl == other.bangumiImageUrl &&
        bangumiMirrorCatalog == other.bangumiMirrorCatalog &&
        minimizeToTray == other.minimizeToTray &&
        useSystemProxy == other.useSystemProxy &&
        proxySettings == other.proxySettings &&
        rssSelectionBehavior == other.rssSelectionBehavior &&
        loaded == other.loaded;
  }

  @override
  int get hashCode => Object.hash(
    themeMode,
    accentColor,
    mikanRss,
    bangumiUrl,
    bangumiUsePrivateApi,
    bangumiSiteUrl,
    bangumiImageUrl,
    bangumiMirrorCatalog,
    minimizeToTray,
    useSystemProxy,
    proxySettings,
    rssSelectionBehavior,
    loaded,
  );
}

/// 应用状态
class BTAppStore extends Notifier<BTAppSettings> {
  /// 应用配置数据库
  final BtsAppConfig sqlite = BtsAppConfig();

  bool _disposed = false;
  late Future<void> _ready;

  /// 启动流程只等待主题模式与网络客户端就绪。
  Future<void> get ready => _ready;
  late final Future<void> preferencesReady = _loadPreferences();

  @override
  BTAppSettings build() {
    ref.onDispose(() => _disposed = true);
    // 设置是异步读取的，先给出默认值，读取完成后整体替换，避免逐项通知
    // 造成主题与镜像地址的中间态。
    _ready = Future.microtask(_loadStartupSettings);
    return const BTAppSettings();
  }

  Future<void> _loadStartupSettings() async {
    if (_disposed) return;
    var themeMode = await ref.read(startupThemeProvider.future);
    var bangumiMirrors = await sqlite.readBangumiMirrors();
    var bangumiUsePrivateApi = await sqlite.readBangumiUsePrivateApi();
    var mikanRss = await sqlite.readMikanUrl();
    var useSystemProxy = await sqlite.readUseSystemProxy();
    var proxySettings = await sqlite.readProxySettings();

    BtrBangumiApi.setBaseUrl(bangumiMirrors.apiUrl);
    BtrBangumiApi.setUsePrivateApi(bangumiUsePrivateApi);
    BtrBangumiApi.setSiteBaseUrl(bangumiMirrors.siteUrl);
    BtrBangumiApi.setImageBaseUrl(bangumiMirrors.imageUrl);
    BtrBangumiApi.setMirrorCatalog(bangumiMirrors.catalog);
    BtrMikanApi.setBaseUrl(mikanRss);
    await BtrClient.configureSystemProxy(
      useSystemProxy,
      settings: proxySettings,
    );
    if (_disposed) return;

    state = BTAppSettings(
      themeMode: themeMode,
      mikanRss: BtrMikanApi.baseUrl,
      bangumiUrl: bangumiMirrors.apiUrl,
      bangumiUsePrivateApi: bangumiUsePrivateApi,
      bangumiSiteUrl: bangumiMirrors.siteUrl,
      bangumiImageUrl: bangumiMirrors.imageUrl,
      bangumiMirrorCatalog: bangumiMirrors.catalog,
      useSystemProxy: useSystemProxy,
      proxySettings: proxySettings,
      loaded: true,
    );
  }

  /// 与窗口和托盘初始化并行。单个偏好读取失败时保留默认值。
  Future<void> _loadPreferences() async {
    await ready;
    if (_disposed) return;
    Future<T> read<T>(Future<T> Function() load, T fallback) async {
      try {
        return await load();
      } catch (error) {
        BTLogTool.warn('读取应用偏好失败：$error');
        return fallback;
      }
    }

    var (accent, minimize, selection) = await (
      read(sqlite.readAccentColor, state.accentColor),
      read(sqlite.readMinimizeToTray, state.minimizeToTray),
      read(sqlite.readRssSelectionBehavior, state.rssSelectionBehavior),
    ).wait;
    if (_disposed) return;
    state = state.copyWith(
      accentColor: accent,
      minimizeToTray: minimize,
      rssSelectionBehavior: selection,
    );
  }

  /// 设置主题：写入成功后才替换状态。
  Future<void> setThemeMode(ThemeMode value) async {
    await sqlite.writeThemeMode(value);
    state = state.copyWith(themeMode: value);
  }

  /// 设置主题色：写入成功后才替换状态。
  Future<void> setAccentColor(AccentColor value) async {
    await preferencesReady;
    await sqlite.writeAccentColor(value);
    state = state.copyWith(accentColor: value);
  }

  /// 设置MikanRss：写入成功后才替换状态。
  Future<void> setMikanRss(String value) async {
    BtrMikanApi.setBaseUrl(value);
    var normalized = BtrMikanApi.baseUrl;
    await sqlite.writeMikanUrl(normalized);
    state = state.copyWith(mikanRss: normalized);
  }

  /// 设置关闭后最小化到托盘配置。
  Future<void> setMinimizeToTray(bool value) async {
    await preferencesReady;
    await sqlite.writeMinimizeToTray(value);
    state = state.copyWith(minimizeToTray: value);
  }

  /// 设置搜索 RSS 的默认行为，写入成功后更新状态。
  Future<void> setRssSelectionBehavior(RssSelectionBehavior value) async {
    await preferencesReady;
    await sqlite.writeRssSelectionBehavior(value);
    state = state.copyWith(rssSelectionBehavior: value);
  }

  /// 设置是否使用所选代理；写入失败时回滚客户端配置并保留原状态。
  Future<void> setUseSystemProxy(bool value) async {
    var previous = state.useSystemProxy;
    try {
      await BtrClient.configureSystemProxy(
        value,
        settings: state.proxySettings,
      );
      await sqlite.writeUseSystemProxy(value);
    } catch (error, stackTrace) {
      try {
        await BtrClient.configureSystemProxy(
          previous,
          settings: state.proxySettings,
        );
      } catch (rollbackError) {
        BTLogTool.warn('回滚系统代理设置失败：$rollbackError');
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    state = state.copyWith(useSystemProxy: value);
  }

  /// 保存代理来源并立即更新应用和下载引擎；失败时恢复原配置。
  Future<void> setProxySettings(ProxySettings value) async {
    var next = ProxySettings.fromJson(value.toJson());
    var previous = state.proxySettings;
    var enabled = state.useSystemProxy;
    var downloadStore = ref.read(btDownloadStoreProvider.notifier);
    try {
      await BtrClient.configureSystemProxy(enabled, settings: next);
      await downloadStore.refreshProxy(await next.resolve());
      await sqlite.writeProxySettings(next);
    } catch (error, stackTrace) {
      try {
        await BtrClient.configureSystemProxy(enabled, settings: previous);
        await downloadStore.refreshProxy(await previous.resolve());
      } catch (rollbackError) {
        BTLogTool.warn('回滚代理配置失败：$rollbackError');
      }
      Error.throwWithStackTrace(error, stackTrace);
    }
    state = state.copyWith(proxySettings: next);
  }

  /// 设置 Bangumi API 镜像地址：写入成功后才替换状态。
  Future<void> setBangumiUrl(String value) =>
      setBangumiMirror(BangumiMirrorType.api, value);

  Future<void> setBangumiUsePrivateApi(bool value) async {
    await sqlite.writeBangumiUsePrivateApi(value);
    BtrBangumiApi.setUsePrivateApi(value);
    state = state.copyWith(bangumiUsePrivateApi: value);
  }

  /// 单独设置网页镜像，写入成功后更新客户端和状态。
  Future<void> setBangumiSiteUrl(String value) =>
      setBangumiMirror(BangumiMirrorType.site, value);

  /// 单独设置图片镜像，写入成功后更新客户端和状态。
  Future<void> setBangumiImageUrl(String value) =>
      setBangumiMirror(BangumiMirrorType.image, value);

  Future<void> setBangumiMirror(BangumiMirrorType type, String value) async {
    var normalized = type.normalize(value);
    await sqlite.write(type.configKey, normalized);
    _applyBangumiMirror(type, normalized);
    state = state.withBangumiMirrorUrl(type, normalized);
  }

  Future<void> saveBangumiMirror(
    BangumiMirrorType type,
    BangumiMirror mirror, {
    String? originalUrl,
  }) async {
    var catalog = state.bangumiMirrorCatalog.save(
      type,
      mirror,
      originalUrl: originalUrl,
    );
    await _saveBangumiMirrorCatalog(type, catalog, mirror.url);
  }

  Future<void> deleteBangumiMirror(BangumiMirrorType type, String url) async {
    var catalog = state.bangumiMirrorCatalog.remove(type, url);
    var selectedUrl = state.bangumiMirrorUrl(type);
    await _saveBangumiMirrorCatalog(
      type,
      catalog,
      selectedUrl == url ? type.defaultUrl : selectedUrl,
    );
  }

  Future<void> _saveBangumiMirrorCatalog(
    BangumiMirrorType type,
    BangumiMirrorCatalog catalog,
    String selectedUrl,
  ) async {
    await sqlite.writeBangumiMirrorCatalog(
      catalog,
      type: type,
      selectedUrl: selectedUrl,
    );
    BtrBangumiApi.setMirrorCatalog(catalog);
    _applyBangumiMirror(type, selectedUrl);
    state = state
        .withBangumiMirrorUrl(type, selectedUrl)
        .copyWith(bangumiMirrorCatalog: catalog);
  }

  void _applyBangumiMirror(BangumiMirrorType type, String url) {
    switch (type) {
      case BangumiMirrorType.site:
        BtrBangumiApi.setSiteBaseUrl(url);
      case BangumiMirrorType.api:
        BtrBangumiApi.setBaseUrl(url);
      case BangumiMirrorType.image:
        BtrBangumiApi.setImageBaseUrl(url);
    }
  }

  /// 首页修仙模式（本地凌晨 6 点换日）。
  Future<bool> readCalendarNightMode() => sqlite.readCalendarNightMode();

  /// 保存首页修仙模式。
  Future<void> writeCalendarNightMode(bool value) =>
      sqlite.writeCalendarNightMode(value);

  /// 本地 bangumi-data 数据集版本。
  Future<String?> readBangumiDataVersion() => sqlite.readBangumiDataVersion();

  /// 上次检查远程 bangumi-data 版本的时间（秒级时间戳字符串）。
  Future<String?> readBangumiDataCheckTime() =>
      sqlite.readBangumiDataCheckTime();

  /// 写入上次检查远程 bangumi-data 版本的时间。
  Future<void> writeBangumiDataCheckTime(String time) =>
      sqlite.writeBangumiDataCheckTime(time);

  /// 首页调整换日方式或更新数据集后，同步工作台的排期展示。
  Stream<({String? dataVersion, bool nightMode})> watchCalendarSettings() =>
      sqlite.watchCalendarSettings();
}

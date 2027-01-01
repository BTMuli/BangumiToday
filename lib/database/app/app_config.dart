// Dart imports:
import 'dart:convert';

// Package imports:
import 'package:drift/drift.dart';
import 'package:fluent_ui/fluent_ui.dart';

// Project imports:
import '../../core/constants/app_constants.dart';
import '../../core/logging/log_tool.dart';
import '../../models/app/bangumi_mirror.dart';
import '../../models/app/bt_download_config.dart';
import '../../models/app/bt_tracker_config.dart';
import '../../models/app/proxy_settings.dart';
import '../../models/app/rss_selection_behavior.dart';
import '../bt_sqlite.dart';
import '../drift/bt_database.dart';

/// 应用配置
class BtsAppConfig {
  BtsAppConfig._();

  /// 实例
  static final BtsAppConfig _instance = BtsAppConfig._();

  /// 获取实例
  factory BtsAppConfig() => _instance;

  /// 数据库
  BtDatabase get _db => BTSqlite().db;

  /// 未配置共享时，下载服务无需定期读取共享目录和挂载状态。
  Stream<bool> watchHasLanShares() =>
      (_db.select(_db.appConfig)..where(
            (table) => table.key.isIn(['lanPublisher', 'lanSavedShares']),
          ))
          .watch()
          .map(
            (rows) => rows.any((row) {
              var value = row.value.trim();
              return value.isNotEmpty && value != '[]';
            }),
          )
          .distinct();

  /// 首页调整换日方式或更新数据集后，同步工作台的排期展示。
  Stream<({String? dataVersion, bool nightMode})> watchCalendarSettings() =>
      (_db.select(_db.appConfig)..where(
            (table) =>
                table.key.isIn(['bangumiDataVersion', 'calendarNightMode']),
          ))
          .watch()
          .map((rows) {
            var values = {for (var row in rows) row.key: row.value};
            return (
              dataVersion: values['bangumiDataVersion'],
              nightMode: values['calendarNightMode'] == 'true',
            );
          })
          .distinct();

  /// 读取配置-通用
  Future<String?> read(String key) async {
    var query = _db.select(_db.appConfig)
      ..where((table) => table.key.equals(key));
    var row = await query.getSingleOrNull();
    if (row == null) return '';
    BTLogTool.info('Read config: $key');
    return row.value;
  }

  /// 写入/更新配置-通用
  Future<void> write(String key, String value) async {
    var query = _db.select(_db.appConfig)
      ..where((table) => table.key.equals(key));
    var existing = await query.getSingleOrNull();
    if (existing == null) {
      await _db
          .into(_db.appConfig)
          .insert(AppConfigCompanion.insert(key: key, value: value));
      BTLogTool.info('Write config: $key');
    } else {
      var update = _db.update(_db.appConfig)
        ..where((table) => table.key.equals(key));
      await update.write(AppConfigCompanion(value: Value(value)));
    }
    BTLogTool.info('Update config: $key');
  }

  /// 删除配置-通用
  Future<void> delete(String key) async {
    var delete = _db.delete(_db.appConfig)
      ..where((table) => table.key.equals(key));
    await delete.go();
    BTLogTool.info('Delete config: $key');
  }

  /// 读取主题模式配置
  Future<ThemeMode> readThemeMode() async {
    var res = await _instance.read('themeMode');
    var defaultValue = ThemeMode.system;
    if (res == null || res.isEmpty) {
      await _instance.writeThemeMode(defaultValue);
      return defaultValue;
    }
    const allowList = ["ThemeMode.system", "ThemeMode.light", "ThemeMode.dark"];
    if (!allowList.contains(res)) {
      BTLogTool.warn('Invalid theme mode: $res');
      await _instance.writeThemeMode(defaultValue);
      return defaultValue;
    }
    switch (res) {
      case 'ThemeMode.system':
        return ThemeMode.system;
      case 'ThemeMode.light':
        return ThemeMode.light;
      case 'ThemeMode.dark':
        return ThemeMode.dark;
    }
    return defaultValue;
  }

  /// 写/更新主题模式配置
  Future<void> writeThemeMode(ThemeMode value) async {
    await _instance.write('themeMode', value.toString());
  }

  /// 读取主题色配置
  Future<AccentColor> readAccentColor() async {
    var res = await _instance.read('accentColor');
    var defaultValue = Colors.blue.toAccentColor();
    if (res == null || res.isEmpty) {
      await _instance.writeAccentColor(defaultValue);
      return defaultValue;
    }
    var trans = int.tryParse(res);
    if (trans == null || trans.isNaN) {
      BTLogTool.warn('Invalid accent color: $res');
      await _instance.writeAccentColor(defaultValue);
      return defaultValue;
    }
    return Color(trans).toAccentColor();
  }

  /// 写/更新主题色配置
  Future<void> writeAccentColor(AccentColor value) async {
    await _instance.write('accentColor', value.colorValue.toString());
  }

  /// 读取关闭后最小化到托盘配置。
  ///
  /// 新配置默认开启，保证旧版本升级后仍能使用托盘恢复窗口。
  Future<bool> readMinimizeToTray() async {
    const defaultValue = true;
    var value = await _instance.read('minimizeToTray');
    if (value == null || value.isEmpty) {
      await _instance.writeMinimizeToTray(defaultValue);
      return defaultValue;
    }
    if (value == 'true') return true;
    if (value == 'false') return false;

    BTLogTool.warn('Invalid minimize-to-tray config: $value');
    await _instance.writeMinimizeToTray(defaultValue);
    return defaultValue;
  }

  /// 写入关闭后最小化到托盘配置。
  Future<void> writeMinimizeToTray(bool value) async {
    await _instance.write('minimizeToTray', value.toString());
  }

  /// 读取搜索 RSS 的默认行为；未设置时默认替换。
  Future<RssSelectionBehavior> readRssSelectionBehavior() async {
    var value = await _instance.read('rssSelectionBehavior');
    var behavior = RssSelectionBehavior.fromConfig(value);
    if (value != behavior.name) await writeRssSelectionBehavior(behavior);
    return behavior;
  }

  Future<void> writeRssSelectionBehavior(RssSelectionBehavior value) async {
    await _instance.write('rssSelectionBehavior', value.name);
  }

  /// 读取是否使用系统代理配置。
  Future<bool> readUseSystemProxy() async {
    const defaultValue = false;
    var value = await _instance.read('useSystemProxy');
    if (value == null || value.isEmpty) {
      await _instance.writeUseSystemProxy(defaultValue);
      return defaultValue;
    }
    if (value == 'true') return true;
    if (value == 'false') return false;

    BTLogTool.warn('Invalid system proxy config: $value');
    await _instance.writeUseSystemProxy(defaultValue);
    return defaultValue;
  }

  /// 写入是否使用系统代理配置。
  Future<void> writeUseSystemProxy(bool value) async {
    await _instance.write('useSystemProxy', value.toString());
  }

  /// 读取下载引擎是否使用系统代理。默认关闭，与应用网络代理相互独立。
  Future<bool> readUseDownloadSystemProxy() async {
    const defaultValue = false;
    var value = await _instance.read('useDownloadSystemProxy');
    if (value == null || value.isEmpty) {
      await _instance.writeUseDownloadSystemProxy(defaultValue);
      return defaultValue;
    }
    if (value == 'true') return true;
    if (value == 'false') return false;

    BTLogTool.warn('Invalid download system proxy config: $value');
    await _instance.writeUseDownloadSystemProxy(defaultValue);
    return defaultValue;
  }

  /// 写入下载引擎是否使用系统代理。
  Future<void> writeUseDownloadSystemProxy(bool value) async {
    await _instance.write('useDownloadSystemProxy', value.toString());
  }

  /// 未配置时沿用系统代理，保留已有应用与下载代理开关。
  Future<ProxySettings> readProxySettings() async {
    var value = await read('proxySettings');
    if (value == null || value.isEmpty) return const ProxySettings();
    try {
      return ProxySettings.fromJson(jsonDecode(value) as Map<String, dynamic>);
    } catch (error) {
      BTLogTool.warn('Invalid proxy settings: $error');
      return const ProxySettings();
    }
  }

  Future<void> writeProxySettings(ProxySettings settings) async {
    var normalized = ProxySettings.fromJson(settings.toJson());
    await write('proxySettings', jsonEncode(normalized.toJson()));
  }

  /// 引擎每次启动或切换开关时读取已保存的代理来源。
  Future<Map<String, dynamic>> buildDownloadProxyConfig({
    required bool enabled,
  }) async {
    if (!enabled) return const {'enabled': false};
    var settings = await readProxySettings();
    return (await settings.resolve()).toEngineJson(enabled: true);
  }

  /// 首页修仙模式，默认关闭。
  Future<bool> readCalendarNightMode() async {
    return await _instance.read('calendarNightMode') == 'true';
  }

  /// 保存首页修仙模式。
  Future<void> writeCalendarNightMode(bool value) async {
    await _instance.write('calendarNightMode', value.toString());
  }

  /// 读取 bangumiDataVersion
  Future<String?> readBangumiDataVersion() async {
    return _instance.read('bangumiDataVersion');
  }

  /// 写入/更新 bangumiDataVersion
  Future<void> writeBangumiDataVersion(String version) async {
    await _instance.write('bangumiDataVersion', version);
  }

  /// 读取 bangumiDataCheckTime
  Future<String?> readBangumiDataCheckTime() async {
    return _instance.read('bangumiDataCheckTime');
  }

  /// 写入/更新 bangumiDataCheckTime
  Future<void> writeBangumiDataCheckTime(String time) async {
    await _instance.write('bangumiDataCheckTime', time);
  }

  /// 读取 mikan url
  Future<String> readMikanUrl() async {
    var res = await _instance.read('mikanUrl');
    var normalized = BTAppConstants.normalizeMikanUrl(res);
    if (res != normalized) {
      if (res != null && res.isNotEmpty) {
        BTLogTool.warn('Normalize Mikan URL: $res -> $normalized');
      }
      await _instance.writeMikanUrl(normalized);
    }
    return normalized;
  }

  /// 写入/更新 mikan url
  Future<void> writeMikanUrl(String url) async {
    await _instance.write('mikanUrl', BTAppConstants.normalizeMikanUrl(url));
  }

  /// 非官方 API 是否采用新版接口，默认为关闭。
  Future<bool> readBangumiUsePrivateApi() async =>
      await read('bangumiUsePrivateApi') == 'true';

  Future<void> writeBangumiUsePrivateApi(bool value) =>
      write('bangumiUsePrivateApi', value.toString());

  /// 读取 Bangumi API 镜像地址
  Future<String> readBangumiUrl() async {
    var res = await _instance.read('bangumiUrl');
    var normalized = BTAppConstants.normalizeBangumiApiUrl(res);
    if (res != normalized) {
      if (res != null && res.isNotEmpty) {
        BTLogTool.warn('Normalize Bangumi API URL: $res -> $normalized');
      }
      await _instance.writeBangumiUrl(normalized);
    }
    return normalized;
  }

  /// 写入/更新 Bangumi API 镜像地址
  Future<void> writeBangumiUrl(String url) async {
    await _instance.write(
      'bangumiUrl',
      BTAppConstants.normalizeBangumiApiUrl(url),
    );
  }

  /// 新配置采用独立默认值；旧配置按原 API 选项补齐站点和图片地址。
  Future<
    ({
      String apiUrl,
      String siteUrl,
      String imageUrl,
      BangumiMirrorCatalog catalog,
    })
  >
  readBangumiMirrors() => _db.transaction(() async {
    var hasLegacySelection =
        (await read('bangumiUrl'))?.trim().isNotEmpty == true;
    var apiUrl = await readBangumiUrl();
    var savedSite = await read('bangumiSiteUrl');
    var savedImage = await read('bangumiImageUrl');
    var initialSiteUrl = hasLegacySelection
        ? BTAppConstants.bangumiSiteBaseUrlFor(apiUrl)
        : BTAppConstants.defaultBangumiSiteBaseUrl;
    var initialImageUrl = hasLegacySelection
        ? BTAppConstants.bangumiImageBaseUrlFor(apiUrl)
        : BTAppConstants.defaultBangumiImageBaseUrl;
    var siteUrl = BTAppConstants.normalizeBangumiSiteUrl(
      savedSite == null || savedSite.isEmpty ? initialSiteUrl : savedSite,
    );
    var imageUrl = BTAppConstants.normalizeBangumiImageUrl(
      savedImage == null || savedImage.isEmpty ? initialImageUrl : savedImage,
    );
    if (savedSite != siteUrl) await writeBangumiSiteUrl(siteUrl);
    if (savedImage != imageUrl) await writeBangumiImageUrl(imageUrl);
    var savedCatalog = await read('bangumiCustomMirrors');
    var catalog = const BangumiMirrorCatalog();
    if (savedCatalog != null && savedCatalog.isNotEmpty) {
      try {
        catalog = BangumiMirrorCatalog.fromJson(
          Map<String, dynamic>.from(jsonDecode(savedCatalog) as Map),
        );
      } catch (error) {
        BTLogTool.warn('Invalid Bangumi mirror catalog: $error');
      }
    }
    return (
      apiUrl: apiUrl,
      siteUrl: siteUrl,
      imageUrl: imageUrl,
      catalog: catalog,
    );
  });

  /// 自定义列表和选中地址在同一事务中保存，避免改址或删除留下悬空选项。
  Future<void> writeBangumiMirrorCatalog(
    BangumiMirrorCatalog catalog, {
    required BangumiMirrorType type,
    required String selectedUrl,
  }) => _db.transaction(() async {
    await write('bangumiCustomMirrors', jsonEncode(catalog.toJson()));
    await write(type.configKey, type.normalize(selectedUrl));
  });

  Future<void> writeBangumiSiteUrl(String url) =>
      write('bangumiSiteUrl', BTAppConstants.normalizeBangumiSiteUrl(url));

  Future<void> writeBangumiImageUrl(String url) =>
      write('bangumiImageUrl', BTAppConstants.normalizeBangumiImageUrl(url));

  Future<BtDownloadConfig> readBtDownloadConfig() async {
    var value = await _instance.read('btDownloadConfig');
    if (value == null || value.isEmpty) {
      const config = BtDownloadConfig.freshInstall();
      await writeBtDownloadConfig(config);
      return config;
    }
    try {
      var decoded = jsonDecode(value);
      if (decoded is! Map) {
        throw const FormatException('config is not an object');
      }
      return BtDownloadConfig.fromJson(Map<String, dynamic>.from(decoded));
    } catch (error) {
      BTLogTool.warn('Invalid BT download config: $error');
      const config = BtDownloadConfig();
      await writeBtDownloadConfig(config);
      return config;
    }
  }

  Future<void> writeBtDownloadConfig(BtDownloadConfig config) async {
    config.validate();
    await _instance.write('btDownloadConfig', jsonEncode(config.toJson()));
  }

  Future<BtTrackerConfig> readBtTrackerConfig() async {
    var value = await _instance.read('btTrackerConfig');
    if (value == null || value.isEmpty) {
      const config = BtTrackerConfig();
      await writeBtTrackerConfig(config);
      return config;
    }
    try {
      var decoded = jsonDecode(value);
      if (decoded is! Map) {
        throw const FormatException('config is not an object');
      }
      return BtTrackerConfig.fromJson(Map<String, dynamic>.from(decoded));
    } catch (error) {
      BTLogTool.warn('Invalid BT Tracker config: $error');
      const config = BtTrackerConfig();
      await writeBtTrackerConfig(config);
      return config;
    }
  }

  Future<void> writeBtTrackerConfig(BtTrackerConfig config) async {
    config.validate();
    await _instance.write('btTrackerConfig', jsonEncode(config.toJson()));
  }
}

// Dart imports:
import 'dart:io';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Package imports:
import 'package:flutter_acrylic/flutter_acrylic.dart';

// Project imports:
import '../services/macos_desktop_service.dart';

/// 判断 Windows 版本是否支持 Mica Alt（Windows 11 22H2 build 22621+）。
///
/// [operatingSystemVersion] 用于测试注入；默认读取当前系统版本。
bool isMicaAltSupported({String? operatingSystemVersion}) {
  var version = operatingSystemVersion ?? Platform.operatingSystemVersion;
  var buildMatch = RegExp(
    r'Build (\d+)',
    caseSensitive: false,
  ).firstMatch(version);
  var build = int.tryParse(buildMatch?.group(1) ?? '');
  if (build != null) return build >= 22621;

  var legacyMatch = RegExp(r'Windows (\d+)\.(\d+)\.(\d+)').firstMatch(version);
  if (legacyMatch == null) return false;
  var legacyBuild = int.tryParse(legacyMatch.group(3) ?? '');
  return legacyBuild != null && legacyBuild >= 22621;
}

/// 本窗口的材质通道是否已初始化。
///
/// `Window.setEffect` 会等待 `Window.initialize` 完成；初始化失败后再调用它会
/// 一直挂起，所以这里记下结果，让调用方能在材质不可用时退回不透明底色。
bool _materialReady = false;

/// 当前窗口是否已有可用的背景材质。
///
/// 每个独立窗口都有自己的引擎与插件注册，这个状态是各窗口独立的。
bool get windowMaterialReady => _materialReady;

/// 初始化本窗口的材质通道，返回材质是否可用。
///
/// 必须在每个窗口各自的入口调用一次；失败只影响窗口底色，不抛出异常。
Future<bool> initializeWindowMaterial() async {
  try {
    if (Platform.isMacOS) {
      var backend = await MacDesktopService.channel
          .invokeMethod<String>('initializeMaterial')
          .timeout(const Duration(seconds: 3));
      if (backend == null) throw StateError('原生窗口材质未初始化');
      debugPrint('macOS 窗口材质：$backend');
    } else {
      await Window.initialize();
    }
    _materialReady = true;
  } catch (error) {
    debugPrint('窗口材质初始化失败: $error');
  }
  return _materialReady;
}

/// macOS 使用原生 Liquid Glass / 系统材质；Windows 使用 Mica Alt / Acrylic。
///
/// [dark] 控制深浅色模式，Mica Alt 与新版 Acrylic 会同步窗口标题栏。
Future<void> applyWindowMaterial({required bool dark}) {
  if (!_materialReady) return Future<void>.value();
  if (Platform.isMacOS) {
    return MacDesktopService.channel.invokeMethod<void>(
      'setMaterialAppearance',
      {'dark': dark},
    );
  }
  return Window.setEffect(
    effect: isMicaAltSupported() ? WindowEffect.tabbed : WindowEffect.acrylic,
    dark: dark,
  );
}

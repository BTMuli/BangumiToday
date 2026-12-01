// Dart imports:
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Project imports:
import '../logging/log_tool.dart';
import 'system_proxy.dart';

/// macOS 静态代理快照与原生变化通知；不执行 PAC 或自动发现。
class MacSystemProxy {
  MacSystemProxy._();

  static const _channel = MethodChannel('ink.btmuli/system_proxy');
  static const _events = EventChannel('ink.btmuli/system_proxy/changes');

  static Stream<void> get changes =>
      _events.receiveBroadcastStream().map<void>((_) {});

  static Future<SystemProxyConfig> read() async {
    try {
      var data = await _channel
          .invokeMapMethod<String, dynamic>('read')
          .timeout(const Duration(seconds: 3));
      if (data == null) throw const FormatException('系统代理快照为空');
      return parseSnapshot(data);
    } catch (error) {
      BTLogTool.warn('读取 macOS 系统代理失败：$error');
      return const SystemProxyConfig.direct(
        notice: '读取系统代理失败；当前直连，可改用手动 HTTP 代理',
      );
    }
  }

  /// 桥接只传递静态端点及开关，PAC URL 和代理凭据不会进入快照。
  static SystemProxyConfig parseSnapshot(Map<String, dynamic> data) {
    if (data['pacEnabled'] as bool || data['autoDiscoveryEnabled'] as bool) {
      return const SystemProxyConfig.direct(
        notice: '暂不支持 PAC 或自动发现；当前直连，请改用手动 HTTP 代理',
      );
    }
    var httpEnabled = data['httpEnabled'] as bool;
    var httpsEnabled = data['httpsEnabled'] as bool;
    var http = httpEnabled
        ? _endpoint(data['httpHost'] as String?, data['httpPort'] as int?)
        : null;
    var https = httpsEnabled
        ? _endpoint(data['httpsHost'] as String?, data['httpsPort'] as int?)
        : null;
    if ((httpEnabled && http == null) || (httpsEnabled && https == null)) {
      return const SystemProxyConfig.direct(
        notice: '系统代理地址或端口无效；当前直连，请检查配置或改用手动 HTTP 代理',
      );
    }
    var bypass = (data['exceptions'] as List)
        .cast<String>()
        .map((rule) => rule.trim().toLowerCase())
        .where((rule) => rule.isNotEmpty)
        .toSet();
    if (data['excludeSimpleHostnames'] as bool) bypass.add('<local>');
    if (bypass.length > 256 ||
        bypass.any((rule) => utf8.encode(rule).length > 512)) {
      return const SystemProxyConfig.direct(
        notice: '系统代理绕过规则超出支持范围；当前直连，请改用手动 HTTP 代理',
      );
    }
    var socks = data['socksEnabled'] as bool;
    return SystemProxyConfig(
      httpProxy: http,
      httpsProxy: https,
      bypass: bypass.toList(growable: false),
      schemeFallback: false,
      notice: socks
          ? (http != null || https != null
                ? '仅采用静态 HTTP/HTTPS 配置；SOCKS 暂不支持'
                : '暂不支持 SOCKS；当前直连，请改用手动 HTTP 代理')
          : null,
    );
  }

  static String? _endpoint(String? value, int? port) {
    if (value == null || port == null || port < 1 || port > 65535) return null;
    var host = value.trim();
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    var address = InternetAddress.tryParse(host);
    var label = RegExp(r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$');
    if (address == null &&
        (host.length > 253 ||
            RegExp(r'^[0-9.]+$').hasMatch(host) ||
            !host.split('.').every(label.hasMatch))) {
      return null;
    }
    if (address?.type == InternetAddressType.IPv6) host = '[$host]';
    return 'http://$host:$port';
  }
}

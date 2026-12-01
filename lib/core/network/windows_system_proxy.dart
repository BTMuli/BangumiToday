// Dart imports:
import 'dart:io';

// Project imports:
import '../logging/log_tool.dart';
import 'system_proxy.dart';

/// 读取 Windows 当前用户的系统代理。
class WindowsSystemProxy {
  WindowsSystemProxy._();

  static const _internetSettingsKey =
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings';

  /// 按开关构建下载引擎运行期代理对象；关闭时始终直连。
  static Future<Map<String, dynamic>> engineConfig({
    required bool enabled,
  }) async {
    if (!enabled) return const <String, dynamic>{'enabled': false};
    return (await read()).toEngineJson(enabled: true);
  }

  /// 读取当前系统代理设置。
  static Future<SystemProxyConfig> read() async {
    if (!Platform.isWindows) return const SystemProxyConfig.direct();

    try {
      var values = await _readRegistryValues();
      var enabled = _parseDword(values['ProxyEnable']) == 1;
      var proxyServer = values['ProxyServer'];
      var autoConfigUrl = values['AutoConfigURL'];
      var hasAutoConfig =
          autoConfigUrl != null && autoConfigUrl.trim().isNotEmpty;
      var config = SystemProxyConfig.fromWindows(
        enabled: enabled,
        proxyServer: proxyServer,
        proxyOverride: values['ProxyOverride'],
      );
      if (enabled && !config.isAvailable) {
        if (hasAutoConfig) {
          BTLogTool.warn('Windows 系统代理使用自动配置脚本，应用暂不支持，请求将直连');
        } else if (_onlyUnsupportedScheme(proxyServer)) {
          BTLogTool.warn('Windows 系统代理仅提供 SOCKS 代理，应用暂不支持，请求将直连');
        } else {
          BTLogTool.warn('Windows 系统代理已启用但没有可用的代理地址，请求将直连');
        }
      }
      if (!enabled && hasAutoConfig) {
        BTLogTool.warn('Windows 系统代理使用自动配置脚本，应用暂不支持，请求将直连');
      }
      return config;
    } catch (error) {
      BTLogTool.warn('读取 Windows 系统代理失败：$error');
      return const SystemProxyConfig.direct();
    }
  }

  /// `ProxyServer` 是否只包含应用不支持的协议（例如 `socks=`）。
  static bool _onlyUnsupportedScheme(String? proxyServer) {
    if (proxyServer == null) return false;
    var hasScheme = false;
    for (var part in proxyServer.split(';')) {
      var separator = part.indexOf('=');
      if (separator <= 0) return false;
      var scheme = part.substring(0, separator).trim().toLowerCase();
      hasScheme = true;
      if (scheme != 'http' && scheme != 'https') return true;
    }
    return hasScheme;
  }

  static Future<Map<String, String>> _readRegistryValues() async {
    var result = await Process.run('reg.exe', [
      'query',
      _internetSettingsKey,
    ], runInShell: false);
    if (result.exitCode != 0) {
      throw StateError('reg.exe exited with code ${result.exitCode}');
    }

    var values = <String, String>{};
    var valuePattern = RegExp(r'^\s+(\S+)\s+REG_\S+\s+(.+?)\s*$');
    for (var line in result.stdout.toString().split(RegExp(r'\r?\n'))) {
      var match = valuePattern.firstMatch(line);
      if (match == null) continue;
      values[match.group(1)!] = match.group(2)!.trim();
    }
    return values;
  }

  static int? _parseDword(String? value) {
    if (value == null) return null;
    value = value.trim().toLowerCase();
    if (value.startsWith('0x')) {
      return int.tryParse(value.substring(2), radix: 16);
    }
    return int.tryParse(value);
  }
}

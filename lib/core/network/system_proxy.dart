// Dart imports:
import 'dart:async';
import 'dart:io';

/// 应用与引擎共用的静态 HTTP/HTTPS 代理配置。
class SystemProxyConfig {
  /// 构造函数。
  const SystemProxyConfig({
    this.httpProxy,
    this.httpsProxy,
    this.bypass = const <String>[],
    this.schemeFallback = true,
    this.notice,
  });

  /// 直连配置。
  const SystemProxyConfig.direct({this.notice})
    : httpProxy = null,
      httpsProxy = null,
      bypass = const <String>[],
      schemeFallback = false;

  /// 根据 Windows Internet 设置创建代理配置。
  factory SystemProxyConfig.fromWindows({
    required bool enabled,
    String? proxyServer,
    String? proxyOverride,
  }) {
    if (!enabled || proxyServer == null || proxyServer.trim().isEmpty) {
      return const SystemProxyConfig.direct();
    }

    String? fallbackProxy;
    String? httpProxy;
    String? httpsProxy;
    for (var part in proxyServer.split(';')) {
      part = part.trim();
      if (part.isEmpty) continue;

      var separator = part.indexOf('=');
      if (separator <= 0) {
        fallbackProxy ??= part;
        continue;
      }

      var scheme = part.substring(0, separator).trim().toLowerCase();
      var proxy = part.substring(separator + 1).trim();
      if (proxy.isEmpty) continue;
      switch (scheme) {
        case 'http':
          httpProxy = proxy;
        case 'https':
          httpsProxy = proxy;
      }
    }

    return SystemProxyConfig(
      httpProxy: httpProxy ?? fallbackProxy,
      httpsProxy: httpsProxy ?? fallbackProxy,
      bypass: _parseBypass(proxyOverride),
    );
  }

  /// HTTP 代理地址。
  final String? httpProxy;

  /// HTTPS 代理地址。
  final String? httpsProxy;

  /// 不经过代理的主机匹配规则。
  final List<String> bypass;

  /// Windows / 手动配置沿用缺省协议回退；macOS 按各协议独立开关。
  final bool schemeFallback;

  /// 不支持或读取失败的原因，也用于标识只采用了部分系统配置。
  final String? notice;

  /// 是否至少配置了一个代理地址。
  bool get isAvailable => httpProxy != null || httpsProxy != null;

  /// 供日志与设置页展示的代理地址，已移除认证信息。
  String describe() {
    if (!isAvailable) return 'DIRECT';
    var http = httpProxy;
    var https = httpsProxy;
    if (http != null && http == https) return _displayEndpoint(http);
    return [
      if (http != null) 'HTTP=${_displayEndpoint(http)}',
      if (https != null) 'HTTPS=${_displayEndpoint(https)}',
    ].join('，');
  }

  /// 移除用户名、密码与 HTTP 默认协议前缀，避免凭据进入日志或界面。
  static String _displayEndpoint(String value) {
    var text = value.trim();
    var at = text.lastIndexOf('@');
    if (at >= 0) {
      var schemeEnd = text.indexOf('://');
      text = schemeEnd >= 0 && schemeEnd < at
          ? '${text.substring(0, schemeEnd + 3)}${text.substring(at + 1)}'
          : text.substring(at + 1);
    }
    return text.toLowerCase().startsWith('http://') ? text.substring(7) : text;
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is SystemProxyConfig &&
            httpProxy == other.httpProxy &&
            httpsProxy == other.httpsProxy &&
            schemeFallback == other.schemeFallback &&
            notice == other.notice &&
            _listEquals(bypass, other.bypass);
  }

  @override
  int get hashCode => Object.hash(
    httpProxy,
    httpsProxy,
    schemeFallback,
    notice,
    Object.hashAll(bypass),
  );

  /// 转换为下载引擎使用的运行期代理对象。
  Map<String, dynamic> toEngineJson({required bool enabled}) {
    if (!enabled) return const <String, dynamic>{'enabled': false};

    var http = _parseEngineEndpoint(
      httpProxy ?? (schemeFallback ? httpsProxy : null),
    );
    var https = _parseEngineEndpoint(
      httpsProxy ?? (schemeFallback ? httpProxy : null),
    );
    var peer = https ?? http;
    return <String, dynamic>{
      'enabled': true,
      if (http != null) 'httpProxy': http.url,
      if (https != null) 'httpsProxy': https.url,
      'bypass': List<String>.of(bypass),
      if (peer != null)
        'peerProxy': <String, dynamic>{
          'host': peer.host,
          'port': peer.port,
          if (peer.username.isNotEmpty) 'username': peer.username,
          if (peer.password.isNotEmpty) 'password': peer.password,
        },
    };
  }

  /// 返回 dart:io 使用的 PAC 代理指令。
  String findProxy(Uri uri) {
    if (!uri.isScheme('http') && !uri.isScheme('https')) return 'DIRECT';
    if (_isBypassed(uri.host)) return 'DIRECT';

    var proxy = uri.isScheme('https')
        ? httpsProxy ?? (schemeFallback ? httpProxy : null)
        : httpProxy ?? (schemeFallback ? httpsProxy : null);
    if (proxy == null || proxy.isEmpty) return 'DIRECT';

    // 复用 dart:io 的解析逻辑，支持 host:port、带协议前缀以及认证信息。
    return HttpClient.findProxyFromEnvironment(
      uri,
      environment: <String, String>{'http_proxy': proxy, 'https_proxy': proxy},
    );
  }

  static List<String> _parseBypass(String? value) {
    if (value == null || value.trim().isEmpty) return const <String>[];
    return value
        .split(';')
        .map((item) => item.trim().toLowerCase())
        .where((item) => item.isNotEmpty)
        .toList(growable: false);
  }

  bool _isBypassed(String host) {
    var normalizedHost = host.toLowerCase().replaceFirst(RegExp(r'\.+$'), '');
    if (normalizedHost.startsWith('[') && normalizedHost.endsWith(']')) {
      normalizedHost = normalizedHost.substring(1, normalizedHost.length - 1);
    }
    for (var pattern in bypass) {
      pattern = pattern.toLowerCase();
      if (pattern == '<local>' &&
          !normalizedHost.contains('.') &&
          !normalizedHost.contains(':')) {
        return true;
      }
      if (pattern == '*') return true;
      if (pattern.contains('/')) {
        if (_matchesSubnet(normalizedHost, pattern)) return true;
        continue;
      }

      var regex = RegExp(
        "^${RegExp.escape(pattern).replaceAll(r'\*', '.*')}\$",
      );
      if (regex.hasMatch(normalizedHost)) return true;
    }
    return false;
  }

  static bool _matchesSubnet(String host, String rule) {
    var parts = rule.split('/');
    if (parts.length != 2 || !RegExp(r'^\d+$').hasMatch(parts[1])) return false;
    var prefix = int.tryParse(parts[1]) ?? -1;
    var network = parts[0];
    // macOS also accepts shortened IPv4 networks, for example 169.254/16.
    if (!network.contains(':')) {
      var octets = network.split('.');
      if (octets.length > 4) return false;
      network = [...octets, ...List.filled(4 - octets.length, '0')].join('.');
    }
    var address = InternetAddress.tryParse(host);
    var subnet = InternetAddress.tryParse(network);
    if (address == null || subnet == null || address.type != subnet.type) {
      return false;
    }
    var bytes = address.rawAddress;
    var subnetBytes = subnet.rawAddress;
    if (prefix < 0 || prefix > bytes.length * 8) return false;
    for (var index = 0; index < bytes.length && prefix > 0; index++) {
      var count = prefix >= 8 ? 8 : prefix;
      var mask = (0xff << (8 - count)) & 0xff;
      if (bytes[index] & mask != subnetBytes[index] & mask) return false;
      prefix -= count;
    }
    return true;
  }

  static _EngineProxyEndpoint? _parseEngineEndpoint(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    var text = value.trim();
    if (!text.contains('://')) text = 'http://$text';
    try {
      var uri = Uri.parse(text);
      var scheme = uri.scheme.toLowerCase();
      if ((scheme != 'http' && scheme != 'https') ||
          uri.host.isEmpty ||
          !RegExp(r'^[A-Za-z0-9._:-]+$').hasMatch(uri.host)) {
        return null;
      }
      if ((uri.path.isNotEmpty && uri.path != '/') ||
          uri.hasQuery ||
          uri.hasFragment) {
        return null;
      }
      var port = uri.hasPort ? uri.port : (scheme == 'https' ? 443 : 80);
      if (port < 1 || port > 65535) return null;

      var username = '';
      var password = '';
      if (uri.userInfo.isNotEmpty) {
        var separator = uri.userInfo.indexOf(':');
        if (separator < 0) {
          username = Uri.decodeComponent(uri.userInfo);
        } else {
          username = Uri.decodeComponent(uri.userInfo.substring(0, separator));
          password = Uri.decodeComponent(uri.userInfo.substring(separator + 1));
        }
      }
      return _EngineProxyEndpoint(
        url: text,
        host: uri.host,
        port: port,
        username: username,
        password: password,
      );
    } on FormatException {
      return null;
    }
  }

  @override
  String toString() {
    return 'SystemProxyConfig('
        'httpProxy: $httpProxy, '
        'httpsProxy: $httpsProxy, '
        'bypass: $bypass)';
  }
}

bool _listEquals<T>(List<T> left, List<T> right) {
  if (identical(left, right)) return true;
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

/// 为应用内所有 dart:io HTTP 客户端提供统一的代理回调。
class SystemProxyController {
  static final _changes = StreamController<void>.broadcast();
  static SystemProxyConfig _config = const SystemProxyConfig.direct();
  static bool _enabled = false;
  static _SystemProxyHttpOverrides? _overrides;

  /// 当前是否启用系统代理。
  static bool get enabled => _enabled;

  /// 当前生效的系统代理配置。
  static SystemProxyConfig get config => _config;

  static Stream<void> get changes => _changes.stream;

  /// 当前配置对应的下载引擎运行期代理对象。
  static Map<String, dynamic> get engineProxyConfig =>
      _config.toEngineJson(enabled: _enabled);

  /// 更新代理配置并安装全局 HTTP 覆盖，使图片缓存等请求也能使用代理。
  static void configure({
    required bool enabled,
    required SystemProxyConfig config,
  }) {
    _installOverrides();
    var changed = _config != config || _enabled != enabled;
    _config = config;
    _enabled = enabled;
    if (changed) _changes.add(null);
  }

  /// 返回 dart:io 使用的 PAC 代理指令。
  static String findProxy(Uri uri) {
    if (_enabled) return _config.findProxy(uri);
    return HttpClient.findProxyFromEnvironment(uri);
  }

  static void _installOverrides() {
    if (_overrides != null) return;
    var overrides = _SystemProxyHttpOverrides(HttpOverrides.current);
    _overrides = overrides;
    HttpOverrides.global = overrides;
  }
}

class _EngineProxyEndpoint {
  const _EngineProxyEndpoint({
    required this.url,
    required this.host,
    required this.port,
    required this.username,
    required this.password,
  });

  final String url;
  final String host;
  final int port;
  final String username;
  final String password;
}

class _SystemProxyHttpOverrides extends HttpOverrides {
  _SystemProxyHttpOverrides(this._parent);

  final HttpOverrides? _parent;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    var client =
        _parent?.createHttpClient(context) ?? super.createHttpClient(context);
    client.findProxy = SystemProxyController.findProxy;
    return client;
  }
}

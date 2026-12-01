// Dart imports:
import 'dart:io';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/network/system_proxy.dart';
import 'package:bangumi_today/models/app/proxy_settings.dart';
import 'package:bangumi_today/request/core/client.dart';

void main() {
  tearDown(() {
    BtrClient.disposeAll();
    SystemProxyController.configure(
      enabled: false,
      config: const SystemProxyConfig.direct(),
    );
  });

  test('手动代理将应用 HTTP 请求转发到指定端口', () async {
    var proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    var received = proxy.first;
    await BtrClient.configureSystemProxy(
      true,
      settings: ProxySettings.manual(
        host: '127.0.0.1',
        port: proxy.port.toString(),
      ),
    );
    var client = BtrClient();
    var response = client.dio.get<String>('http://proxy-check.invalid/日历?q=1');
    var request = await received.timeout(const Duration(seconds: 5));
    request.response.write('proxied');
    await request.response.close();
    expect((await response).data, 'proxied');
    expect(request.uri.host, 'proxy-check.invalid');
    expect(request.uri.pathSegments, ['日历']);
    expect(request.uri.queryParameters['q'], '1');
  });

  test('IPv6 手动 HTTP 代理同时用于 HTTP 和 HTTPS，保留显式 80 端口', () async {
    var settings = ProxySettings.manual(host: '[::1]', port: '80');
    var resolved = await settings.resolve();
    expect(
      resolved.findProxy(Uri.parse('http://example.com')),
      'PROXY [::1]:80',
    );
    expect(
      resolved.findProxy(Uri.parse('https://example.com')),
      'PROXY [::1]:80',
    );
  });

  test('尚未接入系统代理的平台返回直连配置', () async {
    var resolved = await const ProxySettings().resolve();
    expect(resolved.isAvailable, false);
    expect(resolved.findProxy(Uri.parse('https://example.com')), 'DIRECT');
  }, skip: Platform.isWindows || Platform.isMacOS);
}

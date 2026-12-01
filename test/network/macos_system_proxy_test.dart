// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/services.dart';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/network/macos_system_proxy.dart';
import 'package:bangumi_today/core/network/system_proxy.dart';
import 'package:bangumi_today/core/services/system_proxy_watch_service.dart';
import 'package:bangumi_today/models/app/proxy_settings.dart';
import 'package:bangumi_today/request/core/client.dart';

Map<String, dynamic> snapshot([Map<String, dynamic> overrides = const {}]) => {
  'httpEnabled': true,
  'httpHost': '127.0.0.1',
  'httpPort': 7897,
  'httpsEnabled': true,
  'httpsHost': '::1',
  'httpsPort': 80,
  'exceptions': <String>[],
  'excludeSimpleHostnames': false,
  'pacEnabled': false,
  'autoDiscoveryEnabled': false,
  'socksEnabled': false,
  ...overrides,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('ink.btmuli/system_proxy');
  const events = MethodChannel('ink.btmuli/system_proxy/changes');
  var messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() async {
    await SystemProxyWatchService.instance.stop();
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockMethodCallHandler(events, null);
    BtrClient.disposeAll();
    SystemProxyController.configure(
      enabled: false,
      config: const SystemProxyConfig.direct(),
    );
  });

  void changed() {
    ServicesBinding.instance.channelBuffers.push(
      events.name,
      const StandardMethodCodec().encodeSuccessEnvelope(true),
      (_) {},
    );
  }

  test('静态 HTTP/HTTPS 端点独立，IPv6 和显式 80 端口保留', () {
    var config = MacSystemProxy.parseSnapshot(snapshot());
    expect(
      config.findProxy(Uri.parse('http://example.com')),
      'PROXY 127.0.0.1:7897',
    );
    expect(
      config.findProxy(Uri.parse('https://example.com')),
      'PROXY [::1]:80',
    );
    expect(config.toEngineJson(enabled: true), {
      'enabled': true,
      'httpProxy': 'http://127.0.0.1:7897',
      'httpsProxy': 'http://[::1]:80',
      'bypass': <String>[],
      'peerProxy': {'host': '::1', 'port': 80},
    });
  });

  for (var disabled in ['http', 'https']) {
    test('关闭 $disabled 时应用和引擎均不能借用另一协议代理', () {
      var config = MacSystemProxy.parseSnapshot(
        snapshot({'${disabled}Enabled': false}),
      );
      expect(config.findProxy(Uri.parse('$disabled://example.com')), 'DIRECT');
      expect(
        config.toEngineJson(enabled: true).containsKey('${disabled}Proxy'),
        false,
      );
      expect(config.isAvailable, true);
    });
  }

  for (var unsupported in ['pacEnabled', 'autoDiscoveryEnabled']) {
    test('$unsupported 开启时不能把静态端点显示为实际系统代理', () {
      var config = MacSystemProxy.parseSnapshot(snapshot({unsupported: true}));
      expect(config.isAvailable, false);
      expect(config.notice, contains('PAC'));
      expect(config.findProxy(Uri.parse('https://example.com')), 'DIRECT');
      expect(
        config.toEngineJson(enabled: true).containsKey('peerProxy'),
        false,
      );
    });
  }

  test('SOCKS 单独启用时提示未支持，和静态 HTTP 并存时保留静态端点及提示', () {
    var config = MacSystemProxy.parseSnapshot(snapshot({'socksEnabled': true}));
    expect(config.isAvailable, true);
    expect(config.notice, contains('SOCKS'));
    config = MacSystemProxy.parseSnapshot(
      snapshot({
        'socksEnabled': true,
        'httpEnabled': false,
        'httpsEnabled': false,
      }),
    );
    expect(config.isAvailable, false);
    expect(config.notice, contains('当前直连'));
  });

  test('无效端点拒绝生效，提示不包含原始地址或凭据', () {
    for (var overrides in [
      {'httpPort': 0},
      {'httpPort': 65536},
      {'httpHost': 'user:password@host'},
      {'httpHost': 'http://host/path'},
      {'httpHost': ''},
      {'httpHost': '999.999.999.999'},
    ]) {
      var config = MacSystemProxy.parseSnapshot(snapshot(overrides));
      expect(config.isAvailable, false);
      expect(config.notice, contains('地址或端口无效'));
      expect(config.notice, isNot(contains('password')));
    }
  });

  test('绕过规则按引擎的 UTF-8 字节数和条数限制验证', () {
    for (var rules in [
      List.generate(257, (index) => '$index.invalid'),
      [List.filled(180, '字').join()],
    ]) {
      var config = MacSystemProxy.parseSnapshot(
        snapshot({'exceptions': rules}),
      );
      expect(config.isAvailable, false);
      expect(config.notice, contains('绕过规则超出支持范围'));
    }
  });

  test('按系统绕过表匹配域名、短主机名和末尾点，IPv6 不误当作短主机名', () {
    var config = MacSystemProxy.parseSnapshot(
      snapshot({
        'exceptions': [' *.LOCAL ', 'example.com'],
        'excludeSimpleHostnames': true,
      }),
    );
    for (var host in ['NAS', 'a.LOCAL', 'example.com.']) {
      expect(config.findProxy(Uri.parse('http://$host/file')), 'DIRECT');
    }
    expect(
      config.findProxy(Uri.parse('http://[2001:db8::1]')),
      startsWith('PROXY'),
    );
    expect(config.toEngineJson(enabled: true)['bypass'], [
      '*.local',
      'example.com',
      '<local>',
    ]);
  });

  var cases =
      (jsonDecode(
                File(
                  'test/network/fixtures/macos_proxy_bypass.json',
                ).readAsStringSync(),
              )
              as List)
          .cast<Map<String, dynamic>>();
  for (var entry in cases) {
    var rule = entry['rule'] as String;
    var host = entry['host'] as String;
    var bypassed = entry['bypassed'] as bool;
    test('网段绕过：$rule / $host → $bypassed', () {
      var config = MacSystemProxy.parseSnapshot(
        snapshot({
          'exceptions': [rule],
        }),
      );
      expect(
        config.findProxy(Uri.parse('http://$host/file')) == 'DIRECT',
        bypassed,
      );
    });
  }

  test('Windows 缺省协议回退保留，并显式填充引擎端点', () {
    var config = SystemProxyConfig.fromWindows(
      enabled: true,
      proxyServer: 'http=127.0.0.1:7890',
    );
    expect(
      config.findProxy(Uri.parse('https://example.com')),
      'PROXY 127.0.0.1:7890',
    );
    expect(
      config.toEngineJson(enabled: true)['httpsProxy'],
      'http://127.0.0.1:7890',
    );
  });

  test('手动配置不受系统代理刷新覆盖', () async {
    await BtrClient.configureSystemProxy(
      true,
      settings: ProxySettings.manual(host: '127.0.0.1', port: '7890'),
    );
    var before = SystemProxyController.config;
    BtrClient.refreshSystemProxy(MacSystemProxy.parseSnapshot(snapshot()));
    expect(SystemProxyController.config, before);
  });

  test('通知与协议回退参与配置比较，设置页仅在实际变化时收到通知', () async {
    var changes = <void>[];
    var subscription = SystemProxyController.changes.listen(changes.add);
    var config = MacSystemProxy.parseSnapshot(snapshot());
    SystemProxyController.configure(enabled: true, config: config);
    SystemProxyController.configure(
      enabled: true,
      config: MacSystemProxy.parseSnapshot(snapshot()),
    );
    await Future<void>.delayed(Duration.zero);
    expect(changes.length, 1);
    expect(
      config,
      isNot(
        SystemProxyConfig(
          httpProxy: config.httpProxy,
          httpsProxy: config.httpsProxy,
        ),
      ),
    );
    expect(
      config,
      isNot(MacSystemProxy.parseSnapshot(snapshot({'socksEnabled': true}))),
    );
    await subscription.cancel();
  });

  test('原生读取失败时给出可见状态，不误用进程环境代理', () async {
    messenger.setMockMethodCallHandler(
      methods,
      (_) async => throw PlatformException(code: 'read_failed'),
    );
    var config = await MacSystemProxy.read();
    expect(config.isAvailable, false);
    expect(config.notice, contains('读取系统代理失败'));
    expect(config.findProxy(Uri.parse('https://example.com')), 'DIRECT');
  });

  test('系统代理来源通过平台桥接解析到同一份快照', () async {
    if (!Platform.isMacOS) return;
    messenger.setMockMethodCallHandler(methods, (_) async => snapshot());
    expect(
      await const ProxySettings().resolve(),
      MacSystemProxy.parseSnapshot(snapshot()),
    );
  });

  test('原生变化去抖、去重，并在停止后丢弃仍未完成的读取', () async {
    if (!Platform.isMacOS) return;
    var current = snapshot();
    Completer<Map<String, dynamic>>? pending;
    Completer<void>? reading;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (_) async {
      if (pending != null) {
        reading?.complete();
        return pending.future;
      }
      return current;
    });
    var received = <SystemProxyConfig>[];
    var refreshed = Completer<void>();
    await SystemProxyWatchService.instance.start(
      onChanged: (config) async {
        received.add(config);
        if (received.length == 2) refreshed.complete();
      },
    );
    changed();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(received.length, 1);
    current = snapshot({'httpPort': 9001});
    changed();
    changed();
    changed();
    await refreshed.future.timeout(const Duration(seconds: 3));
    expect(received.length, 2);
    expect(received.last.httpProxy, 'http://127.0.0.1:9001');
    pending = Completer<Map<String, dynamic>>();
    reading = Completer<void>();
    changed();
    await reading.future.timeout(const Duration(seconds: 3));
    var stopped = SystemProxyWatchService.instance.stop();
    pending.complete(snapshot({'httpPort': 9999}));
    await stopped;
    expect(received.length, 2);
  });

  test('刷新回调失败后，同一系统配置的下一次通知仍能重试', () async {
    if (!Platform.isMacOS) return;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(methods, (_) async => snapshot());
    var attempts = 0;
    var completed = Completer<void>();
    await SystemProxyWatchService.instance.start(
      onChanged: (_) async {
        if (++attempts == 1) throw StateError('expected refresh failure');
        completed.complete();
      },
    );
    changed();
    await completed.future.timeout(const Duration(seconds: 3));
    expect(attempts, 2);
  });
}

// Dart imports:
import 'dart:io';

// Project imports:
import 'macos_system_proxy.dart';
import 'system_proxy.dart';
import 'windows_system_proxy.dart';

Future<SystemProxyConfig> readSystemProxyConfig() {
  if (Platform.isWindows) return WindowsSystemProxy.read();
  if (Platform.isMacOS) return MacSystemProxy.read();
  return Future.value(const SystemProxyConfig.direct());
}

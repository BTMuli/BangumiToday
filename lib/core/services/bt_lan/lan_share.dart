// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:path/path.dart' as path;

/// 发现结果只是共享公告，身份和实际权限仍由 SMB 验证。
class LanShare {
  final String deviceId;
  final String deviceName;
  final String shareId;
  final String shareName;
  final String mode;
  final String address;
  final String transport;
  final int apiPort;
  final String fingerprint;

  LanShare.fromJson(Map<String, dynamic> json)
    : deviceId = json['deviceId'] as String,
      deviceName = json['deviceName'] as String,
      shareId = json['shareId'] as String,
      shareName = json['shareName'] as String,
      mode = json['mode'] as String,
      address = json['address'] as String,
      transport = json['transport'] as String,
      apiPort = json['apiPort'] as int,
      fingerprint = json['fingerprint'] as String {
    if (!validLanId(deviceId) ||
        !validLanId(shareId) ||
        !validLanName(deviceName) ||
        !validLanShareName(shareName) ||
        !isLanAddress(address) ||
        (mode != 'ro' && mode != 'rw') ||
        (transport != 'app' && transport != 'smb') ||
        (transport == 'app' &&
            (apiPort < 1 ||
                apiPort > 65535 ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(fingerprint))) ||
        (transport == 'smb' && (apiPort != 0 || fingerprint.isNotEmpty))) {
      throw const FormatException('无效的局域网共享信息');
    }
  }

  (String, String) get key => (deviceId, shareId);
  String get name => shareName;
  String get uncPath => windowsPath;

  bool get writable => mode == 'rw';

  String get windowsPath => '\\\\$address\\$shareName';

  Uri get smbUri =>
      Uri(scheme: 'smb', host: address, pathSegments: [shareName]);
}

bool validLanId(String value) => RegExp(r'^[0-9a-f]{32}$').hasMatch(value);

bool validLanName(String value) =>
    value.isNotEmpty &&
    value.trim() == value &&
    utf8.encode(value).length <= 64 &&
    !RegExp(r'[\p{Cc}\p{Cf}]', unicode: true).hasMatch(value);

bool validLanShareName(String value) =>
    validLanName(value) &&
    value != '.' &&
    value != '..' &&
    !RegExp(r'[\\/:*?"<>|]').hasMatch(value);

/// 与 bt_lan 的 IsLAN 一致，只允许 IPv4 私网、链路本地和回环地址。
bool isLanAddress(String value) {
  var address = InternetAddress.tryParse(value);
  if (address == null || address.type != InternetAddressType.IPv4) return false;
  var bytes = address.rawAddress;
  return bytes[0] == 10 ||
      bytes[0] == 127 ||
      (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
      (bytes[0] == 192 && bytes[1] == 168) ||
      (bytes[0] == 169 && bytes[1] == 254);
}

/// 只从安装包中解析服务位置，不搜索 PATH 或执行仓库内的源码。
String bundledLanExecutable({
  required String hostExecutablePath,
  required String operatingSystem,
}) {
  var paths = path.Context(
    style: operatingSystem == 'windows' ? path.Style.windows : path.Style.posix,
  );
  var directory = paths.dirname(hostExecutablePath);
  switch (operatingSystem) {
    case 'windows':
      return paths.join(directory, 'bt_lan', 'bt_lan.exe');
    case 'macos':
      if (paths.basename(directory) != 'MacOS' ||
          paths.basename(paths.dirname(directory)) != 'Contents') {
        throw StateError('局域网服务必须从 macOS 应用包启动');
      }
      return paths.join(paths.dirname(directory), 'Helpers', 'bt_lan');
    default:
      throw UnsupportedError('当前平台不支持局域网共享');
  }
}

/// 核对共享源，而不是从名称猜出 /Volumes 下的挂载点。
String? macLanMountPoint(String mounts, LanShare share) {
  var entry = RegExp(r'^(//.+?) on (/.+?) \(smbfs(?:,|\))');
  for (var line in mounts.split('\n')) {
    var match = entry.firstMatch(line);
    if (match == null) continue;
    var source = Uri.tryParse('smb:${match[1]}');
    if (source != null &&
        source.host == share.address &&
        source.pathSegments.length == 1 &&
        source.pathSegments.single == share.name) {
      return match[2];
    }
  }
  return null;
}

bool lanDirectoryIsWithin(
  String root,
  String directory, {
  required bool windows,
}) {
  var paths = path.Context(
    style: windows ? path.Style.windows : path.Style.posix,
  );
  if (paths.split(directory).contains('..')) return false;
  root = paths.normalize(root);
  directory = paths.normalize(directory);
  return paths.equals(root, directory) || paths.isWithin(root, directory);
}

String normalizeWindowsLanPath(String value) {
  // Windows 的实路径可能用扩展 UNC 前缀表示同一个共享。
  const prefix = r'\\?\UNC\';
  return value.toUpperCase().startsWith(prefix)
      ? r'\\' + value.substring(prefix.length)
      : value;
}

// Dart imports:
import 'dart:io';
import 'dart:typed_data';

// Package imports:
import 'package:path/path.dart' as path;

/// Resolve only the shipped bundle layout; never search the developer's PATH.
String bundledEngineExecutable({
  required String hostExecutablePath,
  required String operatingSystem,
}) {
  var paths = path.Context(
    style: operatingSystem == 'windows' ? path.Style.windows : path.Style.posix,
  );
  var hostDirectory = paths.dirname(hostExecutablePath);
  if (operatingSystem == 'windows') {
    return paths.join(hostDirectory, 'bt_download', 'bt_download.exe');
  }
  if (operatingSystem == 'macos') {
    if (paths.basename(hostDirectory) != 'MacOS' ||
        paths.basename(paths.dirname(hostDirectory)) != 'Contents') {
      throw StateError('下载引擎必须从 macOS 应用包的 Contents/MacOS 启动');
    }
    return paths.join(paths.dirname(hostDirectory), 'Helpers', 'bt_download');
  }
  throw UnsupportedError('当前平台不支持内置下载引擎');
}

/// The first macOS release ships a thin arm64 Mach-O helper.
Future<void> validateMacEngineExecutable(String executable) async {
  var file = File(executable);
  var stat = await file.stat();
  if (stat.type != FileSystemEntityType.file) {
    throw FileSystemException('应用包缺少下载引擎，请重新安装完整应用', executable);
  }
  if (stat.mode & 0x49 == 0) {
    throw FileSystemException('下载引擎没有执行权限，请检查应用安装包', executable);
  }
  var header = await file.open();
  try {
    var bytes = await header.read(8);
    if (bytes.length != 8 ||
        ByteData.sublistView(bytes).getUint32(0, Endian.little) != 0xfeedfacf ||
        ByteData.sublistView(bytes).getUint32(4, Endian.little) != 0x0100000c) {
      throw FileSystemException('下载引擎架构不匹配，当前版本需要 arm64 引擎', executable);
    }
  } finally {
    await header.close();
  }
}

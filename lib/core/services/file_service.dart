// Dart imports:
import 'dart:io';
import 'dart:typed_data';

// Package imports:
import 'package:crypto/crypto.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

// Project imports:
import '../../core/logging/log_tool.dart';
import '../../ui/bt_infobar.dart';
import 'app_data_identity.dart';

/// Cached result of the one-time TensorRT component directory resolution.
Future<String>? _tensorRtDirectory;

/// TensorRT components live in the application's own data directory rather
/// than `%LOCALAPPDATA%`. An MSIX package redirects the latter into its
/// per-package `LocalCache`, so a path built from the environment variable
/// resolves to a physical location that the extractor's own process does not
/// see, and a verified archive appears missing at extraction time.
///
/// An installation made under the previous root is adopted once, so existing
/// users do not re-download the components. Concurrent callers share the same
/// resolution and migration.
Future<String> playbackTensorRtDirectory() {
  return _tensorRtDirectory ??= () async {
    var directory = await BTFileTool().getAppDataPath('playback-tensorrt');
    var local = Platform.environment['LOCALAPPDATA'];
    if (local == null) return directory;
    var legacy = path.join(local, 'BangumiToday', 'playback-tensorrt');
    if (path.equals(legacy, directory) || !await Directory(legacy).exists()) {
      return directory;
    }
    if (!await Directory(directory).exists()) {
      try {
        await Directory(legacy).rename(directory);
        return directory;
      } on FileSystemException {
        /* Fall back to moving the known entries below. */
      }
    }
    for (var name in ['downloads', 'engines']) {
      var source = Directory(path.join(legacy, name));
      var target = Directory(path.join(directory, name));
      if (!await source.exists() || await target.exists()) continue;
      try {
        await source.rename(target.path);
      } on FileSystemException {
        /* A partial move is rebuilt on demand. */
      }
    }
    return directory;
  }();
}

/// 目录不存在与系统无法打开目录是不同的失败原因。
enum DirectoryOpenResult { opened, notFound, failed }

/// 文件工具
class BTFileTool {
  BTFileTool._();

  static final BTFileTool _instance = BTFileTool._();

  /// 获取实例
  factory BTFileTool() => _instance;

  /// 获取应用数据目录
  Future<String> getAppDataDir() async {
    if (Platform.isMacOS) {
      var support = await getApplicationSupportDirectory();
      return path.join(support.path, appDataIdentity);
    }
    var dir = await getApplicationDocumentsDirectory();
    return path.join(dir.path, 'BangumiToday');
  }

  /// 可重建缓存与核心数据分开存放；保留其他平台现有路径。
  Future<String> getCachePath(String relativePath) async {
    if (!Platform.isMacOS) return getAppDataPath('cache/$relativePath');
    var cache = await getApplicationCacheDirectory();
    return path.join(cache.path, appDataIdentity, relativePath);
  }

  /// 获取相对应用数据目录的路径
  Future<String> getAppDataPath(String relativePath) async {
    var dir = await getAppDataDir();
    return path.join(dir, relativePath);
  }

  /// 检测文件是否存在
  Future<bool> isFileExist(String path) async {
    return File(path).exists();
  }

  /// 创建文件
  Future<File> createFile(String path) async {
    return File(path).create(recursive: true);
  }

  /// 读取文件
  Future<String?> readFile(String path) async {
    if (await _instance.isFileExist(path)) {
      return File(path).readAsString();
    } else {
      return null;
    }
  }

  /// 写入文件
  Future<File> writeFile(String path, String content) async {
    return File(path).writeAsString(content);
  }

  /// 检测目录是否存在
  Future<bool> isDirExist(String defaultPath) {
    return Directory(defaultPath).exists();
  }

  /// 创建目录
  Future<Directory> createDir(String defaultPath) {
    return Directory(defaultPath).create(recursive: true);
  }

  /// 获取文件相对路径，递归模式用于种子内的子目录。
  Future<List<String>> getFileNames(
    String dirPath, {
    bool recursive = false,
  }) async {
    var dir = Directory(dirPath);
    if (await dir.exists()) {
      return dir
          .list(recursive: recursive, followLinks: false)
          .where((e) => e is File)
          .map((e) => path.relative(e.path, from: dirPath))
          .toList();
    } else {
      return [];
    }
  }

  /// 文件删除
  Future<bool> deleteFile(String path, {BuildContext? context}) async {
    var check = await isFileExist(path);
    if (!check) return true;
    try {
      await File(path).delete();
    } catch (e) {
      var errInfo = ['删除文件失败', '文件：$path', '错误：$e'];
      if (context != null && context.mounted) {
        await BtInfobar.error(context, errInfo.join('\n'));
      }
      BTLogTool.error(errInfo);
      return false;
    }
    return true;
  }

  /// 获取文件大小-调用FileStat
  int getFileSize(String path) {
    var stat = FileStat.statSync(path);
    return stat.size;
  }

  /// 打开目录
  Future<DirectoryOpenResult> openDir(String dirPath) async {
    try {
      if (!await isDirExist(dirPath)) return DirectoryOpenResult.notFound;
      if (Platform.isWindows) {
        // url_launcher 使用 ShellExecuteW；Explorer 的进程退出码不代表打开结果。
        var opened = await launchUrl(
          Uri.directory(path.absolute(dirPath)),
          mode: LaunchMode.externalApplication,
        );
        if (opened) return DirectoryOpenResult.opened;
        BTLogTool.warn('打开目录失败：$dirPath（Shell 未能打开目录）');
        return DirectoryOpenResult.failed;
      }
      var result = await Process.run('/usr/bin/open', [
        path.absolute(dirPath),
      ], runInShell: false);
      if (result.exitCode == 0) return DirectoryOpenResult.opened;
      BTLogTool.warn('打开目录失败：$dirPath（退出码 ${result.exitCode}）');
    } on Exception catch (error) {
      BTLogTool.warn('打开目录失败：$dirPath，$error');
    }
    return DirectoryOpenResult.failed;
  }

  /// 将unit8list写入文件并返回文件路径
  Future<String> writeTempImage(
    Uint8List data,
    String name,
    int progress,
  ) async {
    var dir = path.join(await getAppDataDir(), 'screenshots');
    await createDir(dir);
    var hashFile = md5.convert(name.codeUnits).toString();
    var file = File(path.join(dir, '${hashFile}_$progress.jpeg'));
    await file.writeAsBytes(data);
    return file.path;
  }

  /// 打开截图目录
  Future<void> openScreenshotDir() async {
    var dir = path.join(await getAppDataDir(), 'screenshots');
    await openDir(dir);
  }

  /// 删除目录
  Future<void> deleteDir(String dirPath) async {
    var check = await isDirExist(dirPath);
    if (!check) return;
    await Directory(dirPath).delete(recursive: true);
  }

  /// 计算目录大小
  Future<int> getDirSize(String dirPath) async {
    var dir = Directory(dirPath);
    if (!await dir.exists()) return 0;
    var size = 0;
    await for (var entity in dir.list(recursive: true)) {
      if (entity is File) {
        size += await entity.length();
      }
    }
    return size;
  }

  /// 清空目录内容（不删除目录本身）
  Future<void> clearDir(String dirPath) async {
    var dir = Directory(dirPath);
    if (!await dir.exists()) return;
    await for (var entity in dir.list()) {
      if (entity is File) {
        await entity.delete();
      } else if (entity is Directory) {
        await entity.delete(recursive: true);
      }
    }
  }

  /// 格式化文件大小
  static String formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(2)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

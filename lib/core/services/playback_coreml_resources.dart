// Dart imports:
import 'dart:convert';
import 'dart:io';

// Package imports:
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

/// Validated resources from the same signed app as the active mpv framework.
/// Installation and model conversion belong to the native bundle build.
class PlaybackCoreMlResources {
  PlaybackCoreMlResources({String? contentsDirectory})
    : contentsDirectory =
          contentsDirectory ??
          path.normalize(
            path.join(path.dirname(Platform.resolvedExecutable), '..'),
          );

  final String contentsDirectory;
  bool ready = false;
  String? error;
  String? manifestSha256;
  Future<void>? _initialization;
  final _models = <({int slot, int width, int height}), String>{};

  String get resourceDirectory =>
      path.join(contentsDirectory, 'Resources', 'bt_animejanai');
  String get modelDirectory => path.join(resourceDirectory, 'models');
  String get mpvLibraryPath => path.join(
    contentsDirectory,
    'Frameworks',
    'Mpv.framework',
    'Versions',
    'A',
    'Mpv',
  );
  String get libraryPath => path.join(
    contentsDirectory,
    'Frameworks',
    'bt_animejanai',
    'libbt_animejanai.dylib',
  );

  Future<void> initialize() => _initialization ??= _initialize();

  Future<void> _initialize() async {
    if (!Platform.isMacOS) return;
    var version = RegExp(
      r'(\d+)\.(\d+)',
    ).firstMatch(Platform.operatingSystemVersion);
    if (version == null || int.parse(version.group(1)!) < 15) {
      error = 'AnimeJaNai Core ML 模型需要 macOS 15 或更高版本';
      return;
    }
    try {
      var runtimeFile = File(
        path.join(resourceDirectory, 'runtime-manifest.json'),
      );
      // An ordinary media_kit bundle remains fully usable without AI assets.
      if (!await runtimeFile.exists()) return;
      var runtime = jsonDecode(await runtimeFile.readAsString()) as Map;
      if (runtime['schemaVersion'] != 1 || runtime['architecture'] != 'arm64') {
        throw const FormatException('不支持的 Core ML 运行时清单');
      }
      var paths = <String>{};
      for (var record in runtime['files'] as List) {
        var relative = record['bundlePath'] as String;
        if (!paths.add(relative)) {
          throw const FormatException('Core ML 运行时文件重复');
        }
        await _verifyFile(contentsDirectory, record, relative);
      }
      if (!paths.contains('Frameworks/Mpv.framework/Versions/A/Mpv') ||
          !paths.contains('Frameworks/bt_animejanai/libbt_animejanai.dylib')) {
        throw const FormatException('Core ML 播放运行时不完整');
      }
      var file = File(path.join(modelDirectory, 'manifest.json'));
      var bytes = await file.readAsBytes();
      var digest = sha256.convert(bytes).toString();
      if (runtime['modelsManifestSha256'] != digest) {
        throw const FormatException('Core ML 模型清单校验失败');
      }
      var manifest = jsonDecode(utf8.decode(bytes)) as Map;
      if (manifest['schemaVersion'] != 1 ||
          (manifest['conversionVersion'] != 'native-pixel-rearrange-v2' &&
              manifest['conversionVersion'] != 'metal-crd4-v3') ||
          manifest['minimumMacOS'] != '15.0') {
        throw const FormatException('不支持的 Core ML 模型转换版本');
      }
      var checkedFiles = <String>{};
      for (var record in manifest['files'] as List) {
        var relative = record['path'] as String;
        if (!checkedFiles.add(relative)) {
          throw const FormatException('Core ML 共享资源重复');
        }
        await _verifyFile(modelDirectory, record, relative);
      }
      if (checkedFiles.length != 2 ||
          !checkedFiles.containsAll([
            'licenses/AnimeJaNai.txt',
            'NOTICE.txt',
          ])) {
        throw const FormatException('Core ML 模型许可与归属说明不完整');
      }
      for (var model in manifest['models'] as List) {
        var slot = model['slot'] as int;
        var width = model['width'] as int;
        var height = model['height'] as int;
        var key = (slot: slot, width: width, height: height);
        if (![1, 2].contains(slot) ||
            ![
              (width: 1280, height: 720),
              (width: 1920, height: 1080),
            ].contains((width: width, height: height)) ||
            _models.containsKey(key) ||
            model['outputWidth'] != width * 2 ||
            model['outputHeight'] != height * 2 ||
            model['inputName'] != 'input' ||
            model['outputName'] != 'output' ||
            model['dataType'] != 'float16' ||
            model['layout'] != 'NCHW' ||
            model['specificationVersion'] != 9 ||
            model['sourceSha256'] != _sourceHashes[slot]) {
          throw const FormatException('Core ML 模型契约不一致');
        }
        var relative = model['modelPath'] as String;
        var package = _contained(modelDirectory, relative);
        if (!relative.endsWith('.mlpackage') ||
            !await Directory(package).exists()) {
          throw const FormatException('Core ML 模型包缺失');
        }
        for (var record in model['files'] as List) {
          var relativeFile = record['path'] as String;
          if (!path.posix.isWithin(relative, relativeFile) ||
              !checkedFiles.add(relativeFile)) {
            throw const FormatException('Core ML 模型文件清单不一致');
          }
          await _verifyFile(modelDirectory, record, relativeFile);
        }
        if (!checkedFiles.contains('$relative/Manifest.json')) {
          throw const FormatException('Core ML 模型缺少包清单');
        }
        _models[key] = package;
      }
      if (_models.length != 4) {
        throw const FormatException('Core ML 两档模型资源不完整');
      }
      manifestSha256 = digest;
      ready = true;
    } catch (failure) {
      _models.clear();
      error = 'Core ML 资源不可用：$failure';
    }
  }

  // Match windows/playback/inference/dependencies.lock.json and the converter.
  static const _sourceHashes = {
    1: '7b804d87320f37b7269d6e27796046fbd975e95e2aa1f65d5557f52a36282716',
    2: 'b308e93c3dda3c4f9f968295b2b7b8d1c0583a711bca53a08d51134d9d1cbd5c',
  };

  String modelPath(int slot, int width, int height) {
    var model = _models[(slot: slot, width: width, height: height)];
    if (!ready || model == null) {
      throw StateError(error ?? 'Core ML 暂仅支持 720p / 1080p 两档模型');
    }
    return model;
  }

  static String _contained(String root, String relative) {
    if (relative.isEmpty ||
        relative.contains(RegExp(r'[\\\r\n\x00]')) ||
        path.posix.isAbsolute(relative) ||
        path.posix.normalize(relative) != relative ||
        relative.split('/').contains('..')) {
      throw const FormatException('无效的 Core ML 资源路径');
    }
    var file = path.joinAll([root, ...relative.split('/')]);
    if (!path.isWithin(root, file)) {
      throw const FormatException('Core ML 资源路径越界');
    }
    return file;
  }

  static Future<void> _verifyFile(
    String root,
    dynamic record,
    String relative,
  ) async {
    var file = File(_contained(root, relative));
    var resolved = await file.resolveSymbolicLinks();
    var resolvedRoot = await Directory(root).resolveSymbolicLinks();
    if (!path.isWithin(resolvedRoot, resolved) ||
        await file.length() != record['bytes'] ||
        (await sha256.bind(file.openRead()).first).toString() !=
            record['sha256']) {
      throw FormatException('Core ML 资源校验失败：$relative');
    }
  }
}

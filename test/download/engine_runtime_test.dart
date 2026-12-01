// Dart imports:
import 'dart:io';
import 'dart:typed_data';

// Package imports:
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;

// Project imports:
import 'package:bangumi_today/core/services/bt_engine/runtime.dart';

void main() {
  test('Windows 保持现有引擎布局与空格路径', () {
    expect(
      bundledEngineExecutable(
        hostExecutablePath: r'C:\Program Files\Bangumi Today\bangumi_today.exe',
        operatingSystem: 'windows',
      ),
      r'C:\Program Files\Bangumi Today\bt_download\bt_download.exe',
    );
  });

  test('macOS 从 Contents/MacOS 定位 Helpers，保留中文和空格', () {
    expect(
      bundledEngineExecutable(
        hostExecutablePath: '/应用程序/Bangumi Today.app/Contents/MacOS/app',
        operatingSystem: 'macos',
      ),
      '/应用程序/Bangumi Today.app/Contents/Helpers/bt_download',
    );
  });

  test('macOS 非应用包路径和不支持的平台不能回退 PATH', () {
    expect(
      () => bundledEngineExecutable(
        hostExecutablePath: '/usr/bin/dart',
        operatingSystem: 'macos',
      ),
      throwsStateError,
    );
    expect(
      () => bundledEngineExecutable(
        hostExecutablePath: '/usr/bin/app',
        operatingSystem: 'linux',
      ),
      throwsUnsupportedError,
    );
  });

  group('macOS 引擎文件检查', () {
    late Directory workspace;
    late File helper;
    setUp(() async {
      var root = await Directory(
        'temp/macos-engine-runtime-test',
      ).create(recursive: true);
      workspace = await root.createTemp('case-');
      helper = File(path.join(workspace.path, '引擎 文件'));
    });
    tearDown(() => workspace.delete(recursive: true));

    Future<void> header(int cpu, {bool executable = true}) async {
      var bytes = ByteData(8)
        ..setUint32(0, 0xfeedfacf, Endian.little)
        ..setUint32(4, cpu, Endian.little);
      await helper.writeAsBytes(bytes.buffer.asUint8List());
      var result = await Process.run('chmod', [
        executable ? '755' : '644',
        helper.path,
      ]);
      expect(result.exitCode, 0);
    }

    test('缺失的引擎报告安装包不完整', () async {
      await expectLater(
        validateMacEngineExecutable(helper.path),
        throwsA(isA<FileSystemException>()),
      );
    });
    test('缺少执行权限时拒绝启动', () async {
      await header(0x0100000c, executable: false);
      await expectLater(
        validateMacEngineExecutable(helper.path),
        throwsA(isA<FileSystemException>()),
      );
    });
    test('x64 架构被拒绝，arm64 通过', () async {
      await header(0x01000007);
      await expectLater(
        validateMacEngineExecutable(helper.path),
        throwsA(isA<FileSystemException>()),
      );
      await header(0x0100000c);
      await validateMacEngineExecutable(helper.path);
    });
    test('截断或错误的 Mach-O 头不能当作引擎', () async {
      await header(0x0100000c);
      await helper.writeAsBytes([1, 2, 3]);
      await expectLater(
        validateMacEngineExecutable(helper.path),
        throwsA(isA<FileSystemException>()),
      );
    });
  }, skip: Platform.isWindows);
}

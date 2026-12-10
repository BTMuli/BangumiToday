// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Project imports:
import '../../../database/app/app_config.dart';
import 'lan_connection.dart';
import 'lan_share.dart';

/// 应用托管的 bt_lan 子进程；离开设置页后继续发布，应用退出时停止。
class BTLanService extends ChangeNotifier {
  BTLanService({String? executable}) : _executable = executable;

  static final instance = BTLanService();
  final String? _executable;
  final selected = ValueNotifier<LanShare?>(null);
  Process? _publisher;
  Process? _scanner;
  Completer<void>? _publisherSettled;
  bool _closing = false;
  bool publishing = false;
  bool changingPublisher = false;
  bool scanning = false;
  String? publisherError;
  String? publisherStatus;
  String? pairingCode;
  String? publisherAccount;
  final _connections = <LanConnection>[];
  List<LanShare> peers = const [];

  String get executable =>
      _executable ??
      bundledLanExecutable(
        hostExecutablePath: Platform.resolvedExecutable,
        operatingSystem: Platform.operatingSystem,
      );

  Future<Process> _start(List<String> arguments) async {
    if (_closing) throw StateError('应用正在退出');
    var file = executable;
    if (!await File(file).exists()) {
      throw FileSystemException('缺少 bt_lan 服务，请重新构建或安装完整应用', file);
    }
    var process = await Process.start(file, arguments);
    if (_closing) {
      await _terminate(process);
      throw StateError('应用正在退出');
    }
    return process;
  }

  Future<void> startPublishing({
    required String directory,
    required String shareName,
    required String deviceName,
    required bool writable,
    String transport = 'app',
  }) async {
    if (_closing || changingPublisher || _publisher != null) {
      throw StateError('请先停止当前发布');
    }
    if (!validLanShareName(shareName) || !validLanName(deviceName)) {
      throw const FormatException('请填写有效的设备名和 SMB 共享名（最多 64 字节）');
    }
    changingPublisher = true;
    _publisherSettled = Completer<void>();
    publisherError = null;
    publisherStatus = '正在检查共享配置';
    notifyListeners();
    Process? process;
    try {
      if (!Directory(directory).isAbsolute ||
          !await Directory(directory).exists()) {
        throw const FormatException('请选择存在的本地共享目录');
      }
      var config = BtsAppConfig();
      var deviceId = await config.read('lanDeviceId');
      if (deviceId == null || !validLanId(deviceId)) {
        var random = Random.secure();
        deviceId = List.generate(
          16,
          (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join();
        await config.write('lanDeviceId', deviceId);
      }
      process = await _start([
        'serve',
        '--configure',
        '--transport',
        transport,
        '--parent-stdin',
        '--directory',
        directory,
        '--share',
        shareName,
        '--name',
        deviceName,
        '--device-id',
        deviceId,
        '--mode',
        writable ? 'rw' : 'ro',
      ]);
      _publisher = process;
      var ready = Completer<void>();
      var diagnostics = StringBuffer();
      var stderrDone = process.stderr.forEach((bytes) {
        if (diagnostics.length < 4096) {
          diagnostics.write(utf8.decode(bytes, allowMalformed: true));
        }
      });
      var stdoutDone = () async {
        try {
          await for (var line
              in process!.stdout
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())) {
            if (ready.isCompleted) continue;
            try {
              var event = jsonDecode(line) as Map<String, dynamic>;
              if (event['event'] == 'status') {
                publisherStatus = switch (event['stage'] as String) {
                  'checking' => '正在检查共享服务与防火墙',
                  'authorizing' => '等待系统管理员授权并配置共享',
                  'verifying' => '正在复核共享服务与防火墙',
                  'accountRequired' => '请在系统设置中启用账户的 SMB 共享',
                  _ => throw const FormatException('无效的共享配置阶段'),
                };
                notifyListeners();
                continue;
              }
              if (event['event'] != 'ready' || event['port'] != 45839) {
                throw const FormatException('无效的 bt_lan 启动响应');
              }
              if (event['transport'] != transport) {
                throw const FormatException('共享方式与启动请求不一致');
              }
              pairingCode = event['pairingCode'] as String;
              publisherAccount = event['account'] as String;
              if (transport == 'app' &&
                  !RegExp(r'^\d{6}$').hasMatch(pairingCode!)) {
                throw const FormatException('无效的设备配对码');
              }
              ready.complete();
            } catch (error, stack) {
              ready.completeError(error, stack);
            }
          }
        } catch (error, stack) {
          if (!ready.isCompleted) ready.completeError(error, stack);
        }
      }();
      var running = process;
      unawaited(() async {
        var code = await running.exitCode;
        try {
          await Future.wait([stderrDone, stdoutDone]);
        } catch (error, stack) {
          if (!ready.isCompleted) ready.completeError(error, stack);
        }
        var reason = diagnostics.toString().trim();
        if (!ready.isCompleted) {
          ready.completeError(StateError('bt_lan 启动失败 ($code)：$reason'));
        }
        if (_publisher == running) {
          _publisher = null;
          publishing = false;
          pairingCode = null;
          publisherAccount = null;
          publisherError =
              'bt_lan 已退出 ($code)'
              '${reason.isEmpty ? '' : '：$reason'}';
          notifyListeners();
        }
      }());
      // 系统授权包含人工操作；不能沿用仅启动广播进程的 5 秒超时。
      await ready.future.timeout(const Duration(minutes: 5));
      if (_publisher != process) {
        throw StateError(publisherError ?? '发布已停止');
      }
      await config.write(
        'lanPublisher',
        jsonEncode({
          'directory': directory,
          'shareName': shareName,
          'deviceName': deviceName,
          'writable': writable,
          'transport': transport,
        }),
      );
      if (_closing || _publisher != process) {
        throw StateError(publisherError ?? '发布已停止');
      }
      publishing = true;
    } catch (error) {
      if (_publisher == process) _publisher = null;
      if (process != null) await _terminate(process);
      publishing = false;
      pairingCode = null;
      publisherAccount = null;
      publisherError = error.toString();
      rethrow;
    } finally {
      changingPublisher = false;
      publisherStatus = null;
      _publisherSettled!.complete();
      _publisherSettled = null;
      notifyListeners();
    }
  }

  Future<void> stopPublishing() async {
    if (changingPublisher) return;
    changingPublisher = true;
    _publisherSettled = Completer<void>();
    notifyListeners();
    try {
      var process = _publisher;
      _publisher = null;
      if (process != null) await _terminate(process);
      publishing = false;
      publisherError = null;
      pairingCode = null;
      publisherAccount = null;
    } finally {
      changingPublisher = false;
      _publisherSettled!.complete();
      _publisherSettled = null;
      notifyListeners();
    }
  }

  Future<void> discover({String host = ''}) async {
    if (scanning) return;
    host = host.trim();
    if (host.isNotEmpty && !isLanAddress(host)) {
      throw const FormatException('请输入局域网 IPv4 地址');
    }
    scanning = true;
    peers = const [];
    notifyListeners();
    Process? process;
    try {
      process = await _start([
        'discover',
        if (host.isNotEmpty) ...['--host', host],
      ]);
      _scanner = process;
      var output = process.stdout.transform(utf8.decoder).join();
      var diagnostics = process.stderr.transform(utf8.decoder).join();
      var code = await process.exitCode.timeout(const Duration(seconds: 7));
      var result = await output;
      var error = await diagnostics;
      if (code != 0) throw StateError('发现失败 ($code)：${error.trim()}');
      var decoded = jsonDecode(result) as List;
      if (decoded.length > 64) {
        throw const FormatException('发现结果超出协议上限');
      }
      peers = decoded
          .map((row) => LanShare.fromJson(row as Map<String, dynamic>))
          .toList(growable: false);
    } finally {
      _scanner = null;
      if (process != null) await _terminate(process);
      scanning = false;
      notifyListeners();
    }
  }

  Future<void> shutdown() async {
    _closing = true;
    await Future.wait(_connections.map((connection) => connection.close()));
    _connections.clear();
    // 授权尚未完成时也要终止服务，让 bt_lan 取消等待系统配置的子进程。
    var settled = _publisherSettled?.future;
    var publisher = _publisher;
    _publisher = null;
    if (publisher != null) await _terminate(publisher);
    var scanner = _scanner;
    _scanner = null;
    if (scanner != null) await _terminate(scanner);
    await settled;
    await stopPublishing();
  }

  Future<void> _terminate(Process process) async {
    unawaited(process.stdin.close().catchError((Object _) {}));
    try {
      await process.exitCode.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      process.kill();
      await process.exitCode.timeout(const Duration(seconds: 2));
    }
  }

  Future<String> rootFor(LanShare share) async {
    if (share.transport != 'smb') {
      throw StateError('应用共享需通过配对文件接口访问，不能作为系统目录');
    }
    String? directory;
    if (Platform.isWindows) {
      directory = share.uncPath;
    } else if (Platform.isMacOS) {
      var result = await Process.run(
        '/sbin/mount',
        const <String>[],
      ).timeout(const Duration(seconds: 4));
      if (result.exitCode == 0) {
        directory = macLanMountPoint(result.stdout as String, share);
      }
    }
    if (directory == null || !await Directory(directory).exists()) {
      var address = share.smbUri;
      throw StateError('共享不可用，请先在系统中连接 $address。');
    }
    return directory;
  }

  Future<void> checkSmbConnection(LanShare share) async {
    try {
      var socket = await Socket.connect(
        share.address,
        445,
        timeout: const Duration(seconds: 4),
      );
      socket.destroy();
    } on SocketException {
      throw StateError(
        '无法连接 ${share.address}:445。请检查发送端 SMB 服务和防火墙，'
        '以及两端网络或跨网段路由是否互通。',
      );
    }
  }

  Future<LanConnection> connect(LanShare peer, String code) async {
    var config = BtsAppConfig();
    var id = await config.read('lanDeviceId');
    if (id == null || !validLanId(id)) {
      var random = Random.secure();
      id = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      await config.write('lanDeviceId', id);
    }
    var connection = await LanConnection.connect(
      executable: executable,
      peer: peer,
      code: code,
      clientId: id,
    );
    if (_closing) {
      await connection.close();
      throw StateError('应用正在退出');
    }
    _connections.add(connection);
    return connection;
  }

  Future<void> disconnect(LanConnection connection) async {
    _connections.remove(connection);
    await connection.close();
  }

  Future<String> validateDirectory(
    LanShare share,
    String selectedPath, {
    required bool requireWrite,
  }) async {
    if (requireWrite && !share.writable) {
      throw StateError('发送端将该共享标为只读，不能用作下载目录。');
    }
    var root = await rootFor(share);
    var realRoot = await Directory(root).resolveSymbolicLinks();
    var realSelected = await Directory(selectedPath).resolveSymbolicLinks();
    if (Platform.isWindows) {
      realRoot = normalizeWindowsLanPath(realRoot);
      realSelected = normalizeWindowsLanPath(realSelected);
    }
    if (!lanDirectoryIsWithin(root, realRoot, windows: Platform.isWindows) ||
        !lanDirectoryIsWithin(
          realRoot,
          realSelected,
          windows: Platform.isWindows,
        )) {
      throw StateError('所选目录不在已确认的共享范围内。');
    }
    if (requireWrite) {
      // 广播里的读写标记不是授权，实际验证当前 SMB 凭据能否写入。
      var probe = await Directory(realSelected).createTemp('.bt-lan-write-');
      await probe.delete();
    }
    return realSelected;
  }
}

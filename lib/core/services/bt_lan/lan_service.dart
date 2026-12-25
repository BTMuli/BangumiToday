// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Project imports:
import '../../../database/app/app_config.dart';
import 'lan_authorization.dart';
import 'lan_share.dart';
import 'windows_smb_connection.dart';

typedef LanExport = ({String directory, String shareName});

/// 应用托管的 bt_lan 子进程；离开设置页后继续发布，应用退出时停止。
class BTLanService extends ChangeNotifier {
  BTLanService({String? executable}) : _executable = executable;

  static final instance = BTLanService();
  final String? _executable;
  late final authorization = LanAuthorization(_start);
  final selected = ValueNotifier<LanShare?>(null);
  Process? _publisher;
  Process? _scanner;
  Completer<void>? _publisherSettled;
  bool _closing = false;
  bool publishing = false;
  bool changingPublisher = false;
  bool closingShare = false;
  bool scanning = false;
  String? publisherError;
  String? publisherStatus;
  String? publisherAccount;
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
    String macAccount = '',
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
        '--parent-stdin',
        if (Platform.isMacOS && macAccount.isNotEmpty) ...[
          '--account',
          macAccount,
        ],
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
              publisherAccount = event['account'] as String;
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
          if (Platform.isMacOS) 'macAccount': macAccount,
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

  Future<bool> systemShareEnabled(LanExport target) =>
      _systemShare(target, close: false);

  Future<bool> _systemShare(LanExport target, {required bool close}) async {
    var process = await _start([
      close ? 'close-share' : 'share-status',
      '--directory',
      target.directory,
      '--share',
      target.shareName,
    ]);
    try {
      var output = process.stdout.transform(utf8.decoder).join();
      var diagnostics = process.stderr.transform(utf8.decoder).join();
      var code = await process.exitCode.timeout(
        close ? const Duration(minutes: 3) : const Duration(seconds: 15),
      );
      var result = await output;
      var detail = (await diagnostics).trim();
      if (code != 0) {
        throw StateError(detail.isEmpty ? 'SMB 操作失败 ($code)' : detail);
      }
      return (jsonDecode(result) as Map<String, dynamic>)['shared'] as bool;
    } finally {
      process.kill();
    }
  }

  Future<void> stopPublishing() => _stopPublishing(null);

  Future<void> closeSystemShare(LanExport target) => _stopPublishing(target);

  Future<void> _stopPublishing(LanExport? target) async {
    if (changingPublisher) throw StateError('正在更新发布状态');
    changingPublisher = true;
    closingShare = target != null;
    publisherStatus = closingShare ? '正在关闭 SMB 共享' : '正在停止广播';
    _publisherSettled = Completer<void>();
    notifyListeners();
    try {
      await authorization.cancel();
      var process = _publisher;
      _publisher = null;
      if (process != null) await _terminate(process);
      publishing = false;
      publisherError = null;
      publisherAccount = null;
      if (target != null) {
        notifyListeners();
        if (await _systemShare(target, close: true)) {
          throw StateError('系统仍在共享此目录');
        }
      }
    } finally {
      closingShare = false;
      publisherStatus = null;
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
      if (peers.isNotEmpty) {
        // New scans go first. Cached entries stay available when peers are off.
        var latest = {for (var peer in peers) peer.key: peer};
        for (var peer in await savedShares()) {
          latest.putIfAbsent(peer.key, () => peer);
        }
        await BtsAppConfig().write(
          'lanSavedShares',
          jsonEncode(latest.values.take(64).toList()),
        );
      }
    } finally {
      _scanner = null;
      if (process != null) await _terminate(process);
      scanning = false;
      notifyListeners();
    }
  }

  Future<void> shutdown() async {
    _closing = true;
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

  /// Cache only discovery metadata, never the SMB credentials.
  Future<List<LanShare>> savedShares() async {
    var value = await BtsAppConfig().read('lanSavedShares');
    if (value == null || value.isEmpty) return const [];
    var rows = jsonDecode(value) as List;
    return rows
        .take(64)
        .map((row) => LanShare.fromJson(row as Map<String, dynamic>))
        .toList(growable: false);
  }

  /// Lists configured SMB paths without trying to connect or change settings.
  Future<List<String>> progressRoots({
    bool writing = false,
    bool cleanupOnly = false,
  }) async {
    var config = BtsAppConfig();
    var enabled = await config.read('lanPublisher');
    var peers = await savedShares();
    var result = <String>[];
    if (enabled != null &&
        enabled.isNotEmpty &&
        (!writing || publishing || cleanupOnly)) {
      var publisher = jsonDecode(enabled);
      if (publisher is Map<String, dynamic> &&
          publisher['directory'] is String) {
        result.add(publisher['directory'] as String);
      }
    }
    // Even with sharing stopped, completion can clean local progress files.
    // Never reconnect or write to a remote share just for this fallback.
    if (cleanupOnly) return result;
    if (Platform.isWindows) {
      // A periodic progress write must not reconnect a disconnected share.
      if (writing) {
        result.addAll(await connectedShares(peers.where((p) => p.writable)));
      } else {
        result.addAll(peers.map((peer) => peer.uncPath));
      }
    } else if (Platform.isMacOS && peers.isNotEmpty) {
      var mounts = await _macMounts();
      for (var peer in peers) {
        if (writing && !peer.writable) continue;
        var mounted = macLanMountPoint(mounts, peer);
        if (mounted != null) result.add(mounted);
      }
    }
    return result;
  }

  Future<String> progressWriterId() async {
    var config = BtsAppConfig();
    var stored = await config.read('lanProgressWriterId');
    if (stored != null && validLanId(stored)) return stored;
    var random = Random.secure();
    var id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await config.write('lanProgressWriterId', id);
    return id;
  }

  Future<String> rootFor(LanShare share) async {
    String? directory;
    if (Platform.isWindows) {
      directory = share.uncPath;
      if (!await Directory(directory).exists()) {
        await authorization.restore(share);
      }
    } else if (Platform.isMacOS) {
      directory = await _macMountFor(share);
      if (directory == null && await authorization.restore(share)) {
        directory = await _macMountFor(share);
      }
    }
    if (directory == null || !await Directory(directory).exists()) {
      var address = share.smbUri;
      throw StateError('共享不可用，请先在系统中连接 $address。');
    }
    return directory;
  }

  Future<String> _macMounts() async {
    var result = await Process.run(
      '/sbin/mount',
      const <String>[],
    ).timeout(const Duration(seconds: 4));
    if (result.exitCode != 0) {
      throw const FileSystemException('无法读取 SMB 挂载状态');
    }
    return result.stdout as String;
  }

  Future<String?> _macMountFor(LanShare share) async =>
      macLanMountPoint(await _macMounts(), share);

  /// Only inspect OS connection tables. Probing a UNC directory may reconnect.
  Future<Set<String>> connectedShares(Iterable<LanShare> shares) async {
    if (shares.isEmpty) return {};
    if (Platform.isWindows) {
      var connected = await windowsSmbConnections();
      return {
        for (var share in shares)
          if (connected.contains(share.uncPath.toLowerCase())) share.uncPath,
      };
    }
    var mounts = await _macMounts();
    return {
      for (var share in shares)
        if (macLanMountPoint(mounts, share) != null) share.uncPath,
    };
  }

  Future<void> disconnectSmb(LanShare share) async {
    if (Platform.isWindows) {
      await disconnectWindowsSmb(share.uncPath);
    } else if (Platform.isMacOS) {
      var mount = await _macMountFor(share);
      if (mount == null) return;
      var result = await Process.run('/usr/sbin/diskutil', ['unmount', mount]);
      if (result.exitCode != 0) {
        throw StateError('无法卸载共享，请先停止播放、下载并关闭相关文件');
      }
    }
    if ((await connectedShares([share])).isNotEmpty) {
      throw StateError('共享仍在连接，请检查占用文件或系统映射的网络驱动器');
    }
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

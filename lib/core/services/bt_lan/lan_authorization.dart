// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Flutter imports:
import 'package:flutter/foundation.dart';

// Project imports:
import '../../../database/app/app_config.dart';
import '../credential_storage.dart';
import 'lan_share.dart';
import 'mac_smb_mount.dart';

/// First-time authorization only. Subsequent file access uses system SMB.
class LanAuthorization extends ChangeNotifier {
  LanAuthorization(this._start);
  final Future<Process> Function(List<String>) _start;

  Process? _inviter;
  bool _starting = false;
  int _generation = 0;
  final _connecting = <String, Future<bool>>{};
  String? invitationCode;
  String? status;

  bool get busy => _starting || _inviter != null;

  Future<void> invite(String address) async {
    if (!Platform.isWindows || busy || !isLanAddress(address)) return;
    var generation = ++_generation;
    _starting = true;
    status = '正在准备授权';
    notifyListeners();
    Process? process;
    try {
      var value = await BtsAppConfig().read('lanPublisher');
      if (value == null || value.isEmpty) {
        throw StateError('请先发布 SMB 共享');
      }
      var config = jsonDecode(value) as Map<String, dynamic>;
      if (generation != _generation) return;
      var running = await _start([
        'invite',
        '--host',
        address,
        '--directory',
        config['directory'] as String,
        '--share',
        config['shareName'] as String,
        '--mode',
        config['writable'] == true ? 'rw' : 'ro',
      ]);
      process = running;
      if (generation != _generation) {
        await running.stdin.close();
        return;
      }
      _inviter = running;
      _starting = false;
      var diagnostics = running.stderr.transform(utf8.decoder).join();
      await for (var line
          in running.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())) {
        if (generation != _generation) break;
        var event = jsonDecode(line) as Map<String, dynamic>;
        if (event['event'] == 'invitation') {
          invitationCode = event['code'] as String;
          status = '等待接收端输入授权码';
        } else if (event['stage'] == 'authorizingAccount') {
          invitationCode = null;
          status = '请在发送端确认管理员授权';
        } else if (event['event'] == 'failed') {
          status = event['reason'] as String;
        }
        notifyListeners();
      }
      var exitCode = await running.exitCode;
      var detail = (await diagnostics).trim();
      if (generation == _generation && exitCode != 0) {
        status = detail.isEmpty ? '授权流程未完成' : detail;
      }
    } catch (error) {
      if (generation == _generation) status = error.toString();
    } finally {
      if (generation == _generation) {
        _inviter = null;
        _starting = false;
        invitationCode = null;
        if (status == '请在发送端确认管理员授权') status = '已发放 SMB 账号，请在接收端确认连接';
        notifyListeners();
      }
      process?.kill();
    }
  }

  Future<void> cancel() async {
    ++_generation;
    var process = _inviter;
    _inviter = null;
    _starting = false;
    invitationCode = null;
    status = null;
    if (process != null) {
      await process.stdin.close();
      try {
        await process.exitCode.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        process.kill();
      }
    }
    notifyListeners();
  }

  String _credentialKey(LanShare share) =>
      'lan.smb.${share.deviceId}.${share.shareId}.${share.address}';

  Future<String> _submit(
    LanShare share,
    String command,
    String privateInput,
  ) async {
    var process = await _start([
      command,
      '--host',
      share.address,
      '--share',
      share.shareName,
    ]);
    try {
      var result = process.stdout.transform(utf8.decoder).join();
      var diagnostics = process.stderr.transform(utf8.decoder).join();
      process.stdin.writeln(privateInput);
      await process.stdin.close();
      var exitCode = await process.exitCode.timeout(const Duration(minutes: 3));
      var detail = (await diagnostics).trim();
      var output = await result;
      if (exitCode != 0) {
        throw StateError(detail.isEmpty ? 'SMB 授权失败' : detail);
      }
      return output;
    } finally {
      process.kill();
    }
  }

  Future<void> redeem(LanShare share, String code) async {
    code = code.trim();
    if (!code.startsWith('BTLAN1-') || code.length > 1024) {
      throw const FormatException('无效的 SMB 授权码');
    }
    var secret = await _submit(share, 'redeem', code);
    var decoded = jsonDecode(secret);
    if (decoded is! Map<String, dynamic> ||
        decoded['user'] is! String ||
        decoded['password'] is! String) {
      throw const FormatException('无效的 SMB 授权凭据');
    }
    await appCredentialStorage.write(
      key: _credentialKey(share),
      value: jsonEncode(decoded),
    );
  }

  Future<bool> hasSavedCredential(LanShare share) =>
      appCredentialStorage.containsKey(key: _credentialKey(share));

  Future<bool> restore(LanShare share) {
    var key = _credentialKey(share);
    var pending = _connecting.putIfAbsent(
      key,
      () => _restore(share, key).whenComplete(() {
        _connecting.remove(key);
      }),
    );
    return pending.timeout(const Duration(seconds: 30));
  }

  Future<bool> _restore(LanShare share, String key) async {
    var secret = await appCredentialStorage.read(key: key);
    if (secret == null) return false;
    if (Platform.isMacOS) {
      var credential = jsonDecode(secret) as Map<String, dynamic>;
      await mountMacSmb(
        share.smbUri,
        credential['user'] as String,
        credential['password'] as String,
      );
    } else {
      await _submit(share, 'login', secret);
    }
    return true;
  }
}

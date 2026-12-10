// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Project imports:
import 'lan_share.dart';

class LanFile {
  LanFile.fromJson(Map<String, dynamic> json)
    : name = json['name'] as String,
      path = json['path'] as String,
      directory = json['directory'] as bool,
      size = json['size'] as int;

  final String name;
  final String path;
  final bool directory;
  final int size;
}

/// 配对密钥与远程令牌留在 bt_lan 内；应用只持有随机的回环网关地址。
class LanConnection {
  LanConnection._(this._process, this._base);

  final Process _process;
  final Uri _base;
  final _http = HttpClient()..connectionTimeout = const Duration(seconds: 5);
  bool _closed = false;
  Future<void>? _closing;

  static Future<LanConnection> connect({
    required String executable,
    required LanShare peer,
    required String code,
    required String clientId,
  }) async {
    var process = await Process.start(executable, [
      'connect',
      '--host',
      peer.address,
      '--api-port',
      peer.apiPort.toString(),
      '--fingerprint',
      peer.fingerprint,
      '--device-id',
      peer.deviceId,
      '--share-id',
      peer.shareId,
    ]);
    var ready = Completer<Uri>();
    var diagnostics = StringBuffer();
    var stderrDone = process.stderr
        .transform(utf8.decoder)
        .forEach((text) {
          if (diagnostics.length < 4096) diagnostics.write(text);
        })
        .catchError((Object error) {
          diagnostics.write(error);
        });
    unawaited(
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .forEach((line) {
            if (ready.isCompleted) return;
            try {
              var event = jsonDecode(line) as Map<String, dynamic>;
              var base = Uri.parse(event['baseUrl'] as String);
              if (event['event'] != 'connected' ||
                  base.scheme != 'http' ||
                  base.host != '127.0.0.1' ||
                  base.pathSegments.length != 1 ||
                  !RegExp(
                    r'^[0-9a-f]{64}$',
                  ).hasMatch(base.pathSegments.single)) {
                throw const FormatException('无效的配对连接响应');
              }
              ready.complete(base);
            } catch (error, stack) {
              ready.completeError(error, stack);
            }
          })
          .catchError((Object error, StackTrace stack) {
            if (!ready.isCompleted) ready.completeError(error, stack);
          }),
    );
    unawaited(
      process.exitCode.then((_) async {
        await stderrDone;
        if (!ready.isCompleted) {
          ready.completeError(
            StateError('配对失败：${diagnostics.toString().trim()}'),
          );
        }
      }),
    );
    process.stdin.writeln(jsonEncode({'code': code, 'clientId': clientId}));
    try {
      var base = await ready.future.timeout(const Duration(seconds: 25));
      return LanConnection._(process, base);
    } catch (_) {
      await process.stdin.close();
      process.kill();
      rethrow;
    }
  }

  Uri _url(String endpoint, String path) => _base.replace(
    path: '${_base.path}/$endpoint',
    queryParameters: {'path': path},
  );

  Future<HttpClientResponse> _response(HttpClientRequest request) async {
    var response = await request.close();
    if (response.statusCode >= 400) {
      var detail = await utf8.decoder.bind(response).join();
      throw StateError(detail.trim());
    }
    return response;
  }

  Future<List<LanFile>> list(String path) async {
    if (_closed) throw StateError('连接已关闭');
    var request = await _http.getUrl(_url('files', path));
    var response = await _response(request);
    var data = jsonDecode(await utf8.decoder.bind(response).join()) as List;
    var entries = data
        .map((value) => LanFile.fromJson(value as Map<String, dynamic>))
        .toList();
    entries.sort(
      (a, b) => a.directory != b.directory
          ? (a.directory ? -1 : 1)
          : a.name.compareTo(b.name),
    );
    return entries;
  }

  Future<void> download(LanFile entry, String destination) async {
    var target = File(destination);
    var temporary = await target.parent.createTemp('.bt-lan-download-');
    var partial = File('${temporary.path}/file');
    try {
      var request = await _http.getUrl(_url('file', entry.path));
      var response = await _response(request);
      var sink = partial.openWrite();
      try {
        await sink.addStream(response);
      } finally {
        await sink.close();
      }
      if (await partial.length() != entry.size) {
        throw StateError('文件大小已变化，请刷新后重试');
      }
      await partial.rename(target.path);
    } finally {
      await temporary.delete(recursive: true);
    }
  }

  Future<void> upload(String source, String relative) async {
    var file = File(source);
    var request = await _http.putUrl(_url('file', relative));
    request.contentLength = await file.length();
    await request.addStream(file.openRead());
    var response = await _response(request);
    await response.drain<void>();
  }

  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    _closed = true;
    _http.close(force: true);
    try {
      await _process.stdin.close();
    } on IOException {
      // Helper 已退出时仍需完成本地资源释放。
    }
    try {
      await _process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      _process.kill();
    }
  }
}

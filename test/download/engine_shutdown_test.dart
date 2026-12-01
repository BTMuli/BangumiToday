// Dart imports:
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/bt_engine/client.dart';
import 'package:bangumi_today/core/services/bt_engine/protocol.dart';
import 'package:bangumi_today/core/services/bt_engine/transport.dart';

class _Process implements BtEngineProcess {
  _Process({this.respondToShutdown = true, this.ignoreKill = false}) {
    stdin = IOSink(_input.sink);
    _input.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            var request = jsonDecode(line) as Map<String, dynamic>;
            var method = request['method'] as String;
            calls.add(method);
            if (method == 'engine.shutdown' && !respondToShutdown) return;
            _emit({
              'jsonrpc': '2.0',
              'id': request['id'],
              'result': method == 'task.list'
                  ? {'tasks': [], 'sequence': 0}
                  : {},
            });
          },
          onDone: () {
            inputClosed = true;
            calls.add('stdin.close');
            if (!_exit.isCompleted) _exit.complete(0);
          },
        );
    _emit({
      'jsonrpc': '2.0',
      'method': 'event.ready',
      'params': {'protocolVersion': btEngineProtocolVersion},
    });
  }

  final bool respondToShutdown;
  final bool ignoreKill;
  final calls = <String>[];
  final signals = <ProcessSignal>[];
  final _input = StreamController<List<int>>();
  final _output = StreamController<List<int>>();
  final _errors = StreamController<List<int>>();
  final _exit = Completer<int>();
  bool inputClosed = false;
  @override
  late final IOSink stdin;
  @override
  Stream<List<int>> get stdout => _output.stream;
  @override
  Stream<List<int>> get stderr => _errors.stream;
  @override
  Future<int> get exitCode => _exit.future;
  void _emit(Map<String, dynamic> value) =>
      _output.add(utf8.encode('${jsonEncode(value)}\n'));

  void corruptProtocol() => _output.add(utf8.encode('invalid-json\n'));
  @override
  bool kill({ProcessSignal signal = ProcessSignal.sigterm}) {
    signals.add(signal);
    if (!ignoreKill && signal == ProcessSignal.sigkill && !_exit.isCompleted) {
      _exit.complete(-9);
    }
    return true;
  }

  Future<void> release() async {
    if (!inputClosed) await stdin.close();
    await _output.close();
    await _errors.close();
  }
}

void main() {
  late Directory workspace;
  late String executable;
  setUp(() async {
    var root = await Directory(
      'temp/engine-shutdown-test',
    ).create(recursive: true);
    workspace = await root.createTemp('case-');
    executable = '${workspace.path}/bt_download';
    var header = ByteData(8)
      ..setUint32(0, 0xfeedfacf, Endian.little)
      ..setUint32(4, 0x0100000c, Endian.little);
    await File(executable).writeAsBytes(header.buffer.asUint8List());
    if (!Platform.isWindows) await Process.run('chmod', ['755', executable]);
  });
  tearDown(() => workspace.delete(recursive: true));

  Future<BtEngineClient> start(_Process process) async {
    var client = BtEngineClient(
      processStarter: (_, _) async => process,
      diagnosticSink: (_) {},
      shutdownTimeout: const Duration(milliseconds: 60),
      terminationTimeout: const Duration(milliseconds: 30),
    );
    await client.start(
      executablePath: executable,
      statePath: '${workspace.path}/state',
    );
    return client;
  }

  test('先发送 shutdown 并等待响应，再关闭 stdin 并等待进程退出', () async {
    var process = _Process();
    var client = await start(process);
    await client.shutdown();
    expect(process.calls.sublist(process.calls.length - 2), [
      'engine.shutdown',
      'stdin.close',
    ]);
    expect(process.signals, isEmpty);
    expect(client.state, BtEngineClientState.stopped);
    await process.release();
  });

  test('超时先发 SIGTERM，进程仍不退出时才发 SIGKILL 并等待回收', () async {
    var process = _Process(respondToShutdown: false);
    var client = await start(process);
    await client.shutdown();
    expect(process.signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    expect(client.state, BtEngineClientState.stopped);
    await process.release();
  }, skip: Platform.isWindows);

  test('协议损坏后同样回收拒绝 SIGTERM 的进程', () async {
    var process = _Process();
    var client = await start(process);
    process.corruptProtocol();
    await process.exitCode.timeout(const Duration(seconds: 2));
    expect(process.signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    expect(client.state, BtEngineClientState.failed);
    await process.release();
    await client.shutdown();
  }, skip: Platform.isWindows);

  test('终止与回收均失败时保留失败状态，不能报告已停止', () async {
    var process = _Process(respondToShutdown: false, ignoreKill: true);
    var client = await start(process);
    await expectLater(client.shutdown(), throwsA(isA<TimeoutException>()));
    expect(client.state, BtEngineClientState.failed);
    await process.release();
    await client.shutdown();
  }, skip: Platform.isWindows);
}

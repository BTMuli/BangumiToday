// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/playback_coreml_preparation.dart';

void main() {
  test('同一已预热模型可重复使用，替换时释放旧模型并更新缓存代数', () async {
    var worker = _Worker();
    var preparation = worker.preparation;
    await preparation.prepare(_request());
    expect(preparation.tokenFor(1), 1);
    expect(preparation.epoch, 1);

    await preparation.prepare(_request());
    expect(worker.requests, hasLength(1));
    expect(preparation.epoch, 1);

    await preparation.prepare(_request(slot: 2));
    expect(preparation.tokenFor(2), 2);
    expect(preparation.epoch, 2);
    expect(worker.released, [('/bridge.dylib', 1)]);
    expect(() => preparation.tokenFor(1), throwsStateError);

    await preparation.close();
    await preparation.close();
    expect(worker.released, [('/bridge.dylib', 1), ('/bridge.dylib', 2)]);
  });

  test('取消准备保留已有模型，并立即注销尚未完成的预留模型', () async {
    var worker = _Worker();
    var preparation = worker.preparation;
    await preparation.prepare(_request());
    worker.gate = Completer<void>();
    var pending = preparation.prepare(_request(slot: 2));

    preparation.cancel();
    await pending;
    expect(worker.registered, {1});
    expect(worker.gate!.isCompleted, isFalse);
    worker.gate!.complete();

    expect(preparation.tokenFor(1), 1);
    expect(preparation.epoch, 1);
    expect(worker.released, [('/bridge.dylib', 2)]);
    await preparation.close();
  });

  test('关闭返回时已注销保留与预留模型，无需等待原生准备完成', () async {
    var worker = _Worker();
    var preparation = worker.preparation;
    await preparation.prepare(_request());
    worker.gate = Completer<void>();
    var pending = preparation.prepare(_request(slot: 2));

    await preparation.close();
    await pending;
    expect(() => preparation.tokenFor(1), throwsStateError);
    expect(worker.registered, isEmpty);
    expect(worker.gate!.isCompleted, isFalse);
    expect(worker.released, [('/bridge.dylib', 2), ('/bridge.dylib', 1)]);
    worker.gate!.complete();

    expect(worker.released, hasLength(2));
    await expectLater(preparation.prepare(_request()), throwsStateError);
  });

  test('被新请求替代的准备结果不能覆盖当前模型', () async {
    var worker = _Worker()..gate = Completer<void>();
    var preparation = worker.preparation;
    var firstGate = worker.gate!;
    var first = preparation.prepare(_request());

    worker.gate = null;
    await preparation.prepare(_request(slot: 2));
    await first;
    expect(worker.registered, {2});
    firstGate.complete();

    expect(preparation.tokenFor(2), 2);
    expect(preparation.epoch, 1);
    expect(worker.released, [('/bridge.dylib', 1)]);
    await preparation.close();
  });

  test('恢复已有模型会取消尚在准备的其他模型', () async {
    var worker = _Worker();
    var preparation = worker.preparation;
    await preparation.prepare(_request());
    worker.gate = Completer<void>();
    var pending = preparation.prepare(_request(slot: 2));

    await preparation.prepare(_request());
    await pending;
    worker.gate!.complete();

    expect(preparation.tokenFor(1), 1);
    expect(worker.released, [('/bridge.dylib', 2)]);
    await preparation.close();
  });

  test('有效准备错误向上传递，取消后的旧错误被忽略', () async {
    var worker = _Worker()..gate = Completer<void>();
    var preparation = worker.preparation;
    var pending = preparation.prepare(_request());
    var failure = expectLater(pending, throwsStateError);
    worker.gate!.completeError(StateError('model failure'));
    await failure;

    worker.gate = Completer<void>();
    pending = preparation.prepare(_request());
    preparation.cancel();
    await pending;
    worker.gate!.completeError(StateError('obsolete model failure'));
    await Future<void>.delayed(Duration.zero);
    await preparation.close();
    expect(worker.registered, isEmpty);
    expect(worker.released, [('/bridge.dylib', 1), ('/bridge.dylib', 2)]);
  });

  test('关闭等待预留模型注销完成，并忽略尚未完成的准备任务', () async {
    var worker = _Worker()
      ..gate = Completer<void>()
      ..releaseGate = Completer<void>();
    var preparation = worker.preparation;
    var pending = preparation.prepare(_request());
    var closed = false;
    var closing = preparation.close().then((_) => closed = true);

    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(worker.registered, {1});
    worker.releaseGate!.complete();
    await closing;
    await pending;

    expect(worker.registered, isEmpty);
    expect(worker.gate!.isCompleted, isFalse);
    worker.gate!.complete();
    expect(worker.released, [('/bridge.dylib', 1)]);
  });

  test('关闭会注销多个尚未完成的准备任务且迟到完成不会重复释放', () async {
    var worker = _Worker()..gate = Completer<void>();
    var preparation = worker.preparation;
    var firstGate = worker.gate!;
    var first = preparation.prepare(_request());
    worker.gate = Completer<void>();
    var second = preparation.prepare(_request(slot: 2));

    await preparation.close();
    await Future.wait([first, second]);
    expect(worker.registered, isEmpty);
    expect(firstGate.isCompleted, isFalse);
    expect(worker.gate!.isCompleted, isFalse);
    firstGate.complete();
    worker.gate!.complete();

    expect(worker.released, [('/bridge.dylib', 1), ('/bridge.dylib', 2)]);
  });
}

PlaybackCoreMlPreparationRequest _request({int slot = 1}) => (
  libraryPath: '/bridge.dylib',
  modelPath: '/model-$slot.mlpackage',
  cacheDirectory: '/cache',
  manifestSha256: 'a' * 64,
  slot: slot,
  width: 1280,
  height: 720,
);

class _Worker {
  late final preparation = PlaybackCoreMlPreparation(
    start: (request) {
      requests.add(request);
      var token = requests.length;
      registered.add(token);
      return PlaybackCoreMlPreparationJob(
        token: token,
        ready: gate?.future ?? Future<void>.value(),
      );
    },
    release: (library, token) async {
      released.add((library, token));
      if (releaseGate != null) await releaseGate!.future;
      registered.remove(token);
    },
  );
  Completer<void>? gate;
  Completer<void>? releaseGate;
  final registered = <int>{};
  final requests = <PlaybackCoreMlPreparationRequest>[];
  final released = <(String, int)>[];
}

// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/application_exit_coordinator.dart';

void main() {
  test(
    'confirmed restart is armed only for its own cleanup and cancel clears it',
    () async {
      late ApplicationExitCoordinator coordinator;
      var requested = <bool>[];
      coordinator = ApplicationExitCoordinator(
        cleanup: () async {
          requested.add(coordinator.restartRequested);
          return requested.length > 1;
        },
        onCancelled: () {},
      );
      expect(await coordinator.request(restart: true), isFalse);
      expect(coordinator.restartRequested, isFalse);
      expect(await coordinator.request(), isTrue);
      expect(requested, [true, false]);
    },
  );

  test('a pending normal exit cannot turn into a restart', () async {
    var gate = Completer<bool>();
    var coordinator = ApplicationExitCoordinator(
      cleanup: () => gate.future,
      onCancelled: () {},
    );
    var exit = coordinator.request();
    var restart = coordinator.request(restart: true);
    expect(identical(exit, restart), isTrue);
    expect(coordinator.restartRequested, isFalse);
    gate.complete(true);
    expect(await exit, isTrue);
  });

  test('多个退出来源同时请求时，只清理一次并共享同一个结果', () async {
    var gate = Completer<bool>();
    var cleanups = 0;
    var cancelled = 0;
    var coordinator = ApplicationExitCoordinator(
      cleanup: () {
        cleanups++;
        return gate.future;
      },
      onCancelled: () => cancelled++,
    );
    var nativeQuit = coordinator.request();
    var trayQuit = coordinator.request();
    expect(identical(nativeQuit, trayQuit), true);
    expect(cleanups, 1);
    expect(gate.isCompleted, false);
    gate.complete(true);
    expect(await nativeQuit, true);
    expect(await trayQuit, true);
    expect(cancelled, 0);
  });

  test('清理成功后，后续重复退出不再次关闭已释放的资源', () async {
    var cleanups = 0;
    var coordinator = ApplicationExitCoordinator(
      cleanup: () async {
        cleanups++;
        return true;
      },
      onCancelled: () => fail('successful exit cannot resume services'),
    );
    expect(await coordinator.request(), true);
    expect(await coordinator.request(), true);
    expect(cleanups, 1);
  });

  test('退出取消后恢复服务，下一次退出能够重新清理', () async {
    var cleanups = 0;
    var cancelled = 0;
    var coordinator = ApplicationExitCoordinator(
      cleanup: () async => ++cleanups > 1,
      onCancelled: () => cancelled++,
    );
    expect(await coordinator.request(), false);
    expect(cancelled, 1);
    expect(await coordinator.request(), true);
    expect(cleanups, 2);
  });

  test('异步清理失败保留异常，并允许再次退出', () async {
    var gate = Completer<bool>();
    var cleanups = 0;
    var cancelled = 0;
    var coordinator = ApplicationExitCoordinator(
      cleanup: () {
        cleanups++;
        return gate.future;
      },
      onCancelled: () => cancelled++,
    );
    var first = coordinator.request();
    var expectation = expectLater(first, throwsStateError);
    gate.completeError(StateError('expected cleanup failure'));
    await expectation;
    expect(cancelled, 1);
    gate = Completer<bool>();
    var retried = coordinator.request();
    expect(cleanups, 2);
    gate.complete(true);
    expect(await retried, true);
  });

  test('同步清理异常也不会让退出永久卡在失败状态', () async {
    var failCleanup = true;
    var cancelled = 0;
    var coordinator = ApplicationExitCoordinator(
      cleanup: () {
        if (failCleanup) throw StateError('expected synchronous failure');
        return Future.value(true);
      },
      onCancelled: () => cancelled++,
    );
    await expectLater(coordinator.request(), throwsStateError);
    expect(cancelled, 1);
    failCleanup = false;
    expect(await coordinator.request(), true);
  });
}

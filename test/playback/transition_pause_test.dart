// Dart imports:
import 'dart:async';

// Package imports:
import 'package:flutter_test/flutter_test.dart';

// Project imports:
import 'package:bangumi_today/core/services/playback_transition_pause.dart';

void main() {
  test('原本暂停的媒体在过渡结束后保持暂停', () async {
    var playback = _Playback()..playing = false;
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);

    await controller.ready(token);
    await controller.finish(token);

    expect(playback.events, ['pause']);
    expect(playback.playing, isFalse);
  });

  test('原本播放的媒体在过渡完成后恢复且重复释放无效', () async {
    var playback = _Playback();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);

    await controller.ready(token);
    expect(playback.playing, isFalse);
    await controller.finish(token);
    await controller.finish(token);

    expect(playback.events, ['pause', 'play']);
    expect(playback.playing, isTrue);
  });

  test('新过渡接管已暂停会话并保留最初恢复意图', () async {
    var playback = _Playback();
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);
    await controller.ready(first);
    var second = playback.begin(controller);

    await controller.ready(second);
    await controller.finish(first);
    expect(playback.events, ['pause']);
    await controller.finish(second);

    expect(playback.events, ['pause', 'play']);
  });

  test('暂停尚未完成时释放仍先等待暂停再恢复', () async {
    var playback = _Playback()..pauseGate = Completer<void>();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);
    var finishing = controller.finish(token);
    await _settle();
    expect(playback.events, ['pause']);

    playback.pauseGate!.complete();
    await finishing;

    expect(playback.events, ['pause', 'play']);
    expect(playback.playing, isTrue);
  });

  test('等待暂停的旧释放不能提前恢复新过渡', () async {
    var playback = _Playback()..pauseGate = Completer<void>();
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);
    var finishing = controller.finish(first);
    var second = playback.begin(controller);

    playback.pauseGate!.complete();
    await finishing;
    await controller.ready(second);
    expect(playback.events, ['pause']);
    await controller.finish(second);

    expect(playback.events, ['pause', 'play']);
  });

  test('换媒体会话放弃旧恢复意图且旧释放不能清理新会话', () async {
    var oldPlayback = _Playback()..pauseGate = Completer<void>();
    var newPlayback = _Playback()..playing = false;
    var controller = PlaybackTransitionPause();
    var first = oldPlayback.begin(controller);
    var finishing = controller.finish(first);
    await _settle();
    oldPlayback.current = false;
    var second = newPlayback.begin(controller);

    oldPlayback.pauseGate!.complete();
    await finishing;
    await controller.ready(second);
    await controller.finish(second);

    expect(oldPlayback.events, ['pause']);
    expect(newPlayback.events, ['pause']);
    expect(newPlayback.playing, isFalse);
  });

  test('取消等待中的恢复不会在暂停完成后重新播放', () async {
    var playback = _Playback()..pauseGate = Completer<void>();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);
    var finishing = controller.finish(token);
    await _settle();

    controller.cancel();
    playback.pauseGate!.complete();
    await finishing;

    expect(playback.events, ['pause']);
    expect(playback.playing, isFalse);
  });

  test('会话已关闭时释放不调用播放', () async {
    var playback = _Playback();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);
    await controller.ready(token);

    playback.current = false;
    await controller.finish(token);

    expect(playback.events, ['pause']);
    expect(playback.playing, isFalse);
  });

  test('明确放弃恢复保持暂停', () async {
    var playback = _Playback();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);
    await controller.ready(token);

    await controller.finish(token, resume: false);

    expect(playback.events, ['pause']);
    expect(playback.playing, isFalse);
  });

  test('暂停失败会释放状态且后续过渡仍可暂停和恢复', () async {
    var playback = _Playback()..pauseFailures = 1;
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);

    await expectLater(controller.ready(first), throwsStateError);
    await expectLater(controller.finish(first), throwsStateError);
    var second = playback.begin(controller);
    await controller.ready(second);
    await controller.finish(second);

    expect(playback.events, ['pause', 'pause', 'play']);
    expect(playback.playing, isTrue);
  });

  test('暂停失败未释放时新令牌仍可重试且保留恢复意图', () async {
    var playback = _Playback()..pauseFailures = 1;
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);

    await expectLater(controller.ready(first), throwsStateError);
    var second = playback.begin(controller);
    await controller.ready(second);
    await controller.finish(first);
    await controller.finish(second);

    expect(playback.events, ['pause', 'pause', 'play']);
  });

  test('恢复失败不会阻塞后续暂停和恢复', () async {
    var playback = _Playback()..playFailures = 1;
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);
    await controller.ready(first);

    await expectLater(controller.finish(first), throwsStateError);
    playback.playing = true;
    var second = playback.begin(controller);
    await controller.ready(second);
    await controller.finish(second);

    expect(playback.events, ['pause', 'play', 'pause', 'play']);
    expect(playback.playing, isTrue);
  });

  test('恢复过程中接管会等恢复结束再暂停且不丢失恢复意图', () async {
    var playback = _Playback()..playGate = Completer<void>();
    var controller = PlaybackTransitionPause();
    var first = playback.begin(controller);
    await controller.ready(first);
    var finishing = controller.finish(first);
    await _settle();
    expect(playback.events, ['pause', 'play']);

    var second = playback.begin(controller);
    await _settle();
    expect(playback.events, ['pause', 'play']);
    playback.playGate!.complete();
    await finishing;
    await controller.ready(second);
    expect(playback.events, ['pause', 'play', 'pause']);
    expect(playback.playing, isFalse);

    await controller.finish(second);
    expect(playback.events, ['pause', 'play', 'pause', 'play']);
    expect(playback.playing, isTrue);
  });

  test('尚未执行的旧会话暂停和恢复在取消后均失效', () async {
    var playback = _Playback();
    var controller = PlaybackTransitionPause();
    var token = playback.begin(controller);
    controller.cancel();

    await controller.ready(token);
    await controller.finish(token);
    await _settle();

    expect(playback.events, isEmpty);
  });
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Playback {
  final session = Object();
  final events = <String>[];
  var playing = true;
  var current = true;
  int pauseFailures = 0;
  int playFailures = 0;
  Completer<void>? pauseGate;
  Completer<void>? playGate;

  int begin(PlaybackTransitionPause controller) => controller.begin(
    session: session,
    playing: playing,
    pause: () async {
      events.add('pause');
      await pauseGate?.future;
      if (pauseFailures > 0) {
        pauseFailures--;
        throw StateError('pause failed');
      }
      playing = false;
    },
    play: () async {
      events.add('play');
      await playGate?.future;
      if (playFailures > 0) {
        playFailures--;
        throw StateError('play failed');
      }
      playing = true;
    },
    isCurrent: () => current,
  );
}

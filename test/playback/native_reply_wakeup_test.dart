// Dart imports:
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as bindings;
import 'package:media_kit/media_kit.dart';

// Project imports:
import 'package:bangumi_today/core/services/native_playback_property_reader.dart';
import 'package:bangumi_today/core/services/native_upscale_adapter.dart';
import 'package:bangumi_today/models/playback/playback_janai_frame_rate.dart';

/// A raw headless core without media, audio, video or a Flutter player.
class _HeadlessPlayer extends Fake implements NativePlayer {
  _HeadlessPlayer(this.mpv, this.ctx);

  @override
  final bindings.MPV mpv;
  @override
  Pointer<bindings.mpv_handle> ctx;
  @override
  bool disposed = false;
  @override
  final List<Future<void> Function()> release = [];
  @override
  Future<void> get waitForPlayerInitialization => Future.value();
  @override
  Future<void> get waitForVideoControllerInitializationIfAttached =>
      Future.value();
}

/// Simulates a busy playback core presenting the filtered frame late. All
/// commands, seeks and frames still run against the bundled libmpv.
class _DelayedRestartMpv extends bindings.MPV {
  _DelayedRestartMpv(super.library);

  Duration restartDelay = Duration.zero;
  Timer? _restartTimer;
  final _delayed = calloc<bindings.mpv_event>();
  final _none = calloc<bindings.mpv_event>();
  bool _ready = false;
  Pointer<NativeFunction<Void Function(Pointer<Void>)>> _wakeup = nullptr;
  Pointer<Void> _wakeupData = nullptr;

  @override
  // ignore: non_constant_identifier_names
  void mpv_set_wakeup_callback(
    Pointer<bindings.mpv_handle> ctx,
    Pointer<NativeFunction<Void Function(Pointer<Void>)>> cb,
    Pointer<Void> data,
  ) {
    _wakeup = cb;
    _wakeupData = data;
    super.mpv_set_wakeup_callback(ctx, cb, data);
  }

  @override
  // ignore: non_constant_identifier_names
  Pointer<bindings.mpv_event> mpv_wait_event(
    Pointer<bindings.mpv_handle> ctx,
    double timeout,
  ) {
    if (_ready) {
      _ready = false;
      return _delayed;
    }
    var event = super.mpv_wait_event(ctx, timeout);
    if (restartDelay > Duration.zero &&
        event.ref.event_id ==
            bindings.mpv_event_id.MPV_EVENT_PLAYBACK_RESTART) {
      _delayed.ref
        ..event_id = event.ref.event_id
        ..error = event.ref.error
        ..reply_userdata = event.ref.reply_userdata;
      _restartTimer = Timer(restartDelay, () {
        _ready = true;
        _wakeup.asFunction<void Function(Pointer<Void>)>()(_wakeupData);
      });
      restartDelay = Duration.zero;
      return _none;
    }
    return event;
  }

  void dispose() {
    _restartTimer?.cancel();
    calloc.free(_delayed);
    calloc.free(_none);
  }
}

void main() {
  var dll = File('build/windows/x64/libmpv-ajan-20261111/libmpv-2.dll');
  var available = Platform.isWindows && dll.existsSync();
  late _HeadlessPlayer player;
  late NativeUpscaleAdapter adapter;
  late NativePlaybackPropertyReader reader;

  setUp(() {
    if (!available) return;
    MediaKit.ensureInitialized(libmpv: dll.absolute.path);
    var api = _DelayedRestartMpv(DynamicLibrary.open(dll.absolute.path));
    var core = api.mpv_create();
    expect(core, isNot(nullptr));
    for (var entry in {'vo': 'null', 'ao': 'null', 'config': 'no'}.entries) {
      var key = entry.key.toNativeUtf8();
      var value = entry.value.toNativeUtf8();
      try {
        expect(api.mpv_set_option_string(core, key.cast(), value.cast()), 0);
      } finally {
        calloc.free(key);
        calloc.free(value);
      }
    }
    expect(api.mpv_initialize(core), 0);
    player = _HeadlessPlayer(api, core);
    adapter = NativeUpscaleAdapter(player);
    reader = NativePlaybackPropertyReader(player);
  });

  tearDown(() async {
    if (!available) return;
    for (var close in player.release) {
      await close().timeout(const Duration(seconds: 3));
    }
    player.mpv.mpv_terminate_destroy(player.ctx);
    (player.mpv as _DelayedRestartMpv).dispose();
    player.disposed = true;
  });

  test(
    '原生唤醒完成串行超分配置命令及并行属性读取',
    () async {
      expect(await adapter.read('mpv-version'), isA<String>());
      await adapter.setString('pause', 'yes');
      expect(await adapter.read('pause'), isTrue);
      // Clearing filters after unloading media has no frame/restart to await.
      await adapter.setVideoFilters('');
      await adapter.command(['set', 'volume', '35']);
      expect(await adapter.read('volume'), 35);
      var values = await Future.wait([
        reader.read('mpv-version'),
        reader.read('pause'),
        reader.read('volume'),
      ]);
      expect(values.every((value) => value.failure == null), isTrue);
      expect(values[1].value, 'yes');
    },
    skip: !available,
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test(
    '暂停重绘只接受当前请求和纹理的发布确认，关闭时取消等待',
    () async {
      var api = player.mpv;
      var renderer = using(
        (arena) => api.mpv_create_weak_client(
          player.ctx,
          'bt_d3d11_async'.toNativeUtf8(allocator: arena).cast(),
        ),
      );
      expect(renderer, isNot(nullptr));
      try {
        Future<List<String>> request() async {
          for (var i = 0; i < 100; i++) {
            var event = api.mpv_wait_event(renderer, 0).ref;
            if (event.event_id ==
                bindings.mpv_event_id.MPV_EVENT_CLIENT_MESSAGE) {
              var message = event.data
                  .cast<bindings.mpv_event_client_message>()
                  .ref;
              return [
                for (var j = 0; j < message.num_args; j++)
                  message.args[j].cast<Utf8>().toDartString(),
              ];
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          fail('未收到重绘请求');
        }

        Future<void> publish(List<String> args, int texture) =>
            adapter.command([
              'script-message-to',
              args[1],
              'bt-paused-published',
              args[2],
              '$texture',
            ]);

        var first = adapter.confirmD3D11Frame(10);
        var old = await request();
        expect(old.first, 'bt-paused-redraw');
        var second = adapter.confirmD3D11Frame(10);
        var current = await request();
        expect(await first, isFalse);
        await publish(old, 10);
        await publish(current, 11);
        expect(await second, isFalse);
        var third = adapter.confirmD3D11Frame(11);
        await publish(await request(), 11);
        expect(await third, isTrue);
        var closing = adapter.confirmD3D11Frame(11);
        await request();
        await adapter.close();
        expect(await closing, isFalse);
      } finally {
        api.mpv_destroy(renderer);
      }
    },
    skip: !available,
    timeout: const Timeout(Duration(seconds: 5)),
  );

  Future<num> loadPausedFrame() async {
    // A seekable Y4M clip exercises mpv's exact paused-frame refresh
    // without launching Flutter, a window, or an output device.
    var fixtures = Directory('temp/native-frame-refresh-$pid');
    expect(fixtures.existsSync(), isFalse);
    fixtures.createSync(recursive: true);
    addTearDown(() => fixtures.delete(recursive: true));
    var clip = File('${fixtures.path}/frames.y4m');
    var sink = clip.openWrite();
    sink.add('YUV4MPEG2 W64 H64 F24:1 Ip A1:1 C420jpeg\n'.codeUnits);
    for (var frame = 0; frame < 96; frame++) {
      sink.add('FRAME\n'.codeUnits);
      sink.add(List<int>.filled(64 * 64, 32 + frame));
      sink.add(List<int>.filled(64 * 64 ~/ 2, 128));
    }
    await sink.close();
    await adapter.setString('pause', 'yes');
    // Match media_kit and force one second of decoder pre-roll even for
    // this all-keyframe clip. Count frames that actually reach the filter.
    await adapter.setString('hr-seek-framedrop', 'no');
    await adapter.setString('hr-seek-demuxer-offset', '1');
    await adapter.command(['loadfile', clip.absolute.path, 'replace']);
    for (var i = 0; i < 100; i++) {
      try {
        if (await adapter.read('seeking') == false &&
            await adapter.read('width') == 64) {
          break;
        }
      } on NativeUpscaleException {
        // Loading returns before the first frame becomes available.
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // Refresh away from the beginning. The exact seek must retain the
    // displayed position rather than restarting or stepping ahead.
    await adapter.command(['seek', '1.125', 'absolute+exact']);
    for (var i = 0; i < 100; i++) {
      if (await adapter.read('seeking') == false &&
          ((await adapter.read('time-pos')) as num) >= 1.125) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    var position = (await adapter.read('time-pos')) as num;
    expect(position, closeTo(1.125, 0.001));
    return position;
  }

  test(
    '倍速抽帧在解码预滚后保留同一暂停帧，兼容未知帧率',
    () async {
      var position = await loadPausedFrame();
      // Simulate one decoded pre-roll frame before the paused frame (27).
      // Without protecting its PTS, the selector keeps 26 and then 28.
      const preroll = 'tpad=start=1:start_mode=clone,settb=1/24,setpts=N+26';
      for (var (speed, fps) in [(1.5, 24.0), (2.0, null), (3.0, 24.0)]) {
        await adapter.setString('speed', speed.toString());
        var rate = PlaybackJanaiFrameRate(
          playbackRate: speed,
          framesPerSecond: fps,
        );
        await adapter.setVideoFiltersForFrame((target) {
          expect(target, closeTo(position, 0.001));
          return 'lavfi=[$preroll,${rate.graphForRefresh(target)}]';
        });
        expect(await adapter.read('time-pos'), closeTo(position, 0.001));
        expect(await adapter.read('pause'), isTrue);
        expect(await adapter.read('speed'), speed);
        await adapter.setVideoFilters('');
        expect(await adapter.read('time-pos'), closeTo(position, 0.001));
      }
    },
    skip: !available,
    timeout: const Timeout(Duration(seconds: 10)),
  );

  for (var delay in [Duration.zero, const Duration(milliseconds: 5200)]) {
    test(
      '暂停滤镜切换等待处理后画面呈现，开关后仍保持原播放位置和暂停状态 '
      '(restart delay: ${delay.inMilliseconds}ms)',
      () async {
        var position = await loadPausedFrame();
        var api = player.mpv as _DelayedRestartMpv;
        using((arena) {
          var level = 'v'.toNativeUtf8(allocator: arena);
          expect(api.mpv_request_log_messages(player.ctx, level.cast()), 0);
        });
        api.restartDelay = delay;
        var elapsed = Stopwatch()..start();
        await adapter.setVideoFilters('lavfi=[showinfo,scale=128:128]');
        expect(elapsed.elapsed, greaterThanOrEqualTo(delay));
        expect(await adapter.read('hr-seek-framedrop'), isFalse);
        var frames = 0;
        while (true) {
          var event = api.mpv_wait_event(player.ctx, 0).ref;
          if (event.event_id == bindings.mpv_event_id.MPV_EVENT_NONE) break;
          if (event.event_id != bindings.mpv_event_id.MPV_EVENT_LOG_MESSAGE) {
            continue;
          }
          var log = event.data.cast<bindings.mpv_event_log_message>().ref;
          var line = log.text.cast<Utf8>().toDartString();
          if (line.contains('showinfo') && line.contains('pts_time:')) frames++;
        }
        expect(frames, inInclusiveRange(1, 4));
        expect(await adapter.read('video-out-params/w'), 128);
        expect(await adapter.read('video-out-params/h'), 128);
        expect(await adapter.read('seeking'), isFalse);
        expect(await adapter.read('pause'), isTrue);
        expect(await adapter.read('time-pos'), closeTo(position, 0.001));

        await adapter.setVideoFilters('');
        expect(await adapter.read('hr-seek-framedrop'), isFalse);
        expect(await adapter.read('video-out-params/w'), 64);
        expect(await adapter.read('video-out-params/h'), 64);
        expect(await adapter.read('pause'), isTrue);
        expect(await adapter.read('time-pos'), closeTo(position, 0.001));

        await expectLater(
          adapter.setVideoFilters('invalid-test-filter'),
          throwsStateError,
        );
        expect(await adapter.read('hr-seek-framedrop'), isFalse);
      },
      skip: !available,
      timeout: const Timeout(Duration(seconds: 20)),
    );
  }

  test(
    '关闭排空已接受回复，迟到的唤醒不访问已销毁客户端',
    () async {
      await adapter.read('mpv-version');
      var pending = [for (var i = 0; i < 30; i++) reader.read('mpv-version')];
      await Future<void>.delayed(Duration.zero);
      await reader.close();
      await Future.wait(pending);
      expect((await reader.read('pause')).issue, 'closed');
      await adapter.close();
      await Future<void>.delayed(const Duration(milliseconds: 10));
    },
    skip: !available,
    timeout: const Timeout(Duration(seconds: 10)),
  );
}

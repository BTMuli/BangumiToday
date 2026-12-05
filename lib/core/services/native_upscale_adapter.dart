// Dart imports:
import 'dart:async';
import 'dart:ffi';

// Package imports:
import 'package:ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart';

class NativeUpscaleException implements Exception {
  const NativeUpscaleException(this.operation, this.code, this.message);

  final String operation;
  final int code;
  final String message;

  @override
  String toString() => '$operation: $message ($code)';
}

class _VideoRefresh {
  final result = Completer<void>();
  int? seekRequest;
  bool seekAccepted = false;
  bool seeking = false;
}

/// Uses a weak client to keep async replies separate from media_kit. Native
/// requests never wait for the playback core on the Flutter isolate. Callers
/// still await each mutation before starting the next one to preserve order.
class NativeUpscaleAdapter {
  NativeUpscaleAdapter(this._player) {
    _player.release.add(close);
  }

  final NativePlayer _player;
  Pointer<mpv.mpv_handle> _client = nullptr;
  Future<void>? _opening;
  final _requests =
      <int, ({String operation, int reply, Completer<Object?> result})>{};
  final _reads = <String, Future<Object?>>{};
  final _closedResult = Completer<void>();
  NativeCallable<Void Function(Pointer<Void>)>? _wakeup;
  _VideoRefresh? _videoRefresh;
  int _nextId = 0;
  bool _closed = false;

  Future<void> close() {
    _closed = true;
    _videoRefresh?.result.completeError(StateError('播放器在刷新视频帧时关闭'));
    _videoRefresh = null;
    if (_requests.isEmpty) _destroy();
    return _closedResult.future;
  }

  Future<void> _open() => NativePlayer.lock.synchronized(() async {
    _checkOpen();
    await _player.waitForPlayerInitialization;
    await _player.waitForVideoControllerInitializationIfAttached;
    _checkOpen();
    if (_player.ctx == nullptr) throw StateError('播放器尚未初始化');
    _client = _player.mpv.mpv_create_weak_client(_player.ctx, nullptr);
    if (_client == nullptr) throw StateError('无法创建超分播放客户端');
    for (var id = 0; id <= mpv.mpv_event_id.MPV_EVENT_HOOK; id++) {
      _player.mpv.mpv_request_event(_client, id, 0);
    }
    _player.mpv.mpv_request_event(
      _client,
      mpv.mpv_event_id.MPV_EVENT_PLAYBACK_RESTART,
      1,
    );
    _player.mpv.mpv_request_event(_client, mpv.mpv_event_id.MPV_EVENT_SEEK, 1);
    // The C callback only posts to Dart; event draining runs on this isolate.
    var wakeup = _wakeup =
        NativeCallable<Void Function(Pointer<Void>)>.listener(
          (Pointer<Void> _) => _drain(),
        );
    _player.mpv.mpv_set_wakeup_callback(
      _client,
      wakeup.nativeFunction,
      nullptr,
    );
  });

  Future<T> _withPlayer<T>(Future<T> Function() action) async {
    _checkOpen();
    await (_opening ??= _open());
    _checkOpen();
    // Do not hold media_kit's disposal lock while waiting for async replies.
    return action();
  }

  void _checkOpen() {
    if (_closed || _player.disposed) {
      throw StateError('播放适配器或播放器已关闭');
    }
  }

  void _checkResult(String operation, int code) {
    if (code >= 0) return;
    var message = _player.mpv.mpv_error_string(code);
    throw NativeUpscaleException(
      operation,
      code,
      message == nullptr
          ? 'unknown mpv error'
          : message.cast<Utf8>().toDartString(),
    );
  }

  Future<Object?> _request(
    String operation,
    int reply,
    int Function(int id) submit,
  ) {
    _checkOpen();
    if (_requests.length >= 64) throw StateError('超分播放请求队列已满');
    var id = ++_nextId;
    var result = Completer<Object?>();
    _requests[id] = (operation: operation, reply: reply, result: result);
    try {
      _checkResult(operation, submit(id));
    } catch (error, stackTrace) {
      _requests.remove(id);
      result.completeError(error, stackTrace);
    }
    return result.future;
  }

  void _drain() {
    var count = 0;
    for (; count < 128 && _client != nullptr; count++) {
      var event = _player.mpv.mpv_wait_event(_client, 0).ref;
      if (event.event_id == mpv.mpv_event_id.MPV_EVENT_NONE) break;
      if (event.event_id == mpv.mpv_event_id.MPV_EVENT_SEEK) {
        var refresh = _videoRefresh;
        if (refresh?.seekAccepted == true) refresh!.seeking = true;
        continue;
      }
      if (event.event_id == mpv.mpv_event_id.MPV_EVENT_PLAYBACK_RESTART) {
        var refresh = _videoRefresh;
        if (refresh?.seeking == true) {
          _videoRefresh = null;
          refresh!.result.complete();
        }
        continue;
      }
      var request = _requests[event.reply_userdata];
      if (request == null || event.event_id != request.reply) continue;
      _requests.remove(event.reply_userdata);
      if (_videoRefresh?.seekRequest == event.reply_userdata) {
        _videoRefresh!.seekAccepted = event.error >= 0;
      }
      try {
        _checkResult(request.operation, event.error);
        Object? value;
        if (event.event_id == mpv.mpv_event_id.MPV_EVENT_GET_PROPERTY_REPLY) {
          if (event.data == nullptr) {
            throw const FormatException('mpv property reply is empty');
          }
          var property = event.data.cast<mpv.mpv_event_property>().ref;
          if (property.format != mpv.mpv_format.MPV_FORMAT_NODE ||
              property.data == nullptr) {
            throw const FormatException('mpv property reply has no node');
          }
          // Event-owned data expires at the next mpv_wait_event. Copy it now;
          // it must not be released with mpv_free_node_contents.
          value = _MpvNodeReader().read(property.data.cast<mpv.mpv_node>().ref);
        }
        request.result.complete(value);
      } catch (error, stackTrace) {
        request.result.completeError(error, stackTrace);
      }
    }
    if (count == 128 && _client != nullptr) scheduleMicrotask(_drain);
    if (_requests.isEmpty) {
      if (_closed) _destroy();
    }
  }

  void _destroy() {
    // mpv_destroy waits for pending replies. Only destroy after draining them,
    // and let Player.release await this before destroying the playback core.
    if (_client != nullptr) {
      _player.mpv.mpv_set_wakeup_callback(_client, nullptr, nullptr);
      _player.mpv.mpv_destroy(_client);
      _client = nullptr;
    }
    _wakeup?.close();
    _wakeup = null;
    if (!_closedResult.isCompleted) _closedResult.complete();
  }

  /// Only used for short playback configuration commands, never media loading.
  Future<void> command(List<String> arguments) => _command(arguments);

  Future<void> _command(List<String> arguments, {_VideoRefresh? refresh}) {
    if (arguments.isEmpty ||
        arguments.length > 16 ||
        arguments.any((value) => value.contains('\u0000'))) {
      throw ArgumentError.value(arguments, 'arguments');
    }
    var command = List<String>.of(arguments);
    return _withPlayer(() {
      var strings = <Pointer<Utf8>>[];
      var pointers = calloc<Pointer<Int8>>(command.length + 1);
      try {
        for (var index = 0; index < command.length; index++) {
          var value = command[index].toNativeUtf8();
          strings.add(value);
          pointers[index] = value.cast();
        }
        return _request(
          command.first,
          mpv.mpv_event_id.MPV_EVENT_COMMAND_REPLY,
          (id) {
            refresh?.seekRequest = id;
            return _player.mpv.mpv_command_async(_client, id, pointers);
          },
        ).then<void>((_) {});
      } finally {
        for (var value in strings) {
          calloc.free(value);
        }
        calloc.free(pointers);
      }
    });
  }

  /// Replace the complete list in one native mutation. MPV_FORMAT_NODE avoids
  /// path-list escaping and keeps the renderer from seeing partial presets.
  Future<void> setStringList(String property, List<String> values) {
    if (property.isEmpty ||
        property.contains('\u0000') ||
        values.any((value) => value.contains('\u0000'))) {
      throw ArgumentError('Invalid mpv string list');
    }
    var entries = List<String>.of(values);
    return _withPlayer(() {
      var name = property.toNativeUtf8();
      var node = calloc<mpv.mpv_node>();
      var list = calloc<mpv.mpv_node_list>();
      var items = calloc<mpv.mpv_node>(entries.length);
      var strings = <Pointer<Utf8>>[];
      try {
        for (var index = 0; index < entries.length; index++) {
          var value = entries[index].toNativeUtf8();
          strings.add(value);
          items[index].format = mpv.mpv_format.MPV_FORMAT_STRING;
          items[index].u.string = value.cast();
        }
        list.ref.num = entries.length;
        list.ref.values = items;
        node.ref.format = mpv.mpv_format.MPV_FORMAT_NODE_ARRAY;
        node.ref.u.list = list;
        return _request(
          'set $property',
          mpv.mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY,
          (id) => _player.mpv.mpv_set_property_async(
            _client,
            id,
            name.cast(),
            mpv.mpv_format.MPV_FORMAT_NODE,
            node.cast(),
          ),
        ).then<void>((_) {});
      } finally {
        for (var value in strings) {
          calloc.free(value);
        }
        calloc.free(items);
        calloc.free(list);
        calloc.free(node);
        calloc.free(name);
      }
    });
  }

  /// Sets one scalar string property. MPV_FORMAT_STRING keeps the value opaque,
  /// so filter chains and option strings need no path escaping.
  Future<void> setString(String property, String value) {
    if (property.isEmpty ||
        property.contains('\u0000') ||
        value.contains('\u0000')) {
      throw ArgumentError('Invalid mpv string property');
    }
    return _withPlayer(() {
      var name = property.toNativeUtf8();
      var text = value.toNativeUtf8();
      try {
        var data = calloc<Pointer<Int8>>();
        try {
          data.value = text.cast();
          return _request(
            'set $property',
            mpv.mpv_event_id.MPV_EVENT_SET_PROPERTY_REPLY,
            (id) => _player.mpv.mpv_set_property_async(
              _client,
              id,
              name.cast(),
              mpv.mpv_format.MPV_FORMAT_STRING,
              data.cast(),
            ),
          ).then<void>((_) {});
        } finally {
          calloc.free(data);
        }
      } finally {
        calloc.free(text);
        calloc.free(name);
      }
    });
  }

  /// Refresh paused filters at the displayed position with a normal exact seek.
  /// mpv's automatic VERY_EXACT refresh disables pre-target frame dropping,
  /// making AI filters infer the entire preceding GOP before showing a frame.
  /// A property reply only confirms the chain; keep the old-frame cover until
  /// PLAYBACK_RESTART confirms the refreshed picture.
  Future<void> setVideoFilters(String value) => _withPlayer(() async {
    var refreshPausedFrame =
        await read('pause') == true && await read('idle-active') == false;
    if (!refreshPausedFrame) {
      await setString('vf', value);
      return;
    }
    var position = await read('time-pos');
    if (position is! num || !position.isFinite || position < 0) {
      throw StateError('无法确认暂停画面的刷新位置');
    }
    if (_videoRefresh != null) throw StateError('视频滤镜刷新尚未完成');
    // Discard already queued restart events before arming this mutation.
    _drain();
    var refresh = _VideoRefresh();
    _videoRefresh = refresh;
    try {
      await Future.wait<void>([
        // Observe shutdown errors immediately, including while the native
        // mutation is pending. Its reply must settle before a timeout can
        // return control to the caller's filter rollback.
        refresh.result.future,
        () async {
          await setString('vf', value);
          // Ignore the automatic refresh's restart: only the seek queued after
          // this command's reply can confirm the final displayed frame.
          await _command([
            'seek',
            position.toString(),
            'absolute+exact',
          ], refresh: refresh);
          // A cold AI context can take several seconds to load its engine and
          // produce the first frame. Start the presentation budget only after
          // the ordered mutations have replied, so a late reply cannot queue
          // a seek after this operation has already timed out and rolled back.
          await refresh.result.future.timeout(
            const Duration(seconds: 30),
            onTimeout: () => throw TimeoutException('暂停视频滤镜刷新超时'),
          );
        }(),
      ], eagerError: true);
    } finally {
      if (identical(_videoRefresh, refresh)) _videoRefresh = null;
    }
  });

  /// Coalesce reads so a delayed core cannot accumulate repeated polling work.
  Future<Object?> read(String property) {
    if (property.isEmpty || property.contains('\u0000')) {
      throw ArgumentError.value(property, 'property');
    }
    _checkOpen();
    return _reads.putIfAbsent(
      property,
      () => _read(property).whenComplete(() {
        _reads.remove(property);
      }),
    );
  }

  Future<Object?> _read(String property) => _withPlayer(() {
    var name = property.toNativeUtf8();
    try {
      return _request(
        'read $property',
        mpv.mpv_event_id.MPV_EVENT_GET_PROPERTY_REPLY,
        (id) => _player.mpv.mpv_get_property_async(
          _client,
          id,
          name.cast(),
          mpv.mpv_format.MPV_FORMAT_NODE,
        ),
      );
    } finally {
      calloc.free(name);
    }
  });
}

class _MpvNodeReader {
  int _remaining = 32768;

  Object? read(mpv.mpv_node node, [int depth = 0]) {
    if (depth > 16 || --_remaining < 0) {
      throw const FormatException('mpv property exceeds decoding limit');
    }
    switch (node.format) {
      case mpv.mpv_format.MPV_FORMAT_NONE:
        return null;
      case mpv.mpv_format.MPV_FORMAT_STRING:
        if (node.u.string == nullptr) {
          throw const FormatException('mpv string is null');
        }
        return node.u.string.cast<Utf8>().toDartString();
      case mpv.mpv_format.MPV_FORMAT_FLAG:
        return node.u.flag != 0;
      case mpv.mpv_format.MPV_FORMAT_INT64:
        return node.u.int64;
      case mpv.mpv_format.MPV_FORMAT_DOUBLE:
        return node.u.double_;
      case mpv.mpv_format.MPV_FORMAT_NODE_ARRAY:
      case mpv.mpv_format.MPV_FORMAT_NODE_MAP:
        if (node.u.list == nullptr) {
          throw const FormatException('mpv list is null');
        }
        var list = node.u.list.ref;
        if (list.num < 0 ||
            list.num > _remaining ||
            (list.num > 0 && list.values == nullptr)) {
          throw const FormatException('mpv list has invalid length');
        }
        if (node.format == mpv.mpv_format.MPV_FORMAT_NODE_ARRAY) {
          return List<Object?>.unmodifiable([
            for (var index = 0; index < list.num; index++)
              read(list.values[index], depth + 1),
          ]);
        }
        if (list.num > 0 && list.keys == nullptr) {
          throw const FormatException('mpv map has no keys');
        }
        var result = <String, Object?>{};
        for (var index = 0; index < list.num; index++) {
          if (list.keys[index] == nullptr) {
            throw const FormatException('mpv map key is null');
          }
          result[list.keys[index].cast<Utf8>().toDartString()] = read(
            list.values[index],
            depth + 1,
          );
        }
        return Map<String, Object?>.unmodifiable(result);
      default:
        throw FormatException('unsupported mpv node format ${node.format}');
    }
  }
}

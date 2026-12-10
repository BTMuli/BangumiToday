// Dart imports:
import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

// Package imports:
import 'package:ffi/ffi.dart';

typedef PlaybackCoreMlPreparationRequest = ({
  String libraryPath,
  String modelPath,
  String cacheDirectory,
  String manifestSha256,
  int slot,
  int width,
  int height,
});

/// A registry slot exists before the asynchronous native work is started.
class PlaybackCoreMlPreparationJob {
  const PlaybackCoreMlPreparationJob({
    required this.token,
    required this.ready,
  });

  final int token;
  final Future<void> ready;
}

/// Owns one warmed native model while obsolete background jobs finish safely.
class PlaybackCoreMlPreparation {
  PlaybackCoreMlPreparation({
    PlaybackCoreMlPreparationJob Function(PlaybackCoreMlPreparationRequest)?
    start,
    Future<void> Function(String libraryPath, int token)? release,
  }) : _start = start ?? _startPreparation,
       _release = release ?? _releaseInBackground;

  final PlaybackCoreMlPreparationJob Function(PlaybackCoreMlPreparationRequest)
  _start;
  final Future<void> Function(String libraryPath, int token) _release;
  ({PlaybackCoreMlPreparationRequest request, int token})? _prepared;
  final _pending = <_PendingPreparation>{};
  final _releases = <Future<void>>{};
  int _revision = 0;
  int _epoch = 0;
  bool _closed = false;
  Future<void>? _closeFuture;

  int get epoch => _epoch;

  int tokenFor(int slot) {
    var prepared = _prepared;
    if (_closed || prepared == null || prepared.request.slot != slot) {
      throw StateError('Core ML 模型尚未完成后台准备');
    }
    return prepared.token;
  }

  Future<void> prepare(PlaybackCoreMlPreparationRequest request) async {
    if (_closed) throw StateError('Core ML 模型准备服务已关闭');
    cancel();
    var revision = _revision;
    if (_prepared?.request == request) return;
    var pending = _PendingPreparation(request, _start(request));
    _pending.add(pending);
    try {
      // Future.any also keeps an error handler on a late worker result after
      // cancellation, without holding up playback teardown for specialization.
      await Future.any([pending.job.ready, pending.cancelled.future]);
    } catch (_) {
      await _releasePending(pending);
      if (_closed || revision != _revision) return;
      rethrow;
    } finally {
      _pending.remove(pending);
    }
    if (_closed || revision != _revision) {
      await _releasePending(pending);
      return;
    }
    var previous = _prepared;
    _prepared = (request: request, token: pending.job.token);
    _epoch++;
    if (previous != null) {
      await _releaseToken(previous.request.libraryPath, previous.token);
    }
  }

  /// Remove pending registry slots now, without waiting for specialization.
  /// A worker finishing after Dart engine shutdown cannot publish a new token.
  void cancel() {
    _revision++;
    for (var pending in _pending) {
      if (!pending.cancelled.isCompleted) pending.cancelled.complete();
      unawaited(_releasePending(pending));
    }
  }

  Future<void> _releasePending(_PendingPreparation pending) =>
      pending.released ??= _releaseToken(
        pending.request.libraryPath,
        pending.job.token,
      );

  Future<void> _releaseToken(String libraryPath, int token) {
    var release = Future<void>.sync(() => _release(libraryPath, token));
    _releases.add(release);
    unawaited(
      release.then<void>(
        (_) {
          _releases.remove(release);
        },
        // cancel is synchronous. Retain failed releases so close reports them,
        // while handling the error immediately to avoid an unhandled Future.
        onError: (Object error, StackTrace stack) {},
      ),
    );
    return release;
  }

  Future<void> close() => _closeFuture ??= () async {
    _closed = true;
    cancel();
    var prepared = _prepared;
    _prepared = null;
    if (prepared != null) {
      unawaited(_releaseToken(prepared.request.libraryPath, prepared.token));
    }
    // Wait for native ownership to be removed before the Flutter engine exits,
    // never for the expensive preparation jobs themselves.
    await Future.wait(_releases.toList());
  }();
}

class _PendingPreparation {
  _PendingPreparation(this.request, this.job);

  final PlaybackCoreMlPreparationRequest request;
  final PlaybackCoreMlPreparationJob job;
  final cancelled = Completer<void>();
  Future<void>? released;
}

PlaybackCoreMlPreparationJob _startPreparation(
  PlaybackCoreMlPreparationRequest request,
) {
  var library = DynamicLibrary.open(request.libraryPath);
  var reserve = library
      .lookupFunction<
        Int32 Function(Pointer<Uint64>),
        int Function(Pointer<Uint64>)
      >('bt_aji_macos_reserve_prepared');
  var release = library
      .lookupFunction<Void Function(Uint64), void Function(int)>(
        'bt_aji_macos_release_prepared',
      );
  var arena = Arena();
  try {
    var token = arena<Uint64>();
    var result = reserve(token);
    if (result != 0 || token.value == 0) {
      throw _nativeError(library, result);
    }
    try {
      return PlaybackCoreMlPreparationJob(
        token: token.value,
        ready: _prepareInBackground(request, token.value),
      );
    } catch (_) {
      release(token.value);
      rethrow;
    }
  } finally {
    arena.releaseAll();
  }
}

// Keep the isolate closure outside the backend so it captures only this record,
// never a Player, native adapter, or the model ownership callbacks above.
Future<void> _prepareInBackground(
  PlaybackCoreMlPreparationRequest request,
  int token,
) => Isolate.run(() => _prepareNative(request, token));

void _prepareNative(PlaybackCoreMlPreparationRequest request, int token) {
  var library = DynamicLibrary.open(request.libraryPath);
  var prepare = library
      .lookupFunction<
        Int32 Function(Pointer<_CoreMlConfig>, Uint64),
        int Function(Pointer<_CoreMlConfig>, int)
      >('bt_aji_macos_prepare_reserved');
  var arena = Arena();
  try {
    var config = arena<_CoreMlConfig>();
    config.ref
      ..structSize = sizeOf<_CoreMlConfig>()
      ..abiVersion = 1
      ..modelPath = request.modelPath.toNativeUtf8(allocator: arena)
      ..cacheDirectory = request.cacheDirectory.toNativeUtf8(allocator: arena)
      ..manifestSha256 = request.manifestSha256.toNativeUtf8(allocator: arena)
      ..inputWidth = request.width
      ..inputHeight = request.height;
    var result = prepare(config, token);
    if (result != 0) throw _nativeError(library, result);
  } finally {
    arena.releaseAll();
  }
}

StateError _nativeError(DynamicLibrary library, int result) {
  var lastError = library
      .lookupFunction<
        Void Function(Pointer<Char>, Size),
        void Function(Pointer<Char>, int)
      >('bt_aji_macos_last_error');
  var error = calloc<Char>(512);
  try {
    // The diagnostic is thread-local: read it in the failed FFI call's isolate.
    lastError(error, 512);
    var reason = error.cast<Utf8>().toDartString();
    return StateError(reason.isEmpty ? 'Core ML 后台模型准备失败（$result）' : reason);
  } finally {
    calloc.free(error);
  }
}

void _releasePrepared(String libraryPath, int token) {
  DynamicLibrary.open(
    libraryPath,
  ).lookupFunction<Void Function(Uint64), void Function(int)>(
    'bt_aji_macos_release_prepared',
  )(token);
}

Future<void> _releaseInBackground(String libraryPath, int token) =>
    Isolate.run(() => _releasePrepared(libraryPath, token));

/// Exact layout of bt_aji_macos_config in the native ABI v1 header.
final class _CoreMlConfig extends Struct {
  @Uint32()
  external int structSize;
  @Uint32()
  external int abiVersion;
  external Pointer<Utf8> modelPath;
  external Pointer<Utf8> cacheDirectory;
  external Pointer<Utf8> manifestSha256;
  external Pointer<Utf8> inputName;
  external Pointer<Utf8> outputName;
  @Uint32()
  external int inputWidth;
  @Uint32()
  external int inputHeight;
  @Uint32()
  external int outputPoolLimit;
  @Uint32()
  external int reserved;
}

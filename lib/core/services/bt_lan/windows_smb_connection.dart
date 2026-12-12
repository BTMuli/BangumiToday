// Dart imports:
import 'dart:ffi';
import 'dart:isolate';

// Package imports:
import 'package:ffi/ffi.dart';

// USE_INFO_1 from lmuse.h. Query the redirector without touching UNC paths,
// since even Directory.exists can establish a new SMB connection.
final class _UseInfo extends Struct {
  external Pointer<Utf16> local;
  external Pointer<Utf16> remote;
  external Pointer<Utf16> password;
  @Uint32()
  external int status;
  @Uint32()
  external int type;
  @Uint32()
  external int refCount;
  @Uint32()
  external int useCount;
}

Future<Set<String>> windowsSmbConnections() => Isolate.run(() {
  var api = DynamicLibrary.open('netapi32.dll');
  try {
    var enumerate = api
        .lookupFunction<
          Uint32 Function(
            Pointer<Utf16>,
            Uint32,
            Pointer<Pointer<_UseInfo>>,
            Uint32,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
          ),
          int Function(
            Pointer<Utf16>,
            int,
            Pointer<Pointer<_UseInfo>>,
            int,
            Pointer<Uint32>,
            Pointer<Uint32>,
            Pointer<Uint32>,
          )
        >('NetUseEnum');
    var release = api
        .lookupFunction<
          Uint32 Function(Pointer<_UseInfo>),
          int Function(Pointer<_UseInfo>)
        >('NetApiBufferFree');
    return using((arena) {
      var buffer = arena<Pointer<_UseInfo>>();
      var count = arena<Uint32>();
      var status = enumerate(
        nullptr,
        1,
        buffer,
        0xffffffff,
        count,
        arena<Uint32>(),
        nullptr,
      );
      try {
        if (status != 0) throw StateError('读取 SMB 连接失败（$status）');
        return {
          for (var i = 0; i < count.value; i++)
            if (buffer.value[i].status == 0 && buffer.value[i].type == 0)
              buffer.value[i].remote.toDartString().toLowerCase(),
        };
      } finally {
        if (buffer.value != nullptr) release(buffer.value);
      }
    });
  } finally {
    api.close();
  }
});

Future<void> disconnectWindowsSmb(String uncPath) => Isolate.run(() {
  var api = DynamicLibrary.open('mpr.dll');
  try {
    var cancel = api
        .lookupFunction<
          Uint32 Function(Pointer<Utf16>, Uint32, Int32),
          int Function(Pointer<Utf16>, int, int)
        >('WNetCancelConnection2W');
    // Keep the user's profile and refuse to force-close open files.
    var status = using(
      (arena) => cancel(uncPath.toNativeUtf16(allocator: arena), 0, 0),
    );
    if (status == 2401 || status == 2404) {
      throw StateError('共享正在使用中，请先停止播放、下载并关闭相关文件');
    }
    // ERROR_NOT_CONNECTED is harmless if the subsequent check agrees.
    if (status != 0 && status != 2250) {
      throw StateError('系统无法断开 SMB 连接（$status）');
    }
  } finally {
    api.close();
  }
});

// Dart imports:
import 'dart:ffi';
import 'dart:isolate';

// Package imports:
import 'package:ffi/ffi.dart';

typedef _Ref = Pointer<Void>;

/// Preserve the Windows account's domain, but keep the password out of URLs.
Uri macSmbAccountUri(Uri share, String account) {
  var parts = account.split(r'\');
  if (parts.length > 2 ||
      parts.any(
        (part) => part.isEmpty || RegExp(r'[;:@\x00]').hasMatch(part),
      )) {
    throw const FormatException('无效的 SMB 账户名');
  }
  return share.replace(userInfo: parts.join(';'));
}

/// Ask macOS to mount the original SMB share without prompting. The caller
/// confirms the resulting mount's server and share before using its path.
Future<void> mountMacSmb(Uri share, String account, String password) {
  var target = macSmbAccountUri(share, account).toString();
  return Isolate.run(() => _mount(target, password));
}

void _mount(String url, String password) {
  var core = DynamicLibrary.open(
    '/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation',
  );
  var netFs = DynamicLibrary.open(
    '/System/Library/Frameworks/NetFS.framework/NetFS',
  );
  var createString = core
      .lookupFunction<
        _Ref Function(_Ref, Pointer<Utf8>, Uint32),
        _Ref Function(_Ref, Pointer<Utf8>, int)
      >('CFStringCreateWithCString');
  var createUrl = core
      .lookupFunction<
        _Ref Function(_Ref, _Ref, _Ref),
        _Ref Function(_Ref, _Ref, _Ref)
      >('CFURLCreateWithString');
  var createDictionary = core
      .lookupFunction<
        _Ref Function(_Ref, Pointer<_Ref>, Pointer<_Ref>, IntPtr, _Ref, _Ref),
        _Ref Function(_Ref, Pointer<_Ref>, Pointer<_Ref>, int, _Ref, _Ref)
      >('CFDictionaryCreate');
  var release = core.lookupFunction<Void Function(_Ref), void Function(_Ref)>(
    'CFRelease',
  );
  var mount = netFs
      .lookupFunction<
        Int32 Function(_Ref, _Ref, _Ref, _Ref, _Ref, _Ref, Pointer<_Ref>),
        int Function(_Ref, _Ref, _Ref, _Ref, _Ref, _Ref, Pointer<_Ref>)
      >('NetFSMountURLSync');

  using((arena) {
    var retained = <_Ref>[];
    _Ref retain(_Ref ref) {
      if (ref == nullptr) throw StateError('无法创建 macOS SMB 挂载参数');
      retained.add(ref);
      return ref;
    }

    _Ref string(String value) {
      var bytes = value.toNativeUtf8(allocator: arena);
      try {
        return retain(createString(nullptr, bytes, 0x08000100));
      } finally {
        bytes
            .cast<Uint8>()
            .asTypedList(bytes.length)
            .fillRange(0, bytes.length, 0);
      }
    }

    try {
      var target = retain(createUrl(nullptr, string(url), nullptr));
      var secret = string(password);
      var keys = arena<_Ref>(1)..value = string('UIOption');
      var values = arena<_Ref>(1)..value = string('NoUI');
      var options = retain(
        createDictionary(
          nullptr,
          keys,
          values,
          1,
          core.lookup<Void>('kCFTypeDictionaryKeyCallBacks'),
          core.lookup<Void>('kCFTypeDictionaryValueCallBacks'),
        ),
      );
      var paths = arena<_Ref>();
      var status = mount(
        target,
        nullptr,
        nullptr,
        secret,
        options,
        nullptr,
        paths,
      );
      if (paths.value != nullptr) release(paths.value);
      // NetFS can report an existing mount; verify its identity in the caller.
      if (status != 0 && status != 17) {
        throw StateError('macOS 无法挂载 SMB 共享（错误码 $status）');
      }
    } finally {
      for (var object in retained.reversed) {
        release(object);
      }
    }
  });
}

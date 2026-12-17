import 'dart:ffi';
import 'dart:io';

import 'app_update_models.dart';

// Keep a read-only sharing handle through process creation. Dart's ordinary
// read streams allow other processes to replace the file after hashing.
Future<void> withUpdateLock(String path, Future<void> Function() action) async {
  if (!Platform.isWindows) return action();
  final kernel = DynamicLibrary.open('kernel32.dll');
  final allocate = kernel
      .lookupFunction<
        Pointer<Uint16> Function(Uint32, IntPtr),
        Pointer<Uint16> Function(int, int)
      >('LocalAlloc');
  final free = kernel
      .lookupFunction<
        Pointer<Uint16> Function(Pointer<Uint16>),
        Pointer<Uint16> Function(Pointer<Uint16>)
      >('LocalFree');
  final open = kernel
      .lookupFunction<
        IntPtr Function(
          Pointer<Uint16>,
          Uint32,
          Uint32,
          Pointer<Void>,
          Uint32,
          Uint32,
          IntPtr,
        ),
        int Function(Pointer<Uint16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
  final close = kernel
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  const busy = UpdateFailure('file_busy', '无法锁定安装包，请关闭占用文件的程序后重试');
  final name = allocate(0, (path.length + 1) * 2);
  if (name == nullptr) throw busy;
  late final int handle;
  try {
    name.asTypedList(path.length + 1).setAll(0, [...path.codeUnits, 0]);
    // GENERIC_READ, FILE_SHARE_READ, OPEN_EXISTING.
    handle = open(name, 0x80000000, 1, nullptr, 3, 0, 0);
  } finally {
    free(name);
  }
  if (handle == -1) throw busy;
  try {
    await action();
  } finally {
    close(handle);
  }
}

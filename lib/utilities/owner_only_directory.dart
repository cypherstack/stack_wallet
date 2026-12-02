import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'logger.dart';

typedef _ChmodNative = Int32 Function(Pointer<Utf8>, Uint32);
typedef _ChmodDart = int Function(Pointer<Utf8>, int);

_ChmodDart? _chmod;

/// Replaces chmod in tests. Returns what chmod returns: 0 on success.
@visibleForTesting
int Function(String path, int mode)? debugChmod;

/// Sets [path] to mode 0700 on Linux and macOS. Does nothing elsewhere.
///
/// Throws [FileSystemException] if the mode cannot be set.
void restrictDirectoryToOwner(String path) {
  if (!(Platform.isLinux || Platform.isMacOS)) return;
  final override = debugChmod;
  if (override != null) {
    if (override(path, 448) != 0) {
      throw FileSystemException("Could not restrict directory", path);
    }
    return;
  }
  final chmod = _chmod ??= DynamicLibrary.process()
      .lookupFunction<_ChmodNative, _ChmodDart>("chmod");
  final nativePath = path.toNativeUtf8();
  try {
    if (chmod(nativePath, 448) != 0) {
      throw FileSystemException("Could not restrict directory", path);
    }
  } finally {
    malloc.free(nativePath);
  }
}

/// Creates [path] and its parents if needed, then restricts [path] to its
/// owner.
///
/// A filesystem without Unix modes, such as FAT or exFAT, refuses the
/// change, and its mount options set the mode instead. A refused change is
/// accepted only when the directory already has no group or other access,
/// as a desktop automount of such a filesystem usually gives it.
Future<Directory> createOwnerOnlyDirectory(String path) async {
  final dir = Directory(path);
  if (!await dir.exists()) await dir.create(recursive: true);
  try {
    restrictDirectoryToOwner(dir.path);
  } on FileSystemException {
    final mode = (await dir.stat()).mode;
    if (mode & 0x3F != 0) rethrow;
    Logging.instance.i(
      "Could not set the mode of ${dir.path}; it is already owner-only.",
    );
  }
  return dir;
}

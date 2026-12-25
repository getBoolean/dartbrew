import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../process/tool_group.dart';

/// Runs [build] while holding the OS lock at [segments] beneath [anchor]. Only
/// cold requests start a lock owner. It closes its handles even when the build
/// isolate is killed without unwinding its Dart stack.
///
/// When [checkAnchorNotLink] is true, the lock owner also rejects a symbolic
/// link or junction at [anchor] itself. Every segment beneath [anchor] is
/// always traversed without following links or reparse points.
Future<T> withCacheLock<T>(
  Directory anchor,
  List<String> segments,
  void Function()? checkCancelled,
  String? windowsJobName,
  Future<T> Function() build, {
  bool checkAnchorNotLink = false,
}) async {
  final normalizedAnchor = _normalizeAnchorPath(anchor.path);
  final validatedSegments = _validateSegments(segments);
  final replies = ReceivePort();
  final messages = StreamIterator<Object>(
    replies.takeWhile((message) => message != null).cast<Object>(),
  );
  SendPort? commands;
  try {
    await Isolate.spawn(_ownCacheLock, (
      Isolate.current,
      replies.sendPort,
      normalizedAnchor,
      validatedSegments,
      checkAnchorNotLink,
      windowsJobName,
    ), onExit: replies.sendPort);
    Future<Object> reply() async {
      if (!await messages.moveNext()) {
        throw StateError('Native cache lock owner exited before replying.');
      }
      final message = messages.current;
      if (message case (Object error, StackTrace trace)) {
        Error.throwWithStackTrace(error, trace);
      }
      return message;
    }

    commands = await reply() as SendPort;
    while (true) {
      checkCancelled?.call();
      commands.send(true);
      if (await reply() == true) break;
      await Future<void>.delayed(const Duration(milliseconds: 75));
    }
    checkCancelled?.call();
    return await build();
  } finally {
    if (commands != null) {
      commands.send(null);
      await messages.moveNext();
    }
    replies.close();
    await messages.cancel();
  }
}

String _normalizeAnchorPath(String rawPath) {
  if (rawPath.isEmpty || rawPath.contains('\u0000')) {
    throw FileSystemException('Invalid native cache lock path', rawPath);
  }
  if (Platform.isWindows) {
    return _toExtendedWindowsPath(rawPath);
  }
  return p.normalize(p.absolute(rawPath));
}

List<String> _validateSegments(List<String> segments) {
  if (segments.isEmpty) {
    throw ArgumentError.value(
      segments,
      'segments',
      'Expected at least one lock path segment',
    );
  }
  final validated = <String>[];
  for (final segment in segments) {
    if (segment.isEmpty ||
        segment == '.' ||
        segment == '..' ||
        segment.contains('/') ||
        segment.contains(r'\') ||
        segment.contains(':') ||
        segment.contains('\u0000') ||
        (Platform.isWindows &&
            (segment.endsWith('.') || segment.endsWith(' ')))) {
      throw FileSystemException(
        'Invalid native cache lock path segment "$segment"',
        segment,
      );
    }
    validated.add(segment);
  }
  return List<String>.unmodifiable(validated);
}

final _windowsDriveRoot = RegExp(r'^[A-Za-z]:\\');
final _windowsDriveOnly = RegExp(r'^[A-Za-z]:$');

String _toExtendedWindowsPath(String rawPath) {
  final slashes = rawPath.replaceAll('/', r'\');
  if (slashes.startsWith(r'\\.\')) {
    throw FileSystemException(
      'Unsupported Windows device path for native cache lock',
      rawPath,
    );
  }
  if (slashes.startsWith(r'\\?\')) {
    final rest = slashes.substring(4);
    if (rest.length >= 4 && rest.substring(0, 4).toUpperCase() == r'UNC\') {
      final unc = _normalizeUncPath(r'\\' + rest.substring(4), rawPath);
      return r'\\?\UNC\' + unc.substring(2);
    }
    if (_windowsDriveRoot.hasMatch(rest) || _windowsDriveOnly.hasMatch(rest)) {
      final normalized = p.windows.normalize(
        rest.length == 2 ? '$rest\\' : rest,
      );
      if (!_windowsDriveRoot.hasMatch(normalized)) {
        throw FileSystemException(
          'Unsupported Windows extended path for native cache lock',
          rawPath,
        );
      }
      return r'\\?\' + normalized;
    }
    throw FileSystemException(
      'Unsupported Windows extended path for native cache lock',
      rawPath,
    );
  }
  final normalized = p.windows.normalize(p.windows.absolute(slashes));
  if (normalized.startsWith(r'\\.\') || normalized.startsWith(r'\\?\')) {
    throw FileSystemException(
      'Unsupported Windows device path for native cache lock',
      rawPath,
    );
  }
  if (normalized.startsWith(r'\\')) {
    final unc = _normalizeUncPath(normalized, rawPath);
    return r'\\?\UNC\' + unc.substring(2);
  }
  if (_windowsDriveRoot.hasMatch(normalized)) {
    return r'\\?\' + normalized;
  }
  if (_windowsDriveOnly.hasMatch(normalized)) {
    return r'\\?\' + normalized + r'\';
  }
  throw FileSystemException(
    'Unsupported Windows path for native cache lock',
    rawPath,
  );
}

String _normalizeUncPath(String uncPath, String rawPath) {
  final normalized = p.windows.normalize(uncPath);
  if (!normalized.startsWith(r'\\') ||
      normalized.startsWith(r'\\.\') ||
      normalized.startsWith(r'\\?\')) {
    throw FileSystemException(
      'Unsupported Windows UNC path for native cache lock',
      rawPath,
    );
  }
  final parts = normalized.substring(2).split(r'\');
  if (parts.length < 2 ||
      parts[0].isEmpty ||
      parts[1].isEmpty ||
      parts[0] == '.' ||
      parts[0] == '..' ||
      parts[1] == '.' ||
      parts[1] == '..') {
    throw FileSystemException(
      'Unsupported Windows UNC path for native cache lock',
      rawPath,
    );
  }
  return normalized;
}

Future<void> _ownCacheLock(
  (Isolate, SendPort, String, List<String>, bool, String?) request,
) async {
  final (
    builder,
    replies,
    anchorPath,
    segments,
    checkAnchorNotLink,
    windowsJobName,
  ) = request;
  final commands = ReceivePort();
  final control = commands.sendPort;
  // An immediate ping acknowledges all earlier control messages, including
  // registration of the builder's exit notification. If it already died, no
  // ping arrives. Retire the idle helper without opening a file.
  builder.addOnExitListener(control, response: 'builder exited');
  builder.ping(control, response: 'ready');
  final startup = Timer(const Duration(seconds: 30), () => control.send(null));
  void Function()? release;
  try {
    await for (final command in commands) {
      if (command == null) break;
      if (command == 'builder exited') {
        // Windows tools can still hold staging files open after isolate death.
        // Keep ownership until their job has released those handles.
        if (release != null && windowsJobName != null) {
          await finishWindowsToolJob(windowsJobName);
        }
        break;
      }
      if (command == 'ready') {
        startup.cancel();
        replies.send(control);
      } else {
        release = _tryCacheLock(
          anchorPath,
          segments,
          checkAnchorNotLink: checkAnchorNotLink,
        );
        replies.send(release != null);
      }
    }
  } catch (error, trace) {
    replies.send((error, trace));
  } finally {
    release?.call();
    startup.cancel();
    builder.removeOnExitListener(control);
    commands.close();
  }
}

/// Tries to lock one cache key. Each successful acquisition owns its own OS
/// handle, even across isolates in the same process. The OS releases the lock
/// on process exit. Never unlink lock files: a waiter could still have the
/// original inode open when its replacement gets a different lock.
void Function()? _tryCacheLock(
  String anchorPath,
  List<String> segments, {
  required bool checkAnchorNotLink,
}) {
  if (Platform.isWindows) {
    return _WindowsLock.acquire(
      anchorPath,
      segments,
      checkAnchorNotLink: checkAnchorNotLink,
    );
  }
  return _UnixLock.acquire(
    anchorPath,
    segments,
    checkAnchorNotLink: checkAnchorNotLink,
  );
}

abstract final class _WindowsLock {
  static final _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _createFileW = _kernel32
      .lookupFunction<
        IntPtr Function(
          Pointer<Utf16>,
          Uint32,
          Uint32,
          Pointer<Void>,
          Uint32,
          Uint32,
          IntPtr,
        ),
        int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)
      >('CreateFileW');
  static final _getFileInformationByHandle = _kernel32
      .lookupFunction<
        Int32 Function(IntPtr, Pointer<Uint8>),
        int Function(int, Pointer<Uint8>)
      >('GetFileInformationByHandle');
  static final _getFileType = _kernel32
      .lookupFunction<Uint32 Function(IntPtr), int Function(int)>(
        'GetFileType',
        isLeaf: true,
      );
  static final _getFinalPathNameByHandleW = _kernel32
      .lookupFunction<
        Uint32 Function(IntPtr, Pointer<Utf16>, Uint32, Uint32),
        int Function(int, Pointer<Utf16>, int, int)
      >('GetFinalPathNameByHandleW');
  static final _closeHandle = _kernel32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
  static final _getLastError = _kernel32
      .lookupFunction<Uint32 Function(), int Function()>(
        'GetLastError',
        isLeaf: true,
      );

  static const _invalidHandleValue = -1;
  static const _genericReadWrite = 0xC0000000;
  static const _fileListDirectory = 0x0001;
  static const _fileReadAttributes = 0x80;
  // Omit FILE_SHARE_DELETE so verified directories and the lockfile cannot be
  // unlinked or replaced with a symlink/junction while acquiring LockFileEx.
  static const _fileShareReadWrite = 0x3;
  static const _openExisting = 3;
  static const _openAlways = 4;
  static const _fileAttributeNormal = 0x80;
  static const _fileFlagBackupSemantics = 0x02000000;
  static const _fileFlagOpenReparsePoint = 0x00200000;
  static const _fileAttributeDirectory = 0x10;
  static const _fileAttributeReparsePoint = 0x400;
  static const _fileTypeDisk = 0x0001;
  static const _volumeNameDos = 0x0;
  static const _fileInfoSize = 64; // BY_HANDLE_FILE_INFORMATION is 52 bytes.
  static const _numberOfLinksIndex = 10; // Byte offset 40 as Uint32 index.

  static String _joinChild(String dir, String child) {
    return dir.endsWith(r'\') ? '$dir$child' : '$dir\\$child';
  }

  static void Function()? acquire(
    String anchorPath,
    List<String> segments, {
    required bool checkAnchorNotLink,
  }) {
    final createFileW = _createFileW;
    final getFileInfo = _getFileInformationByHandle;
    final getFileType = _getFileType;
    final getFinalPathName = _getFinalPathNameByHandleW;
    final closeHandle = _closeHandle;
    final lastError = _getLastError;

    return using((arena) {
      final infoPtr = arena<Uint8>(_fileInfoSize);
      final dirHandles = <int>[];
      var guardHandle = _invalidHandleValue;
      RandomAccessFile? lockHandle;

      String finalPathForHandle(int handle, String displayPath) {
        final len = getFinalPathName(handle, nullptr, 0, _volumeNameDos);
        if (len == 0) {
          final error = lastError();
          throw FileSystemException(
            'Cannot resolve native cache lock handle path',
            displayPath,
            OSError('GetFinalPathNameByHandleW', error),
          );
        }
        final buf = arena<Uint16>(len).cast<Utf16>();
        final written = getFinalPathName(handle, buf, len, _volumeNameDos);
        if (written == 0 || written >= len) {
          final error = lastError();
          throw FileSystemException(
            'Cannot resolve native cache lock handle path',
            displayPath,
            OSError('GetFinalPathNameByHandleW', error),
          );
        }
        return buf.toDartString(length: written);
      }

      String openPinnedDirectory(
        String nativeDirPath, {
        required bool rejectReparse,
      }) {
        final handle = createFileW(
          nativeDirPath.toNativeUtf16(allocator: arena),
          _fileListDirectory | _fileReadAttributes,
          _fileShareReadWrite,
          nullptr,
          _openExisting,
          _fileFlagBackupSemantics |
              (rejectReparse ? _fileFlagOpenReparsePoint : 0),
          0,
        );
        if (handle == _invalidHandleValue) {
          final error = lastError();
          throw FileSystemException(
            'Cannot open native cache lock directory',
            nativeDirPath,
            OSError('CreateFileW', error),
          );
        }
        dirHandles.add(handle);
        if (getFileType(handle) != _fileTypeDisk) {
          throw FileSystemException(
            'Refusing to open non-disk native cache lock directory',
            nativeDirPath,
          );
        }
        if (getFileInfo(handle, infoPtr) == 0) {
          final error = lastError();
          throw FileSystemException(
            'Cannot inspect native cache lock directory',
            nativeDirPath,
            OSError('GetFileInformationByHandle', error),
          );
        }
        final attributes = infoPtr.cast<Uint32>()[0];
        if ((attributes & _fileAttributeDirectory) == 0) {
          throw FileSystemException(
            'Expected a directory in native cache lock path',
            nativeDirPath,
          );
        }
        if (rejectReparse && (attributes & _fileAttributeReparsePoint) != 0) {
          throw FileSystemException(
            'Refusing to follow reparse point in native cache lock path',
            nativeDirPath,
          );
        }
        return finalPathForHandle(handle, nativeDirPath);
      }

      try {
        var currentDir = openPinnedDirectory(
          anchorPath,
          rejectReparse: checkAnchorNotLink,
        );
        for (var i = 0; i < segments.length - 1; i++) {
          final expectedDir = _joinChild(currentDir, segments[i]);
          final resolvedDir = openPinnedDirectory(
            expectedDir,
            rejectReparse: true,
          );
          if (resolvedDir.toLowerCase() != expectedDir.toLowerCase()) {
            throw FileSystemException(
              'Refusing to follow redirected directory in native cache lock path',
              expectedDir,
            );
          }
          currentDir = resolvedDir;
        }
        final leafPath = _joinChild(currentDir, segments.last);
        guardHandle = createFileW(
          leafPath.toNativeUtf16(allocator: arena),
          _genericReadWrite,
          _fileShareReadWrite,
          nullptr,
          _openAlways,
          _fileAttributeNormal | _fileFlagOpenReparsePoint,
          0,
        );
        if (guardHandle == _invalidHandleValue) {
          final error = lastError();
          throw FileSystemException(
            'Cannot open native cache lock',
            leafPath,
            OSError('CreateFileW', error),
          );
        }
        if (getFileType(guardHandle) != _fileTypeDisk) {
          throw FileSystemException(
            'Refusing to open non-disk file as native cache lock',
            leafPath,
          );
        }
        if (getFileInfo(guardHandle, infoPtr) == 0) {
          final error = lastError();
          throw FileSystemException(
            'Cannot inspect native cache lock',
            leafPath,
            OSError('GetFileInformationByHandle', error),
          );
        }
        final fields = infoPtr.cast<Uint32>();
        final attributes = fields[0];
        if ((attributes & _fileAttributeReparsePoint) != 0 ||
            (attributes & _fileAttributeDirectory) != 0) {
          throw FileSystemException(
            'Refusing to open reparse point or directory as native cache lock',
            leafPath,
          );
        }
        if (fields[_numberOfLinksIndex] != 1) {
          throw FileSystemException(
            'Refusing to open hardlinked or unlinked file as native cache lock',
            leafPath,
          );
        }
        final resolvedLeaf = finalPathForHandle(guardHandle, leafPath);
        if (resolvedLeaf.toLowerCase() != leafPath.toLowerCase()) {
          throw FileSystemException(
            'Refusing to open redirected file as native cache lock',
            leafPath,
          );
        }
        // Delegate LockFileEx + GetLastError to dart:io C++ so no Dart/VM code
        // runs between them and clobbers the thread-local Win32 last error.
        lockHandle = File(leafPath).openSync(mode: FileMode.append);
        try {
          lockHandle.lockSync(FileLock.exclusive);
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode == 33) return null;
          rethrow;
        }
        final ownedGuard = guardHandle;
        final ownedLock = lockHandle;
        final ownedDirs = List<int>.of(dirHandles);
        guardHandle = _invalidHandleValue;
        lockHandle = null;
        dirHandles.clear();
        return () {
          try {
            ownedLock.closeSync();
          } finally {
            try {
              closeHandle(ownedGuard);
            } finally {
              for (final handle in ownedDirs.reversed) {
                closeHandle(handle);
              }
            }
          }
        };
      } finally {
        try {
          lockHandle?.closeSync();
        } finally {
          if (guardHandle != _invalidHandleValue) closeHandle(guardHandle);
          for (final handle in dirHandles.reversed) {
            closeHandle(handle);
          }
        }
      }
    });
  }
}

// Dart File.lock uses process-scoped fcntl locks on Unix. flock instead
// associates ownership with the open file description, so two builds in the
// same process cannot both own a key or release one another's lock.
abstract final class _UnixLock {
  static final _libc = DynamicLibrary.process();
  static final _open = _libc
      .lookupFunction<
        Int32 Function(Pointer<Utf8>, Int32, VarArgs<(Int32,)>),
        int Function(Pointer<Utf8>, int, int)
      >('open');
  static final _openat = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Utf8>, Int32, VarArgs<(Int32,)>),
        int Function(int, Pointer<Utf8>, int, int)
      >('openat');
  static final _close = _libc
      .lookupFunction<Int32 Function(Int32), int Function(int)>(
        'close',
        isLeaf: true,
      );
  static final _flock = _libc
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'flock',
        isLeaf: true,
      );
  static final _errno = _libc
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        Platform.isMacOS ? '__error' : '__errno_location',
        isLeaf: true,
      );
  static final _statx = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Utf8>, Int32, Uint32, Pointer<Uint8>),
        int Function(int, Pointer<Utf8>, int, int, Pointer<Uint8>)
      >('statx');
  static final _fstat = _libc
      .lookupFunction<
        Int32 Function(Int32, Pointer<Uint8>),
        int Function(int, Pointer<Uint8>)
      >(Abi.current() == Abi.macosX64 ? r'fstat$INODE64' : 'fstat');
  static bool get _isLinuxArm =>
      Abi.current() == Abi.linuxArm64 || Abi.current() == Abi.linuxArm;
  static const _readOnly = 0;
  static const _readWrite = 2;
  static const _ownerReadWrite = 0x180;
  static const _exclusiveNonBlocking = 2 | 4;
  static const _fileTypeMask = 0xf000;
  static const _regularFile = 0x8000;
  // Linux struct statx (256 bytes): stx_mask @ 0 (u32), stx_nlink @ 16 (u32),
  // stx_mode @ 28 (u16).
  static const _statBufSize = 256;
  static const _atEmptyPath = 0x1000;
  static const _statxTypeAndNlink = 0x1 | 0x4;
  static const _statxNlinkOffset = 16;
  static const _statxModeOffset = 28;
  // Darwin __DARWIN_STRUCT_STAT64: st_mode @ 4 (u16), st_nlink @ 6 (u16).
  static const _darwinModeOffset = 4;
  static const _darwinNlinkOffset = 6;
  static int get _create => Platform.isMacOS ? 0x0200 : 0x40;
  static int get _nonBlock => Platform.isMacOS ? 0x0004 : 0x0800;
  static int get _noFollow =>
      Platform.isMacOS ? 0x0100 : (_isLinuxArm ? 0x8000 : 0x20000);
  static int get _directory =>
      Platform.isMacOS ? 0x100000 : (_isLinuxArm ? 0x4000 : 0x10000);
  static int get _closeOnExec => Platform.isMacOS ? 0x1000000 : 0x80000;

  static void Function()? acquire(
    String anchorPath,
    List<String> segments, {
    required bool checkAnchorNotLink,
  }) {
    // Resolve lazy FFI bindings before open/openat/stat/flock so lookup cannot
    // clobber errno.
    final open = _open;
    final openat = _openat;
    final close = _close;
    final flock = _flock;
    final errno = _errno;
    final statx = Platform.isMacOS ? null : _statx;
    final fstat = Platform.isMacOS ? _fstat : null;
    final leafDisplayPath = p.joinAll([anchorPath, ...segments]);
    return using((arena) {
      var dirFd = -1;
      var fd = -1;
      try {
        dirFd = open(
          anchorPath.toNativeUtf8(allocator: arena),
          _readOnly |
              _directory |
              (checkAnchorNotLink ? _noFollow : 0) |
              _closeOnExec,
          0,
        );
        if (dirFd == -1) {
          final error = errno().value;
          throw FileSystemException(
            'Cannot open native cache lock directory',
            anchorPath,
            OSError('open', error),
          );
        }
        for (var i = 0; i < segments.length - 1; i++) {
          final segment = segments[i];
          final nextFd = openat(
            dirFd,
            segment.toNativeUtf8(allocator: arena),
            _readOnly | _directory | _noFollow | _closeOnExec,
            0,
          );
          if (nextFd == -1) {
            final error = errno().value;
            throw FileSystemException(
              'Cannot open native cache lock directory',
              p.joinAll([anchorPath, ...segments.take(i + 1)]),
              OSError('openat', error),
            );
          }
          close(dirFd);
          dirFd = nextFd;
        }
        fd = openat(
          dirFd,
          segments.last.toNativeUtf8(allocator: arena),
          _readWrite | _create | _noFollow | _nonBlock | _closeOnExec,
          _ownerReadWrite,
        );
        if (fd == -1) {
          final error = errno().value;
          throw FileSystemException(
            'Cannot open native cache lock',
            leafDisplayPath,
            OSError('openat', error),
          );
        }
        final statBuf = arena<Uint8>(_statBufSize);
        final int mode;
        final int nlink;
        if (statx != null) {
          if (statx(
                fd,
                ''.toNativeUtf8(allocator: arena),
                _atEmptyPath,
                _statxTypeAndNlink,
                statBuf,
              ) !=
              0) {
            final error = errno().value;
            throw FileSystemException(
              'Cannot inspect native cache lock',
              leafDisplayPath,
              OSError('statx', error),
            );
          }
          final mask = statBuf.cast<Uint32>().value;
          if ((mask & _statxTypeAndNlink) != _statxTypeAndNlink) {
            throw FileSystemException(
              'Cannot inspect native cache lock metadata',
              leafDisplayPath,
            );
          }
          mode = (statBuf + _statxModeOffset).cast<Uint16>().value;
          nlink = (statBuf + _statxNlinkOffset).cast<Uint32>().value;
        } else {
          if (fstat!(fd, statBuf) != 0) {
            final error = errno().value;
            throw FileSystemException(
              'Cannot inspect native cache lock',
              leafDisplayPath,
              OSError('fstat', error),
            );
          }
          mode = (statBuf + _darwinModeOffset).cast<Uint16>().value;
          nlink = (statBuf + _darwinNlinkOffset).cast<Uint16>().value;
        }
        if ((mode & _fileTypeMask) != _regularFile) {
          throw FileSystemException(
            'Refusing to open non-regular file as native cache lock',
            leafDisplayPath,
          );
        }
        if (nlink != 1) {
          throw FileSystemException(
            'Refusing to open hardlinked or unlinked file as native cache lock',
            leafDisplayPath,
          );
        }
        if (flock(fd, _exclusiveNonBlocking) == 0) {
          final ownedFd = fd;
          fd = -1;
          return () {
            close(ownedFd);
          };
        }
        final error = errno().value;
        final wouldBlock = Platform.isMacOS ? 35 : 11;
        if (error == wouldBlock || error == 4 /* EINTR */ ) return null;
        throw FileSystemException(
          'Cannot lock native cache key',
          leafDisplayPath,
          OSError('flock', error),
        );
      } finally {
        if (fd != -1) close(fd);
        if (dirFd != -1) close(dirFd);
      }
    });
  }
}

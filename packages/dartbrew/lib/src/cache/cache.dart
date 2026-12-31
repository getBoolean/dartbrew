import 'dart:io';

import 'package:path/path.dart' as p;
import 'cache_lock.dart';

/// A cache of immutable native build directories. A directory becomes visible
/// under its final key only after its contents have been built successfully.
final class NativeCache {
  final Directory root;
  final Directory? _base;
  final List<String> _ownedSegments;

  NativeCache(this.root) : _base = null, _ownedSegments = const [];

  NativeCache._(
    this.root, {
    required Directory base,
    required List<String> ownedSegments,
  }) : _base = base,
       _ownedSegments = ownedSegments;

  factory NativeCache.forUser({Map<String, String>? environment}) =>
      _forUserBucket('native', environment: environment);

  factory NativeCache.forUserAnalyzerSdk({Map<String, String>? environment}) =>
      _forUserBucket('analyzer-sdk', environment: environment);

  static NativeCache _forUserBucket(
    String bucket, {
    Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    String requiredVariable(String name) {
      final path = env[name];
      if (path == null || !p.isAbsolute(path)) {
        throw FileSystemException(
          'Cannot locate native cache: set $name to an absolute path.',
        );
      }
      return path;
    }

    final String location;
    if (Platform.isWindows) {
      location = requiredVariable('LOCALAPPDATA');
    } else if (Platform.isMacOS) {
      location = p.join(requiredVariable('HOME'), 'Library', 'Caches');
    } else {
      final xdg = env['XDG_CACHE_HOME'];
      location = xdg != null && p.isAbsolute(xdg)
          ? xdg
          : p.join(requiredVariable('HOME'), '.cache');
    }
    final ownedSegments = ['dartbrew', bucket];
    return NativeCache._(
      Directory(p.joinAll([location, ...ownedSegments])),
      base: Directory(location),
      ownedSegments: ownedSegments,
    );
  }

  /// Returns the entry for [key], allowing only one active builder per key.
  /// Checks cancellation while waiting and immediately before publication.
  Future<Directory> getOrBuild(
    String key,
    Future<void> Function(Directory work) build, {
    void Function()? checkCancelled,
    Future<String?> Function()? windowsJobName,
  }) async {
    if (!RegExp(r'^[a-z0-9]+$').hasMatch(key)) {
      throw ArgumentError.value(key, 'key', 'Expected a cache identifier');
    }
    final base = _base;
    final String lockAnchorPath;
    final String rootPath;
    final List<String> ownedDirs;
    final bool checkAnchorNotLink;
    if (base != null) {
      lockAnchorPath = p.normalize(p.absolute(base.path));
      ownedDirs = _ownedSegments;
      rootPath = p.joinAll([lockAnchorPath, ...ownedDirs]);
      checkAnchorNotLink = false;
    } else {
      rootPath = p.normalize(p.absolute(root.path));
      lockAnchorPath = rootPath;
      ownedDirs = const [];
      checkAnchorNotLink = true;
    }
    final resolvedRoot = Directory(rootPath);
    void verifyOwnedTree({required bool allowMissing}) {
      if (base != null) {
        var current = lockAnchorPath;
        for (final segment in ownedDirs) {
          current = p.join(current, segment);
          _ensureSafeDirectory(
            current,
            'native cache directory',
            allowMissing: allowMissing,
          );
        }
      } else {
        _ensureSafeDirectory(
          rootPath,
          'native cache root',
          allowMissing: allowMissing,
        );
      }
    }

    verifyOwnedTree(allowMissing: true);
    final entry = Directory(p.join(rootPath, key));
    checkCancelled?.call();
    if (_hasSafeCacheEntry(entry)) return entry;
    final lockDir = Directory(p.join(rootPath, '.locks'));
    _ensureSafeDirectory(
      lockDir.path,
      'native cache lock directory',
      allowMissing: true,
    );
    if (base != null) {
      _createMissingDirectoriesSafely(lockAnchorPath);
      var current = lockAnchorPath;
      for (final segment in [...ownedDirs, '.locks']) {
        current = p.join(current, segment);
        _ensureSafeDirectory(
          current,
          'native cache directory',
          allowMissing: true,
        );
        Directory(current).createSync();
        _ensureSafeDirectory(current, 'native cache directory');
      }
    } else {
      _createMissingDirectoriesSafely(rootPath);
      _ensureSafeDirectory(rootPath, 'native cache root');
      _ensureSafeDirectory(
        lockDir.path,
        'native cache lock directory',
        allowMissing: true,
      );
      lockDir.createSync();
      _ensureSafeDirectory(lockDir.path, 'native cache lock directory');
    }
    return withCacheLock(
      Directory(lockAnchorPath),
      [...ownedDirs, '.locks', key],
      checkCancelled,
      await windowsJobName?.call(),
      () async {
        verifyOwnedTree(allowMissing: false);
        _ensureSafeDirectory(lockDir.path, 'native cache lock directory');
        if (_hasSafeCacheEntry(entry)) return entry;
        final prefix = '.build-$key-';
        // The OS may have released the previous owner's lock on a hard
        // termination. Only that key's unpublished directories are ours.
        for (final old in resolvedRoot.listSync(followLinks: false)) {
          if (old is Directory && p.basename(old.path).startsWith(prefix)) {
            await _removeStaging(old, checkCancelled);
          }
        }
        final work = resolvedRoot.createTempSync(prefix);
        try {
          await build(work);
          checkCancelled?.call();
          work.renameSync(entry.path);
          return entry;
        } finally {
          if (work.existsSync()) await _removeStaging(work, null);
        }
      },
      checkAnchorNotLink: checkAnchorNotLink,
    );
  }

  static void _createMissingDirectoriesSafely(String targetPath) {
    final missing = <String>[];
    var current = targetPath;
    while (FileSystemEntity.typeSync(current, followLinks: false) ==
        FileSystemEntityType.notFound) {
      missing.add(current);
      final parent = p.dirname(current);
      if (parent == current) break;
      current = parent;
    }
    for (final dir in missing.reversed) {
      _ensureSafeDirectory(dir, 'native cache directory', allowMissing: true);
      Directory(dir).createSync();
      _ensureSafeDirectory(dir, 'native cache directory');
    }
  }

  static void _ensureSafeDirectory(
    String path,
    String label, {
    bool allowMissing = false,
  }) {
    switch (FileSystemEntity.typeSync(path, followLinks: false)) {
      case FileSystemEntityType.directory:
        return;
      case FileSystemEntityType.notFound when allowMissing:
        return;
      case FileSystemEntityType.link:
        throw FileSystemException(
          'Refusing to use symbolic link as $label',
          path,
        );
      default:
        throw FileSystemException('Expected a directory for $label', path);
    }
  }

  static bool _hasSafeCacheEntry(Directory entry) {
    return switch (FileSystemEntity.typeSync(entry.path, followLinks: false)) {
      FileSystemEntityType.directory => true,
      FileSystemEntityType.notFound => false,
      _ => throw FileSystemException(
        'Refusing to use symbolic link or non-directory as native cache entry',
        entry.path,
      ),
    };
  }

  // The lock owner can disappear before Windows finishes closing its
  // native tools' file handles. Retry only sharing and lock violations,
  // with the cache key still locked. Report persistent filesystem errors.
  static Future<void> _removeStaging(
    Directory stage,
    void Function()? checkCancelled,
  ) async {
    for (var attempt = 0; ; attempt++) {
      try {
        stage.deleteSync(recursive: true);
        return;
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        if (!Platform.isWindows ||
            (code != 32 && code != 33) ||
            attempt >= 24) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 75));
        checkCancelled?.call();
      }
    }
  }
}

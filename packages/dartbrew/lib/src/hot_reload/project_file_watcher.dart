import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:watcher/watcher.dart';
import 'package:yaml/yaml.dart';

import '../targets/ctr/project_pubspec.dart';

/// A debounced batch of classified project-relative file changes.
final class FileChangeBatch {
  /// Reloadable `.dart` files changed in this batch.
  final List<String> dartFiles;

  /// Changed files that require a full rebuild instead of a kernel reload.
  final List<String> rebuildRequiredFiles;

  FileChangeBatch({
    required List<String> dartFiles,
    required List<String> rebuildRequiredFiles,
  }) : dartFiles = List.unmodifiable(dartFiles),
       rebuildRequiredFiles = List.unmodifiable(rebuildRequiredFiles);

  /// Whether no classified files changed in this batch.
  bool get isEmpty => dartFiles.isEmpty && rebuildRequiredFiles.isEmpty;
}

final _mountOctalEscape = RegExp(r'\\([0-7]{3})');

/// Parses Linux `/proc/self/mountinfo` and returns the filesystem type for
/// the longest matching mount point containing [targetPath], or `null` if
/// none matches.
String? linuxMountFilesystemType(String targetPath, String mountInfo) {
  final normalizedTarget = _stripTrailingSlash(targetPath);
  String? bestFsType;
  var bestLength = -1;

  for (final rawLine in mountInfo.split('\n')) {
    final line = rawLine.trim();
    if (line.isEmpty) continue;
    final separator = line.indexOf(' - ');
    if (separator < 0) continue;
    final leftFields = line.substring(0, separator).split(' ');
    if (leftFields.length < 5) continue;
    final rightFields = line.substring(separator + 3).split(' ');
    if (rightFields.isEmpty || rightFields.first.isEmpty) continue;

    final mountPoint = _stripTrailingSlash(_unescapeMountField(leftFields[4]));
    if (mountPoint.isEmpty) continue;
    final matches = mountPoint == '/'
        ? normalizedTarget.startsWith('/')
        : normalizedTarget == mountPoint ||
              normalizedTarget.startsWith('$mountPoint/');
    if (matches && mountPoint.length >= bestLength) {
      bestLength = mountPoint.length;
      bestFsType = rightFields.first;
    }
  }
  return bestFsType;
}

String _stripTrailingSlash(String path) {
  var result = path;
  while (result.length > 1 && result.endsWith('/')) {
    result = result.substring(0, result.length - 1);
  }
  return result;
}

String _unescapeMountField(String field) => field.replaceAllMapped(
  _mountOctalEscape,
  (match) => String.fromCharCode(int.parse(match.group(1)!, radix: 8)),
);

/// Watches a project directory, ignores build/tool metadata, and emits
/// debounced [FileChangeBatch] events classified into reloadable Dart edits
/// and rebuild-required changes.
final class ProjectFileWatcher {
  static const defaultDebounce = Duration(milliseconds: 250);
  static const defaultPollingDelay = Duration(milliseconds: 250);

  static const _ignoredDirectoryPrefixes = ['.dart_tool', 'build', '.git'];
  static const _pollingLinuxFilesystemTypes = {
    '9p',
    'drvfs',
    'cifs',
    'smb3',
    'nfs',
    'nfs4',
    'fuse.sshfs',
    'vboxsf',
  };
  static const _rebuildRootFiles = {
    'pubspec.yaml',
    'pubspec.lock',
    'pubspec_overrides.yaml',
  };

  final String _projectRoot;
  final Duration debounce;
  final Iterable<String>? _explicitAssetPaths;
  final Iterable<String>? _explicitNativePaths;
  List<String> _rebuildPrefixes;
  final DirectoryWatcher _watcher;
  final _changes = StreamController<FileChangeBatch>.broadcast();
  final _pendingDartFiles = SplayTreeSet<String>();
  final _pendingRebuildFiles = SplayTreeSet<String>();

  StreamSubscription<WatchEvent>? _subscription;
  Timer? _debounceTimer;
  Future<void>? _disposeFuture;
  var _disposed = false;

  /// Creates and starts watching [projectRoot].
  ///
  /// When [assetPaths] or [nativePaths] are omitted, declared `dartbrew.assets`
  /// and `dartbrew.native` paths are read from `pubspec.yaml` when readable.
  ProjectFileWatcher(
    String projectRoot, {
    this.debounce = defaultDebounce,
    Iterable<String>? assetPaths,
    Iterable<String>? nativePaths,
  }) : _projectRoot = p.normalize(p.absolute(projectRoot)),
       _explicitAssetPaths = assetPaths,
       _explicitNativePaths = nativePaths,
       _rebuildPrefixes = _buildRebuildPrefixes(
         p.normalize(p.absolute(projectRoot)),
         assetPaths: assetPaths,
         nativePaths: nativePaths,
       ),
       _watcher = _createDirectoryWatcher(
         p.normalize(p.absolute(projectRoot)),
       ) {
    _subscription = _watcher.events.listen(
      _onEvent,
      onError: (Object error, StackTrace stackTrace) {
        if (!_disposed) {
          _changes.addError(error, stackTrace);
        }
      },
    );
  }

  /// Completes once the underlying directory watcher is ready to deliver
  /// filesystem events.
  Future<void> get ready => _watcher.ready;

  /// Debounced stream of classified file change batches.
  Stream<FileChangeBatch> get changes => _changes.stream;

  /// Re-reads `pubspec.yaml` to update the watched asset and native path
  /// prefixes after configuration edits.
  void refreshRebuildPrefixes() {
    if (_disposed) return;
    _rebuildPrefixes = _buildRebuildPrefixes(
      _projectRoot,
      assetPaths: _explicitAssetPaths,
      nativePaths: _explicitNativePaths,
    );
  }

  /// Cancels any pending debounce timer and releases the directory watcher.
  ///
  /// Safe to call multiple times.
  Future<void> dispose() => _disposeFuture ??= _close();

  Future<void> _close() async {
    _disposed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _pendingDartFiles.clear();
    _pendingRebuildFiles.clear();
    await _subscription?.cancel();
    _subscription = null;
    await _changes.close();
  }

  void _onEvent(WatchEvent event) {
    if (_disposed) return;
    final relative = _normalizeRelative(event.path);
    if (relative == null) return;
    final folded = relative.toLowerCase();
    if (_isIgnored(folded)) return;

    if (_requiresRebuild(folded)) {
      _pendingRebuildFiles.add(relative);
    } else if (folded.endsWith('.dart')) {
      _pendingDartFiles.add(relative);
    } else {
      return;
    }

    _debounceTimer?.cancel();
    _debounceTimer = Timer(debounce, _flush);
  }

  void _flush() {
    _debounceTimer = null;
    if (_disposed) return;
    if (_pendingDartFiles.isEmpty && _pendingRebuildFiles.isEmpty) return;
    final batch = FileChangeBatch(
      dartFiles: _pendingDartFiles.toList(),
      rebuildRequiredFiles: _pendingRebuildFiles.toList(),
    );
    _pendingDartFiles.clear();
    _pendingRebuildFiles.clear();
    _changes.add(batch);
  }

  String? _normalizeRelative(String eventPath) {
    final normalized = p.normalize(p.absolute(eventPath));
    final relative = p.relative(normalized, from: _projectRoot);
    if (relative.isEmpty ||
        relative == '.' ||
        relative == '..' ||
        p.isAbsolute(relative)) {
      return null;
    }
    var posixRelative = relative.replaceAll(r'\', '/');
    while (posixRelative.startsWith('./')) {
      posixRelative = posixRelative.substring(2);
    }
    if (posixRelative.startsWith('../')) return null;
    return posixRelative;
  }

  bool _isIgnored(String foldedPath) => _ignoredDirectoryPrefixes.any(
    (prefix) => foldedPath == prefix || foldedPath.startsWith('$prefix/'),
  );

  bool _requiresRebuild(String foldedPath) {
    if (_rebuildRootFiles.contains(foldedPath)) return true;
    return _rebuildPrefixes.any(
      (prefix) => foldedPath == prefix || foldedPath.startsWith('$prefix/'),
    );
  }

  static List<String> _buildRebuildPrefixes(
    String projectRoot, {
    Iterable<String>? assetPaths,
    Iterable<String>? nativePaths,
  }) {
    final prefixes = <String>{'hook'};
    final pubspecPath = p.join(projectRoot, 'pubspec.yaml');

    void addNormalized(String raw) {
      final cleaned = _tryNormalizeDeclaredPath(raw, pubspecPath);
      if (cleaned != null) prefixes.add(cleaned.toLowerCase());
    }

    if (assetPaths != null) {
      for (final path in assetPaths) {
        addNormalized(path);
      }
    }
    if (nativePaths != null) {
      for (final path in nativePaths) {
        addNormalized(path);
      }
    }

    if (assetPaths == null || nativePaths == null) {
      final declared = _readDeclaredPaths(projectRoot);
      if (assetPaths == null) {
        for (final path in declared.assets) {
          addNormalized(path);
        }
      }
      if (nativePaths == null) {
        for (final path in declared.native) {
          addNormalized(path);
        }
      }
    }
    return List.unmodifiable(prefixes);
  }

  static String? _tryNormalizeDeclaredPath(String raw, String pubspecPath) {
    try {
      final (:segments, trailingSlash: _) = parseProjectRelativePath(
        raw,
        field: 'watch path',
        pubspecPath: pubspecPath,
      );
      return segments.join('/');
    } on FormatException {
      return null;
    }
  }

  static ({List<String> assets, List<String> native}) _readDeclaredPaths(
    String projectRoot,
  ) {
    try {
      final (file: _, root: _, :dartbrew) = readDartbrewPubspec(projectRoot);
      final assets = <String>[..._extractStringList(dartbrew['assets'])];
      final icon = dartbrew['icon'];
      if (icon is String && icon.isNotEmpty) {
        assets.add(icon);
      }
      final native = <String>[];
      final rawNative = dartbrew['native'];
      if (rawNative is YamlMap) {
        native.addAll(_extractStringList(rawNative['sources']));
        native.addAll(_extractStringList(rawNative['include_dirs']));
        final sharedLibraries = rawNative['shared_libraries'];
        if (sharedLibraries is YamlMap) {
          for (final value in sharedLibraries.values) {
            if (value is YamlList) {
              native.addAll(_extractStringList(value));
            } else if (value is YamlMap) {
              native.addAll(_extractStringList(value['sources']));
              native.addAll(_extractStringList(value['include_dirs']));
            }
          }
        }
      }
      return (assets: assets, native: native);
    } on FormatException {
      return (assets: const [], native: const []);
    } on FileSystemException {
      return (assets: const [], native: const []);
    }
  }

  static DirectoryWatcher _createDirectoryWatcher(String normalizedRoot) {
    if (Platform.isLinux) {
      var resolvedRoot = normalizedRoot;
      final directory = Directory(normalizedRoot);
      if (directory.existsSync()) {
        try {
          resolvedRoot = directory.resolveSymbolicLinksSync();
        } on FileSystemException {
          resolvedRoot = normalizedRoot;
        }
      }
      try {
        final mountInfo = File('/proc/self/mountinfo').readAsStringSync();
        final fsType = linuxMountFilesystemType(resolvedRoot, mountInfo);
        if (fsType != null && _pollingLinuxFilesystemTypes.contains(fsType)) {
          return PollingDirectoryWatcher(
            normalizedRoot,
            pollingDelay: defaultPollingDelay,
          );
        }
      } on FileSystemException {
        return DirectoryWatcher(normalizedRoot);
      }
    }
    return DirectoryWatcher(normalizedRoot);
  }

  static List<String> _extractStringList(Object? value) {
    if (value is! YamlList) return const [];
    return [
      for (final item in value)
        if (item is String) item,
    ];
  }
}

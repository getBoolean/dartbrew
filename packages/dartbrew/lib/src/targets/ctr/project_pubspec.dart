import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'safe_yaml.dart';

/// Maximum byte size accepted for a project's `pubspec.yaml`.
const maxPubspecBytes = 1024 * 1024;

String? _readSafePubspec(File file, {required bool rejectUnsafe}) {
  final type = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) return null;
  if (type != FileSystemEntityType.file) {
    if (!rejectUnsafe) return null;
    throw FormatException(
      'pubspec.yaml must be a regular file, not a symbolic link or special '
      'file: ${file.path}',
    );
  }
  final length = file.lengthSync();
  if (length > maxPubspecBytes) {
    if (!rejectUnsafe) return null;
    throw FormatException(
      'pubspec.yaml exceeds maximum size ($maxPubspecBytes bytes): '
      '${file.path}',
    );
  }
  return file.readAsStringSync();
}

/// The parsed root and `dartbrew:` map of [project]'s `pubspec.yaml`.
///
/// Absent pubspecs yield empty maps. Throws a [FormatException] when
/// `dartbrew` is present and not a map, when `pubspec.yaml` is a symlink or
/// oversized, or when the file is not valid YAML.
({File file, YamlMap root, YamlMap dartbrew}) readDartbrewPubspec(
  String project,
) {
  final file = File(p.join(project, 'pubspec.yaml'));
  final source = _readSafePubspec(file, rejectUnsafe: true);
  if (source != null) validateSafeYamlSource(source, file.path);
  final pubspec = source != null ? loadYaml(source, sourceUrl: file.uri) : null;
  final root = pubspec is YamlMap ? pubspec : YamlMap();
  final overrides = root['dartbrew'] ?? YamlMap();
  if (overrides is! YamlMap) {
    throw FormatException('`dartbrew` in ${file.path} must be a map.');
  }
  return (file: file, root: root, dartbrew: overrides);
}

/// Returns whether `dartbrew.bundle_package_config` is enabled in [project]'s
/// `pubspec.yaml`, defaulting to `false` when absent.
///
/// Throws a [FormatException] when `bundle_package_config` is present with a
/// non-boolean value or when `pubspec.yaml` fails validation.
bool readBundlePackageConfig(String project) {
  final (:file, root: _, :dartbrew) = readDartbrewPubspec(project);
  if (!dartbrew.containsKey('bundle_package_config')) return false;
  final raw = dartbrew['bundle_package_config'];
  if (raw is! bool) {
    throw FormatException(
      '`dartbrew.bundle_package_config` in ${file.path} must be a boolean.',
    );
  }
  return raw;
}

/// The string `name` of [project]'s `pubspec.yaml`, or null when it has none.
///
/// A pubspec that is not a regular file, is oversized, or is not valid YAML
/// also yields null; the build's `packages` stage reports it.
String? readPubspecName(String project) {
  final pubspec = File(p.join(project, 'pubspec.yaml'));
  final source = _readSafePubspec(pubspec, rejectUnsafe: false);
  if (source == null) return null;
  try {
    validateSafeYamlSource(source, pubspec.path);
    return switch (loadYaml(source)) {
      {'name': final String name} => name,
      _ => null,
    };
  } on FormatException {
    return null;
  }
}

/// The nearest directory at or above [entry]'s directory that holds a regular
/// `pubspec.yaml`, as `dart compile` resolves packages; the entry's own
/// directory when none does.
String findOwningProject(String entry) {
  var directory = p.dirname(entry);
  while (true) {
    final type = FileSystemEntity.typeSync(
      p.join(directory, 'pubspec.yaml'),
      followLinks: false,
    );
    if (type == FileSystemEntityType.file) return directory;
    final parent = p.dirname(directory);
    if (parent == directory) return p.dirname(entry);
    directory = parent;
  }
}

/// Parses and validates a project-relative path declared in [pubspecPath].
///
/// Rejects NUL bytes, colons, absolute paths (POSIX or Windows), empty
/// internal segments, `..` traversal, and paths that resolve to the project
/// root itself.
({List<String> segments, bool trailingSlash}) parseProjectRelativePath(
  String declaration, {
  required String field,
  required String pubspecPath,
}) {
  if (declaration.isEmpty || declaration.contains('\x00')) {
    throw FormatException(
      'Declared $field "$declaration" in $pubspecPath is invalid.',
    );
  }
  if (declaration.startsWith('/') ||
      declaration.startsWith(r'\') ||
      RegExp(r'^[A-Za-z]:').hasMatch(declaration) ||
      p.isAbsolute(declaration) ||
      p.posix.isAbsolute(declaration) ||
      p.windows.isAbsolute(declaration)) {
    throw FormatException(
      'Declared $field "$declaration" in $pubspecPath must be a project-'
      'relative path, not absolute.',
    );
  }
  if (declaration.contains(':')) {
    throw FormatException(
      'Declared $field "$declaration" in $pubspecPath contains an invalid '
      '":" character.',
    );
  }
  final trailingSlash = declaration.endsWith('/') || declaration.endsWith(r'\');
  final rawSegments = declaration.split(RegExp(r'[/\\]'));
  if (trailingSlash) {
    while (rawSegments.isNotEmpty && rawSegments.last.isEmpty) {
      rawSegments.removeLast();
    }
  }
  final segments = <String>[];
  for (final segment in rawSegments) {
    if (segment.isEmpty) {
      throw FormatException(
        'Declared $field "$declaration" in $pubspecPath contains an empty '
        'path segment.',
      );
    }
    if (segment == '..') {
      throw FormatException(
        'Declared $field "$declaration" in $pubspecPath must not escape the '
        'project directory.',
      );
    }
    if (segment == '.') continue;
    segments.add(segment);
  }
  if (segments.isEmpty) {
    throw FormatException(
      'Declared $field "$declaration" in $pubspecPath must name a file or '
      'directory inside the project.',
    );
  }
  return (segments: segments, trailingSlash: trailingSlash);
}

/// Resolves [segments] inside [projectRoot] component-by-component without
/// following symbolic links or Windows NTFS junctions.
({String resolvedPath, FileSystemEntityType type}) resolveSafeProjectEntry(
  String projectRoot,
  List<String> segments, {
  required String declaration,
  required String field,
}) {
  var current = projectRoot;
  var type = FileSystemEntityType.notFound;
  for (var i = 0; i < segments.length; i++) {
    current = p.join(current, segments[i]);
    type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FormatException(
        'Declared $field "$declaration" contains a symbolic link or junction: '
        '$current',
      );
    }
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Declared $field "$declaration" was not found',
        p.joinAll([projectRoot, ...segments]),
      );
    }
    if (i < segments.length - 1 && type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Declared $field "$declaration" has a non-directory parent',
        current,
      );
    }
  }
  if (!p.isWithin(projectRoot, current)) {
    throw FormatException(
      'Declared $field "$declaration" escapes the project directory.',
    );
  }
  return (resolvedPath: current, type: type);
}

/// Validates every existing path component from [projectRoot] through
/// [segments] without following symbolic links or Windows NTFS junctions,
/// returning the full path inside [projectRoot].
///
/// Unlike [resolveSafeProjectEntry], missing trailing segments are permitted so
/// callers can safely create or recreate build directories and generated files
/// under `.dart_tool/dartbrew/`. Throws a [FileSystemException] if any
/// existing component is a symbolic link/junction, an intermediate existing
/// component is not a directory, a segment is invalid, or the leaf does not
/// match [expectFile] when it already exists.
String ensureSafeProjectPath(
  String projectRoot,
  List<String> segments, {
  bool expectFile = false,
}) {
  final root = p.normalize(p.absolute(projectRoot));
  if (segments.isEmpty) {
    throw FileSystemException('Project build path cannot be empty', root);
  }
  var current = root;
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    if (segment.isEmpty ||
        segment == '.' ||
        segment == '..' ||
        segment.contains('/') ||
        segment.contains(r'\') ||
        segment.contains(':') ||
        segment.contains('\x00')) {
      throw FileSystemException(
        'Invalid project build path segment "$segment"',
        root,
      );
    }
    current = p.join(current, segment);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to follow symbolic link or junction in project build path',
        current,
      );
    }
    if (type == FileSystemEntityType.notFound) continue;
    final isLeaf = i == segments.length - 1;
    if (!isLeaf && type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Expected a directory in project build path',
        current,
      );
    }
    if (isLeaf && expectFile && type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Expected a regular file in project build path',
        current,
      );
    }
    if (isLeaf && !expectFile && type != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Expected a directory in project build path',
        current,
      );
    }
  }
  if (!p.isWithin(root, current)) {
    throw FileSystemException(
      'Project build path escapes project directory',
      current,
    );
  }
  return current;
}

/// Validates every path in [project] that `dart pub get` or `ctr-kernel`
/// may read, create, overwrite, or prune, rejecting symbolic links and Windows
/// NTFS junctions.
///
/// Covers `pubspec.yaml`, `pubspec.lock`, `pubspec_overrides.yaml`,
/// `.dart_tool/package_config.json`, `.dart_tool/package_graph.json`, every
/// existing entry under `.dart_tool/pub`, and any Pub Workspace members
/// declared via `workspace:` in either `pubspec.yaml` or
/// `pubspec_overrides.yaml` (including nested workspaces and all enclosing
/// workspace ancestors when `resolution: workspace` is set).
void validateSafePubProject(String project) {
  final root = p.normalize(p.absolute(project));
  final visited = <String>{};
  final scannedSubtrees = <String>{};
  _validatePubDirectory(root, visited, scannedSubtrees);

  final effective = _readEffectivePubWorkspace(root);
  if (effective.hasPubspec && effective.resolution == 'workspace') {
    var parent = p.dirname(root);
    while (parent != root) {
      final parentEffective = _readEffectivePubWorkspace(parent);
      if (parentEffective.hasPubspec && parentEffective.hasWorkspace) {
        _validatePubDirectory(parent, visited, scannedSubtrees);
      }
      final next = p.dirname(parent);
      if (next == parent) break;
      parent = next;
    }
  }
}

YamlMap _readSafeYamlMap(File file) {
  final source = _readSafePubspec(file, rejectUnsafe: true);
  if (source == null) return YamlMap();
  validateSafeYamlSource(source, file.path);
  final parsed = loadYaml(source, sourceUrl: file.uri);
  if (parsed == null) return YamlMap();
  if (parsed is! YamlMap) {
    throw FormatException('${file.path} must contain a YAML map.');
  }
  return parsed;
}

({
  bool hasPubspec,
  Object? resolution,
  List<({String sourcePath, YamlList entries})> workspaces,
  bool hasWorkspace,
})
_readEffectivePubWorkspace(String directory) {
  final pubspecFile = File(p.join(directory, 'pubspec.yaml'));
  final pubspec = _readSafeYamlMap(pubspecFile);
  final hasPubspec =
      FileSystemEntity.typeSync(pubspecFile.path, followLinks: false) ==
      FileSystemEntityType.file;
  if (!hasPubspec) {
    return (
      hasPubspec: false,
      resolution: null,
      workspaces: const [],
      hasWorkspace: false,
    );
  }
  final overridesFile = File(p.join(directory, 'pubspec_overrides.yaml'));
  final overrides = _readSafeYamlMap(overridesFile);
  final resolution = overrides.containsKey('resolution')
      ? overrides['resolution']
      : pubspec['resolution'];
  final workspaces = <({String sourcePath, YamlList entries})>[];
  if (pubspec['workspace'] case final YamlList list) {
    workspaces.add((sourcePath: pubspecFile.path, entries: list));
  }
  if (overrides['workspace'] case final YamlList list) {
    workspaces.add((sourcePath: overridesFile.path, entries: list));
  }
  final hasWorkspace =
      pubspec.containsKey('workspace') || overrides.containsKey('workspace');
  return (
    hasPubspec: true,
    resolution: resolution,
    workspaces: workspaces,
    hasWorkspace: hasWorkspace,
  );
}

void _validatePubDirectory(
  String directory,
  Set<String> visited,
  Set<String> scannedSubtrees,
) {
  final root = p.normalize(p.absolute(directory));
  if (!visited.add(root)) return;

  ensureSafeProjectPath(root, const ['pubspec.yaml'], expectFile: true);
  ensureSafeProjectPath(root, const ['pubspec.lock'], expectFile: true);
  ensureSafeProjectPath(root, const [
    'pubspec_overrides.yaml',
  ], expectFile: true);
  ensureSafeProjectPath(root, const [
    '.dart_tool',
    'package_config.json',
  ], expectFile: true);
  ensureSafeProjectPath(root, const [
    '.dart_tool',
    'package_graph.json',
  ], expectFile: true);
  final pubToolDir = ensureSafeProjectPath(root, const ['.dart_tool', 'pub']);
  _rejectSymlinksRecursive(Directory(pubToolDir));

  final effective = _readEffectivePubWorkspace(root);
  for (final (:sourcePath, :entries) in effective.workspaces) {
    for (final entry in entries) {
      if (entry is! String || entry.isEmpty) continue;
      if (entry.contains(RegExp(r'[\\{}\[\]]'))) {
        throw FormatException(
          'Declared workspace "$entry" in $sourcePath must not contain '
          'backslashes, braces, or character classes.',
        );
      }
      final (:segments, trailingSlash: _) = parseProjectRelativePath(
        entry,
        field: 'workspace',
        pubspecPath: sourcePath,
      );
      final hasGlob = segments.any(_containsGlob);
      if (!hasGlob) {
        final memberPath = ensureSafeProjectPath(root, segments);
        if (FileSystemEntity.typeSync(memberPath, followLinks: false) ==
            FileSystemEntityType.directory) {
          _validatePubDirectory(memberPath, visited, scannedSubtrees);
        }
        continue;
      }
      final staticPrefix = <String>[];
      for (final segment in segments) {
        if (_containsGlob(segment)) break;
        staticPrefix.add(segment);
      }
      final scanRoot = staticPrefix.isEmpty
          ? root
          : ensureSafeProjectPath(root, staticPrefix);
      if (FileSystemEntity.typeSync(scanRoot, followLinks: false) ==
          FileSystemEntityType.directory) {
        _validateWorkspaceSubtree(
          Directory(scanRoot),
          visited,
          scannedSubtrees,
        );
      }
    }
  }
}

bool _containsGlob(String segment) =>
    segment.contains('*') || segment.contains('?');

void _rejectSymlinksRecursive(Directory directory) {
  final type = FileSystemEntity.typeSync(
    p.normalize(directory.path),
    followLinks: false,
  );
  if (type == FileSystemEntityType.notFound) return;
  if (type == FileSystemEntityType.link) {
    throw FileSystemException(
      'Refusing to follow symbolic link or junction in pub tool directory',
      directory.path,
    );
  }
  if (type != FileSystemEntityType.directory) return;
  for (final entity in directory.listSync(followLinks: false)) {
    final childType = FileSystemEntity.typeSync(
      p.normalize(entity.path),
      followLinks: false,
    );
    if (entity is Link || childType == FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to follow symbolic link or junction in pub tool directory',
        entity.path,
      );
    }
    if (childType == FileSystemEntityType.directory) {
      _rejectSymlinksRecursive(Directory(entity.path));
    }
  }
}

void _validateWorkspaceSubtree(
  Directory directory,
  Set<String> visited,
  Set<String> scannedSubtrees,
) {
  final normalizedDir = p.normalize(p.absolute(directory.path));
  if (!scannedSubtrees.add(normalizedDir)) return;
  for (final entity in directory.listSync(followLinks: false)) {
    final childType = FileSystemEntity.typeSync(
      p.normalize(entity.path),
      followLinks: false,
    );
    if (entity is Link || childType == FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to follow symbolic link or junction in workspace tree',
        entity.path,
      );
    }
    if (childType == FileSystemEntityType.directory) {
      final sub = Directory(entity.path);
      final pubspecPath = p.join(sub.path, 'pubspec.yaml');
      final overridesPath = p.join(sub.path, 'pubspec_overrides.yaml');
      final pubspecType = FileSystemEntity.typeSync(
        pubspecPath,
        followLinks: false,
      );
      final overridesType = FileSystemEntity.typeSync(
        overridesPath,
        followLinks: false,
      );
      if (pubspecType == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to follow symbolic link pubspec.yaml in workspace member',
          pubspecPath,
        );
      }
      if (overridesType == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to follow symbolic link pubspec_overrides.yaml in '
          'workspace member',
          overridesPath,
        );
      }
      if (pubspecType == FileSystemEntityType.file ||
          overridesType == FileSystemEntityType.file) {
        _validatePubDirectory(sub.path, visited, scannedSubtrees);
      }
      _validateWorkspaceSubtree(sub, visited, scannedSubtrees);
    }
  }
}

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../sdk/package_config.dart' show packageNamePattern;
import 'project_pubspec.dart';
import 'safe_yaml.dart' show yamlMapToPlain;

/// How native hook libraries are linked for CTR.
enum NativeLinkMode {
  /// Link native hook libraries statically into the `.3dsx` binary.
  staticLink('static'),

  /// Build loadable `.so` libraries staged alongside the app (and in RomFS for
  /// netloader runs) for runtime loading via `DynamicLibrary.open`.
  dynamicLink('dynamic');

  final String value;
  const NativeLinkMode(this.value);

  static NativeLinkMode parse(String raw, String pubspecPath) => switch (raw) {
    'static' => NativeLinkMode.staticLink,
    'dynamic' => NativeLinkMode.dynamicLink,
    _ => throw FormatException(
      '`dartbrew.native.link_mode` in $pubspecPath must be "static" or '
      '"dynamic", got "$raw".',
    ),
  };
}

/// Supported native source file extensions.
const ctrNativeSourceExtensions = <String>{'.c', '.cc', '.cpp', '.cxx'};

/// Valid C/C++ symbol name accepted in `exports.S` (prevents assembly injection).
final ctrSymbolNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_.$]*$');

/// Valid C/C++ preprocessor macro identifier.
final ctrDefineNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

/// Valid shared library output filename (`lib<name>.so`).
final ctrSharedLibraryNamePattern = RegExp(r'^[A-Za-z0-9_.-]+\.so$');

/// Maximum byte size accepted for a CTR shared library (`.so`), matching
/// `ctr::DynamicLibraryLoader::kMaxSharedObjectBytes`.
const ctrMaxSharedObjectBytes = 16 * 1024 * 1024;

/// One project-declared shared library target built as an ARMv6K `.so`.
final class SharedLibrarySpec {
  /// Output filename (e.g., `libsample.so`).
  final String fileName;

  /// Validated absolute paths to C/C++ source files in deterministic order.
  final List<String> sources;

  /// Validated absolute include directories specific to this shared library.
  final List<String> includeDirs;

  /// Preprocessor defines specific to this shared library.
  final Map<String, String?> defines;

  const SharedLibrarySpec({
    required this.fileName,
    required this.sources,
    this.includeDirs = const [],
    this.defines = const {},
  });
}

/// Validated `dartbrew.native:` configuration from a project's `pubspec.yaml`.
final class CtrNativeConfig {
  final List<String> sources;
  final List<String> includeDirs;
  final List<String> includePackages;
  final Map<String, String?> defines;
  final List<String> exports;
  final List<SharedLibrarySpec> sharedLibraries;
  final NativeLinkMode linkMode;

  /// Project-supplied `hooks.user_defines` map (package name -> defines map).
  final Map<String, Map<String, Object?>> hookUserDefines;

  const CtrNativeConfig({
    this.sources = const [],
    this.includeDirs = const [],
    this.includePackages = const [],
    this.defines = const {},
    this.exports = const [],
    this.sharedLibraries = const [],
    this.linkMode = NativeLinkMode.staticLink,
    this.hookUserDefines = const {},
  });

  bool get isEmpty =>
      sources.isEmpty &&
      exports.isEmpty &&
      sharedLibraries.isEmpty &&
      includePackages.isEmpty;
}

/// Reads and validates the optional `dartbrew.native:` and `hooks.user_defines:`
/// sections of [project]'s `pubspec.yaml`.
///
/// Rejects symlinks, Windows junctions, escaping paths, malformed symbol or
/// define identifiers, and duplicate shared-library filenames.
CtrNativeConfig readCtrNativeConfig(String project) {
  final rootDir = p.normalize(p.absolute(project));
  final (:file, :root, :dartbrew) = readDartbrewPubspec(rootDir);
  final pubspecPath = file.path;

  final hookUserDefines = _parseHookUserDefines(root['hooks'], pubspecPath);
  final rawNative = dartbrew['native'];
  if (rawNative == null) {
    return CtrNativeConfig(hookUserDefines: hookUserDefines);
  }
  if (rawNative is! YamlMap) {
    throw FormatException('`dartbrew.native` in $pubspecPath must be a map.');
  }

  final sources = _parseSourceList(
    rawNative['sources'],
    projectRoot: rootDir,
    field: 'native source',
    pubspecPath: pubspecPath,
  );
  final includeDirs = _parseIncludeDirs(
    rawNative['include_dirs'],
    projectRoot: rootDir,
    field: 'native include directory',
    pubspecPath: pubspecPath,
  );
  final includePackages = _parsePackageList(
    rawNative['include_packages'],
    pubspecPath: pubspecPath,
  );
  final defines = _parseDefines(
    rawNative['defines'],
    field: 'dartbrew.native.defines',
    pubspecPath: pubspecPath,
  );
  final exports = _parseExports(rawNative['exports'], pubspecPath: pubspecPath);
  final linkMode = switch (rawNative['link_mode']) {
    null => NativeLinkMode.staticLink,
    final String raw => NativeLinkMode.parse(raw, pubspecPath),
    _ => throw FormatException(
      '`dartbrew.native.link_mode` in $pubspecPath must be a string.',
    ),
  };
  final sharedLibraries = _parseSharedLibraries(
    rawNative['shared_libraries'],
    projectRoot: rootDir,
    pubspecPath: pubspecPath,
  );

  return CtrNativeConfig(
    sources: sources,
    includeDirs: includeDirs,
    includePackages: includePackages,
    defines: defines,
    exports: exports,
    sharedLibraries: sharedLibraries,
    linkMode: linkMode,
    hookUserDefines: hookUserDefines,
  );
}

List<String> _parseSourceList(
  Object? raw, {
  required String projectRoot,
  required String field,
  required String pubspecPath,
}) {
  if (raw == null) return const [];
  if (raw is! YamlList) {
    throw FormatException('`$field` in $pubspecPath must be a list of paths.');
  }
  final collected = <String>{};
  for (final item in raw) {
    if (item is! String || item.isEmpty) {
      throw FormatException(
        'Every entry in `$field` in $pubspecPath must be a non-empty path.',
      );
    }
    final (:segments, :trailingSlash) = parseProjectRelativePath(
      item,
      field: field,
      pubspecPath: pubspecPath,
    );
    final (:resolvedPath, :type) = resolveSafeProjectEntry(
      projectRoot,
      segments,
      declaration: item,
      field: field,
    );
    if (type == FileSystemEntityType.directory) {
      _walkNativeSources(Directory(resolvedPath), collected, item, field);
    } else if (type == FileSystemEntityType.file) {
      if (trailingSlash) {
        throw FormatException(
          'Declared $field "$item" in $pubspecPath has a trailing slash but '
          'is not a directory.',
        );
      }
      final ext = p.extension(resolvedPath).toLowerCase();
      if (!ctrNativeSourceExtensions.contains(ext)) {
        throw FormatException(
          'Declared $field "$item" in $pubspecPath has unsupported extension '
          '"$ext" (expected ${ctrNativeSourceExtensions.join(', ')}).',
        );
      }
      collected.add(resolvedPath);
    } else {
      throw FormatException(
        'Declared $field "$item" in $pubspecPath must be a regular file or '
        'directory.',
      );
    }
  }
  final sorted = collected.toList()..sort();
  return List.unmodifiable(sorted);
}

void _walkNativeSources(
  Directory dir,
  Set<String> out,
  String declaration,
  String field,
) {
  final children = dir.listSync(followLinks: false)
    ..sort((a, b) => a.path.compareTo(b.path));
  for (final entity in children) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (entity is Link || type == FileSystemEntityType.link) {
      throw FormatException(
        'Declared $field "$declaration" contains a symbolic link or junction: '
        '${entity.path}',
      );
    }
    if (type == FileSystemEntityType.directory) {
      _walkNativeSources(Directory(entity.path), out, declaration, field);
    } else if (type == FileSystemEntityType.file &&
        ctrNativeSourceExtensions.contains(
          p.extension(entity.path).toLowerCase(),
        )) {
      out.add(p.normalize(entity.path));
    }
  }
}

List<String> _parseIncludeDirs(
  Object? raw, {
  required String projectRoot,
  required String field,
  required String pubspecPath,
}) {
  if (raw == null) return const [];
  if (raw is! YamlList) {
    throw FormatException('`$field` in $pubspecPath must be a list of paths.');
  }
  final result = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! String || item.isEmpty) {
      throw FormatException(
        'Every entry in `$field` in $pubspecPath must be a non-empty path.',
      );
    }
    final (:segments, trailingSlash: _) = parseProjectRelativePath(
      item,
      field: field,
      pubspecPath: pubspecPath,
    );
    final (:resolvedPath, :type) = resolveSafeProjectEntry(
      projectRoot,
      segments,
      declaration: item,
      field: field,
    );
    if (type != FileSystemEntityType.directory) {
      throw FormatException(
        'Declared $field "$item" in $pubspecPath must be a directory.',
      );
    }
    if (seen.add(resolvedPath)) result.add(resolvedPath);
  }
  return List.unmodifiable(result);
}

List<String> _parsePackageList(Object? raw, {required String pubspecPath}) {
  if (raw == null) return const [];
  if (raw is! YamlList) {
    throw FormatException(
      '`dartbrew.native.include_packages` in $pubspecPath must be a list.',
    );
  }
  final result = <String>[];
  final seen = <String>{};
  for (final item in raw) {
    if (item is! String || !packageNamePattern.hasMatch(item)) {
      throw FormatException(
        'Invalid package name "$item" in `dartbrew.native.include_packages` '
        'in $pubspecPath.',
      );
    }
    if (seen.add(item)) result.add(item);
  }
  return List.unmodifiable(result);
}

Map<String, String?> _parseDefines(
  Object? raw, {
  required String field,
  required String pubspecPath,
}) {
  if (raw == null) return const {};
  final defines = <String, String?>{};
  if (raw is YamlList) {
    for (final item in raw) {
      if (item is! String || item.isEmpty) {
        throw FormatException(
          'Invalid define "$item" in `$field` ($pubspecPath).',
        );
      }
      final eq = item.indexOf('=');
      final name = eq == -1 ? item : item.substring(0, eq);
      final value = eq == -1 ? null : item.substring(eq + 1);
      _validateDefine(name, value, field, pubspecPath);
      defines[name] = value;
    }
  } else if (raw is YamlMap) {
    for (final entry in raw.entries) {
      final name = entry.key;
      if (name is! String) {
        throw FormatException(
          'Define key in `$field` ($pubspecPath) must be a string.',
        );
      }
      final rawVal = entry.value;
      final value = rawVal?.toString();
      _validateDefine(name, value, field, pubspecPath);
      defines[name] = value;
    }
  } else {
    throw FormatException('`$field` in $pubspecPath must be a list or map.');
  }
  return Map.unmodifiable(defines);
}

void _validateDefine(
  String name,
  String? value,
  String field,
  String pubspecPath,
) {
  if (!ctrDefineNamePattern.hasMatch(name)) {
    throw FormatException(
      'Invalid macro name "$name" in `$field` in $pubspecPath.',
    );
  }
  if (value != null && value.contains(RegExp(r'[\x00\r\n]'))) {
    throw FormatException(
      'Invalid macro value for "$name" in `$field` in $pubspecPath.',
    );
  }
}

List<String> _parseExports(Object? raw, {required String pubspecPath}) {
  if (raw == null) return const [];
  if (raw is! YamlList) {
    throw FormatException(
      '`dartbrew.native.exports` in $pubspecPath must be a list of symbols.',
    );
  }
  final result = <String>{};
  for (final item in raw) {
    if (item is! String || !ctrSymbolNamePattern.hasMatch(item)) {
      throw FormatException(
        'Invalid export symbol "$item" in `dartbrew.native.exports` in '
        '$pubspecPath.',
      );
    }
    result.add(item);
  }
  final sorted = result.toList()..sort();
  return List.unmodifiable(sorted);
}

List<SharedLibrarySpec> _parseSharedLibraries(
  Object? raw, {
  required String projectRoot,
  required String pubspecPath,
}) {
  if (raw == null) return const [];
  if (raw is! YamlMap) {
    throw FormatException(
      '`dartbrew.native.shared_libraries` in $pubspecPath must be a map of '
      '`lib<name>.so` to configuration.',
    );
  }
  final specs = <SharedLibrarySpec>[];
  final names = raw.keys.toList();
  for (final rawName in names) {
    if (rawName is! String ||
        !ctrSharedLibraryNamePattern.hasMatch(rawName) ||
        rawName.contains('..')) {
      throw FormatException(
        'Invalid shared library name "$rawName" in $pubspecPath '
        '(expected e.g. "libsample.so").',
      );
    }
    final value = raw[rawName];
    if (value is YamlList) {
      final sources = _parseSourceList(
        value,
        projectRoot: projectRoot,
        field: 'shared library "$rawName" source',
        pubspecPath: pubspecPath,
      );
      if (sources.isEmpty) {
        throw FormatException(
          'Shared library "$rawName" in $pubspecPath has no sources.',
        );
      }
      specs.add(SharedLibrarySpec(fileName: rawName, sources: sources));
    } else if (value is YamlMap) {
      final sources = _parseSourceList(
        value['sources'],
        projectRoot: projectRoot,
        field: 'shared library "$rawName" source',
        pubspecPath: pubspecPath,
      );
      if (sources.isEmpty) {
        throw FormatException(
          'Shared library "$rawName" in $pubspecPath has no sources.',
        );
      }
      final includeDirs = _parseIncludeDirs(
        value['include_dirs'],
        projectRoot: projectRoot,
        field: 'shared library "$rawName" include directory',
        pubspecPath: pubspecPath,
      );
      final defines = _parseDefines(
        value['defines'],
        field: 'dartbrew.native.shared_libraries.$rawName.defines',
        pubspecPath: pubspecPath,
      );
      specs.add(
        SharedLibrarySpec(
          fileName: rawName,
          sources: sources,
          includeDirs: includeDirs,
          defines: defines,
        ),
      );
    } else {
      throw FormatException(
        'Shared library "$rawName" in $pubspecPath must map to a source list '
        'or configuration map.',
      );
    }
  }
  specs.sort((a, b) => a.fileName.compareTo(b.fileName));
  return List.unmodifiable(specs);
}

Map<String, Map<String, Object?>> _parseHookUserDefines(
  Object? rawHooks,
  String pubspecPath,
) {
  if (rawHooks == null) return const {};
  if (rawHooks is! YamlMap) return const {};
  final rawUserDefines = rawHooks['user_defines'];
  if (rawUserDefines == null) return const {};
  if (rawUserDefines is! YamlMap) {
    throw FormatException(
      '`hooks.user_defines` in $pubspecPath must be a map.',
    );
  }
  final result = <String, Map<String, Object?>>{};
  for (final entry in rawUserDefines.entries) {
    final pkg = entry.key;
    final map = entry.value;
    if (pkg is! String || pkg.isEmpty) {
      throw FormatException(
        'Every key in `hooks.user_defines` in $pubspecPath must be a package '
        'name string.',
      );
    }
    if (map is! YamlMap) {
      throw FormatException(
        '`hooks.user_defines.$pkg` in $pubspecPath must be a map.',
      );
    }
    result[pkg] = yamlMapToPlain(map);
  }
  return Map.unmodifiable(result);
}

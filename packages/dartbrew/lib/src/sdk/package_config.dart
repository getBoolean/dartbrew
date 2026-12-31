import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Maximum byte size accepted for project YAML/JSON config files.
const maxConfigBytes = 1024 * 1024;

/// Valid Dart package identifier.
final packageNamePattern = RegExp(r'^[a-z_][a-z0-9_]*$');

/// One validated package entry from `.dart_tool/package_config.json`.
final class PackageConfigEntry {
  final String name;
  final String rootPath;
  final String? packageUri;

  const PackageConfigEntry({
    required this.name,
    required this.rootPath,
    this.packageUri,
  });
}

/// Validated view of a project's `.dart_tool/package_config.json`.
///
/// Rejects symlinks/non-regular config files, oversized files, non-`file` URIs,
/// host/query/fragment URIs, UNC paths, and NUL bytes.
final class PackageConfig {
  final File file;
  final List<PackageConfigEntry> packages;

  const PackageConfig._(this.file, this.packages);

  /// Reads and validates [configFile].
  ///
  /// Throws [FormatException] for malformed JSON, unsafe URIs, or oversized
  /// configs, and [FileSystemException] when [configFile] is missing or not a
  /// regular file. When [allowEmptyObject] is true, an empty `{}` map without
  /// a `"packages"` key is treated as having no packages.
  static PackageConfig read(File configFile, {bool allowEmptyObject = false}) =>
      readWithSource(configFile, allowEmptyObject: allowEmptyObject).config;

  /// Reads, validates, and returns both the parsed [PackageConfig] and the
  /// exact UTF-8 source read from [configFile] in a single read.
  static ({PackageConfig config, String source}) readWithSource(
    File configFile, {
    bool allowEmptyObject = false,
  }) {
    final type = FileSystemEntity.typeSync(configFile.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Package config file was not found',
        configFile.path,
      );
    }
    if (type != FileSystemEntityType.file) {
      throw FormatException(
        'Package config must be a regular file, not a symbolic link or '
        'special file: ${configFile.path}',
      );
    }
    if (configFile.lengthSync() > maxConfigBytes) {
      throw FormatException(
        'Package config exceeds maximum size ($maxConfigBytes bytes): '
        '${configFile.path}',
      );
    }
    final source = configFile.readAsStringSync();
    return (
      config: parse(
        source,
        file: configFile,
        allowEmptyObject: allowEmptyObject,
      ),
      source: source,
    );
  }

  /// Parses and validates [source] as a `package_config.json` document from
  /// [file].
  static PackageConfig parse(
    String source, {
    required File file,
    bool allowEmptyObject = false,
  }) {
    final configFile = file;
    final Object? parsed;
    try {
      parsed = jsonDecode(source);
    } on FormatException catch (error) {
      throw FormatException(
        'Invalid package config ${configFile.path}: ${error.message}',
      );
    }
    if (parsed is Map && parsed.isEmpty && allowEmptyObject) {
      return PackageConfig._(configFile, const []);
    }
    if (parsed is! Map || parsed['packages'] is! List) {
      throw FormatException(
        'Invalid package config ${configFile.path}: missing "packages" list.',
      );
    }
    final baseUri = configFile.parent.uri;
    final entries = <PackageConfigEntry>[];
    final seenNames = <String>{};
    for (final rawEntry in parsed['packages'] as List<Object?>) {
      if (rawEntry is! Map) {
        throw FormatException(
          'Invalid package entry in ${configFile.path}: expected an object.',
        );
      }
      final name = rawEntry['name'];
      if (name is! String || !packageNamePattern.hasMatch(name)) {
        throw FormatException(
          'Invalid package name "$name" in ${configFile.path}.',
        );
      }
      if (!seenNames.add(name)) {
        throw FormatException(
          'Duplicate package name "$name" in ${configFile.path}.',
        );
      }
      final rawUri = rawEntry['rootUri'];
      if (rawUri is! String || rawUri.isEmpty) {
        throw FormatException(
          'Invalid rootUri for package "$name" in ${configFile.path}.',
        );
      }
      final parsedUri = Uri.parse(rawUri);
      if (parsedUri.hasScheme && parsedUri.scheme != 'file') {
        throw FormatException(
          'Unsupported rootUri scheme "${parsedUri.scheme}" for package '
          '"$name" in ${configFile.path}.',
        );
      }
      final resolvedUri = parsedUri.hasScheme
          ? parsedUri
          : baseUri.resolveUri(parsedUri);
      if (resolvedUri.scheme != 'file' ||
          resolvedUri.host.isNotEmpty ||
          resolvedUri.hasQuery ||
          resolvedUri.hasFragment) {
        throw FormatException(
          'Unsupported rootUri "$rawUri" for package "$name" in '
          '${configFile.path}: must be a local file URI without host, query, '
          'or fragment.',
        );
      }
      final String rawPath;
      try {
        rawPath = resolvedUri.toFilePath();
      } on UnsupportedError catch (error) {
        throw FormatException(
          'Invalid rootUri "$rawUri" for package "$name" in '
          '${configFile.path}: ${error.message}',
        );
      } on ArgumentError catch (error) {
        throw FormatException(
          'Invalid rootUri "$rawUri" for package "$name" in '
          '${configFile.path}: ${error.message}',
        );
      }
      if (rawPath.contains('\x00') ||
          rawPath.startsWith(r'\\') ||
          rawPath.startsWith('//')) {
        throw FormatException(
          'Refusing unsafe rootUri "$rawUri" for package "$name" in '
          '${configFile.path}.',
        );
      }
      final packageUri = rawEntry['packageUri'];
      if (packageUri != null && packageUri is! String) {
        throw FormatException(
          'Invalid packageUri for package "$name" in ${configFile.path}: '
          'expected a string.',
        );
      }
      entries.add(
        PackageConfigEntry(
          name: name,
          rootPath: p.normalize(rawPath),
          packageUri: packageUri as String?,
        ),
      );
    }
    return PackageConfig._(configFile, List.unmodifiable(entries));
  }

  /// Returns the entry for [packageName], or null when absent.
  PackageConfigEntry? find(String packageName) {
    for (final entry in packages) {
      if (entry.name == packageName) return entry;
    }
    return null;
  }
}

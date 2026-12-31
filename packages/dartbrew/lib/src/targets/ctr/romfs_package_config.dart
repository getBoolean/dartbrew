import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../sdk/package_config.dart';
import 'build_cache.dart' show relativePathSegmentsWithin;
import 'project_pubspec.dart' show ensureSafeProjectPath;

/// Maximum byte size accepted for a rewritten RomFS `package_config.json`.
const ctrMaxRomfsPackageConfigBytes = 256 * 1024;

/// Canonical RomFS path where the rewritten `package_config.json` is stored.
const ctrRomfsPackageConfigPath = '.dart_tool/package_config.json';

final _languageVersionPattern = RegExp(r'^\d+\.\d+$');
final _invalidPercentPattern = RegExp(r'%(?![0-9A-Fa-f]{2})');

/// Rewrites [packageConfigFile] into a deterministic, host-path-free
/// `package_config.json` rooted at `romfs:/` for packages inside [projectRoot].
///
/// External packages (such as pub-cache dependencies outside [projectRoot]) are
/// omitted. Throws a [FileSystemException] when [packageConfigFile] is missing
/// or a project-local package path contains a symbolic link/junction, and a
/// [FormatException] when the config is invalid, has no project-local packages,
/// or exceeds [ctrMaxRomfsPackageConfigBytes].
Uint8List generateRomfsPackageConfig({
  required File packageConfigFile,
  required String projectRoot,
}) {
  final (:config, :source) = PackageConfig.readWithSource(packageConfigFile);
  final rawDoc = jsonDecode(source) as Map;
  final languageVersions = <String, String>{};
  for (final rawEntry in rawDoc['packages'] as List<Object?>) {
    final entry = rawEntry as Map;
    final name = entry['name'] as String;
    if (entry.containsKey('languageVersion') &&
        entry['languageVersion'] != null) {
      final rawVersion = entry['languageVersion'];
      if (rawVersion is! String ||
          !_languageVersionPattern.hasMatch(rawVersion)) {
        throw FormatException(
          'Invalid languageVersion "$rawVersion" for package "$name" in '
          '${packageConfigFile.path}.',
        );
      }
      languageVersions[name] = rawVersion;
    }
  }

  final normalizedProjectRoot = p.normalize(p.absolute(projectRoot));
  final sortedPackages = [...config.packages]
    ..sort((a, b) => a.name.compareTo(b.name));
  final outputPackages = <Map<String, Object?>>[];
  for (final pkg in sortedPackages) {
    final normalizedPkgRoot = p.normalize(p.absolute(pkg.rootPath));
    final String rootUri;
    if (p.equals(normalizedPkgRoot, normalizedProjectRoot)) {
      rootUri = 'romfs:/';
    } else {
      final segments = relativePathSegmentsWithin(
        normalizedProjectRoot,
        normalizedPkgRoot,
      );
      if (segments == null) continue;
      ensureSafeProjectPath(normalizedProjectRoot, segments);
      rootUri = 'romfs:/${segments.map(Uri.encodeComponent).join('/')}/';
    }

    final entry = <String, Object?>{'name': pkg.name, 'rootUri': rootUri};
    final rawPackageUri = pkg.packageUri;
    if (rawPackageUri != null) {
      final normalized = _normalizePackageUri(
        rawPackageUri,
        pkg.name,
        packageConfigFile.path,
      );
      if (normalized != null) {
        entry['packageUri'] = normalized;
      }
    }
    final languageVersion = languageVersions[pkg.name];
    if (languageVersion != null) {
      entry['languageVersion'] = languageVersion;
    }
    outputPackages.add(entry);
  }

  if (outputPackages.isEmpty) {
    throw FormatException(
      'No project-local packages remain after rewriting '
      '${packageConfigFile.path} for RomFS.',
    );
  }

  final encoded = Uint8List.fromList(
    utf8.encode(
      '${jsonEncode({'configVersion': 2, 'packages': outputPackages})}\n',
    ),
  );
  if (encoded.length > ctrMaxRomfsPackageConfigBytes) {
    throw FormatException(
      'Rewritten RomFS package_config.json exceeds maximum size '
      '($ctrMaxRomfsPackageConfigBytes bytes): ${encoded.length} bytes.',
    );
  }
  return encoded;
}

String? _normalizePackageUri(
  String raw,
  String packageName,
  String configPath,
) {
  Never fail() => throw FormatException(
    'Invalid packageUri "$raw" for package "$packageName" in $configPath.',
  );
  if (raw.isEmpty ||
      raw.contains('\x00') ||
      raw.contains(r'\') ||
      raw.startsWith('/') ||
      _invalidPercentPattern.hasMatch(raw)) {
    fail();
  }
  final rawParts = raw.split('/');
  if (raw.endsWith('/')) rawParts.removeLast();
  for (final part in rawParts) {
    if (part.isEmpty) fail();
  }
  final Uri parsed;
  try {
    parsed = Uri.parse(raw);
  } on FormatException {
    fail();
  }
  if (parsed.hasScheme ||
      parsed.hasAuthority ||
      parsed.hasQuery ||
      parsed.hasFragment) {
    fail();
  }
  final rawSegments = parsed.pathSegments;
  final effectiveLength = raw.endsWith('/') && rawSegments.isNotEmpty
      ? rawSegments.length - 1
      : rawSegments.length;
  final segments = <String>[];
  for (var i = 0; i < effectiveLength; i++) {
    final segment = rawSegments[i];
    if (segment.isEmpty ||
        segment == '..' ||
        segment.contains('/') ||
        segment.contains(r'\') ||
        segment.contains('\x00')) {
      fail();
    }
    if (segment == '.') continue;
    segments.add(segment);
  }
  if (segments.isEmpty) return null;
  return '${segments.map(Uri.encodeComponent).join('/')}/';
}

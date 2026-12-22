import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'project_pubspec.dart';
import 'romfs.dart';

/// Maximum cumulative byte size of all RomFS assets read into memory during a
/// build (256 MiB).
const maxTotalAssetBytes = 256 * 1024 * 1024;

/// Resolves `dartbrew.assets` from [project]'s `pubspec.yaml`.
///
/// Returns `null` when there is no `pubspec.yaml`, no `dartbrew.assets` key,
/// or an empty asset list. Otherwise walks every declared project-relative file
/// and directory, coalesces overlapping declarations, includes empty files and
/// empty directories, and sorts entries by canonical image path.
///
/// Throws a [FormatException] for malformed lists, invalid/absolute/escaping
/// paths, trailing slashes on files, case-conflicting declarations on
/// case-insensitive hosts, cumulative asset sizes over [maxTotalBytes], or
/// symbolic links/junctions anywhere along a declared path or inside a
/// declared directory. Throws a [FileSystemException] when a declared entry
/// does not exist.
RomfsAssetTree? resolveProjectAssets(
  String project, {
  int maxTotalBytes = maxTotalAssetBytes,
}) {
  final (:file, root: _, :dartbrew) = readDartbrewPubspec(project);
  if (!dartbrew.containsKey('assets')) return null;
  final raw = dartbrew['assets'];
  if (raw is! YamlList) {
    throw FormatException(
      '`dartbrew.assets` in ${file.path} must be a list of relative paths.',
    );
  }
  if (raw.isEmpty) return null;

  final collector = _AssetCollector(p.normalize(p.absolute(project)));
  for (final item in raw) {
    if (item is! String || item.isEmpty) {
      throw FormatException(
        'Each `dartbrew.assets` entry in ${file.path} must be a non-empty '
        'string path (got: $item).',
      );
    }
    collector.addDeclaration(item, file.path);
  }
  return collector.build(maxTotalBytes: maxTotalBytes);
}

final class _AssetCollector {
  final String _projectRoot;
  final _directories = SplayTreeSet<String>();
  final _fileSources = SplayTreeMap<String, File>();
  final _canonicalByLower = <String, String>{};
  final bool _caseInsensitiveHost = Platform.isWindows || Platform.isMacOS;

  _AssetCollector(this._projectRoot);

  void addDeclaration(String declaration, String pubspecPath) {
    final (:segments, :trailingSlash) = parseProjectRelativePath(
      declaration,
      field: 'asset',
      pubspecPath: pubspecPath,
    );
    final (:resolvedPath, type: targetType) = resolveSafeProjectEntry(
      _projectRoot,
      segments,
      declaration: declaration,
      field: 'asset',
    );
    final canonical = segments.join('/');
    if (targetType == FileSystemEntityType.file) {
      if (trailingSlash) {
        throw FormatException(
          'Declared asset "$declaration" ends with a slash but is a file, not '
          'a directory.',
        );
      }
      _addAncestors(segments, declaration);
      _recordCanonical(canonical, declaration);
      _fileSources[canonical] = File(resolvedPath);
    } else if (targetType == FileSystemEntityType.directory) {
      _addAncestors(segments, declaration);
      _recordCanonical(canonical, declaration);
      _directories.add(canonical);
      _walkDirectory(Directory(resolvedPath), canonical, declaration);
    } else {
      throw FormatException(
        'Declared asset "$declaration" is not a regular file or directory.',
      );
    }
  }

  RomfsAssetTree build({required int maxTotalBytes}) {
    var totalBytes = 0;
    for (final source in _fileSources.values) {
      totalBytes += source.lengthSync();
      if (totalBytes > maxTotalBytes) {
        throw FormatException(
          'Declared assets exceed the maximum total size of '
          '$maxTotalBytes bytes.',
        );
      }
    }
    final files = SplayTreeMap<String, Uint8List>();
    for (final MapEntry(key: path, value: source) in _fileSources.entries) {
      files[path] = source.readAsBytesSync();
    }
    return RomfsAssetTree(directories: _directories.toList(), files: files);
  }

  void _recordCanonical(String canonical, String declaration) {
    if (!_caseInsensitiveHost) return;
    final folded = canonical.toLowerCase();
    final existing = _canonicalByLower[folded];
    if (existing != null && existing != canonical) {
      throw FormatException(
        'Declared asset "$declaration" conflicts in case with "$existing".',
      );
    }
    _canonicalByLower[folded] = canonical;
  }

  void _addAncestors(List<String> segments, String declaration) {
    for (var i = 1; i < segments.length; i++) {
      final ancestor = segments.sublist(0, i).join('/');
      _recordCanonical(ancestor, declaration);
      _directories.add(ancestor);
    }
  }

  void _walkDirectory(
    Directory directory,
    String canonicalPrefix,
    String declaration,
  ) {
    final children = directory.listSync(followLinks: false)
      ..sort((a, b) => p.basename(a.path).compareTo(p.basename(b.path)));
    for (final child in children) {
      final childType = FileSystemEntity.typeSync(
        child.path,
        followLinks: false,
      );
      final name = p.basename(child.path);
      final canonical = '$canonicalPrefix/$name';
      if (child is Link || childType == FileSystemEntityType.link) {
        throw FormatException(
          'Declared asset "$declaration" contains a symbolic link or junction: '
          '${child.path}',
        );
      }
      _recordCanonical(canonical, declaration);
      if (childType == FileSystemEntityType.directory) {
        _directories.add(canonical);
        _walkDirectory(Directory(child.path), canonical, declaration);
      } else if (childType == FileSystemEntityType.file) {
        _fileSources[canonical] = File(child.path);
      } else {
        throw FormatException(
          'Declared asset "$declaration" contains an unsupported entry: '
          '${child.path}',
        );
      }
    }
  }
}

import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'smdh.dart';

const _headerSize = 0x28;
const _dirEntryFixedSize = 0x18;
const _fileEntryFixedSize = 0x20;
const _emptyEntry = 0xffffffff;
const _hashSeed = 123456789;

/// A resolved, sorted set of project assets ready to pack into a RomFS image.
///
/// Paths are canonical relative POSIX paths (for example `data/hello.txt` or
/// `data/empty`) without leading or trailing slashes.
final class RomfsAssetTree {
  /// Canonical directory paths, including empty directories and parents of
  /// every file, in sorted order.
  final List<String> directories;

  /// File bytes keyed by canonical path, in sorted key order.
  final Map<String, Uint8List> files;

  RomfsAssetTree({
    required List<String> directories,
    required Map<String, Uint8List> files,
  }) : directories = List.unmodifiable(directories),
       files = Map.unmodifiable(files);
}

/// Resolves `dartbrew.assets` from [project]'s `pubspec.yaml`.
///
/// Returns `null` when there is no `pubspec.yaml`, no `dartbrew.assets` key,
/// or an empty asset list. Otherwise walks every declared project-relative file
/// and directory, coalesces overlapping declarations, includes empty files and
/// empty directories, and sorts entries by canonical image path.
///
/// Throws a [FormatException] for malformed lists, invalid/absolute/escaping
/// paths, trailing slashes on files, or symbolic links/junctions anywhere along
/// a declared path or inside a declared directory. Throws a
/// [FileSystemException] when a declared entry does not exist.
RomfsAssetTree? resolveProjectAssets(String project) {
  final (:file, root: _, :dartbrew) = readDartbrewPubspec(project);
  if (!dartbrew.containsKey('assets')) return null;
  final raw = dartbrew['assets'];
  if (raw is! YamlList) {
    throw FormatException(
      '`dartbrew.assets` in ${file.path} must be a list of relative paths.',
    );
  }
  if (raw.isEmpty) return null;

  final projectRoot = p.normalize(p.absolute(project));
  final directories = SplayTreeSet<String>();
  final fileSources = SplayTreeMap<String, File>();

  void addAncestors(List<String> segments) {
    for (var i = 1; i < segments.length; i++) {
      directories.add(segments.sublist(0, i).join('/'));
    }
  }

  void walkDirectory(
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
      if (childType == FileSystemEntityType.directory) {
        directories.add(canonical);
        walkDirectory(Directory(child.path), canonical, declaration);
      } else if (childType == FileSystemEntityType.file) {
        fileSources[canonical] = File(child.path);
      } else {
        throw FormatException(
          'Declared asset "$declaration" contains an unsupported entry: '
          '${child.path}',
        );
      }
    }
  }

  for (final item in raw) {
    if (item is! String || item.isEmpty) {
      throw FormatException(
        'Each `dartbrew.assets` entry in ${file.path} must be a non-empty '
        'string path (got: $item).',
      );
    }
    final (:segments, :trailingSlash) = _parseDeclaration(item, file.path);

    // Check every path component inside the project root without following
    // links so symlinks and Windows junctions are always caught.
    var current = projectRoot;
    for (var i = 0; i < segments.length; i++) {
      current = p.join(current, segments[i]);
      final type = FileSystemEntity.typeSync(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw FormatException(
          'Declared asset "$item" contains a symbolic link or junction: '
          '$current',
        );
      }
      if (type == FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Declared asset "$item" was not found',
          p.joinAll([projectRoot, ...segments]),
        );
      }
      if (i < segments.length - 1 && type != FileSystemEntityType.directory) {
        throw FileSystemException(
          'Declared asset "$item" has a non-directory parent',
          current,
        );
      }
    }
    if (!p.isWithin(projectRoot, current)) {
      throw FormatException(
        'Declared asset "$item" escapes the project directory.',
      );
    }

    final targetType = FileSystemEntity.typeSync(current, followLinks: false);
    final canonical = segments.join('/');
    if (targetType == FileSystemEntityType.file) {
      if (trailingSlash) {
        throw FormatException(
          'Declared asset "$item" ends with a slash but is a file, not a '
          'directory.',
        );
      }
      addAncestors(segments);
      fileSources[canonical] = File(current);
    } else if (targetType == FileSystemEntityType.directory) {
      addAncestors(segments);
      directories.add(canonical);
      walkDirectory(Directory(current), canonical, item);
    } else {
      throw FormatException(
        'Declared asset "$item" is not a regular file or directory.',
      );
    }
  }

  final files = SplayTreeMap<String, Uint8List>();
  for (final MapEntry(key: path, value: source) in fileSources.entries) {
    files[path] = source.readAsBytesSync();
  }
  return RomfsAssetTree(directories: directories.toList(), files: files);
}

({List<String> segments, bool trailingSlash}) _parseDeclaration(
  String declaration,
  String pubspecPath,
) {
  if (declaration.contains('\x00')) {
    throw FormatException(
      'Declared asset "$declaration" in $pubspecPath contains a NUL byte.',
    );
  }
  if (declaration.startsWith('/') ||
      declaration.startsWith(r'\') ||
      RegExp(r'^[A-Za-z]:').hasMatch(declaration) ||
      p.isAbsolute(declaration) ||
      p.posix.isAbsolute(declaration) ||
      p.windows.isAbsolute(declaration)) {
    throw FormatException(
      'Declared asset "$declaration" in $pubspecPath must be a project-'
      'relative path, not absolute.',
    );
  }
  if (declaration.contains(':')) {
    throw FormatException(
      'Declared asset "$declaration" in $pubspecPath contains an invalid '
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
        'Declared asset "$declaration" in $pubspecPath contains an empty path '
        'segment.',
      );
    }
    if (segment == '..') {
      throw FormatException(
        'Declared asset "$declaration" in $pubspecPath must not escape the '
        'project directory.',
      );
    }
    if (segment == '.') continue;
    segments.add(segment);
  }
  if (segments.isEmpty) {
    throw FormatException(
      'Declared asset "$declaration" in $pubspecPath must name a file or '
      'directory inside the project.',
    );
  }
  return (segments: segments, trailingSlash: trailingSlash);
}

/// Encodes [assets] as a deterministic CTR RomFS Level 3 image.
///
/// Entry names are encoded as UTF-16LE and traversed in canonical sorted order.
/// File data blocks are 4-byte aligned, matching `mkromfs3ds` / `3dsxtool`.
Uint8List encodeRomfs(RomfsAssetTree assets) {
  final root = _DirNode('');

  _DirNode ensureDirectory(List<String> segments) {
    var current = root;
    for (final segment in segments) {
      if (segment.isEmpty || segment == '.' || segment == '..') {
        throw FormatException('Invalid RomFS directory segment: "$segment"');
      }
      if (current.files.containsKey(segment)) {
        throw FormatException(
          'RomFS path conflict: "$segment" is both a file and a directory.',
        );
      }
      current = current.directories.putIfAbsent(
        segment,
        () => _DirNode(segment),
      );
    }
    return current;
  }

  for (final dirPath in assets.directories) {
    if (dirPath.isEmpty) continue;
    ensureDirectory(dirPath.split('/'));
  }
  for (final MapEntry(key: filePath, value: bytes) in assets.files.entries) {
    final segments = filePath.split('/');
    final name = segments.last;
    if (name.isEmpty || name == '.' || name == '..') {
      throw FormatException('Invalid RomFS file path: "$filePath"');
    }
    final parent = ensureDirectory(segments.sublist(0, segments.length - 1));
    if (parent.directories.containsKey(name)) {
      throw FormatException(
        'RomFS path conflict: "$filePath" is both a file and a directory.',
      );
    }
    parent.files[name] = _FileNode(name, bytes);
  }

  var dirCount = 0;
  var fileCount = 0;
  void countNodes(_DirNode node) {
    dirCount++;
    fileCount += node.files.length;
    for (final child in node.directories.values) {
      countNodes(child);
    }
  }

  countNodes(root);

  final dirBuckets = _hashTableSize(dirCount);
  final fileBuckets = _hashTableSize(fileCount);
  final dirHashTable = Uint32List(dirBuckets)
    ..fillRange(0, dirBuckets, _emptyEntry);
  final fileHashTable = Uint32List(fileBuckets)
    ..fillRange(0, fileBuckets, _emptyEntry);

  final orderedDirs = <_DirNode>[];
  final orderedFiles = <_FileNode>[];
  var dirMetaSize = 0;
  var fileMetaSize = 0;
  var dataCursor = 0;

  void layout(_DirNode dir, _DirNode? parent) {
    dir.parentOffset = parent == null ? 0 : parent.offset;
    dir.offset = dirMetaSize;
    dirMetaSize += _dirEntryFixedSize + _align4(dir.nameUnits.length * 2);
    orderedDirs.add(dir);

    final dirBucket = _pathHash(dir.parentOffset, dir.nameUnits) % dirBuckets;
    dir.hashNext = dirHashTable[dirBucket];
    dirHashTable[dirBucket] = dir.offset;

    if (parent != null) {
      dir.siblingOffset = parent.childDirOffset;
      parent.childDirOffset = dir.offset;
    }

    // Visit subdirectories and files together in deterministic sorted name
    // order (UTF-16 code unit order, matching NTFS / mkromfs3ds on Windows).
    final childNames = <String>[...dir.directories.keys, ...dir.files.keys]
      ..sort();
    for (final name in childNames) {
      final subDir = dir.directories[name];
      if (subDir != null) {
        layout(subDir, dir);
        continue;
      }
      final file = dir.files[name]!;
      file.parentOffset = dir.offset;
      file.offset = fileMetaSize;
      fileMetaSize += _fileEntryFixedSize + _align4(file.nameUnits.length * 2);
      file.dataOffset = dataCursor;
      dataCursor += _align4(file.bytes.length);
      orderedFiles.add(file);

      final fileBucket =
          _pathHash(file.parentOffset, file.nameUnits) % fileBuckets;
      file.hashNext = fileHashTable[fileBucket];
      fileHashTable[fileBucket] = file.offset;

      file.siblingOffset = dir.childFileOffset;
      dir.childFileOffset = file.offset;
    }
  }

  layout(root, null);

  final dirHashTableOffset = _headerSize;
  final dirHashTableSize = dirBuckets * 4;
  final dirMetaOffset = dirHashTableOffset + dirHashTableSize;
  final fileHashTableOffset = dirMetaOffset + dirMetaSize;
  final fileHashTableSize = fileBuckets * 4;
  final fileMetaOffset = fileHashTableOffset + fileHashTableSize;
  final fileDataOffset = fileMetaOffset + fileMetaSize;
  final totalSize = fileDataOffset + dataCursor;

  final output = Uint8List(totalSize);
  final view = ByteData.sublistView(output);

  view
    ..setUint32(0x00, _headerSize, Endian.little)
    ..setUint32(0x04, dirHashTableOffset, Endian.little)
    ..setUint32(0x08, dirHashTableSize, Endian.little)
    ..setUint32(0x0c, dirMetaOffset, Endian.little)
    ..setUint32(0x10, dirMetaSize, Endian.little)
    ..setUint32(0x14, fileHashTableOffset, Endian.little)
    ..setUint32(0x18, fileHashTableSize, Endian.little)
    ..setUint32(0x1c, fileMetaOffset, Endian.little)
    ..setUint32(0x20, fileMetaSize, Endian.little)
    ..setUint32(0x24, fileDataOffset, Endian.little);

  for (var i = 0; i < dirBuckets; i++) {
    view.setUint32(dirHashTableOffset + i * 4, dirHashTable[i], Endian.little);
  }
  for (final dir in orderedDirs) {
    final base = dirMetaOffset + dir.offset;
    final nameBytes = dir.nameUnits.length * 2;
    view
      ..setUint32(base + 0x00, dir.parentOffset, Endian.little)
      ..setUint32(base + 0x04, dir.siblingOffset, Endian.little)
      ..setUint32(base + 0x08, dir.childDirOffset, Endian.little)
      ..setUint32(base + 0x0c, dir.childFileOffset, Endian.little)
      ..setUint32(base + 0x10, dir.hashNext, Endian.little)
      ..setUint32(base + 0x14, nameBytes, Endian.little);
    for (var i = 0; i < dir.nameUnits.length; i++) {
      view.setUint16(base + 0x18 + i * 2, dir.nameUnits[i], Endian.little);
    }
  }

  for (var i = 0; i < fileBuckets; i++) {
    view.setUint32(
      fileHashTableOffset + i * 4,
      fileHashTable[i],
      Endian.little,
    );
  }
  for (final file in orderedFiles) {
    final base = fileMetaOffset + file.offset;
    final nameBytes = file.nameUnits.length * 2;
    view
      ..setUint32(base + 0x00, file.parentOffset, Endian.little)
      ..setUint32(base + 0x04, file.siblingOffset, Endian.little)
      ..setUint64(base + 0x08, file.dataOffset, Endian.little)
      ..setUint64(base + 0x10, file.bytes.length, Endian.little)
      ..setUint32(base + 0x18, file.hashNext, Endian.little)
      ..setUint32(base + 0x1c, nameBytes, Endian.little);
    for (var i = 0; i < file.nameUnits.length; i++) {
      view.setUint16(base + 0x20 + i * 2, file.nameUnits[i], Endian.little);
    }
    output.setAll(fileDataOffset + file.dataOffset, file.bytes);
  }

  return output;
}

int _align4(int size) => (size + 3) & ~3;

int _hashTableSize(int entryCount) {
  if (entryCount < 3) return 3;
  if (entryCount < 19) return entryCount | 1;
  var count = entryCount;
  while (count % 2 == 0 ||
      count % 3 == 0 ||
      count % 5 == 0 ||
      count % 7 == 0 ||
      count % 11 == 0 ||
      count % 13 == 0 ||
      count % 17 == 0) {
    count++;
  }
  return count;
}

int _pathHash(int parentOffset, List<int> codeUnits) {
  var hash = (parentOffset ^ _hashSeed) & 0xffffffff;
  for (final unit in codeUnits) {
    hash = (((hash >>> 5) | (hash << 27)) & 0xffffffff) ^ unit;
  }
  return hash;
}

final class _DirNode {
  final List<int> nameUnits;
  final directories = SplayTreeMap<String, _DirNode>();
  final files = SplayTreeMap<String, _FileNode>();
  int offset = 0;
  int parentOffset = 0;
  int siblingOffset = _emptyEntry;
  int childDirOffset = _emptyEntry;
  int childFileOffset = _emptyEntry;
  int hashNext = _emptyEntry;

  _DirNode(String name) : nameUnits = name.codeUnits;
}

final class _FileNode {
  final List<int> nameUnits;
  final Uint8List bytes;
  int offset = 0;
  int parentOffset = 0;
  int siblingOffset = _emptyEntry;
  int dataOffset = 0;
  int hashNext = _emptyEntry;

  _FileNode(String name, this.bytes) : nameUnits = name.codeUnits;
}

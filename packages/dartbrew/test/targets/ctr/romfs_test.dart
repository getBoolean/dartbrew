import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartbrew/src/targets/ctr/project_assets.dart';
import 'package:dartbrew/src/targets/ctr/romfs.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/test_folder.dart';

/// Independent RomFS Level 3 reader used only by tests to inspect built images
/// without sharing any logic with [encodeRomfs].
final class _RomfsReader {
  final Uint8List bytes;
  final ByteData data;
  late final int headerSize;
  late final int dirHashOffset, dirHashSize;
  late final int dirMetaOffset, dirMetaSize;
  late final int fileHashOffset, fileHashSize;
  late final int fileMetaOffset, fileMetaSize;
  late final int fileDataOffset;

  _RomfsReader(this.bytes) : data = ByteData.sublistView(bytes) {
    headerSize = _u32(0x00);
    dirHashOffset = _u32(0x04);
    dirHashSize = _u32(0x08);
    dirMetaOffset = _u32(0x0c);
    dirMetaSize = _u32(0x10);
    fileHashOffset = _u32(0x14);
    fileHashSize = _u32(0x18);
    fileMetaOffset = _u32(0x1c);
    fileMetaSize = _u32(0x20);
    fileDataOffset = _u32(0x24);
  }

  int _u32(int offset) => data.getUint32(offset, Endian.little);
  int _u64(int offset) => data.getUint64(offset, Endian.little);

  String _utf16(int offset, int byteLength) {
    final units = <int>[
      for (var i = 0; i < byteLength; i += 2)
        data.getUint16(offset + i, Endian.little),
    ];
    return String.fromCharCodes(units);
  }

  static int _hash(int parentOffset, String name) {
    var h = (parentOffset ^ 123456789) & 0xffffffff;
    for (final unit in name.codeUnits) {
      h = (((h >>> 5) | (h << 27)) & 0xffffffff) ^ unit;
    }
    return h;
  }

  int? findDir(String path) {
    final segments = path.isEmpty ? const <String>[] : path.split('/');
    var dirOffset = 0;
    for (final segment in segments) {
      final buckets = dirHashSize ~/ 4;
      final bucket = _hash(dirOffset, segment) % buckets;
      var cursor = _u32(dirHashOffset + bucket * 4);
      int? found;
      while (cursor != 0xffffffff) {
        final base = dirMetaOffset + cursor;
        final parent = _u32(base + 0x00);
        final next = _u32(base + 0x10);
        final nameLen = _u32(base + 0x14);
        final name = _utf16(base + 0x18, nameLen);
        if (parent == dirOffset && name == segment) {
          found = cursor;
          break;
        }
        cursor = next;
      }
      if (found == null) return null;
      dirOffset = found;
    }
    return dirOffset;
  }

  Uint8List? readFile(String path) {
    final segments = path.split('/');
    final dirPath = segments.length == 1
        ? ''
        : segments.sublist(0, segments.length - 1).join('/');
    final dirOffset = findDir(dirPath);
    if (dirOffset == null) return null;
    final fileName = segments.last;
    final buckets = fileHashSize ~/ 4;
    final bucket = _hash(dirOffset, fileName) % buckets;
    var cursor = _u32(fileHashOffset + bucket * 4);
    while (cursor != 0xffffffff) {
      final base = fileMetaOffset + cursor;
      final parent = _u32(base + 0x00);
      final dataOffset = _u64(base + 0x08);
      final dataSize = _u64(base + 0x10);
      final next = _u32(base + 0x18);
      final nameLen = _u32(base + 0x1c);
      final name = _utf16(base + 0x20, nameLen);
      if (parent == dirOffset && name == fileName) {
        final start = fileDataOffset + dataOffset;
        return Uint8List.sublistView(bytes, start, start + dataSize);
      }
      cursor = next;
    }
    return null;
  }

  ({List<String> dirs, List<String> files}) listDir(String path) {
    final dirOffset = findDir(path);
    if (dirOffset == null) {
      throw StateError('Directory not found in RomFS: $path');
    }
    final base = dirMetaOffset + dirOffset;
    final dirs = <String>[];
    var childDir = _u32(base + 0x08);
    while (childDir != 0xffffffff) {
      final childBase = dirMetaOffset + childDir;
      dirs.add(_utf16(childBase + 0x18, _u32(childBase + 0x14)));
      childDir = _u32(childBase + 0x04);
    }
    final files = <String>[];
    var childFile = _u32(base + 0x0c);
    while (childFile != 0xffffffff) {
      final childBase = fileMetaOffset + childFile;
      files.add(_utf16(childBase + 0x20, _u32(childBase + 0x1c)));
      childFile = _u32(childBase + 0x04);
    }
    return (dirs: dirs, files: files);
  }

  int countFileHashChainSteps() {
    final buckets = fileHashSize ~/ 4;
    var chained = 0;
    for (var i = 0; i < buckets; i++) {
      var cursor = _u32(fileHashOffset + i * 4);
      if (cursor == 0xffffffff) continue;
      cursor = _u32(fileMetaOffset + cursor + 0x18);
      while (cursor != 0xffffffff) {
        chained++;
        cursor = _u32(fileMetaOffset + cursor + 0x18);
      }
    }
    return chained;
  }

  int countDirHashChainSteps() {
    final buckets = dirHashSize ~/ 4;
    var chained = 0;
    for (var i = 0; i < buckets; i++) {
      var cursor = _u32(dirHashOffset + i * 4);
      if (cursor == 0xffffffff) continue;
      cursor = _u32(dirMetaOffset + cursor + 0x10);
      while (cursor != 0xffffffff) {
        chained++;
        cursor = _u32(dirMetaOffset + cursor + 0x10);
      }
    }
    return chained;
  }
}

Directory _tempProject({String? pubspec}) {
  final root = testFolder('dartbrew-romfs-');
  if (pubspec != null) {
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  }
  return root;
}

File? _findMkromfs3ds() {
  final candidates = <String>[
    if (Platform.environment['DEVKITPRO'] case final env?
        when env.isNotEmpty) ...[
      p.join(
        env,
        'tools',
        'bin',
        Platform.isWindows ? 'mkromfs3ds.exe' : 'mkromfs3ds',
      ),
    ],
    if (Platform.isWindows) r'B:\tools\devkitPro\tools\bin\mkromfs3ds.exe',
    if (Platform.isWindows) r'C:\devkitPro\tools\bin\mkromfs3ds.exe',
    '/opt/devkitpro/tools/bin/mkromfs3ds',
  ];
  for (final candidate in candidates) {
    final file = File(candidate);
    if (file.existsSync()) return file;
  }
  return null;
}

void main() {
  group('resolveProjectAssets', () {
    test('returns null when pubspec, dartbrew, assets, or list is empty', () {
      expect(resolveProjectAssets(_tempProject().path), isNull);
      expect(
        resolveProjectAssets(_tempProject(pubspec: 'name: app\n').path),
        isNull,
      );
      expect(
        resolveProjectAssets(
          _tempProject(pubspec: 'name: app\ndartbrew:\n  title: App\n').path,
        ),
        isNull,
      );
      expect(
        resolveProjectAssets(
          _tempProject(pubspec: 'name: app\ndartbrew:\n  assets: []\n').path,
        ),
        isNull,
      );
    });

    test(
      'walks directories recursively, preserves empty files, empty dirs, dotfiles, and coalesces overlaps',
      () {
        final project = _tempProject(
          pubspec:
              'name: app\n'
              'dartbrew:\n'
              '  assets:\n'
              '    - data/hello.txt\n'
              '    - data/\n'
              '    - data/sub\n',
        );
        Directory(
          p.join(project.path, 'data', 'empty'),
        ).createSync(recursive: true);
        Directory(
          p.join(project.path, 'data', 'sub'),
        ).createSync(recursive: true);
        File(
          p.join(project.path, 'data', 'hello.txt'),
        ).writeAsStringSync('hello');
        File(p.join(project.path, 'data', 'zero.bin')).writeAsBytesSync([]);
        File(
          p.join(project.path, 'data', 'sub', '.dotfile'),
        ).writeAsStringSync('dot');

        final tree = resolveProjectAssets(project.path)!;
        expect(tree.directories, ['data', 'data/empty', 'data/sub']);
        expect(tree.files.keys.toList(), [
          'data/hello.txt',
          'data/sub/.dotfile',
          'data/zero.bin',
        ]);
        expect(utf8.decode(tree.files['data/hello.txt']!), 'hello');
        expect(tree.files['data/zero.bin'], isEmpty);
        expect(utf8.decode(tree.files['data/sub/.dotfile']!), 'dot');
      },
    );

    test('rejects malformed dartbrew.assets values', () {
      for (final yaml in [
        'name: app\ndartbrew:\n  assets: data/\n',
        'name: app\ndartbrew:\n  assets: 42\n',
        'name: app\ndartbrew:\n  assets:\n',
        'name: app\ndartbrew:\n  assets:\n    - 123\n',
        'name: app\ndartbrew:\n  assets:\n    - ""\n',
      ]) {
        final project = _tempProject(pubspec: yaml);
        expect(() => resolveProjectAssets(project.path), throwsFormatException);
      }
    });

    test('rejects missing asset naming the offending path', () {
      final project = _tempProject(
        pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/missing.txt\n',
      );
      expect(
        () => resolveProjectAssets(project.path),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            contains('data/missing.txt'),
          ),
        ),
      );
    });

    test(
      'rejects absolute, escaping, root, and trailing-slash-on-file paths',
      () {
        for (final bad in [
          '/etc/passwd',
          r'C:\Windows\System32',
          '../outside.txt',
          'data/../../outside.txt',
          '.',
          './',
          'romfs:/data/hello.txt',
          'data//hello.txt',
        ]) {
          final project = _tempProject(
            pubspec:
                'name: app\ndartbrew:\n  assets:\n    - ${jsonEncode(bad)}\n',
          );
          expect(
            () => resolveProjectAssets(project.path),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains(bad),
              ),
            ),
          );
        }

        final project = _tempProject(
          pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/hello.txt/\n',
        );
        File(p.join(project.path, 'data', 'hello.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('hi');
        expect(
          () => resolveProjectAssets(project.path),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('data/hello.txt/'),
            ),
          ),
        );
      },
    );

    test(
      'rejects symlinks and Windows junctions in declared paths and walked directories',
      () {
        final outside = testFolder('dartbrew-outside-');
        File(p.join(outside.path, 'secret.txt')).writeAsStringSync('secret');

        final project = _tempProject(
          pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/\n',
        );
        final dataDir = Directory(p.join(project.path, 'data'))..createSync();

        if (Platform.isWindows) {
          final junction = p.join(dataDir.path, 'linked');
          final result = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            junction,
            outside.path,
          ]);
          expect(result.exitCode, 0, reason: result.stderr.toString());
          addTearDown(() {
            Process.runSync('cmd', ['/c', 'rmdir', junction]);
          });
          expect(
            () => resolveProjectAssets(project.path),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                allOf(contains('data/'), contains('linked')),
              ),
            ),
          );

          // Also reject when the junction is an ancestor of a declared file.
          final direct = _tempProject(
            pubspec:
                'name: app\ndartbrew:\n  assets:\n    - linked/secret.txt\n',
          );
          final directJunc = p.join(direct.path, 'linked');
          final directResult = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            directJunc,
            outside.path,
          ]);
          expect(directResult.exitCode, 0);
          addTearDown(() {
            Process.runSync('cmd', ['/c', 'rmdir', directJunc]);
          });
          expect(
            () => resolveProjectAssets(direct.path),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                contains('linked/secret.txt'),
              ),
            ),
          );
        } else {
          Link(p.join(dataDir.path, 'linked')).createSync(outside.path);
          expect(
            () => resolveProjectAssets(project.path),
            throwsA(
              isA<FormatException>().having(
                (e) => e.message,
                'message',
                allOf(contains('data/'), contains('linked')),
              ),
            ),
          );
        }
      },
    );

    test(
      'rejects case-conflicting duplicate declarations on case-insensitive hosts',
      () {
        final project = _tempProject(
          pubspec:
              'name: app\n'
              'dartbrew:\n'
              '  assets:\n'
              '    - data/hello.txt\n'
              '    - Data/hello.txt\n',
        );
        File(p.join(project.path, 'data', 'hello.txt'))
          ..createSync(recursive: true)
          ..writeAsStringSync('hi');
        expect(
          () => resolveProjectAssets(project.path),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('conflicts in case'),
            ),
          ),
        );
      },
      skip: !(Platform.isWindows || Platform.isMacOS),
    );
  });

  group('encodeRomfs', () {
    test(
      'round-trips nested paths, binary data, zero-length file, empty dir, and UTF-16 names',
      () {
        final binary = Uint8List.fromList([for (var i = 0; i < 256; i++) i]);
        final image = encodeRomfs(
          RomfsAssetTree(
            directories: const ['data', 'data/empty', 'data/日本語'],
            files: {
              'data/hello.txt': Uint8List.fromList(
                utf8.encode('hello from romfs\n'),
              ),
              'data/zero.bin': Uint8List(0),
              'data/all_bytes.bin': binary,
              'data/日本語/café.txt': Uint8List.fromList(utf8.encode('utf16-ok')),
              'top.txt': Uint8List.fromList(utf8.encode('root-file')),
            },
          ),
        );

        final reader = _RomfsReader(image);
        expect(reader.headerSize, 0x28);
        expect(reader.dirHashOffset, 0x28);
        expect(reader.fileDataOffset % 4, 0);
        expect(image.length % 4, 0);

        expect(reader.findDir(''), 0);
        expect(reader.findDir('data'), isNotNull);
        expect(reader.findDir('data/empty'), isNotNull);
        expect(reader.findDir('data/日本語'), isNotNull);
        expect(reader.findDir('missing'), isNull);

        expect(
          utf8.decode(reader.readFile('data/hello.txt')!),
          'hello from romfs\n',
        );
        expect(reader.readFile('data/zero.bin'), isEmpty);
        expect(reader.readFile('data/all_bytes.bin'), orderedEquals(binary));
        expect(utf8.decode(reader.readFile('data/日本語/café.txt')!), 'utf16-ok');
        expect(utf8.decode(reader.readFile('top.txt')!), 'root-file');
        expect(reader.readFile('data/missing.txt'), isNull);

        final dataListing = reader.listDir('data');
        expect(dataListing.dirs.toSet(), {'empty', '日本語'});
        expect(dataListing.files.toSet(), {
          'all_bytes.bin',
          'hello.txt',
          'zero.bin',
        });
        final emptyListing = reader.listDir('data/empty');
        expect(emptyListing.dirs, isEmpty);
        expect(emptyListing.files, isEmpty);
      },
    );

    test(
      'produces identical bytes for equivalent trees built in different orders',
      () {
        final first = _tempProject(
          pubspec:
              'name: app\ndartbrew:\n  assets:\n    - data/\n    - extra.bin\n',
        );
        Directory(
          p.join(first.path, 'data', 'empty'),
        ).createSync(recursive: true);
        File(p.join(first.path, 'data', 'b.txt')).writeAsStringSync('B');
        File(p.join(first.path, 'data', 'a.txt')).writeAsStringSync('A');
        File(p.join(first.path, 'extra.bin')).writeAsBytesSync([1, 2, 3]);

        final second = _tempProject(
          pubspec:
              'name: app\ndartbrew:\n  assets:\n    - extra.bin\n    - data/b.txt\n    - data/\n',
        );
        File(p.join(second.path, 'extra.bin')).writeAsBytesSync([1, 2, 3]);
        Directory(
          p.join(second.path, 'data', 'empty'),
        ).createSync(recursive: true);
        File(p.join(second.path, 'data', 'a.txt')).writeAsStringSync('A');
        File(p.join(second.path, 'data', 'b.txt')).writeAsStringSync('B');

        final image1 = encodeRomfs(resolveProjectAssets(first.path)!);
        final image2 = encodeRomfs(resolveProjectAssets(second.path)!);
        expect(image1, orderedEquals(image2));
      },
    );

    test('handles an image with only empty directories and zero files', () {
      final image = encodeRomfs(
        RomfsAssetTree(directories: const ['empty_only'], files: const {}),
      );
      final reader = _RomfsReader(image);
      expect(reader.findDir('empty_only'), isNotNull);
      expect(reader.fileMetaSize, 0);
      expect(reader.fileHashSize, 12);
    });

    test('matches mkromfs3ds byte-for-byte on Windows', () {
      final mkromfs3ds = _findMkromfs3ds()!;
      final project = _tempProject(
        pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/\n',
      );
      final dataDir = Directory(p.join(project.path, 'data'))..createSync();
      Directory(p.join(dataDir.path, 'empty')).createSync();
      Directory(p.join(dataDir.path, 'sub')).createSync();
      File(p.join(dataDir.path, 'hello.txt')).writeAsStringSync('hello\n');
      File(p.join(dataDir.path, 'zero.bin')).writeAsBytesSync([]);
      File(
        p.join(dataDir.path, 'sub', 'binary.dat'),
      ).writeAsBytesSync([0, 1, 2, 255, 128]);
      File(
        p.join(dataDir.path, 'sub', 'café.txt'),
      ).writeAsStringSync('non-ascii');

      // Stage under a root matching the RomFS root (containing `data/`).
      final stage = testFolder('dartbrew-mkromfs-');
      final outFile = File(p.join(stage.path, 'expected.romfs'));
      // Remove pubspec.yaml from a copy so mkromfs3ds sees only `data/`.
      final treeDir = Directory(p.join(stage.path, 'tree'))..createSync();
      Directory(
        p.join(treeDir.path, 'data', 'empty'),
      ).createSync(recursive: true);
      Directory(
        p.join(treeDir.path, 'data', 'sub'),
      ).createSync(recursive: true);
      File(
        p.join(treeDir.path, 'data', 'hello.txt'),
      ).writeAsStringSync('hello\n');
      File(p.join(treeDir.path, 'data', 'zero.bin')).writeAsBytesSync([]);
      File(
        p.join(treeDir.path, 'data', 'sub', 'binary.dat'),
      ).writeAsBytesSync([0, 1, 2, 255, 128]);
      File(
        p.join(treeDir.path, 'data', 'sub', 'café.txt'),
      ).writeAsStringSync('non-ascii');

      final result = Process.runSync(mkromfs3ds.path, [
        treeDir.path,
        outFile.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());

      final expected = outFile.readAsBytesSync();
      final actual = encodeRomfs(resolveProjectAssets(project.path)!);
      expect(actual, orderedEquals(expected));
    }, skip: !Platform.isWindows || _findMkromfs3ds() == null);

    test('uses coprime hash table sizing and chains hash collisions cleanly '
        'for >= 19 directories and files', () {
      final directories = <String>[for (var d = 0; d < 20; d++) 'dir_$d']
        ..sort();
      final files = <String, Uint8List>{
        for (var i = 0; i < 25; i++)
          'dir_${i % 20}/file_$i.bin': Uint8List.fromList([i, i ^ 0xaa]),
      };
      // Add extra files so collision chaining is guaranteed across buckets.
      for (var i = 25; i < 45; i++) {
        files['dir_${i % 20}/extra_$i.dat'] = Uint8List.fromList([i]);
      }
      final sortedFiles = {
        for (final key in files.keys.toList()..sort()) key: files[key]!,
      };
      final image = encodeRomfs(
        RomfsAssetTree(directories: directories, files: sortedFiles),
      );
      final reader = _RomfsReader(image);

      // 21 dirs (20 + root): coprime >= 21 is 23.
      expect(reader.dirHashSize ~/ 4, 23);
      // 45 files: coprime >= 45 is 47.
      expect(reader.fileHashSize ~/ 4, 47);
      expect(
        reader.countFileHashChainSteps() + reader.countDirHashChainSteps(),
        greaterThan(0),
      );

      for (final dir in directories) {
        expect(reader.findDir(dir), isNotNull, reason: 'missing dir $dir');
      }
      for (final MapEntry(:key, :value) in sortedFiles.entries) {
        expect(reader.readFile(key), orderedEquals(value), reason: key);
      }
    });

    test('rejects cumulative asset size exceeding maxTotalBytes', () {
      final project = _tempProject(
        pubspec: 'name: app\ndartbrew:\n  assets:\n    - data/\n',
      );
      final data = Directory(p.join(project.path, 'data'))..createSync();
      File(p.join(data.path, 'a.bin')).writeAsBytesSync(List.filled(600, 1));
      File(p.join(data.path, 'b.bin')).writeAsBytesSync(List.filled(600, 2));
      expect(
        () => resolveProjectAssets(project.path, maxTotalBytes: 1024),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('maximum total size'),
          ),
        ),
      );
    });
  });
}

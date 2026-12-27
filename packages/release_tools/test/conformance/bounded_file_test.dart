import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:test/test.dart';

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('dartbrew-bounded-file-');
  });

  tearDown(() {
    if (temp.existsSync()) {
      temp.deleteSync(recursive: true);
    }
  });

  group('sha256RegularFileSync', () {
    test('hashes empty, small, exact-chunk, and multi-chunk files', () {
      final sizes = [0, 17, 65536, 150000];
      for (final size in sizes) {
        final bytes = Uint8List.fromList(
          List<int>.generate(size, (index) => (index * 37 + 11) & 0xff),
        );
        final file = File(p.join(temp.path, 'sample-$size.bin'))
          ..writeAsBytesSync(bytes);
        final expected = sha256.convert(bytes).toString();
        expect(
          sha256RegularFileSync(file, maxBytes: size),
          expected,
          reason: 'size=$size',
        );
      }
    });

    test('accepts empty file when maxBytes is 0', () {
      final file = File(p.join(temp.path, 'empty.bin'))
        ..writeAsBytesSync(const []);
      expect(
        sha256RegularFileSync(file, maxBytes: 0),
        sha256.convert(const []).toString(),
      );
    });

    test('rejects files exceeding maxBytes', () {
      final file = File(p.join(temp.path, 'too-big.bin'))
        ..writeAsBytesSync(Uint8List(65));
      expect(
        () => sha256RegularFileSync(file, maxBytes: 64),
        throwsFormatException,
      );
    });

    test('rejects negative maxBytes with RangeError', () {
      final file = File(p.join(temp.path, 'file.bin'))
        ..writeAsBytesSync(const [1]);
      expect(() => sha256RegularFileSync(file, maxBytes: -1), throwsRangeError);
    });

    test('rejects missing files and directories', () {
      final missing = File(p.join(temp.path, 'missing.bin'));
      expect(
        () => sha256RegularFileSync(missing),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        () => sha256RegularFileSync(File(temp.path)),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('rejects symbolic links', () {
      final target = File(p.join(temp.path, 'target.bin'))
        ..writeAsBytesSync(utf8.encode('hello'));
      final linkPath = p.join(temp.path, 'link.bin');
      try {
        Link(linkPath).createSync(target.path);
      } on FileSystemException catch (error) {
        if (Platform.isWindows && error.osError?.errorCode == 1314) {
          markTestSkipped(
            'Requires Windows Developer Mode or symlink privilege (error 1314).',
          );
          return;
        }
        rethrow;
      }
      expect(
        () => sha256RegularFileSync(File(linkPath)),
        throwsA(isA<FileSystemException>()),
      );
    });
  });

  group('UpstreamCase.verifiedSource', () {
    test('verifies sources larger than defaultMaxTextFileBytes', () {
      final sdk = Directory(p.join(temp.path, 'sdk'))..createSync();
      final sourceFile = File(p.join(sdk.path, 'tests', 'large_source.dart'))
        ..createSync(recursive: true);
      final bytes = Uint8List(defaultMaxTextFileBytes + 1);
      for (var i = 0; i < bytes.length; i += 4096) {
        bytes[i] = 0x41;
      }
      sourceFile.writeAsBytesSync(bytes);
      final digest = sha256.convert(bytes).toString();

      final valid = UpstreamCase({
        'id': 'language/large_source',
        'path': 'tests/large_source.dart',
        'sourceSha256': digest,
      });
      expect(
        valid.verifiedSource(sdk).path,
        sourceFile.resolveSymbolicLinksSync(),
      );

      final mismatched = UpstreamCase({
        'id': 'language/large_source',
        'path': 'tests/large_source.dart',
        'sourceSha256': '0' * 64,
      });
      expect(() => mismatched.verifiedSource(sdk), throwsFormatException);
    });
  });
}

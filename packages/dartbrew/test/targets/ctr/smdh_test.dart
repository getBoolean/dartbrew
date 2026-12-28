import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartbrew/src/targets/ctr/default_icon.dart';
import 'package:dartbrew/src/targets/ctr/smdh.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/test_folder.dart';

const _small = 0x2040, _large = 0x24c0;

String _project({String? pubspec}) {
  final root = testFolder('dartbrew-smdh-');
  if (pubspec != null) {
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  }
  return root.path;
}

/// The UTF-16LE string in the title struct [language] at [field] offset.
String _text(Uint8List smdh, int language, int field, int size) {
  final start = 8 + language * 0x200 + field;
  final units = ByteData.sublistView(smdh, start, start + size);
  final codes = [
    for (var i = 0; i < size; i += 2) units.getUint16(i, Endian.little),
  ];
  final end = codes.indexOf(0);
  return String.fromCharCodes(end < 0 ? codes : codes.sublist(0, end));
}

String _short(Uint8List smdh, [int language = 1]) =>
    _text(smdh, language, 0, 0x80);
String _long(Uint8List smdh, [int language = 1]) =>
    _text(smdh, language, 0x80, 0x100);
String _publisher(Uint8List smdh, [int language = 1]) =>
    _text(smdh, language, 0x180, 0x80);

Uint8List _smdh(String project, {StringSink? warnings}) =>
    projectSmdh(project, fallbackTitle: 'fallback', warnings: warnings);

void main() {
  test('covers AE6: pubspec name and description become the titles', () {
    final smdh = _smdh(
      _project(
        pubspec:
            'name: snake\ndescription: >-\n  Eat the apples and\n'
            '  avoid your tail.\n',
      ),
    );
    expect(smdh.length, 0x36c0);
    expect(ascii.decode(smdh.sublist(0, 4)), 'SMDH');
    for (var language = 0; language < 16; language++) {
      expect(_short(smdh, language), 'snake');
      expect(_long(smdh, language), 'Eat the apples and avoid your tail.');
    }
    expect(_publisher(smdh), '');
    // Region free and visible on the menu.
    final settings = ByteData.sublistView(smdh);
    expect(settings.getUint32(0x2018, Endian.little), 0x7fffffff);
    expect(settings.getUint32(0x2028, Endian.little) & 1, 1);
  });

  test('dartbrew overrides replace the pubspec values', () {
    final smdh = _smdh(
      _project(
        pubspec:
            'name: snake\ndescription: plain\ndartbrew:\n'
            '  title: Snake Deluxe\n  description: Better\n  author: Me\n',
      ),
    );
    expect(_short(smdh), 'Snake Deluxe');
    expect(_long(smdh), 'Better');
    expect(_publisher(smdh), 'Me');
  });

  test('without a pubspec the fallback title is used', () {
    expect(_short(_smdh(_project())), 'fallback');
  });

  test('over-long strings are truncated with a warning', () {
    final warnings = StringBuffer();
    final smdh = _smdh(
      _project(pubspec: 'name: snake\ndartbrew:\n  title: ${'t' * 100}\n'),
      warnings: warnings,
    );
    expect(_short(smdh), 't' * 63);
    expect(smdh.sublist(8 + 0x7e, 8 + 0x80), [0, 0]);
    expect(warnings.toString(), contains('title'));
    expect(warnings.toString(), contains('63'));
  });

  test('truncation does not split a surrogate pair', () {
    final warnings = StringBuffer();
    final title = '${'t' * 62}\u{1F40D}';
    final smdh = encodeSmdh(
      AppMetadata(title: title, description: '', author: '', icon: null),
      warnings: warnings,
    );
    expect(_short(smdh), 't' * 62);
    expect(warnings.toString(), isNotEmpty);
  });

  test('a 64x64 PNG icon is scaled into both tiled RGB565 icons', () {
    final project = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: art/icon.png\n',
    );
    final red = img.Image(width: 64, height: 64)
      ..clear(img.ColorRgb8(255, 0, 0));
    File(p.join(project, 'art/icon.png'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(img.encodePng(red));
    final smdh = _smdh(project);
    final small = ByteData.sublistView(smdh, _small, _large);
    final large = ByteData.sublistView(smdh, _large, 0x36c0);
    expect(small.lengthInBytes, 0x480);
    expect(large.lengthInBytes, 0x1200);
    for (final icon in [small, large]) {
      for (var i = 0; i < icon.lengthInBytes; i += 2) {
        expect(icon.getUint16(i, Endian.little), 0xf800);
      }
    }
  });

  test('icons are written in 8x8 tiles in Z-order', () {
    final image = img.Image(width: 48, height: 48);
    for (final pixel in image) {
      pixel
        ..r = pixel.x * 4
        ..g = pixel.y * 4
        ..b = 0;
    }
    final icon = ByteData.sublistView(encodeIcon(image, 48));
    int at(int index) => icon.getUint16(index * 2, Endian.little);
    int rgb565(int x, int y) => ((x * 4) >> 3) << 11 | ((y * 4) >> 2) << 5;
    expect(at(0), rgb565(0, 0));
    expect(at(1), rgb565(1, 0));
    expect(at(2), rgb565(0, 1));
    expect(at(3), rgb565(1, 1));
    expect(at(4), rgb565(2, 0));
    expect(at(8), rgb565(0, 2));
    expect(at(63), rgb565(7, 7));
    expect(at(64), rgb565(8, 0));
    expect(at(6 * 64), rgb565(0, 8));
  });

  test('a missing icon fails with an error naming the path', () {
    final project = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: missing.png\n',
    );
    expect(
      () => _smdh(project),
      throwsA(
        isA<FileSystemException>().having(
          (e) => e.path,
          'path',
          p.join(project, 'missing.png'),
        ),
      ),
    );
  });

  test('a file that is not a PNG fails with an error naming the path', () {
    final project = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: icon.png\n',
    );
    File(p.join(project, 'icon.png')).writeAsStringSync('not a png');
    expect(
      () => _smdh(project),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains(p.join(project, 'icon.png')),
        ),
      ),
    );
  });

  test('without an icon override the built-in default icon is used', () {
    final smdh = _smdh(_project(pubspec: 'name: snake\n'));
    final icon = defaultIcon();
    expect(smdh.sublist(_small, _large), encodeIcon(icon, 24));
    expect(smdh.sublist(_large, 0x36c0), encodeIcon(icon, 48));
    // Not a blank image.
    expect(smdh.sublist(_large, 0x36c0).toSet().length, greaterThan(2));
  });

  test('a dartbrew value that is not a map is rejected', () {
    expect(
      () => _smdh(_project(pubspec: 'name: snake\ndartbrew: yes\n')),
      throwsFormatException,
    );
  });

  test('an escaping or absolute icon path is rejected', () {
    for (final bad in ['../outside.png', '/etc/passwd', r'C:\icon.png']) {
      expect(
        () => _smdh(
          _project(
            pubspec: 'name: snake\ndartbrew:\n  icon: ${jsonEncode(bad)}\n',
          ),
        ),
        throwsFormatException,
      );
    }
  });

  test(
    'a PNG icon claiming excessive dimensions is rejected before decode',
    () {
      // Minimal valid PNG header (signature + IHDR with valid CRC32) declaring
      // 10000x10000 pixels, followed by IEND.
      final ihdr = <int>[
        0x49, 0x48, 0x44, 0x52, // "IHDR"
        0x00, 0x00, 0x27, 0x10, // width = 10000
        0x00, 0x00, 0x27, 0x10, // height = 10000
        0x08, 0x06, 0x00, 0x00, 0x00, // 8-bit RGBA
      ];
      var crc = 0xffffffff;
      for (final byte in ihdr) {
        crc ^= byte;
        for (var i = 0; i < 8; i++) {
          crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xedb88320 : crc >>> 1;
        }
      }
      crc ^= 0xffffffff;
      final header = Uint8List.fromList([
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, // PNG signature
        0x00, 0x00, 0x00, 0x0d, // IHDR length (13)
        ...ihdr,
        (crc >> 24) & 0xff,
        (crc >> 16) & 0xff,
        (crc >> 8) & 0xff,
        crc & 0xff,
        0x00, 0x00, 0x00, 0x00, // IEND length (0)
        0x49, 0x45, 0x4e, 0x44, // "IEND"
        0xae, 0x42, 0x60, 0x82, // IEND CRC
      ]);
      final project = _project(
        pubspec: 'name: snake\ndartbrew:\n  icon: bomb.png\n',
      );
      File(p.join(project, 'bomb.png')).writeAsBytesSync(header);
      expect(
        () => _smdh(project),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('exceed safe limits'),
          ),
        ),
      );
    },
  );

  test('rejects directory, trailing-slash, and oversized icon PNG paths', () {
    final project = _project(pubspec: 'name: snake\ndartbrew:\n  icon: art\n');
    Directory(p.join(project, 'art')).createSync();
    expect(
      () => _smdh(project),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('not a regular file'),
        ),
      ),
    );

    final trailingSlash = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: art/icon.png/\n',
    );
    File(p.join(trailingSlash, 'art', 'icon.png'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(
        img.encodePng(
          img.Image(width: 8, height: 8)..clear(img.ColorRgb8(255, 0, 0)),
        ),
      );
    expect(
      () => _smdh(trailingSlash),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('must name a file'),
        ),
      ),
    );

    final oversized = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: huge.png\n',
    );
    final hugeFile = File(p.join(oversized, 'huge.png'));
    final raf = hugeFile.openSync(mode: FileMode.write);
    try {
      raf.truncateSync(maxIconFileBytes + 1);
    } finally {
      raf.closeSync();
    }
    expect(
      () => _smdh(oversized),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('exceeds maximum size'),
        ),
      ),
    );
  });

  test('rejects a symlinked icon PNG', () {
    final outside = testFolder('dartbrew-smdh-outside-');
    final realIcon = File(p.join(outside.path, 'icon.png'))
      ..writeAsBytesSync(
        img.encodePng(
          img.Image(width: 8, height: 8)..clear(img.ColorRgb8(0, 255, 0)),
        ),
      );
    final project = _project(
      pubspec: 'name: snake\ndartbrew:\n  icon: icon.png\n',
    );
    final linkPath = p.join(project, 'icon.png');
    try {
      Link(linkPath).createSync(realIcon.path);
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      markTestSkipped('Host does not permit creating symbolic links.');
      return;
    }
    expect(() => _smdh(project), throwsA(isA<FormatException>()));
  });

  test('blends semi-transparent and transparent PNG pixels onto black', () {
    final image = img.Image(width: 24, height: 24, numChannels: 4);
    for (final pixel in image) {
      if (pixel.x == 0 && pixel.y == 0) {
        pixel
          ..r = 255
          ..g = 255
          ..b = 255
          ..a = 0;
      } else if (pixel.x == 1 && pixel.y == 0) {
        pixel
          ..r = 255
          ..g = 0
          ..b = 0
          ..a = 128;
      } else {
        pixel
          ..r = 0
          ..g = 255
          ..b = 0
          ..a = 255;
      }
    }
    final icon = ByteData.sublistView(encodeIcon(image, 24));
    // Morton index 0 is (0, 0) -> fully transparent -> black (0x0000).
    expect(icon.getUint16(0, Endian.little), 0x0000);
    // Morton index 1 is (1, 0) -> half-alpha red blended onto black.
    // (1.0 * (128 / 255) * 255).round() == 128; 128 >> 3 == 16; 16 << 11 == 0x8000.
    expect(icon.getUint16(2, Endian.little), 0x8000);
    // Morton index 2 is (0, 1) -> opaque green -> 0x07e0.
    expect(icon.getUint16(4, Endian.little), 0x07e0);
  });
}

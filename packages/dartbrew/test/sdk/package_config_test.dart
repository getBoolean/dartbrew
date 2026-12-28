import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/sdk/package_config.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

void _createDirectoryLink(String linkPath, String targetPath) {
  if (Platform.isWindows) {
    final res = Process.runSync('cmd', [
      '/c',
      'mklink',
      '/J',
      linkPath,
      targetPath,
    ]);
    expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
  } else {
    Link(linkPath).createSync(targetPath);
  }
  addTearDown(() {
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.link) {
      Link(linkPath).deleteSync();
    }
  });
}

void main() {
  test('resolves relative rootUri entries against configFile.parent.uri', () {
    final root = testFolder('dartbrew-pkgcfg-');
    final dep = Directory(p.join(root.path, 'dep'))..createSync();
    final app = Directory(p.join(root.path, 'app'))..createSync();
    final configFile =
        File(p.join(app.path, '.dart_tool', 'package_config.json'))
          ..createSync(recursive: true)
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {'name': 'app', 'rootUri': '../', 'packageUri': 'lib/'},
                {'name': 'dep', 'rootUri': '../../dep', 'packageUri': 'lib/'},
              ],
            }),
          );

    final config = PackageConfig.read(configFile);
    expect(config.find('app')?.rootPath, p.normalize(app.path));
    expect(config.find('dep')?.rootPath, p.normalize(dep.path));
    expect(config.find('missing'), isNull);
  });

  test('rejects missing file with FileSystemException', () {
    final root = testFolder('dartbrew-pkgcfg-missing-');
    final missing = File(p.join(root.path, 'package_config.json'));
    expect(
      () => PackageConfig.read(missing),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('rejects directory and symlink or junction config paths', () {
    final root = testFolder('dartbrew-pkgcfg-link-');
    final targetDir = Directory(p.join(root.path, 'target_dir'))..createSync();
    expect(
      () => PackageConfig.read(File(targetDir.path)),
      throwsA(isA<FormatException>()),
    );

    final linkPath = p.join(root.path, 'package_config.json');
    _createDirectoryLink(linkPath, targetDir.path);
    expect(
      () => PackageConfig.read(File(linkPath)),
      throwsA(isA<FormatException>()),
    );

    final realFile = File(p.join(root.path, 'real.json'))
      ..writeAsStringSync('{"configVersion":2,"packages":[]}');
    final fileLinkPath = p.join(root.path, 'file_link.json');
    var createdFileLink = false;
    try {
      Link(fileLinkPath).createSync(realFile.path);
      createdFileLink = true;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      // Unprivileged Windows without Developer Mode only permits junctions.
    }
    if (createdFileLink) {
      expect(
        () => PackageConfig.read(File(fileLinkPath)),
        throwsA(isA<FormatException>()),
      );
    }
  });

  test('rejects oversized config files beyond maxConfigBytes', () {
    final root = testFolder('dartbrew-pkgcfg-big-');
    final configFile = File(p.join(root.path, 'package_config.json'))
      ..writeAsBytesSync(List<int>.filled(maxConfigBytes + 1, 0x20));
    expect(
      () => PackageConfig.read(configFile),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('exceeds maximum size'),
        ),
      ),
    );
  });

  test('rejects malformed JSON', () {
    final root = testFolder('dartbrew-pkgcfg-json-');
    final configFile = File(p.join(root.path, 'package_config.json'))
      ..writeAsStringSync('{not valid json');
    expect(
      () => PackageConfig.read(configFile),
      throwsA(isA<FormatException>()),
    );
  });

  test('rejects NUL byte encoded as %00 in rootUri', () {
    final root = testFolder('dartbrew-pkgcfg-nul-');
    for (final badUri in ['../dep%00evil', 'file:///tmp/pkg%00evil']) {
      final configFile = File(p.join(root.path, 'package_config.json'))
        ..writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {'name': 'evil', 'rootUri': badUri, 'packageUri': 'lib/'},
            ],
          }),
        );
      expect(
        () => PackageConfig.read(configFile),
        throwsA(isA<FormatException>()),
        reason: 'badUri=$badUri',
      );
    }
  });

  test('honors allowEmptyObject flag for empty JSON object', () {
    final root = testFolder('dartbrew-pkgcfg-empty-');
    final configFile = File(p.join(root.path, 'package_config.json'))
      ..writeAsStringSync('{}');
    expect(
      PackageConfig.read(configFile, allowEmptyObject: true).packages,
      isEmpty,
    );
    expect(
      () => PackageConfig.read(configFile),
      throwsA(isA<FormatException>()),
    );
  });
}

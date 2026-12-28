import 'dart:io';
import 'dart:isolate';

import 'package:dartbrew/src/cache/native_directory.dart';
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
  test('exclusive directory creation preserves an existing owner', () {
    final parent = testFolder('dartbrew directory ');
    final path = p.join(parent.path, 'build');
    createDirectoryExclusively(path);
    final owner = File(p.join(path, 'owner'))..writeAsStringSync('keep');
    expect(
      () => createDirectoryExclusively(path),
      throwsA(isA<FileSystemException>()),
    );
    expect(Directory(path).listSync().map((e) => e.path), [owner.path]);
    expect(owner.readAsStringSync(), 'keep');
  });

  test('paths with dot segments reserve their normalized directory', () {
    final parent = testFolder('dartbrew directory dots ');
    Directory(p.join(parent.path, 'sub')).createSync();
    createDirectoryExclusively(p.join(parent.path, '.', 'sub', '..', 'build'));
    expect(Directory(p.join(parent.path, 'build')).existsSync(), isTrue);
    expect(
      () =>
          createDirectoryExclusively(p.join(parent.path, 'sub', '..', 'build')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('a relative output resolves against the working directory', () {
    final parent = testFolder('dartbrew directory rel ');
    final target = p.join(parent.path, 'build');
    final relativePath = p.relative(target, from: Directory.current.path);
    expect(p.isAbsolute(relativePath), isFalse);
    createDirectoryExclusively(relativePath);
    expect(Directory(target).existsSync(), isTrue);
  });

  test('rejects paths containing a NUL byte', () {
    final parent = testFolder('dartbrew directory nul ');
    expect(
      () => createDirectoryExclusively(p.join(parent.path, 'bad\u0000dir')),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('rejects a pre-existing regular file and preserves it', () {
    final parent = testFolder('dartbrew directory file ');
    final existing = File(p.join(parent.path, 'build'))
      ..writeAsStringSync('keep');
    expect(
      () => createDirectoryExclusively(existing.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(existing.readAsStringSync(), 'keep');
  });

  test('rejects a pre-existing symlink or junction', () {
    final parent = testFolder('dartbrew directory link ');
    final target = Directory(p.join(parent.path, 'target'))..createSync();
    final linkPath = p.join(parent.path, 'build');
    _createDirectoryLink(linkPath, target.path);
    expect(
      () => createDirectoryExclusively(linkPath),
      throwsA(isA<FileSystemException>()),
    );
    expect(target.listSync(), isEmpty);
  });

  test('rejects creation when the parent directory does not exist', () {
    final parent = testFolder('dartbrew directory missing ');
    final path = p.join(parent.path, 'nonexistent', 'build');
    expect(
      () => createDirectoryExclusively(path),
      throwsA(isA<FileSystemException>()),
    );
    expect(Directory(path).existsSync(), isFalse);
  });

  test('independent callers cannot both reserve the same directory', () async {
    final parent = testFolder('dartbrew directory race ');
    final path = p.join(parent.path, 'build');
    Future<bool> reserve() => Isolate.run(() {
      try {
        createDirectoryExclusively(path);
        return true;
      } on FileSystemException {
        return false;
      }
    });
    final results = await Future.wait([reserve(), reserve()]);
    expect(results.where((success) => success).length, 1);
    expect(Directory(path).existsSync(), isTrue);
  });
}

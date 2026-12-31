import 'dart:io';

import 'package:dartbrew/src/hot_reload/project_file_watcher.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

void main() {
  test('linuxMountFilesystemType resolves longest matching mount with escapes '
      'and stacked mounts', () {
    const mountInfo = '''
100 1 0:10 / / rw - overlay overlay rw
101 100 0:11 / /work rw - 9p B:\\134 rw
102 100 0:12 / /work/sub rw - ext4 /dev/sdb1 rw
103 100 0:13 / /mnt/my\\040drive rw - cifs //server/share rw
104 100 0:14 / /stacked rw - ext4 /dev/sdc1 rw
105 100 0:15 / /stacked rw - nfs4 server:/export rw
malformed line without separator
106 100 0:16 /short - ext4 /dev/sdd1 rw
''';

    expect(linuxMountFilesystemType('/tmp/app', mountInfo), 'overlay');
    expect(linuxMountFilesystemType('/work/out/app', mountInfo), '9p');
    expect(linuxMountFilesystemType('/work', mountInfo), '9p');
    expect(linuxMountFilesystemType('/work2/out', mountInfo), 'overlay');
    expect(linuxMountFilesystemType('/work/sub/pkg', mountInfo), 'ext4');
    expect(linuxMountFilesystemType('/mnt/my drive/proj', mountInfo), 'cifs');
    expect(linuxMountFilesystemType('/stacked/file.dart', mountInfo), 'nfs4');
    expect(linuxMountFilesystemType('relative/path', mountInfo), isNull);
  });

  test('classifies dart edits vs rebuild-required files and ignores generated '
      'directories', () async {
    final project = testFolder('watcher-');
    Directory(p.join(project.path, 'lib')).createSync(recursive: true);
    Directory(p.join(project.path, 'hook')).createSync(recursive: true);
    Directory(p.join(project.path, 'assets')).createSync(recursive: true);
    Directory(p.join(project.path, 'native')).createSync(recursive: true);
    Directory(p.join(project.path, '.dart_tool')).createSync(recursive: true);
    Directory(p.join(project.path, 'build')).createSync(recursive: true);
    Directory(p.join(project.path, '.git')).createSync(recursive: true);

    File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: sample
dartbrew:
  assets:
    - assets/
  native:
    sources:
      - native/helper.c
''');

    final watcher = ProjectFileWatcher(
      project.path,
      debounce: const Duration(milliseconds: 80),
    );
    addTearDown(watcher.dispose);
    await watcher.ready;

    final firstBatch = watcher.changes.first.timeout(
      const Duration(seconds: 5),
    );

    // Ignored paths must not trigger or enter the batch.
    File(
      p.join(project.path, '.dart_tool', 'cache.dart'),
    ).writeAsStringSync('x');
    File(p.join(project.path, 'build', 'out.dart')).writeAsStringSync('x');
    File(p.join(project.path, '.git', 'index.dart')).writeAsStringSync('x');

    // Reloadable Dart edit.
    File(
      p.join(project.path, 'lib', 'main.dart'),
    ).writeAsStringSync('void main() {}');
    // Rebuild-required edits (including hook/*.dart which must NOT go in dartFiles).
    File(
      p.join(project.path, 'hook', 'build.dart'),
    ).writeAsStringSync('void main() {}');
    File(p.join(project.path, 'assets', 'data.bin')).writeAsStringSync('abc');
    File(
      p.join(project.path, 'native', 'helper.c'),
    ).writeAsStringSync('int f(){return 1;}');
    File(p.join(project.path, 'pubspec.lock')).writeAsStringSync('# lock');

    final batch = await firstBatch;
    expect(batch.isEmpty, isFalse);
    expect(batch.dartFiles, ['lib/main.dart']);
    expect(
      batch.rebuildRequiredFiles,
      containsAll([
        'assets/data.bin',
        'hook/build.dart',
        'native/helper.c',
        'pubspec.lock',
      ]),
    );
    expect(
      batch.rebuildRequiredFiles.any((path) => path.startsWith('.dart_tool/')),
      isFalse,
    );
    expect(
      batch.rebuildRequiredFiles.any((path) => path.startsWith('build/')),
      isFalse,
    );
    expect(
      batch.rebuildRequiredFiles.any((path) => path.startsWith('.git/')),
      isFalse,
    );

    // Dispose is idempotent.
    await watcher.dispose();
    await watcher.dispose();
  });

  test('dartbrew.icon triggers rebuild-required notice', () async {
    final project = testFolder('watcher-icon-');
    Directory(p.join(project.path, 'assets')).createSync(recursive: true);
    File(p.join(project.path, 'pubspec.yaml')).writeAsStringSync('''
name: sample
dartbrew:
  icon: assets/icon.png
''');

    final watcher = ProjectFileWatcher(
      project.path,
      debounce: const Duration(milliseconds: 80),
    );
    addTearDown(watcher.dispose);
    await watcher.ready;

    final nextBatch = watcher.changes.first.timeout(const Duration(seconds: 5));
    File(
      p.join(project.path, 'assets', 'icon.png'),
    ).writeAsBytesSync([1, 2, 3]);

    final batch = await nextBatch;
    expect(batch.dartFiles, isEmpty);
    expect(batch.rebuildRequiredFiles, ['assets/icon.png']);
  });

  test('refreshRebuildPrefixes picks up newly declared pubspec asset '
      'directories', () async {
    final project = testFolder('watcher-refresh-');
    Directory(p.join(project.path, 'extra')).createSync(recursive: true);
    final pubspec = File(p.join(project.path, 'pubspec.yaml'))
      ..writeAsStringSync('''
name: sample
dartbrew:
  assets:
    - assets/
''');

    final watcher = ProjectFileWatcher(
      project.path,
      debounce: const Duration(milliseconds: 80),
    );
    addTearDown(watcher.dispose);
    await watcher.ready;

    pubspec.writeAsStringSync('''
name: sample
dartbrew:
  assets:
    - assets/
    - extra/
''');
    watcher.refreshRebuildPrefixes();

    final nextBatch = watcher.changes.first.timeout(const Duration(seconds: 5));
    File(p.join(project.path, 'extra', 'data.bin')).writeAsBytesSync([9, 8]);

    final batch = await nextBatch;
    expect(batch.rebuildRequiredFiles, contains('extra/data.bin'));
  });
}

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/sdk_manifest.dart' show ctrChannelPackageFiles;
import 'package:dartbrew/src/commands/create.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

class Created {
  final int? code;
  final Directory root;
  final FakeSdk sdk;
  final List<String?> workingDirectories;
  Created(this.code, this.root, this.sdk, this.workingDirectories);
  File file(String relative) => File(p.join(root.path, relative));
}

Future<Created> create(
  List<String> args, {
  String name = 'snake',
  Map<String, String> assets = const {},
  void Function(Directory)? prepare,
}) async {
  final sdk = fakeSdk(tools: {'dart': 0}, assets: assets);
  final parent = testFolder('dartbrew-create-test-');
  final root = Directory(p.join(parent.path, name));
  if (prepare != null) {
    root.createSync();
    prepare(root);
  }
  final directories = <String?>[];
  final runner = CommandRunner<int>('dartbrew', 'test')
    ..addCommand(
      createCommand(
        sdkDir: () => sdk.root.path,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) {
              directories.add(workingDirectory);
              return startStub(exe, args);
            },
      ),
    );
  final code = await runner.run(['create', ...args, root.path]);
  return Created(code, root, sdk, directories);
}

void main() {
  test('writes the project files with the directory name as package', () async {
    final r = await create(['--no-pub']);
    expect(r.code, 0);
    for (final path in [
      'pubspec.yaml',
      'data/greeting.txt',
      'bin/main.dart',
      'lib/snake.dart',
      'test/snake_test.dart',
      'analysis_options.yaml',
      'README.md',
      '.gitignore',
    ]) {
      expect(r.file(path).existsSync(), isTrue, reason: path);
    }
    final pubspec = r.file('pubspec.yaml').readAsStringSync();
    expect(pubspec, contains('name: snake\n'));
    expect(pubspec, contains('title: snake\n'));
    expect(pubspec, contains('# icon: assets/icon.png'));
    expect(pubspec, contains('assets:\n    - data/\n'));
    expect(
      r.file('data/greeting.txt').readAsStringSync(),
      'Hello from snake\n',
    );
    final readme = r.file('README.md').readAsStringSync();
    for (final word in [
      'dartbrew compile',
      'dartbrew run',
      'dartbrew test',
      'dartbrew devices',
      'dart test',
      'press Y',
    ]) {
      expect(readme, contains(word));
    }
    expect(readme, isNot(contains('3DS')));
  });

  for (final name in ['Snake', '1snake', 'my-app', 'class', 'a b']) {
    test('invalid name "$name" exits 64 without writing', () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final parent = testFolder('dartbrew-create-');
      final target = p.join(parent.path, name);
      final runner = CommandRunner<int>('dartbrew', 'test')
        ..addCommand(createCommand(sdkDir: () => sdk.root.path));
      await expectLater(
        runner.run(['create', target]),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            contains('not a valid package name'),
          ),
        ),
      );
      expect(Directory(target).existsSync(), isFalse);
      expect(sdk.calls('dart'), isEmpty);
    });
  }

  test('a non-empty directory fails untouched unless --force', () async {
    final kept = <String>[];
    await expectLater(
      create(
        ['--no-pub'],
        prepare: (d) {
          File(p.join(d.path, 'keep.txt')).writeAsStringSync('x');
          kept.add(d.path);
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(Directory(kept.single).listSync().map((e) => p.basename(e.path)), [
      'keep.txt',
    ]);
    final r = await create(
      ['--no-pub', '--force'],
      prepare: (d) {
        File(p.join(d.path, 'keep.txt')).writeAsStringSync('x');
        File(p.join(d.path, 'pubspec.yaml')).writeAsStringSync('old');
      },
    );
    expect(r.code, 0);
    expect(r.file('keep.txt').existsSync(), isTrue);
    expect(r.file('pubspec.yaml').readAsStringSync(), contains('name: snake'));
  });

  test('an empty existing directory is accepted', () async {
    final r = await create(['--no-pub'], prepare: (_) {});
    expect(r.code, 0);
  });

  test('--no-pub does not start dart', () async {
    final r = await create(['--no-pub']);
    expect(r.sdk.calls('dart'), isEmpty);
  });

  test('pub get runs once in the new directory', () async {
    final r = await create([]);
    expect(r.code, 0);
    expect(r.sdk.calls('dart'), [
      ['pub', 'get'],
    ]);
    expect(r.workingDirectories, [r.root.path]);
  });

  test('pub get non-zero exit code is propagated', () async {
    final sdk = fakeSdk(tools: {'dart': 7});
    final parent = testFolder('dartbrew-create-fail-');
    final root = Directory(p.join(parent.path, 'snake'));
    final runner = CommandRunner<int>('dartbrew', 'test')
      ..addCommand(
        createCommand(
          sdkDir: () => sdk.root.path,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) => startStub(exe, args),
        ),
      );
    final code = await runner.run(['create', root.path]);
    expect(code, 7);
    expect(sdk.calls('dart'), [
      ['pub', 'get'],
    ]);
  });

  test(
    '-t console and --offline forward cleanly; unknown template fails',
    () async {
      final r = await create(['-t', 'console', '--offline']);
      expect(r.code, 0);
      expect(r.sdk.calls('dart'), [
        ['pub', 'get', '--offline'],
      ]);
      await expectLater(
        create(['-t', 'server-shelf', '--no-pub']),
        throwsA(isA<UsageException>()),
      );
    },
  );

  test(
    'channel template is self-contained and preserves its package sources',
    () async {
      final assets = {
        for (final relative in ctrChannelPackageFiles)
          'packages/dartbrew_channels/$relative': 'sealed $relative',
      };
      final r = await create(['-t', 'channel', '--offline'], assets: assets);
      expect(r.code, 0);
      expect(r.sdk.calls('dart'), [
        ['pub', 'get', '--offline'],
      ]);
      final pubspec = r.file('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('path: vendor/dartbrew_channels'));
      expect(pubspec, contains('native/echo.c'));
      expect(pubspec, isNot(contains(r.sdk.root.path)));
      for (final relative in ctrChannelPackageFiles) {
        expect(
          r.file('vendor/dartbrew_channels/$relative').readAsStringSync(),
          'sealed $relative',
        );
      }
      expect(
        r.file('native/echo.c').readAsStringSync(),
        contains('dartbrew_channel_reply('),
      );
      expect(
        r.file('lib/snake.dart').readAsStringSync(),
        contains('BasicMessageChannel'),
      );
    },
  );

  test(
    'channel template rejects a damaged hook before creating files',
    () async {
      final assets = {
        for (final relative in ctrChannelPackageFiles)
          'packages/dartbrew_channels/$relative': 'sealed $relative',
      };
      final sdk = fakeSdk(tools: {'dart': 0}, assets: assets);
      File(
        p.join(sdk.root.path, 'packages/dartbrew_channels/hook/build.dart'),
      ).writeAsStringSync('changed');
      final destination = Directory(p.join(sdk.root.path, 'example'));
      final runner = CommandRunner<int>('dartbrew', 'test')
        ..addCommand(createCommand(sdkDir: () => sdk.root.path));
      await expectLater(
        runner.run(['create', '-t', 'channel', '--no-pub', destination.path]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('hook/build.dart'),
          ),
        ),
      );
      expect(destination.existsSync(), isFalse);
    },
  );

  test(
    'channel template rejects package names that conflict with its dependencies',
    () async {
      for (final name in ['test', 'dartbrew_channels']) {
        await expectLater(
          create(['-t', 'channel', '--no-pub'], name: name),
          throwsA(isA<UsageException>()),
        );
      }
    },
  );

  test('--force refuses symlinked directory or template target', () async {
    final outside = testFolder('dartbrew-outside-');
    final secret = File(p.join(outside.path, 'secret.txt'))
      ..writeAsStringSync('keep');
    await expectLater(
      create(
        ['--no-pub', '--force'],
        prepare: (d) {
          final target = p.join(d.path, 'bin');
          if (Platform.isWindows) {
            final res = Process.runSync('cmd', [
              '/c',
              'mklink',
              '/J',
              target,
              outside.path,
            ]);
            expect(res.exitCode, 0, reason: '${res.stderr}');
          } else {
            Link(target).createSync(outside.path);
          }
          addTearDown(() {
            if (FileSystemEntity.typeSync(target, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(target).deleteSync();
            }
          });
        },
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(secret.readAsStringSync(), 'keep');
    expect(File(p.join(outside.path, 'main.dart')).existsSync(), isFalse);
  });

  test(
    'refuses regular file and symlink/junction as target directory',
    () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final parent = testFolder('dartbrew-create-targets-');
      final fileTarget = File(p.join(parent.path, 'snake'))
        ..writeAsStringSync('keep');
      final runner = CommandRunner<int>('dartbrew', 'test')
        ..addCommand(createCommand(sdkDir: () => sdk.root.path));
      for (final args in [
        ['create', '--no-pub', fileTarget.path],
        ['create', '--no-pub', '--force', fileTarget.path],
      ]) {
        await expectLater(
          runner.run(args),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('not a directory'),
            ),
          ),
        );
      }
      expect(fileTarget.readAsStringSync(), 'keep');

      final outside = Directory(p.join(parent.path, 'outside'))..createSync();
      final linkTarget = p.join(parent.path, 'lizard');
      if (Platform.isWindows) {
        final res = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkTarget,
          outside.path,
        ]);
        expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
      } else {
        Link(linkTarget).createSync(outside.path);
      }
      addTearDown(() {
        if (FileSystemEntity.typeSync(linkTarget, followLinks: false) ==
            FileSystemEntityType.link) {
          Link(linkTarget).deleteSync();
        }
      });
      for (final args in [
        ['create', '--no-pub', linkTarget],
        ['create', '--no-pub', '--force', linkTarget],
      ]) {
        await expectLater(
          runner.run(args),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.message,
              'message',
              contains('symbolic link directory'),
            ),
          ),
        );
      }
      expect(outside.listSync(), isEmpty);
    },
  );

  test('--force refuses symlinked .dart_tool before running pub get', () async {
    final outside = testFolder('dartbrew-create-tool-outside-');
    final sdk = fakeSdk(tools: {'dart': 0});
    final parent = testFolder('dartbrew-create-tool-');
    final root = Directory(p.join(parent.path, 'snake'))..createSync();
    final dartTool = p.join(root.path, '.dart_tool');
    if (Platform.isWindows) {
      final res = Process.runSync('cmd', [
        '/c',
        'mklink',
        '/J',
        dartTool,
        outside.path,
      ]);
      expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
    } else {
      Link(dartTool).createSync(outside.path);
    }
    addTearDown(() {
      if (FileSystemEntity.typeSync(dartTool, followLinks: false) ==
          FileSystemEntityType.link) {
        Link(dartTool).deleteSync();
      }
    });
    final runner = CommandRunner<int>('dartbrew', 'test')
      ..addCommand(createCommand(sdkDir: () => sdk.root.path));
    await expectLater(
      runner.run(['create', '--force', root.path]),
      throwsA(isA<FileSystemException>()),
    );
    expect(sdk.calls('dart'), isEmpty);
  });

  test(
    'the generated test imports only package:test and the library',
    () async {
      final r = await create(['--no-pub']);
      final imports = RegExp(
        r"^import '([^']+)';",
        multiLine: true,
      ).allMatches(r.file('test/snake_test.dart').readAsStringSync());
      expect(
        [for (final m in imports) m[1]],
        ['package:test/test.dart', 'package:snake/snake.dart'],
      );
    },
  );

  test(
    'works when created inside a parent directory containing spaces',
    () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final parent = testFolder('dartbrew create spaces ');
      final root = Directory(p.join(parent.path, 'hello_app'));
      final runner = CommandRunner<int>('dartbrew', 'test')
        ..addCommand(createCommand(sdkDir: () => sdk.root.path));
      final code = await runner.run(['create', '--no-pub', root.path]);
      expect(code, 0);
      expect(
        File(p.join(root.path, 'data', 'greeting.txt')).readAsStringSync(),
        'Hello from hello_app\n',
      );
    },
  );

  test(
    'a generated project analyzes and tests with the host SDK',
    () async {
      final r = await create(['--no-pub']);
      Future<void> dart(List<String> args) async {
        final result = await Process.run(
          Platform.resolvedExecutable,
          args,
          workingDirectory: r.root.path,
        );
        expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
      }

      await dart(['pub', 'get']);
      await dart(['analyze']);
      await dart(['test']);
      await dart(['run', 'bin/main.dart']);
    },
    skip: Platform.environment['DARTBREW_CREATE_INTEGRATION'] == '1'
        ? false
        : 'set DARTBREW_CREATE_INTEGRATION=1 to run',
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

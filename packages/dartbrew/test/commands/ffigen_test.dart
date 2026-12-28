import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/ffigen.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/targets/ctr/project_pubspec.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_sdk.dart';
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

Future<int?> _runFfigen(
  FakeSdk sdk,
  String project,
  List<String> args, {
  Map<String, String>? environment,
  ProcessStarter start = startBuildStub,
}) async {
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      ffigenCommand(start: start, environment: environment ?? sdk.environment),
    );
  return runner.run([
    'ffigen',
    '--sdk',
    sdk.root.path,
    '--project-directory',
    project,
    ...args,
  ]);
}

String _project({String pubspec = 'name: app\n'}) {
  final root = testFolder('dartbrew-ffigen-');
  File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  return root.path;
}

List<File> _tempConfigs(String dir) => Directory(dir)
    .listSync(followLinks: false)
    .whereType<File>()
    .where((f) => p.basename(f.path).startsWith('.dartbrew_ffigen_'))
    .toList();

final class _ExitProcess implements Process {
  @override
  final Future<int> exitCode;
  _ExitProcess(int code) : exitCode = Future.value(code);
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}

void main() {
  test('--config rejects missing file with FileSystemException', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final llvm = testFolder('dartbrew-llvm-');
    await expectLater(
      _runFfigen(sdk, project, [
        '--llvm-path',
        llvm.path,
        '--config',
        p.join(project, 'missing.yaml'),
      ]),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('--config rejects directory and symlink or junction', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final llvm = testFolder('dartbrew-llvm-');
    final dirConfig = Directory(p.join(project, 'dir.yaml'))..createSync();
    await expectLater(
      _runFfigen(sdk, project, [
        '--llvm-path',
        llvm.path,
        '--config',
        dirConfig.path,
      ]),
      throwsA(isA<FormatException>()),
    );

    final linkConfig = p.join(project, 'link.yaml');
    _createDirectoryLink(linkConfig, dirConfig.path);
    await expectLater(
      _runFfigen(sdk, project, [
        '--llvm-path',
        llvm.path,
        '--config',
        linkConfig,
      ]),
      throwsA(isA<FormatException>()),
    );

    final realConfig = File(p.join(project, 'real.yaml'))
      ..writeAsStringSync('name: Native\n');
    final fileLink = p.join(project, 'file_link.yaml');
    var createdFileLink = false;
    try {
      Link(fileLink).createSync(realConfig.path);
      createdFileLink = true;
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      // Unprivileged Windows without Developer Mode only permits junctions.
    }
    if (createdFileLink) {
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          fileLink,
        ]),
        throwsA(isA<FormatException>()),
      );
    }
  });

  test(
    '--config rejects oversized file, YAML bomb, and non-map YAML',
    () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final llvm = testFolder('dartbrew-llvm-');

      final oversized = File(p.join(project, 'big.yaml'))
        ..writeAsStringSync('a' * (maxPubspecBytes + 1));
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          oversized.path,
        ]),
        throwsA(isA<FormatException>()),
      );

      final bomb = File(p.join(project, 'bomb.yaml'))
        ..writeAsStringSync('${'[' * 130}${']' * 130}\n');
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          bomb.path,
        ]),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('flow collection count'),
          ),
        ),
      );

      final anchorBomb = File(p.join(project, 'anchor.yaml'))
        ..writeAsStringSync('a: &a [1, 2]\nb: *a\n');
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          anchorBomb.path,
        ]),
        throwsA(isA<FormatException>()),
      );

      final nonMap = File(p.join(project, 'list.yaml'))
        ..writeAsStringSync('- item\n');
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          nonMap.path,
        ]),
        throwsA(isA<FormatException>()),
      );
    },
  );

  test(
    'default pubspec.yaml rejects missing or non-map ffigen section',
    () async {
      final sdk = ctrBuildSdk();
      final llvm = testFolder('dartbrew-llvm-');

      final missing = _project(pubspec: 'name: app\n');
      await expectLater(
        _runFfigen(sdk, missing, ['--llvm-path', llvm.path]),
        throwsA(isA<UsageException>()),
      );

      final nonMap = _project(pubspec: 'name: app\nffigen: true\n');
      await expectLater(
        _runFfigen(sdk, nonMap, ['--llvm-path', llvm.path]),
        throwsA(isA<UsageException>()),
      );
    },
  );

  test('rejects invalid compiler-opts type with FormatException', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final llvm = testFolder('dartbrew-llvm-');
    for (final content in [
      'name: Native\ncompiler-opts: 42\n',
      'name: Native\ncompiler-opts:\n  flag: true\n',
    ]) {
      final config = File(p.join(project, 'bad_opts.yaml'))
        ..writeAsStringSync(content);
      await expectLater(
        _runFfigen(sdk, project, [
          '--llvm-path',
          llvm.path,
          '--config',
          config.path,
        ]),
        throwsA(isA<FormatException>()),
        reason: content,
      );
    }
    expect(_tempConfigs(project), isEmpty);
  });

  test(
    'discovers LLVM with explicit, LLVM_PATH precedence, and LIBCLANG_PATH fallback',
    () {
      final llvmDir = testFolder('dartbrew-llvm-primary-');
      final fallbackDir = testFolder('dartbrew-llvm-fallback-');
      final missingDir = p.join(llvmDir.path, 'does-not-exist');

      expect(
        () => discoverLlvmPath(explicit: missingDir),
        throwsA(
          isA<DartbrewException>().having((e) => e.exitCode, 'exitCode', 78),
        ),
      );
      expect(
        discoverLlvmPath(
          environment: {
            'LLVM_PATH': llvmDir.path,
            'LIBCLANG_PATH': fallbackDir.path,
          },
        ),
        p.normalize(p.absolute(llvmDir.path)),
      );
      expect(
        discoverLlvmPath(
          environment: {
            'LLVM_PATH': missingDir,
            'LIBCLANG_PATH': fallbackDir.path,
          },
        ),
        p.normalize(p.absolute(fallbackDir.path)),
      );
      expect(
        discoverLlvmPath(environment: {'LIBCLANG_PATH': fallbackDir.path}),
        p.normalize(p.absolute(fallbackDir.path)),
      );
    },
  );

  test(
    'mergeFfigenConfig quotes embedded quotes, backslashes, spaces, and empty options',
    () {
      final merged = mergeFfigenConfig(
        baseConfig: const {
          'name': 'Native',
          'compiler-opts': ['-DUSER=1'],
        },
        ctrCompilerOpts: const [
          '-march=armv6k',
          '-I/path with spaces',
          '',
          '-DFOO="bar"',
          r'-Itrail\',
          r'-Itrail dir\',
          r'-DBAZ=\"quoted\"',
        ],
      );
      expect(merged['compiler-opts'], [
        '-march=armv6k',
        '"-I/path with spaces"',
        '""',
        r'"-DFOO=\"bar\""',
        r'-Itrail\',
        r'"-Itrail dir\\"',
        r'"-DBAZ=\\\"quoted\\\""',
        '-DUSER=1',
      ]);
    },
  );

  test(
    'cleans up temporary config on non-zero exit and start throw, and writes merged config',
    () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final llvm = testFolder('dartbrew-llvm-');
      final fallback = testFolder('dartbrew-llvm-fb-');
      final config = File(
        p.join(project, 'ffigen.yaml'),
      )..writeAsStringSync('name: Native\ncompiler-opts:\n  - -DUSER_FLAG=1\n');
      final env = {
        ...sdk.environment,
        'LLVM_PATH': llvm.path,
        'LIBCLANG_PATH': fallback.path,
      };

      Map<String, Object?>? capturedConfig;
      Future<Process> captureAndExit(
        int code,
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Map<String, String>? environment,
        ProcessStartMode mode = ProcessStartMode.normal,
      }) async {
        if (arguments.length >= 4 &&
            arguments[0] == 'run' &&
            arguments[1] == 'ffigen' &&
            arguments[2] == '--config') {
          capturedConfig =
              jsonDecode(File(arguments[3]).readAsStringSync())
                  as Map<String, Object?>;
          return _ExitProcess(code);
        }
        return startBuildStub(
          executable,
          arguments,
          workingDirectory: workingDirectory,
          environment: environment,
          mode: mode,
        );
      }

      final exitCode = await _runFfigen(
        sdk,
        project,
        ['--config', config.path],
        environment: env,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) => captureAndExit(
              7,
              exe,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
            ),
      );
      expect(exitCode, 7);
      expect(_tempConfigs(project), isEmpty);
      expect(capturedConfig, isNotNull);
      expect(capturedConfig!['llvm-path'], [
        p.normalize(p.absolute(llvm.path)),
      ]);
      final compilerOpts = (capturedConfig!['compiler-opts']! as List<Object?>)
          .cast<String>();
      expect(compilerOpts.last, '-DUSER_FLAG=1');
      expect(compilerOpts.length, greaterThan(1));

      await expectLater(
        _runFfigen(
          sdk,
          project,
          ['--config', config.path],
          environment: env,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                if (args.isNotEmpty && args.first == 'run') {
                  throw const ProcessException('dart', [
                    'run',
                    'ffigen',
                  ], 'boom');
                }
                return startBuildStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                );
              },
        ),
        throwsA(isA<ProcessException>()),
      );
      expect(_tempConfigs(project), isEmpty);
    },
  );
}

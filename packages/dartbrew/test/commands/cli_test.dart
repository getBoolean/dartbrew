// Each test starts the CLI from source in fresh VMs, which can exceed the
// default 30 s under a fully loaded parallel run.
@Timeout(Duration(minutes: 3))
library;

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/target_option.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';
import '../support/ctr_build_stubs.dart';

final hostCli = File('bin/dartbrew.dart').absolute.path;
Future<ProcessResult> invoke(
  List<String> args, {
  List<String> vm = const [],
  Map<String, String>? environment,
  bool includeParentEnvironment = true,
}) => Process.run(
  Platform.resolvedExecutable,
  [...vm, hostCli, ...args],
  environment: environment,
  includeParentEnvironment: includeParentEnvironment,
);

Map<String, String> _isolatedDoctorEnv(FakeSdk sdk) => {
  ...sdk.environment,
  'PATH': '',
};

class _TargetProbe extends Command<int> {
  @override
  String get name => 'probe';
  @override
  String get description => 'Reports the selected target.';
  _TargetProbe() {
    addTargetOption(argParser);
  }
  @override
  int run() => argResults!.option('target') == 'ctr' ? 0 : 1;
}

void main() {
  test('help lists the owned and passthrough commands', () async {
    final help = await invoke(['--help']);
    expect(help.exitCode, 0);
    expect(help.stdout, contains('Usage: dartbrew <command> [arguments]'));
    for (final command in [
      'create',
      'compile',
      'run',
      'test',
      'devices',
      'devtools',
      'ffigen',
      'doctor',
      'pub',
      'analyze',
      'format',
      'fix',
      'doc',
      'info',
    ]) {
      expect(help.stdout, contains(command));
    }
    expect(help.stdout, isNot(contains('  install')));
    expect(help.stdout, isNot(contains('3DS')));
    expect(help.stdout, contains('--version'));
    expect(help.stdout, contains('--sdk'));
    expect(help.stderr, isEmpty);
    final doctorHelp = await invoke(['help', 'doctor']);
    expect(doctorHelp.exitCode, 0);
    expect(doctorHelp.stdout, isNot(contains('3DS')));
    final compileExeHelp = await invoke(['help', 'compile', 'exe']);
    expect(compileExeHelp.exitCode, 0);
    expect(compileExeHelp.stdout, contains('dartbrew compile [exe|kernel]'));
    final devtoolsHelp = await invoke(['help', 'devtools']);
    expect(devtoolsHelp.exitCode, 0);
    expect(devtoolsHelp.stdout, contains('dartbrew devtools'));
    expect(devtoolsHelp.stdout, isNot(contains('3DS')));
  });

  test('root --sdk works before subcommands', () async {
    final sdk = ctrBuildSdk();
    final result = await invoke(
      ['--sdk', sdk.root.path, 'doctor'],
      environment: _isolatedDoctorEnv(sdk),
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(result.stdout, contains('Verified native SDK for '));
  });

  test('--version prints development without a define', () async {
    final result = await invoke(['--version']);
    expect(result.exitCode, 0);
    expect(result.stdout, 'development\n');
  });

  test('--version prints the injected version', () async {
    final result = await invoke(
      ['--version'],
      vm: ['-DDARTBREW_VERSION=9.8.7-test'],
    );
    expect(result.exitCode, 0);
    expect(result.stdout, '9.8.7-test\n');
  });

  test('an unknown command exits 64 with usage on stderr', () async {
    final result = await invoke(['frobnicate']);
    expect(result.exitCode, 64);
    expect(result.stdout, isEmpty);
    expect(
      result.stderr,
      contains('Could not find a command named "frobnicate".'),
    );
    expect(result.stderr, contains('Usage: dartbrew <command> [arguments]'));
  });

  for (final invalid in ['300.1.1.1', '::1', 'my-console']) {
    test('run -d $invalid exits 64 with usage on stderr', () async {
      final result = await invoke(['run', '-d', invalid]);
      expect(result.exitCode, 64);
      expect(
        result.stderr,
        contains(
          '-d must be "console", "azahar" or a console\'s IPv4 address.',
        ),
      );
      expect(result.stderr, contains('Usage: dartbrew run'));
    });
  }

  test('doctor verifies a sealed SDK', () async {
    final sdk = ctrBuildSdk();
    final result = await invoke(
      ['doctor', '--sdk', sdk.root.path],
      environment: _isolatedDoctorEnv(sdk),
      includeParentEnvironment: false,
    );
    expect(result.stderr, isEmpty);
    expect(result.exitCode, 0);
    expect(result.stdout, contains('Verified native SDK for '));
    expect(
      result.stdout,
      contains('Qualified: devkitARM r68-1, libctru 2.7.0-1.'),
    );
  });

  test('doctor names a modified file', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    File(p.join(sdk.root.path, 'tools', 'dart.dart')).writeAsStringSync('x');
    final result = await invoke(
      ['doctor', '--sdk', sdk.root.path],
      environment: _isolatedDoctorEnv(sdk),
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 65);
    expect(result.stdout, isEmpty);
    expect(result.stderr, contains('SDK asset hash mismatch: tools/dart.dart'));
  });

  test('doctor rejects extra positional arguments with exit 64', () async {
    final sdk = ctrBuildSdk();
    final result = await invoke(
      ['doctor', '--sdk', sdk.root.path, 'extra'],
      environment: _isolatedDoctorEnv(sdk),
      includeParentEnvironment: false,
    );
    expect(result.exitCode, 64);
    expect(result.stderr, contains('doctor takes no arguments.'));
  });

  group('runCli exit-code mapping', () {
    test('direct .dart invocation rewrites to dartbrew run', () async {
      final result = await invoke(['missing_entry.dart']);
      expect(result.exitCode, 64);
      expect(result.stdout, isEmpty);
      expect(result.stderr, isNot(contains('Could not find a command')));
      expect(
        result.stderr,
        isNot(contains('is not supported. Use "dartbrew run')),
      );
      expect(result.stderr, contains('No entrypoint at missing_entry.dart.'));

      final sdk = ctrBuildSdk();
      final withLeadingAndTrailing = await invoke(
        ['--sdk', sdk.root.path, 'missing_entry.dart', '--app-flag', 'val'],
        environment: _isolatedDoctorEnv(sdk),
        includeParentEnvironment: false,
      );
      expect(withLeadingAndTrailing.exitCode, 64);
      expect(withLeadingAndTrailing.stdout, isEmpty);
      expect(
        withLeadingAndTrailing.stderr,
        isNot(contains('Could not find a command')),
      );
      expect(
        withLeadingAndTrailing.stderr,
        contains('No entrypoint at missing_entry.dart.'),
      );
    });

    test('FileSystemException exits 78', () async {
      final sdk = ctrBuildSdk();
      final missing = p.join(sdk.root.path, 'does-not-exist');
      final result = await invoke(
        ['doctor', '--sdk', missing],
        environment: _isolatedDoctorEnv(sdk),
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 78);
      expect(result.stderr, isNotEmpty);
    });

    test('DartbrewException exits with its own code', () async {
      final sdk = ctrBuildSdk();
      final missingDevkit = p.join(sdk.root.path, 'no-devkitpro');
      final result = await invoke(
        ['doctor', '--sdk', sdk.root.path],
        environment: {
          ..._isolatedDoctorEnv(sdk),
          'DEVKITPRO': missingDevkit,
          'DEVKITARM': '',
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 78);
      expect(result.stderr, contains('DEVKITARM'));
    });

    test('ProcessException with positive errorCode preserves it', () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final result = await invoke(
        ['--sdk', sdk.root.path, 'info'],
        environment: _isolatedDoctorEnv(sdk),
        includeParentEnvironment: false,
      );
      final expectedCode = Platform.isWindows ? 193 : 13;
      expect(result.exitCode, expectedCode, reason: '${result.stderr}');
      expect(result.stderr, isNot(contains('Invalid SDK asset path')));
      expect(result.stderr, isNotEmpty);
    });
  });

  group('--target', () {
    CommandRunner<int> runner() =>
        CommandRunner<int>('dartbrew', '')..addCommand(_TargetProbe());

    test('defaults to ctr', () async {
      expect(await runner().run(['probe']), 0);
    });

    test('accepts ctr', () async {
      expect(await runner().run(['probe', '--target', 'ctr']), 0);
    });

    test('rejects an unknown target and lists ctr', () async {
      await expectLater(
        runner().run(['probe', '--target', 'ntr']),
        throwsA(
          isA<UsageException>()
              .having(
                (e) => e.message,
                'message',
                contains('"ntr" is not an allowed value'),
              )
              .having((e) => e.usage, 'usage', contains('[ctr] (default)')),
        ),
      );
    });
  });
}

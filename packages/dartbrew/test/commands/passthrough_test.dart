import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/passthrough.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/fake_sdk.dart';

CommandRunner<int> runnerFor(FakeSdk sdk, [ProcessStarter? start]) {
  final runner = CommandRunner<int>('dartbrew', 'test');
  for (final command
      in start == null
          ? passthroughCommands(sdkDir: () => sdk.root.path)
          : passthroughCommands(sdkDir: () => sdk.root.path, start: start)) {
    runner.addCommand(command);
  }
  return runner;
}

class Run {
  final int? code;
  final FakeSdk sdk;
  final List<ProcessStartMode> modes;
  Run(this.code, this.sdk, this.modes);
}

Future<Run> run(
  List<String> args, {
  int exitCode = 0,
  bool modify = false,
}) async {
  final sdk = fakeSdk(tools: {'dart': exitCode});
  if (modify) {
    File(
      p.join(sdk.root.path, 'tools', 'dart.dart'),
    ).writeAsStringSync('// tampered\n', mode: FileMode.append);
  }
  final modes = <ProcessStartMode>[];
  final runner = runnerFor(sdk, (
    exe,
    args, {
    workingDirectory,
    environment,
    mode = ProcessStartMode.normal,
  }) {
    modes.add(mode);
    return startStub(exe, args);
  });
  final code = await runner.run(forwardHelpArguments(args));
  return Run(code, sdk, modes);
}

void main() {
  test('format forwards exact arguments and returns exit code 1', () async {
    final r = await run([
      'format',
      '--set-exit-if-changed',
      'lib',
    ], exitCode: 1);
    expect(r.code, 1);
    expect(r.sdk.calls('dart'), [
      ['format', '--set-exit-if-changed', 'lib'],
    ]);
    expect(r.modes, [ProcessStartMode.inheritStdio]);
  });

  test('pub get --offline passes through and returns 0', () async {
    final r = await run(['pub', 'get', '--offline']);
    expect(r.code, 0);
    expect(r.sdk.calls('dart'), [
      ['pub', 'get', '--offline'],
    ]);
  });

  test('analyze is no longer in passthroughNames', () {
    expect(passthroughNames, isNot(contains('analyze')));
    expect(forwardHelpArguments(['help', 'analyze']), ['help', 'analyze']);
  });

  test(
    '--help and help <command> [subcommand] are forwarded to the host dart',
    () async {
      for (final (args, expected) in [
        (['format', '--help'], ['format', '--help']),
        (['help', 'format'], ['format', '--help']),
        (['help', 'pub', 'add'], ['pub', 'add', '--help']),
        (['--sdk', '/ignored', 'help', 'pub', 'get'], ['pub', 'get', '--help']),
        (['--sdk=/ignored', 'help', 'pub', 'get'], ['pub', 'get', '--help']),
      ]) {
        final normalized = forwardHelpArguments(args);
        if (args.first == '--sdk') {
          expect(normalized, ['--sdk', '/ignored', ...expected]);
        } else if (args.first.startsWith('--sdk=')) {
          expect(normalized, ['--sdk=/ignored', ...expected]);
        } else {
          final r = await run(args);
          expect(r.sdk.calls('dart'), [expected]);
        }
      }
      expect(forwardHelpArguments(['help', 'compile', 'exe']), [
        'help',
        'compile',
      ]);
      expect(forwardHelpArguments(['--sdk', '/x', 'help', 'compile', 'exe']), [
        '--sdk',
        '/x',
        'help',
        'compile',
      ]);
    },
  );

  test('flags, -- and short options are not interpreted', () async {
    final r = await run(['fix', '--apply', '-x', '--', 'a']);
    expect(r.sdk.calls('dart'), [
      ['fix', '--apply', '-x', '--', 'a'],
    ]);
  });

  for (final name in unsupportedNames) {
    test('$name exits 64 as a usage error without starting dart', () async {
      final sdk = fakeSdk(tools: {'dart': 0});
      final runner = runnerFor(sdk);
      await expectLater(
        runner.run([name, '--anything']),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('not supported for the CTR target'),
              isNot(contains('3DS')),
            ),
          ),
        ),
      );
      expect(sdk.calls('dart'), isEmpty);
    });
  }

  test('direct .dart invocations rewrite to dartbrew run preserving flags and '
      'trailing args', () {
    expect(rewriteDirectFileInvocation(['hello.dart']), ['run', 'hello.dart']);
    expect(rewriteDirectFileInvocation(['hello.dart', '--foo', 'bar']), [
      'run',
      'hello.dart',
      '--foo',
      'bar',
    ]);
    expect(rewriteDirectFileInvocation(['--sdk', '/x', 'hello.dart', 'arg1']), [
      '--sdk',
      '/x',
      'run',
      'hello.dart',
      'arg1',
    ]);
    expect(rewriteDirectFileInvocation(['--sdk=/x', 'hello.dart', '-v']), [
      '--sdk=/x',
      'run',
      'hello.dart',
      '-v',
    ]);
    expect(rewriteDirectFileInvocation(['format', 'hello.dart']), [
      'format',
      'hello.dart',
    ]);
    expect(rewriteDirectFileInvocation(['help', 'devtools']), [
      'help',
      'devtools',
    ]);
    expect(rewriteDirectFileInvocation(['--version']), ['--version']);
    expect(rewriteDirectFileInvocation(['frobnicate']), ['frobnicate']);
    expect(rewriteDirectFileInvocation([]), isEmpty);
    expect(rewriteDirectFileInvocation(['--sdk', '/x']), ['--sdk', '/x']);
  });

  test('devtools is no longer in unsupportedNames', () {
    expect(unsupportedNames, isNot(contains('devtools')));
  });

  test('quick verification lets a modified host-dart file pass', () async {
    final r = await run(['info'], modify: true);
    expect(r.code, 0);
    expect(r.sdk.calls('dart'), [
      ['info'],
    ]);
  });

  test('root --sdk overrides default SDK directory for passthrough', () async {
    final sdk = fakeSdk(tools: {'dart': 0});
    final runner = CommandRunner<int>('dartbrew', 'test');
    addSdkOption(runner.argParser);
    for (final command in passthroughCommands(
      sdkDir: () => throw StateError('default sdkDir should not be called'),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) => startStub(exe, args),
    )) {
      runner.addCommand(command);
    }
    final code = await runner.run(['--sdk', sdk.root.path, 'pub', 'get']);
    expect(code, 0);
    expect(sdk.calls('dart'), [
      ['pub', 'get'],
    ]);
    final equalsCode = await runner.run([
      '--sdk=${sdk.root.path}',
      'pub',
      'deps',
    ]);
    expect(equalsCode, 0);
    expect(sdk.calls('dart').last, ['pub', 'deps']);
  });

  test('without an injected SDK directory, the SDK next to the running '
      'executable is loaded', () async {
    // The test runner's directory holds no sdk.json, so a correct default
    // fails while loading the SDK instead of while choosing its directory.
    final runner = CommandRunner<int>('dartbrew', 'test');
    passthroughCommands().forEach(runner.addCommand);
    final expected = p.join(
      Directory(
        p.dirname(Platform.resolvedExecutable),
      ).resolveSymbolicLinksSync(),
      'sdk.json',
    );
    await expectLater(
      runner.run(['info']),
      throwsA(
        isA<FileSystemException>().having(
          (e) => p.normalize(e.path ?? ''),
          'path',
          p.normalize(expected),
        ),
      ),
    );
  });
}

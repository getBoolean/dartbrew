import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/kernel_comparison.dart';
import 'package:test/test.dart';

void main() {
  const error = 'case.dart:1:2: Error: Invalid argument.';
  test('compilation requires clean completion and a new kernel', () {
    const ok = (
      code: 0,
      timedOut: false,
      truncated: false,
      stdout: '',
      stderr: '',
      output: '',
    );
    expect(kernelOutcome(ok, hasKernel: true)['outcome'], 'compiled');
    expect(kernelOutcome(ok, hasKernel: false)['outcome'], 'compiler-failure');
    expect(
      kernelOutcome((
        code: 0,
        timedOut: false,
        truncated: false,
        stdout: error,
        stderr: '',
        output: error,
      ), hasKernel: true)['outcome'],
      'compiler-failure',
    );
    expect(
      kernelOutcome((
        code: 0,
        timedOut: true,
        truncated: false,
        stdout: '',
        stderr: '',
        output: '',
      ), hasKernel: true)['outcome'],
      'timeout',
    );
    expect(
      kernelOutcome((
        code: 0,
        timedOut: false,
        truncated: true,
        stdout: '',
        stderr: '',
        output: '',
      ), hasKernel: true)['outcome'],
      'compiler-failure',
    );
  });

  test('a diagnostic, a compiler crash and a timeout remain distinct', () {
    final rejected = kernelOutcome((
      code: 254,
      timedOut: false,
      truncated: false,
      stdout: '',
      stderr: error,
      output: error,
    ), hasKernel: false);
    expect(rejected, {
      'outcome': 'rejected',
      'exitCode': 254,
      'diagnostic': error,
    });
    for (final failed in [
      (
        code: 255,
        timedOut: false,
        truncated: false,
        stdout: '',
        stderr: error,
        output: error,
      ),
      (
        code: 254,
        timedOut: false,
        truncated: false,
        stdout: '',
        stderr: 'Unhandled exception',
        output: 'Unhandled exception',
      ),
    ]) {
      expect(
        kernelOutcome(failed, hasKernel: false)['outcome'],
        'compiler-failure',
      );
    }
    expect(
      kernelOutcome((
        code: 254,
        timedOut: true,
        truncated: false,
        stdout: '',
        stderr: error,
        output: error,
      ), hasKernel: false)['outcome'],
      'timeout',
    );
  });

  test(
    'the CLI refuses a different reference SDK before compilation',
    () async {
      final dir = await Directory.systemTemp.createTemp('kernel reference ');
      addTearDown(() => dir.delete(recursive: true));
      await File(p.join(dir.path, 'revision')).writeAsString('other\n');
      final target = File(p.join(dir.path, 'comparison.json.gz'));
      final result = await Process.run(Platform.resolvedExecutable, [
        'bin/compare_kernels.dart',
        '--reference-sdk',
        dir.path,
        '--mode',
        'jit',
        '--output',
        target.path,
        '--dart-sdk',
        dir.path,
        '--platform',
        'unused',
        '--kernel',
        'unused',
        '--inventory',
        'unused',
        '--status-file',
        'unused',
      ]);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('Expected reference SDK'));
      expect(target.existsSync(), isFalse);
    },
  );
}

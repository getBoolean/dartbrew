import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/kernel_comparison.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:test/test.dart';

import '../support/test_folder.dart';

Future<File> _compileFakeCompiler(
  Directory dir,
  String name,
  String source,
) async {
  final src = File(p.join(dir.path, '$name.dart'))..writeAsStringSync(source);
  final exe = File(
    p.join(dir.path, '$name${Platform.isWindows ? '.exe' : ''}'),
  );
  final res = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    src.path,
    '-o',
    exe.path,
  ]);
  expect(res.exitCode, 0, reason: '${res.stdout}${res.stderr}');
  return exe;
}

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
      final dir = testFolder('kernel reference ');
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

  test(
    'compareKernels bisects batches when CTR or stock fails and deletes stale '
    '.dill between invocations',
    () async {
      final root = testFolder('compare-kernels-');
      final sdkDir = Directory(p.join(root.path, 'sdk'))..createSync();
      File(p.join(sdkDir.path, '.dart_tool', 'package_config.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{"configVersion":2,"packages":[]}');
      final platform = File(p.join(root.path, 'platform.dill'))
        ..writeAsStringSync('platform');
      final refPlatform = File(p.join(root.path, 'ref_platform.dill'))
        ..writeAsStringSync('ref-platform');
      final refCompiler = File(p.join(root.path, 'ref_compiler.dart'))
        ..writeAsStringSync('// ref');

      // Fake compiler writes output only on valid inputs, fails on bad_ctr
      // (CTR) and bad_stock (stock), and exits 0 without output on no_output.
      final compilerStub = await _compileFakeCompiler(root, 'fake_kernel', r'''
import 'dart:io';

void main(List<String> args) {
  final isStock = args.isNotEmpty && args.first.endsWith('ref_compiler.dart');
  final outputArg = args.firstWhere((a) => a.startsWith('--output='));
  final outputPath = outputArg.substring('--output='.length);
  final sourcePath = args.last;
  final source = File(sourcePath).readAsStringSync();
  final failMarker = isStock ? 'bad_stock.dart' : 'bad_ctr.dart';
  if (source.contains(failMarker)) {
    stderr.writeln('$sourcePath:1:1: Error: intentional failure.');
    exit(254);
  }
  if (source.contains('no_output.dart') && !isStock) {
    // Exit 0 without writing output; stale .dill deletion must make this fail.
    exit(0);
  }
  File(outputPath).writeAsStringSync('dill');
}
''');

      TestCase makeCase(String id, String relPath) => TestCase(
        id: id,
        suite: 'corelib',
        relativePath: relPath,
        absolutePath: p.join(sdkDir.path, relPath),
        disposition: TestDisposition.runnable,
      );

      final programs = [
        makeCase('corelib/ok_a', 'ok_a.dart'),
        makeCase('corelib/bad_ctr', 'bad_ctr.dart'),
        makeCase('corelib/no_output', 'no_output.dart'),
        makeCase('corelib/bad_stock', 'bad_stock.dart'),
      ];
      final progress = <int>[];
      final rows = await compareKernels(
        programs: programs,
        mode: ConformanceMode.aot,
        sdk: sdkDir,
        kernel: compilerStub,
        platform: platform,
        referenceRuntime: compilerStub,
        referenceCompiler: refCompiler,
        referencePlatform: refPlatform,
        onProgress: progress.add,
      );
      expect(progress, hasLength(4));
      final byId = {for (final r in rows) r['id']! as String: r};
      expect((byId['corelib/ok_a']!['ctr']! as Map)['outcome'], 'compiled');
      expect((byId['corelib/ok_a']!['stock']! as Map)['outcome'], 'compiled');
      expect((byId['corelib/bad_ctr']!['ctr']! as Map)['outcome'], 'rejected');
      expect(
        (byId['corelib/bad_ctr']!['stock']! as Map)['outcome'],
        'compiled',
      );
      expect(
        (byId['corelib/no_output']!['ctr']! as Map)['outcome'],
        'compiler-failure',
      );
      expect(
        (byId['corelib/no_output']!['stock']! as Map)['outcome'],
        'compiled',
      );
      expect(
        (byId['corelib/bad_stock']!['ctr']! as Map)['outcome'],
        'compiled',
      );
      expect(
        (byId['corelib/bad_stock']!['stock']! as Map)['outcome'],
        'rejected',
      );
    },
  );

  test(
    'check_il CLI validates required options and rejects mismatched inventory',
    () async {
      final help = await Process.run(Platform.resolvedExecutable, [
        'bin/check_il.dart',
        '--help',
      ]);
      expect(help.exitCode, 0);

      final missing = await Process.run(Platform.resolvedExecutable, [
        'bin/check_il.dart',
        '--inventory',
        'inventory.json',
      ]);
      expect(missing.exitCode, 64);

      final dir = testFolder('check-il-bad-inv-');
      final inv = File(p.join(dir.path, 'inventory.json'))
        ..writeAsStringSync('{}');
      final bad = await Process.run(Platform.resolvedExecutable, [
        'bin/check_il.dart',
        '--inventory',
        inv.path,
        '--dart-sdk',
        dir.path,
        '--kernel',
        p.join(dir.path, 'kernel'),
        '--snapshot',
        p.join(dir.path, 'snapshot'),
        '--platform',
        p.join(dir.path, 'platform.dill'),
        '--output',
        p.join(dir.path, 'out.json.gz'),
      ]);
      expect(bad.exitCode, isNot(0));
      expect(bad.stderr, contains('Unexpected aot upstream inventory digest'));
    },
  );
}

import 'dart:io';

import 'package:dartbrew/src/targets/ctr/project_pubspec.dart'
    show maxPubspecBytes;
import 'package:dartbrew/src/targets/ctr/test_entrypoint.dart';
import 'package:dartbrew/src/test_runner/reporter.dart';
import 'package:dartbrew/src/test_runner/selection.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/test_folder.dart';

String _tempProject() {
  final root = testFolder('dartbrew-entry-');
  return root.resolveSymbolicLinksSync();
}

void _write(String project, String path, String contents) =>
    File(p.join(project, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);

/// The resolved `test` version the generated entrypoint is checked against.
const _testVersion = '1.33.0';

const _noCache =
    'package:test $_testVersion is not in the pub cache; run '
    '"dart pub cache add test --version $_testVersion" to enable this test.';

void main() {
  test('refuses to write through a symlinked .dart_tool directory', () {
    final project = _tempProject();
    final outside = _tempProject();
    final dartTool = p.join(project, '.dart_tool');
    if (Platform.isWindows) {
      final result = Process.runSync('cmd', [
        '/c',
        'mklink',
        '/J',
        dartTool,
        outside,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } else {
      Link(dartTool).createSync(outside);
    }
    expect(
      () => writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'a_test.dart')],
      ),
      throwsA(isA<FileSystemException>()),
    );
    expect(
      File(
        p.join(outside, 'dartbrew', 'test', 'dartbrew_test.dart'),
      ).existsSync(),
      isFalse,
    );
  });

  test('two files are imported under unique prefixes, filters are baked in '
      'and dart:io is not used', () {
    final project = _tempProject();
    final entry = writeTestEntrypoint(
      project: project,
      testFiles: [
        p.join(project, 'test', 'a_test.dart'),
        p.join(project, 'test', 'nested', 'b_test.dart'),
      ],
      config: const TestEntrypointConfig(
        names: ['parse'],
        plainNames: [r'a $b'],
        firstId: 3,
      ),
    );

    expect(
      entry.path,
      p.join(project, '.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
    );
    final source = entry.readAsStringSync();
    expect(source, contains("import \"../../../test/a_test.dart\" as t0;"));
    expect(
      source,
      contains("import \"../../../test/nested/b_test.dart\" as t1;"),
    );
    expect(source, contains('"test/nested/b_test.dart",'));
    expect(source, contains('RegExp("parse"),'));
    expect(source, contains(r'"a \$b",'));
    expect(source, contains('int _nextId = 3;'));
    expect(source, isNot(contains('dart:io')));
  });

  test('resolvedTestApiVersion reads pubspec.lock, then package_config', () {
    final project = _tempProject();
    expect(resolvedTestApiVersion(project), isNull);
    _write(project, '.dart_tool/package_config.json', '''
{"configVersion": 2, "packages": [
  {"name": "test_api", "rootUri": "file:///cache/hosted/pub.dev/test_api-0.7.14", "packageUri": "lib/"}
]}''');
    expect(resolvedTestApiVersion(project), '0.7.14');
    _write(project, 'pubspec.lock', '''
packages:
  test:
    dependency: "direct dev"
    description:
      name: test
    source: hosted
    version: "1.40.0"
  test_api:
    dependency: transitive
    description:
      name: test_api
      url: "https://pub.dev"
    source: hosted
    version: "0.8.1"
''');
    expect(resolvedTestApiVersion(project), '0.8.1');
    expect(isTestedTestApi('0.8.1'), isFalse);
    expect(isTestedTestApi('0.7.15'), isTrue);
    expect(isTestedTestApi('0.70.0'), isFalse);
  });

  test('resolvedTestApiVersion ignores oversized pubspec.lock', () {
    final project = _tempProject();
    _write(project, '.dart_tool/package_config.json', '''
{"configVersion": 2, "packages": [
  {"name": "test_api", "rootUri": "file:///cache/hosted/pub.dev/test_api-0.7.14", "packageUri": "lib/"}
]}''');
    final lock = File(p.join(project, 'pubspec.lock'));
    final raf = lock.openSync(mode: FileMode.write);
    try {
      raf.truncateSync(maxPubspecBytes + 1);
    } finally {
      raf.closeSync();
    }
    expect(resolvedTestApiVersion(project), '0.7.14');
  });

  test('resolvedTestApiVersion ignores symlinked pubspec.lock', () {
    final project = _tempProject();
    final outside = _tempProject();
    final realLock = File(p.join(outside, 'pubspec.lock'))
      ..writeAsStringSync('''
packages:
  test_api:
    dependency: transitive
    source: hosted
    version: "0.9.9"
''');
    _write(project, '.dart_tool/package_config.json', '''
{"configVersion": 2, "packages": [
  {"name": "test_api", "rootUri": "file:///cache/hosted/pub.dev/test_api-0.7.14", "packageUri": "lib/"}
]}''');
    final linkPath = p.join(project, 'pubspec.lock');
    try {
      Link(linkPath).createSync(realLock.path);
    } on FileSystemException catch (error) {
      if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
      markTestSkipped('Host does not permit creating symbolic links.');
      return;
    }
    expect(resolvedTestApiVersion(project), '0.7.14');
  });

  test('testEntrypointSource rejects more than maxTestEntrypointSuites', () {
    final imports = List.generate(
      maxTestEntrypointSuites + 1,
      (i) => 't_$i.dart',
    );
    expect(
      () => testEntrypointSource(imports: imports, paths: imports),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          'message',
          contains('$maxTestEntrypointSuites'),
        ),
      ),
    );
  });

  group('against a project resolving test $_testVersion', () {
    late String project;
    final dart = Platform.resolvedExecutable;

    setUpAll(() async {
      final root = testFolder('dartbrew-entry-');
      project = root.resolveSymbolicLinksSync();
      _write(project, 'pubspec.yaml', '''
name: sample
environment:
  sdk: '>=3.0.0 <4.0.0'
dev_dependencies:
  test: $_testVersion
''');
      _write(project, 'test/parse_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('parse', () {
    test('an int', () => expect(int.parse('7'), 7));
    test('fails', () {
      print('about to fail');
      expect(int.parse('7'), 8);
    });
  });
  test('skipped', () {}, skip: 'not today');
}
''');
      _write(project, 'test/other_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('adds', () async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    expect(1 + 1, 2);
  });
  test('hybrid', () => spawnHybridUri('hybrid.dart'));
}
''');
      final get = await Process.run(dart, [
        'pub',
        'get',
        '--offline',
      ], workingDirectory: project);
      if (get.exitCode != 0) {
        markTestSkipped('$_noCache\n${get.stderr}');
        project = '';
      }
    });

    List<String> files() => [
      p.join(project, 'test', 'other_test.dart'),
      p.join(project, 'test', 'parse_test.dart'),
    ];

    /// Runs the entrypoint on the host VM and renders its output.
    Future<({int code, String report})> runOnHost() async {
      final run = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
      ], workingDirectory: project);
      expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(2);
      session.addOutput(run.stdout as String);
      expect(session.deviceDone, isTrue);
      return (code: session.finish(), report: out.toString());
    }

    test('the generated entrypoint passes dart analyze', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      final entry = writeTestEntrypoint(project: project, testFiles: files());
      final analyze = await Process.run(dart, [
        'analyze',
        '--fatal-infos',
        entry.path,
      ], workingDirectory: project);
      expect(
        analyze.exitCode,
        0,
        reason: '${analyze.stdout}\n${analyze.stderr}',
      );
      expect(resolvedTestApiVersion(project), '0.7.15');
    });

    test('run on the host, it reports every test as events', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      writeTestEntrypoint(project: project, testFiles: files());
      final r = await runOnHost();
      printOnFailure(r.report);

      expect(r.code, 1);
      expect(r.report, contains('test/other_test.dart: adds'));
      expect(
        r.report,
        contains(
          'test/other_test.dart: hybrid [E]\n'
          '  hybrid tests (spawnHybridUri and spawnHybridCode) is not '
          'supported on CTR.',
        ),
      );
      expect(r.report, contains('about to fail\n'));
      expect(r.report, contains('test/parse_test.dart: parse fails [E]'));
      expect(r.report, contains('Expected: <8>'));
      expect(r.report, endsWith('+2 ~1 -2: Some tests failed.\n'));
    });

    test('--name parse bakes the filter in: only matching tests run', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      writeTestEntrypoint(
        project: project,
        testFiles: files(),
        config: const TestEntrypointConfig(
          names: ['parse'],
          plainNames: ['an int'],
        ),
      );
      final r = await runOnHost();

      expect(r.code, 0, reason: r.report);
      expect(r.report, contains('test/parse_test.dart: parse an int'));
      expect(r.report, isNot(contains('adds')));
      expect(r.report, isNot(contains('fails')));
      expect(r.report, endsWith('+1: All tests passed!\n'));
    });

    test('tags, fail-fast (with tearDownAll), run-skipped, timeout, seed, '
        'and per-suite filters execute and analyze cleanly', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      _write(project, 'test/parity_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('lifecycle', () {
    tearDownAll(() {
      print('TEARDOWN_ALL_RAN');
    });
    test('first fails', () {
      expect(1, 2);
    }, tags: ['fast', 'fail']);
    test('second skipped on fail-fast', () {
      print('SECOND_SHOULD_NOT_RUN');
    }, tags: ['fast']);
  });
  test('unit pass', () {
    expect(2 + 2, 4);
  }, tags: ['unit']);
  test('slow unit', () async {
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }, tags: ['unit', 'slow']);
  test('was skipped', () {
    print('SKIPPED_TEST_EXECUTED');
  }, skip: 'skipped by default', tags: ['skipped_tag']);
}
''');
      final parityFile = p.join(project, 'test', 'parity_test.dart');

      // 1. Tags & exclude-tags: select unit && !slow.
      final entry1 = writeTestEntrypoint(
        project: project,
        testFiles: [parityFile],
        config: const TestEntrypointConfig(
          tags: ['unit'],
          excludeTags: ['slow'],
        ),
      );
      final analyze1 = await Process.run(dart, [
        'analyze',
        '--fatal-infos',
        entry1.path,
      ], workingDirectory: project);
      expect(
        analyze1.exitCode,
        0,
        reason: '${analyze1.stdout}\n${analyze1.stderr}',
      );
      final r1 = await runOnHost();
      expect(r1.code, 0, reason: r1.report);
      expect(r1.report, contains('unit pass'));
      expect(r1.report, isNot(contains('slow unit')));

      // 2. --fail-fast stops after first failure and STILL runs tearDownAll.
      writeTestEntrypoint(
        project: project,
        testFiles: [parityFile],
        config: const TestEntrypointConfig(tags: ['fast'], failFast: true),
      );
      final r2 = await runOnHost();
      expect(r2.code, 1, reason: r2.report);
      expect(r2.report, contains('TEARDOWN_ALL_RAN'));
      expect(r2.report, isNot(contains('SECOND_SHOULD_NOT_RUN')));

      // 3. --run-skipped executes skipped tests.
      writeTestEntrypoint(
        project: project,
        testFiles: [parityFile],
        config: const TestEntrypointConfig(
          tags: ['skipped_tag'],
          runSkipped: true,
        ),
      );
      final r3 = await runOnHost();
      expect(r3.code, 0, reason: r3.report);
      expect(r3.report, contains('SKIPPED_TEST_EXECUTED'));
      expect(r3.report, endsWith('+1: All tests passed!\n'));

      // 4. --timeout 50ms times out slow unit; --no-chain-stack-traces analyzes cleanly.
      final entry4 = writeTestEntrypoint(
        project: project,
        testFiles: [parityFile],
        config: const TestEntrypointConfig(
          tags: ['slow'],
          timeout: '50ms',
          chainStackTraces: false,
          randomizeOrderingSeed: 42,
        ),
      );
      final analyze4 = await Process.run(dart, [
        'analyze',
        '--fatal-infos',
        entry4.path,
      ], workingDirectory: project);
      expect(
        analyze4.exitCode,
        0,
        reason: '${analyze4.stdout}\n${analyze4.stderr}',
      );
      final r4 = await runOnHost();
      expect(r4.code, 1, reason: r4.report);
      expect(r4.report, contains('Test timed out'));

      // 5. Per-suite ?full-name= filter selects exact test.
      final entry5 = writeTestEntrypoint(
        project: project,
        testFiles: [parityFile],
        config: const TestEntrypointConfig(
          suiteFilters: [TestSuiteFilter(fullName: 'unit pass')],
        ),
      );
      final analyze5 = await Process.run(dart, [
        'analyze',
        '--fatal-infos',
        entry5.path,
      ], workingDirectory: project);
      expect(
        analyze5.exitCode,
        0,
        reason: '${analyze5.stdout}\n${analyze5.stderr}',
      );
      final r5 = await runOnHost();
      expect(r5.code, 0, reason: r5.report);
      expect(r5.report, contains('unit pass'));
      expect(r5.report, endsWith('+1: All tests passed!\n'));
    });

    test('handles setUpAll failure, main(args), synchronous throw in main(), '
        'and skipped groups', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);

      // 1. setUpAll failure skips group body and tearDownAll.
      _write(project, 'test/setup_fail_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('broken', () {
    setUpAll(() {
      throw StateError('setup boom');
    });
    tearDownAll(() {
      print('TEARDOWN_MUST_NOT_RUN');
    });
    test('body skipped', () {
      print('BODY_MUST_NOT_RUN');
    });
  });
}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'setup_fail_test.dart')],
      );
      final setupFail = await runOnHost();
      expect(setupFail.code, 1, reason: setupFail.report);
      expect(setupFail.report, contains('setup boom'));
      expect(setupFail.report, isNot(contains('BODY_MUST_NOT_RUN')));
      expect(setupFail.report, isNot(contains('TEARDOWN_MUST_NOT_RUN')));

      // 2. main(args) signature emits load error.
      _write(project, 'test/main_args_test.dart', '''
void main(List<String> args) {}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'main_args_test.dart')],
      );
      final mainArgs = await runOnHost();
      expect(mainArgs.code, 1, reason: mainArgs.report);
      expect(mainArgs.report, contains('takes arguments'));

      // 3. Synchronous throw inside main() emits load error.
      _write(project, 'test/main_throw_test.dart', '''
void main() {
  throw ArgumentError('boom in main');
}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'main_throw_test.dart')],
      );
      final mainThrow = await runOnHost();
      expect(mainThrow.code, 1, reason: mainThrow.report);
      expect(mainThrow.report, contains('boom in main'));

      // 4. Skipped group skips child tests without running them.
      _write(project, 'test/skip_group_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('skipped group', () {
    test('inside skipped', () {
      print('SKIPPED_GROUP_BODY_RAN');
    });
  }, skip: 'group disabled');
  test('outside runs', () => expect(true, isTrue));
}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'skip_group_test.dart')],
      );
      final skipGroup = await runOnHost();
      expect(skipGroup.code, 0, reason: skipGroup.report);
      expect(skipGroup.report, isNot(contains('SKIPPED_GROUP_BODY_RAN')));
      expect(skipGroup.report, contains('outside runs'));
      expect(skipGroup.report, endsWith('+1 ~1: All other tests passed!\n'));
    });
  }, timeout: const Timeout(Duration(minutes: 3)));
}

import 'dart:async';
import 'dart:io';

import 'package:dartbrew/src/device/tls_session.dart';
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
          '  Unsupported operation: Hybrid tests '
          '(spawnHybridUri/spawnHybridCode) require TLS (default) or '
          '--allow-insecure-hybrid when --no-tls is used on a LAN console.',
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

    test(
      'layers yamlBase -> yamlTags -> testMetadata, handles retry with '
      'dartbrew.retry, and formats stack traces with StackTraceFormatter',
      () async {
        if (project.isEmpty) return markTestSkipped(_noCache);
        _write(project, 'test/layering_test.dart', '''
import 'package:test/test.dart';

int _yamlRetryCount = 0;
int _testRetryCount = 0;

void main() {
  test('untagged inherits base skip', () {
    print('UNTAGGED_SHOULD_SKIP');
  });
  test('tag overrides base skip timeout and retry', () async {
    _yamlRetryCount++;
    await Future<void>.delayed(const Duration(milliseconds: 120));
    if (_yamlRetryCount < 2) {
      fail('transient failure #\$_yamlRetryCount');
    }
    expect(_yamlRetryCount, 2);
  }, tags: ['override']);
  test('explicit test metadata overrides tag and base', () {
    _testRetryCount++;
    fail('should not retry');
  }, tags: ['override'], skip: false, retry: 0);
  test('test retry emits dartbrew.retry', () {
    _testRetryCount++;
    if (_testRetryCount < 3) {
      fail('test retry #\$_testRetryCount');
    }
    expect(_testRetryCount, 3);
  }, tags: ['override'], retry: 1);
}
''');
        _write(project, 'test/fold_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('fails with stack trace', () {
    expect(1, 2);
  });
}
''');
        final layeringFile = p.join(project, 'test', 'layering_test.dart');
        final foldFile = p.join(project, 'test', 'fold_test.dart');

        // 1. Base sets skip='base skip', timeout='50ms', retry=0.
        //    Tag 'override' sets skip=false, timeout='2s', retry=2.
        final entry = writeTestEntrypoint(
          project: project,
          testFiles: [layeringFile],
          config: const TestEntrypointConfig(
            skip: true,
            skipReason: 'base skip',
            timeout: '50ms',
            retry: 0,
            tagRules: [
              TestTagRule(
                'override',
                TestMetadataOverrides(skip: false, timeout: '2s', retry: 2),
              ),
            ],
          ),
        );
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
        final run = await Process.run(dart, [
          'run',
          p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
        ], workingDirectory: project);
        expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
        final rawOutput = run.stdout as String;
        // Initial start must not emit dartbrew.retry; retries must emit it.
        final retryEvents = rawOutput
            .split('\n')
            .where((l) => l.contains('"dartbrew.retry"'))
            .toList();
        expect(retryEvents, hasLength(2));

        final out = StringBuffer();
        final session = TestSession(
          CompactRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        session.addOutput(rawOutput);
        final code = session.finish();
        final report = out.toString();
        expect(code, 1, reason: report);
        expect(report, isNot(contains('UNTAGGED_SHOULD_SKIP')));
        expect(report, contains('Skip: base skip'));
        expect(report, contains('tag overrides base skip timeout and retry'));
        expect(report, isNot(contains('transient failure #1')));
        expect(report, contains('should not retry'));
        expect(report, endsWith('+2 ~1 -1: Some tests failed.\n'));

        // 2. StackTraceFormatter folding: except vs only vs verbose_trace.
        Future<String> runFold(TestEntrypointConfig config) async {
          final e = writeTestEntrypoint(
            project: project,
            testFiles: [foldFile],
            config: config,
          );
          final a = await Process.run(dart, [
            'analyze',
            '--fatal-infos',
            e.path,
          ], workingDirectory: project);
          expect(a.exitCode, 0, reason: '${a.stdout}\n${a.stderr}');
          final r = await Process.run(dart, [
            'run',
            p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
          ], workingDirectory: project);
          expect(r.exitCode, 0, reason: '${r.stdout}\n${r.stderr}');
          return r.stdout as String;
        }

        final onlySample = await runFold(
          const TestEntrypointConfig(
            foldStackFrames: FoldStackFrames.only(['nonexistent_pkg']),
          ),
        );
        expect(onlySample, contains('test/fold_test.dart'));
        expect(onlySample, isNot(contains('package:matcher/src/')));

        final verbose = await runFold(
          const TestEntrypointConfig(
            foldStackFrames: FoldStackFrames.only(['nonexistent_pkg']),
            verboseTrace: true,
          ),
        );
        expect(verbose, contains('package:matcher/src/'));

        final exceptMatcher = await runFold(
          const TestEntrypointConfig(
            foldStackFrames: FoldStackFrames.except(['matcher', 'test_api']),
          ),
        );
        expect(exceptMatcher, isNot(contains('package:matcher/src/')));
        expect(exceptMatcher, isNot(contains('package:test_api/src/')));
      },
    );

    test('applies add_tags before include_tags/exclude_tags selection and '
        'supports per-tag chain_stack_traces', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      _write(project, 'test/add_tags_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('picked up via tag add_tags', () {
    expect(1, 1);
  }, tags: ['raw']);
  test('excluded', () {
    print('EXCLUDED_RAN');
  });
}
''');
      final file = p.join(project, 'test', 'add_tags_test.dart');
      final entry = writeTestEntrypoint(
        project: project,
        testFiles: [file],
        config: const TestEntrypointConfig(
          tags: ['derived'],
          chainStackTraces: true,
          tagRules: [
            TestTagRule(
              'raw',
              TestMetadataOverrides(
                addTags: ['derived'],
                chainStackTraces: false,
              ),
            ),
          ],
        ),
      );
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
      final r = await runOnHost();
      expect(r.code, 0, reason: r.report);
      expect(r.report, contains('picked up via tag add_tags'));
      expect(r.report, isNot(contains('EXCLUDED_RAN')));
    });

    test('setUpAll and tearDownAll run iff a group has runnable tests, keep '
        'unskipped children in dartbrew.plan, and count only visible skipped '
        'tests', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);

      // (a) Base skip with a group whose child is unskipped via tag rule,
      //     and a skipped group whose child has explicit skip: false.
      _write(project, 'test/b1_unskipped_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('base-skipped with tagged child', () {
    setUpAll(() => print('TAG_SETUP_ALL'));
    tearDownAll(() => print('TAG_TEARDOWN_ALL'));
    test('unskipped by tag', () => expect(1, 1), tags: ['run_me']);
    test('stays skipped', () => print('MUST_SKIP'));
  });
  group('group-skipped with explicit child', () {
    setUpAll(() => print('GROUP_SETUP_ALL'));
    tearDownAll(() => print('GROUP_TEARDOWN_ALL'));
    test('explicitly unskipped', () => expect(2, 2), skip: false);
  }, skip: 'group skip');
}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'b1_unskipped_test.dart')],
        config: const TestEntrypointConfig(
          skip: true,
          skipReason: 'base skip',
          tagRules: [TestTagRule('run_me', TestMetadataOverrides(skip: false))],
        ),
      );
      final runA = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
      ], workingDirectory: project);
      expect(runA.exitCode, 0, reason: '${runA.stdout}\n${runA.stderr}');
      final rawA = runA.stdout as String;
      final outA = StringBuffer();
      final sessionA = TestSession(
        CompactRenderer(outA),
        elapsed: () => Duration.zero,
      )..begin(1);
      sessionA.addOutput(rawA);
      expect(sessionA.finish(), 0, reason: '$outA');
      expect('$outA', contains('TAG_SETUP_ALL'));
      expect('$outA', contains('TAG_TEARDOWN_ALL'));
      expect('$outA', contains('GROUP_SETUP_ALL'));
      expect('$outA', contains('GROUP_TEARDOWN_ALL'));
      expect('$outA', isNot(contains('MUST_SKIP')));
      expect('$outA', endsWith('+2 ~1: All other tests passed!\n'));
      expect(rawA, contains('"dartbrew.plan"'));
      final planLine = rawA
          .split('\n')
          .firstWhere((l) => l.contains('"dartbrew.plan"'));
      expect(planLine, contains('unskipped by tag'));
      expect(planLine, contains('explicitly unskipped'));

      // (b) Base skip with a group whose children are ALL skipped.
      _write(project, 'test/b1_all_skipped_test.dart', '''
import 'package:test/test.dart';

void main() {
  group('all skipped', () {
    setUpAll(() => print('NEVER_SETUP_ALL'));
    tearDownAll(() => print('NEVER_TEARDOWN_ALL'));
    test('skipped child', () => print('NEVER_BODY'));
  });
}
''');
      writeTestEntrypoint(
        project: project,
        testFiles: [p.join(project, 'test', 'b1_all_skipped_test.dart')],
        config: const TestEntrypointConfig(skip: true, skipReason: 'base skip'),
      );
      final runB = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
      ], workingDirectory: project);
      expect(runB.exitCode, 0, reason: '${runB.stdout}\n${runB.stderr}');
      final outB = StringBuffer();
      final sessionB = TestSession(
        CompactRenderer(outB),
        elapsed: () => Duration.zero,
      )..begin(1);
      sessionB.addOutput(runB.stdout as String);
      expect(sessionB.finish(), 0, reason: '$outB');
      expect('$outB', isNot(contains('NEVER_SETUP_ALL')));
      expect('$outB', isNot(contains('NEVER_TEARDOWN_ALL')));
      expect('$outB', isNot(contains('NEVER_BODY')));
      expect('$outB', endsWith('~1: All tests skipped.\n'));
    });

    test('custom timeout still retries test(..., retry: N) and caps total '
        'attempts across timeout and failure retries', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      _write(project, 'test/b4_timeout_retry_test.dart', '''
import 'package:test/test.dart';

int _passOnSecond = 0;
int _failAfterTimeout = 0;

void main() {
  test('times out then passes', () async {
    _passOnSecond++;
    if (_passOnSecond == 1) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    expect(_passOnSecond, 2);
  }, retry: 1);

  test('times out then fails without extra retry', () async {
    _failAfterTimeout++;
    print('FAIL_AFTER_TIMEOUT_ATTEMPT_\$_failAfterTimeout');
    if (_failAfterTimeout == 1) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    fail('boom #\$_failAfterTimeout');
  }, retry: 1);
}
''');
      final file = p.join(project, 'test', 'b4_timeout_retry_test.dart');
      final entry = writeTestEntrypoint(
        project: project,
        testFiles: [file],
        config: const TestEntrypointConfig(timeout: '50ms'),
      );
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
      final run = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
      ], workingDirectory: project);
      expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
      final raw = run.stdout as String;
      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      session.addOutput(raw);
      final code = session.finish();
      final report = '$out';
      expect(code, 1, reason: report);
      expect(report, contains('times out then passes'));
      expect(report, contains('Retry: times out then passes'));
      expect(report, contains('FAIL_AFTER_TIMEOUT_ATTEMPT_2'));
      expect(report, isNot(contains('FAIL_AFTER_TIMEOUT_ATTEMPT_3')));
      expect(report, endsWith('+1 -1: Some tests failed.\n'));
    });

    test('generated _HybridSuiteClient destroys socket on oversized line '
        'instead of buffering unboundedly', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      _write(project, 'test/c4_hybrid_oversized_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('hybrid client drops oversized frame', () async {
    final channel = spawnHybridUri('unused.dart');
    await channel.stream.toList();
  });
}
''');
      final file = p.join(project, 'test', 'c4_hybrid_oversized_test.dart');
      final entry = writeTestEntrypoint(
        project: project,
        testFiles: [file],
        config: const TestEntrypointConfig(enableHybrid: true),
      );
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

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final token = 'a' * 64;
      var clientClosedEarly = false;
      var bytesWritten = 0;
      const chunkBytes = 64 * 1024;
      const maxSendBytes = 5 * 1024 * 1024;
      final payload = List<int>.filled(chunkBytes, 0x61); // 'a'
      final serverDone = server.first.then((socket) async {
        // Keep a single active subscription so peer FIN/RST is observed even
        // when Linux loopback TCP buffers the entire 5 MiB flood before the
        // client finishes reading past 4 MiB.
        final received = StringBuffer();
        final ready = Completer<void>();
        final peerClosed = Completer<void>();
        final sub = socket.listen(
          (chunk) {
            if (ready.isCompleted) return;
            received.write(String.fromCharCodes(chunk));
            if (received.toString().contains('\n') &&
                received.toString().split('\n').length >= 3) {
              ready.complete();
            }
          },
          onDone: () {
            clientClosedEarly = true;
            if (!ready.isCompleted) ready.complete();
            if (!peerClosed.isCompleted) peerClosed.complete();
          },
          onError: (Object _) {
            clientClosedEarly = true;
            if (!ready.isCompleted) ready.complete();
            if (!peerClosed.isCompleted) peerClosed.complete();
          },
        );
        try {
          await ready.future.timeout(const Duration(seconds: 5));
          while (bytesWritten < maxSendBytes && !peerClosed.isCompleted) {
            socket.add(payload);
            bytesWritten += chunkBytes;
            await socket.flush();
          }
          if (!peerClosed.isCompleted) {
            await peerClosed.future.timeout(const Duration(seconds: 5));
          }
        } on SocketException {
          clientClosedEarly = true;
        } on IOException {
          clientClosedEarly = true;
        } on TimeoutException {
          // Leave clientClosedEarly false so the expect below reports clearly.
        } finally {
          await sub.cancel();
          socket.destroy();
        }
      });

      final run = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
        '--dartbrew-hybrid=127.0.0.1:${server.port}:$token',
      ], workingDirectory: project);
      await serverDone.timeout(const Duration(seconds: 5));
      expect(run.exitCode, 0, reason: '${run.stdout}\n${run.stderr}');
      expect(
        clientClosedEarly,
        isTrue,
        reason:
            'expected client to destroy socket on >4 MiB line; '
            'server wrote $bytesWritten bytes without disconnect',
      );
    });

    test('generated _HybridSuiteClient connects over pinned TLS for 4-part '
        'hybrid arg and rejects wrong fingerprint', () async {
      if (project.isEmpty) return markTestSkipped(_noCache);
      _write(project, 'test/tls_hybrid_test.dart', '''
import 'package:test/test.dart';

void main() {
  test('tls hybrid connects', () async {
    final channel = spawnHybridUri('unused.dart');
    await channel.stream.toList();
  });
}
''');
      final file = p.join(project, 'test', 'tls_hybrid_test.dart');
      writeTestEntrypoint(
        project: project,
        testFiles: [file],
        config: const TestEntrypointConfig(enableHybrid: true),
      );

      final tls = TlsSession.generate();
      final otherTls = TlsSession.generate();
      final server = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        tls.serverSecurityContext(),
      );
      addTearDown(server.close);
      final token = 'b' * 64;
      final sawAuth = server.first.then((socket) async {
        final buf = StringBuffer();
        await for (final chunk in socket) {
          buf.write(String.fromCharCodes(chunk));
          if (buf.toString().contains('\n')) break;
        }
        socket.destroy();
        return buf.toString();
      });

      final goodRun = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
        '--dartbrew-hybrid=127.0.0.1:${server.port}:$token:${tls.fingerprintSha256}',
      ], workingDirectory: project);
      expect(
        goodRun.exitCode,
        0,
        reason: '${goodRun.stdout}\n${goodRun.stderr}',
      );
      final authLine = await sawAuth.timeout(const Duration(seconds: 5));
      expect(authLine, startsWith('CTR_HYBRID_AUTH $token\n'));

      final badServer = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        tls.serverSecurityContext(),
      );
      final badSub = badServer.listen(
        (socket) => socket.destroy(),
        onError: (Object _) {},
      );
      addTearDown(() async {
        await badSub.cancel();
        await badServer.close();
      });
      final badRun = await Process.run(dart, [
        'run',
        p.join('.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
        '--dartbrew-hybrid=127.0.0.1:${badServer.port}:$token:${otherTls.fingerprintSha256}',
      ], workingDirectory: project);
      expect(badRun.exitCode, 0, reason: '${badRun.stdout}\n${badRun.stderr}');
      expect(badRun.stdout, contains('HandshakeException'));
    });
  }, timeout: const Timeout(Duration(minutes: 3)));
}

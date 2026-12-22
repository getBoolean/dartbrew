import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/batch_harness.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/runner.dart';
import 'package:test/test.dart';

final class _FakeExecutor implements BatchExecutor {
  _FakeExecutor({
    this.compileErrorIds = const <String>{},
    this.crashDuringIds = const <String>{},
    this.preStartCrashIds = const <String>{},
    this.failIds = const <String>{},
    this.timeoutOnFirstCallAtId,
    this.alwaysTimeoutId,
    this.throwInfraError = false,
  });

  final Set<String> compileErrorIds;
  final Set<String> crashDuringIds;
  final Set<String> preStartCrashIds;
  final Set<String> failIds;
  final String? timeoutOnFirstCallAtId;
  final String? alwaysTimeoutId;
  final bool throwInfraError;
  final List<List<String>> invocations = <List<String>>[];

  @override
  Future<BatchExecutionOutcome> executeBatch({
    required List<TestCase> tests,
    required Directory workspace,
    required File entrypoint,
    required String batchToken,
    required ConformanceRunConfig config,
  }) async {
    invocations.add([for (final test in tests) test.id]);
    if (throwInfraError) {
      throw const ConformanceInfrastructureException('Azahar missing');
    }
    if (tests.any((test) => compileErrorIds.contains(test.id))) {
      return const BatchCompileFailed(
        diagnostic: 'Error: synthetic compile failure',
      );
    }
    if (tests.any((test) => preStartCrashIds.contains(test.id))) {
      return const BatchCrashed(
        events: <BatchEvent>[],
        diagnostic: 'Aborted before start',
      );
    }
    final events = <BatchEvent>[];
    for (var i = 0; i < tests.length; i++) {
      final test = tests[i];
      events.add(BatchTestStart(index: i, id: test.id));
      if (timeoutOnFirstCallAtId == test.id && invocations.length == 1) {
        return BatchTimedOut(
          events: events,
          diagnostic: 'Batch timed out while running ${test.id}',
        );
      }
      if (alwaysTimeoutId == test.id) {
        return BatchTimedOut(
          events: events,
          diagnostic: 'Test ${test.id} timed out',
        );
      }
      if (crashDuringIds.contains(test.id)) {
        return BatchCrashed(
          events: events,
          diagnostic: 'Crash during ${test.id}',
        );
      }
      final failed = failIds.contains(test.id);
      events.add(
        BatchTestEnd(
          index: i,
          id: test.id,
          outcome: failed ? ActualOutcome.fail : ActualOutcome.pass,
          durationMs: 5,
          error: failed ? 'Failed ${test.id}' : null,
        ),
      );
    }
    events.add(BatchDoneEvent(count: tests.length));
    return BatchCompleted(events: events);
  }
}

Future<Directory> _makeSyntheticSdk(List<String> names) async {
  final tmp = await Directory.systemTemp.createTemp('conformance-runner-');
  final suiteDir = Directory(p.join(tmp.path, 'tests', 'corelib'));
  await suiteDir.create(recursive: true);
  for (final name in names) {
    await File(
      p.join(suiteDir.path, '${name}_test.dart'),
    ).writeAsString('void main() {}\n');
  }
  return tmp;
}

void main() {
  group('ConformanceRunner', () {
    test(
      'bisects compile failures in O(K log N) and isolates culprit',
      () async {
        final sdk = await _makeSyntheticSdk([
          'a0',
          'a1',
          'a2',
          'a3',
          'a4',
          'a5',
          'a6',
          'a7',
        ]);
        addTearDown(() => sdk.delete(recursive: true));

        final fake = _FakeExecutor(compileErrorIds: {'corelib/a5_test'});
        final runner = ConformanceRunner(executor: fake);
        final report = await runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            batchSize: 8,
          ),
        );

        expect(report.discoveredCount, 8);
        expect(report.executedCount, 8);
        expect(report.passedCount, 7);
        expect(report.unexpectedFailureCount, 1);
        final culprit = report.outcomes.singleWhere(
          (outcome) => outcome.id == 'corelib/a5_test',
        );
        expect(culprit.actual, ActualOutcome.compileError);
        expect(culprit.matched, isFalse);
        expect(fake.invocations.length, lessThanOrEqualTo(7));
      },
    );

    test('continues in O(1) after mid-batch crash without bisecting', () async {
      final sdk = await _makeSyntheticSdk(['b0', 'b1', 'b2', 'b3', 'b4', 'b5']);
      addTearDown(() => sdk.delete(recursive: true));

      final fake = _FakeExecutor(crashDuringIds: {'corelib/b2_test'});
      final runner = ConformanceRunner(executor: fake);
      final report = await runner.run(
        ConformanceRunConfig(
          dartSdk: sdk,
          suites: const ['corelib'],
          mode: ConformanceMode.aot,
          environment: ConformanceEnvironment.azahar,
          batchSize: 6,
        ),
      );

      expect(fake.invocations, [
        [
          'corelib/b0_test',
          'corelib/b1_test',
          'corelib/b2_test',
          'corelib/b3_test',
          'corelib/b4_test',
          'corelib/b5_test',
        ],
        ['corelib/b3_test', 'corelib/b4_test', 'corelib/b5_test'],
      ]);
      expect(report.passedCount, 5);
      expect(report.unexpectedFailureCount, 1);
      final crashed = report.outcomes.singleWhere(
        (outcome) => outcome.id == 'corelib/b2_test',
      );
      expect(crashed.actual, ActualOutcome.crash);
    });

    test(
      'batch timeout retries active test instead of falsely blaming it',
      () async {
        final sdk = await _makeSyntheticSdk(['t0', 't1', 't2', 't3']);
        addTearDown(() => sdk.delete(recursive: true));

        final fake = _FakeExecutor(timeoutOnFirstCallAtId: 'corelib/t2_test');
        final runner = ConformanceRunner(executor: fake);
        final report = await runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            batchSize: 4,
          ),
        );

        expect(report.succeeded, isTrue);
        expect(report.passedCount, 4);
        expect(fake.invocations, [
          [
            'corelib/t0_test',
            'corelib/t1_test',
            'corelib/t2_test',
            'corelib/t3_test',
          ],
          ['corelib/t2_test', 'corelib/t3_test'],
        ]);
      },
    );

    test(
      'persistent timeout marks culprit timeout and finishes remaining tests',
      () async {
        final sdk = await _makeSyntheticSdk(['u0', 'u1', 'u2']);
        addTearDown(() => sdk.delete(recursive: true));

        final fake = _FakeExecutor(alwaysTimeoutId: 'corelib/u1_test');
        final runner = ConformanceRunner(executor: fake);
        final report = await runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            batchSize: 3,
          ),
        );

        expect(report.passedCount, 2);
        expect(report.unexpectedFailureCount, 1);
        expect(
          report.outcomes.singleWhere((o) => o.id == 'corelib/u1_test').actual,
          ActualOutcome.timeout,
        );
      },
    );

    test('infrastructure error fails fast without bisecting', () async {
      final sdk = await _makeSyntheticSdk(['x0', 'x1', 'x2', 'x3']);
      addTearDown(() => sdk.delete(recursive: true));

      final fake = _FakeExecutor(throwInfraError: true);
      final runner = ConformanceRunner(executor: fake);
      await expectLater(
        runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            batchSize: 4,
          ),
        ),
        throwsA(isA<ConformanceInfrastructureException>()),
      );
      expect(fake.invocations, hasLength(1));
    });

    test('bisects pre-start crashes when no start event was emitted', () async {
      final sdk = await _makeSyntheticSdk(['c0', 'c1', 'c2', 'c3']);
      addTearDown(() => sdk.delete(recursive: true));

      final fake = _FakeExecutor(preStartCrashIds: {'corelib/c1_test'});
      final runner = ConformanceRunner(executor: fake);
      final report = await runner.run(
        ConformanceRunConfig(
          dartSdk: sdk,
          suites: const ['corelib'],
          mode: ConformanceMode.aot,
          environment: ConformanceEnvironment.azahar,
          batchSize: 4,
        ),
      );

      expect(report.passedCount, 3);
      expect(report.unexpectedFailureCount, 1);
      expect(
        report.outcomes.singleWhere((o) => o.id == 'corelib/c1_test').actual,
        ActualOutcome.crash,
      );
    });

    test(
      'reconciles status rules, stale rules, and sharding with zero drops',
      () async {
        final sdk = await _makeSyntheticSdk(['d0', 'd1', 'd2', 'd3']);
        addTearDown(() => sdk.delete(recursive: true));

        final statusFile = File(p.join(sdk.path, 'ctr.status'));
        await statusFile.writeAsString('''
corelib/d1_test: Skip # [unsupported-by-design] Skipped test.
corelib/d2_test: Fail # [out-of-scope] Known failing test.
corelib/stale_test: Skip # [out-of-scope] Removed upstream.
''');

        final fake = _FakeExecutor(failIds: {'corelib/d2_test'});
        final runner = ConformanceRunner(executor: fake);

        final shard1 = await runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            statusFilePath: statusFile.path,
            shardIndex: 1,
            shardCount: 2,
          ),
        );
        final shard2 = await runner.run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            statusFilePath: statusFile.path,
            shardIndex: 2,
            shardCount: 2,
          ),
        );

        expect(shard1.succeeded, isTrue);
        expect(shard2.succeeded, isTrue);
        expect(shard1.staleRules.map((r) => r.pattern), ['corelib/stale_test']);

        final combinedIds = {
          for (final outcome in shard1.outcomes) outcome.id,
          for (final outcome in shard2.outcomes) outcome.id,
        };
        expect(combinedIds, {
          'corelib/d0_test',
          'corelib/d1_test',
          'corelib/d2_test',
          'corelib/d3_test',
        });
        expect(shard1.discoveredCount + shard2.discoveredCount, 4);
      },
    );

    test(
      'explicit Pass rule on non-runnable test records matched=false',
      () async {
        final sdk = await _makeSyntheticSdk(['m0']);
        addTearDown(() => sdk.delete(recursive: true));
        await File(
          p.join(sdk.path, 'tests', 'corelib', 'm0_test.dart'),
        ).writeAsString('void main() { int x = 1; //# 01: ok\n}\n');
        final statusFile = File(p.join(sdk.path, 'ctr.status'));
        await statusFile.writeAsString('corelib/m0_test: Pass\n');

        final report = await ConformanceRunner(executor: _FakeExecutor()).run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.azahar,
            statusFilePath: statusFile.path,
          ),
        );

        expect(report.succeeded, isFalse);
        expect(report.unexpectedFailureCount, 1);
        expect(report.outcomes.single.actual, ActualOutcome.skipped);
        expect(report.outcomes.single.matched, isFalse);
      },
    );
  });

  group('batch_executor CLI parity & classification', () {
    test(
      'buildDartbrewBatchArgs targets console or IPv4 for hardware without --ip',
      () {
        final entry = File('/tmp/batch_1.dart');
        final hwDefault = buildDartbrewBatchArgs(
          entrypoint: entry,
          packageConfigPath: '/tmp/.dart_tool/package_config.json',
          config: ConformanceRunConfig(
            dartSdk: Directory('/sdk'),
            suites: const ['lib/math'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.hardware,
          ),
        );
        expect(hwDefault, containsAllInOrder(['-d', 'console']));
        expect(hwDefault, isNot(contains('--ip')));

        final hwIp = buildDartbrewBatchArgs(
          entrypoint: entry,
          packageConfigPath: '/tmp/.dart_tool/package_config.json',
          config: ConformanceRunConfig(
            dartSdk: Directory('/sdk'),
            suites: const ['lib/math'],
            mode: ConformanceMode.jit,
            environment: ConformanceEnvironment.hardware,
            deviceIp: '192.168.8.41',
          ),
        );
        expect(hwIp, containsAllInOrder(['-d', '192.168.8.41']));
        expect(hwIp, isNot(contains('--ip')));
      },
    );

    test(
      'classifyDartbrewResult distinguishes stage failures and infra errors',
      () {
        expect(
          () => classifyDartbrewResult(
            exitCode: 64,
            timedOut: false,
            events: const <BatchEvent>[],
            expectedTestCount: 1,
            diagnostic: 'Could not find an option named --ip.',
          ),
          throwsA(isA<ConformanceInfrastructureException>()),
        );
        expect(
          classifyDartbrewResult(
            exitCode: 1,
            timedOut: false,
            events: const <BatchEvent>[],
            expectedTestCount: 1,
            diagnostic: 'link failed (1); see link.log',
          ),
          isA<BatchCompileFailed>(),
        );
        expect(
          classifyDartbrewResult(
            exitCode: 1,
            timedOut: false,
            events: const <BatchEvent>[],
            expectedTestCount: 1,
            diagnostic: 'snapshot failed (255); see snapshot.log',
          ),
          isA<BatchCompileFailed>(),
        );
        expect(
          () => classifyDartbrewResult(
            exitCode: 1,
            timedOut: false,
            events: const <BatchEvent>[],
            expectedTestCount: 1,
            diagnostic: 'Could not connect to console at 192.168.8.41',
          ),
          throwsA(isA<ConformanceInfrastructureException>()),
        );
      },
    );

    test(
      'isValidIpv4 rejects signed, whitespace, leading-zero, and invalid strings',
      () {
        expect(isValidIpv4('192.168.8.41'), isTrue);
        expect(isValidIpv4('127.0.0.1'), isTrue);
        expect(isValidIpv4('0.0.0.0'), isTrue);
        expect(isValidIpv4('256.0.0.1'), isFalse);
        expect(isValidIpv4('192.168.01.1'), isFalse);
        expect(isValidIpv4('-0.0.0.0'), isFalse);
        expect(isValidIpv4('+1.2.3.4'), isFalse);
        expect(isValidIpv4('1.2.3.4\n'), isFalse);
        expect(isValidIpv4(' 1.2.3.4'), isFalse);
        expect(isValidIpv4('console'), isFalse);
        expect(isValidIpv4('1.2.3'), isFalse);
      },
    );

    test(
      'writeBatchWorkspace rejects escaping rootUri, non-file scheme, and bad packageUri',
      () async {
        final sdk = await _makeSyntheticSdk(['w0']);
        final workspace = await Directory.systemTemp.createTemp(
          'conformance-ws-',
        );
        addTearDown(() async {
          await sdk.delete(recursive: true);
          await workspace.delete(recursive: true);
        });

        final goodPkg = Directory(p.join(sdk.path, 'pkg', 'expect', 'lib'));
        await goodPkg.create(recursive: true);
        final dartTool = Directory(p.join(sdk.path, '.dart_tool'));
        await dartTool.create(recursive: true);
        await File(p.join(dartTool.path, 'package_config.json')).writeAsString(
          '''
{
  "configVersion": 2,
  "packages": [
    {"name": "expect", "rootUri": "../../outside", "packageUri": "lib/"},
    {"name": "escape_rel", "rootUri": "../../outside", "packageUri": "lib/"},
    {"name": "escape_http", "rootUri": "http://example.com/pkg", "packageUri": "lib/"},
    {"name": "escape_unc", "rootUri": "file://attacker.example/share/pkg", "packageUri": "lib/"},
    {"name": "bad_pkg_uri", "rootUri": "../pkg/expect", "packageUri": "../../etc/"},
    {"name": "encoded_pkg_uri", "rootUri": "../pkg/expect", "packageUri": "%2e%2e/%2e%2e/outside/"},
    {"name": "missing_root", "rootUri": "../pkg/nonexistent", "packageUri": "lib/"}
  ]
}
''',
        );

        final relativeSdk = Directory(
          p.relative(sdk.path, from: Directory.current.path),
        );
        final configFile = await writeBatchWorkspace(
          dartSdk: relativeSdk,
          workspace: workspace,
        );
        final text = await configFile.readAsString();
        // Rejected escaping "expect" entry must not poison `seen`; the valid
        // `<sdk>/pkg/expect` must still be picked up by the pkg/ scan.
        expect(text, contains('"name": "expect"'));
        expect(text, contains('file:///'));
        expect(text, isNot(contains('escape_rel')));
        expect(text, isNot(contains('escape_http')));
        expect(text, isNot(contains('escape_unc')));
        expect(text, isNot(contains('bad_pkg_uri')));
        expect(text, isNot(contains('encoded_pkg_uri')));
        expect(text, isNot(contains('missing_root')));
      },
    );

    test(
      'host executor streams protocol events past >600 KiB noisy stdout without truncation',
      () async {
        final sdk = await _makeSyntheticSdk(['noisy']);
        addTearDown(() => sdk.delete(recursive: true));
        await File(
          p.join(sdk.path, 'tests', 'corelib', 'noisy_test.dart'),
        ).writeAsString('''
import 'dart:io';
void main() {
  final line = 'X' * 1024;
  for (var i = 0; i < 650; i++) {
    stdout.writeln(line);
  }
}
''');

        final report = await ConformanceRunner().run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.host,
          ),
        );
        expect(report.succeeded, isTrue);
        expect(report.passedCount, 1);
      },
    );

    test(
      'host executor preserves protocol framing after unterminated and >16 KiB stdout.write',
      () async {
        final sdk = await _makeSyntheticSdk(['partial', 'after_partial']);
        addTearDown(() => sdk.delete(recursive: true));
        await File(
          p.join(sdk.path, 'tests', 'corelib', 'partial_test.dart'),
        ).writeAsString('''
import 'dart:io';
void main() {
  stdout.write('no-newline');
  stdout.write('X' * 20000);
}
''');

        final report = await ConformanceRunner().run(
          ConformanceRunConfig(
            dartSdk: sdk,
            suites: const ['corelib'],
            mode: ConformanceMode.aot,
            environment: ConformanceEnvironment.host,
          ),
        );
        expect(report.succeeded, isTrue);
        expect(report.passedCount, 2);
      },
    );

    test(
      'selectSurvivingPosixDescendants skips recycled PIDs and post-reap rootPid walks',
      () {
        final after = <int, PosixProcessInfo>{
          // Same PID + same startTime (reparented to PID 1): MUST be killed.
          201: (ppid: 1, startTime: 'Tue Dec 22 10:00:01 2026'),
          // Recycled descendant PID with different startTime: MUST NOT be killed.
          202: (ppid: 999, startTime: 'Tue Dec 22 10:00:04 2026'),
          // Recycled rootPid (100) with an unrelated child (300): MUST NOT be walked when reaped.
          100: (ppid: 1, startTime: 'Tue Dec 22 10:00:04 2026'),
          300: (ppid: 100, startTime: 'Tue Dec 22 10:00:04 2026'),
        };
        final initial = <int, String>{
          201: 'Tue Dec 22 10:00:01 2026',
          202: 'Tue Dec 22 10:00:01 2026',
          203: 'Tue Dec 22 10:00:01 2026', // Already exited.
        };

        expect(
          selectSurvivingPosixDescendants(
            rootPid: 100,
            rootStartTime: 'Tue Dec 22 10:00:00 2026',
            parentStillAlive: false,
            initialDescendants: initial,
            afterSnapshot: after,
          ),
          {201},
        );
        // Even with parentStillAlive=true, a mismatched or null rootStartTime
        // proves rootPid was recycled and must NOT walk unrelated child 300.
        expect(
          selectSurvivingPosixDescendants(
            rootPid: 100,
            rootStartTime: 'Tue Dec 22 10:00:00 2026',
            parentStillAlive: true,
            initialDescendants: initial,
            afterSnapshot: after,
          ),
          {201},
        );
        expect(
          selectSurvivingPosixDescendants(
            rootPid: 100,
            rootStartTime: null,
            parentStillAlive: true,
            initialDescendants: initial,
            afterSnapshot: after,
          ),
          {201},
        );
        // Matching rootStartTime with parentStillAlive=true walks new child 300.
        expect(
          selectSurvivingPosixDescendants(
            rootPid: 100,
            rootStartTime: 'Tue Dec 22 10:00:04 2026',
            parentStillAlive: true,
            initialDescendants: initial,
            afterSnapshot: after,
          ),
          {201, 300},
        );
      },
    );
  });
}

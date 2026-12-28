import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:release_tools/src/conformance/batch_executor.dart';
import 'package:release_tools/src/conformance/batch_harness.dart';
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/device_progress.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/negative_compiler.dart';
import 'package:release_tools/src/conformance/qualification.dart';
import 'package:release_tools/src/conformance/runner.dart'
    show conformanceBatches, resumeBatches;
import 'package:release_tools/src/conformance/status_file.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:test/test.dart';

import '../support/test_folder.dart';

UpstreamCase example(String suite, [JsonObject fields = const {}]) =>
    UpstreamCase({
      'id': '$suite/example_test',
      'suite': suite,
      'kind': 'pass',
      'path': 'tests/$suite/example_test.dart',
      'expected': ['Pass'],
      ...fields,
    });

void main() {
  const mode = ConformanceMode.aot;
  final cases = requiredSuites.map(example).toList();
  final rows = [
    for (final test in cases)
      <String, Object?>{
        'id': test.id,
        'suite': test.suite,
        'actual': 'pass',
        'disposition': 'runnable',
        'expected': ['Pass'],
        'matched': true,
        'batch': {
          'run_id': 'a' * 32,
          'artifact_sha256': 'b' * 64,
          'sdk_manifest_sha256': 'd' * 64,
          'count': cases.length,
        },
      },
  ];
  final report = <String, Object?>{
    'schema': 1,
    'mode': 'aot',
    'environment': 'hardware',
    'inventorySha256': pinnedSuiteDigests[mode],
    'suites': requiredSuites.toList(),
    'shard': {'index': 1, 'count': 1},
    'summary': {
      'discovered': cases.length,
      'runnable': cases.length,
      'executed': cases.length,
      'passed': cases.length,
      'expected_failures': 0,
      'unexpected_failures': 0,
      'skipped': 0,
      'stale_rules': 0,
    },
    'stale_rules': <Object?>[],
    'outcomes': rows,
  };
  List<String> validate({
    JsonObject overrides = const {},
    String status = '',
  }) => runtimeProblems(
    cases: cases,
    status: StatusFile.parse(status),
    mode: mode,
    environment: ConformanceEnvironment.hardware,
    report: {...report, ...overrides},
    sdkManifestDigests: {'d' * 64},
  );

  test('all suites and a complete receipt satisfy the runtime contract', () {
    expect(validate(), isEmpty);
  });

  test('pending work cannot count as a completed device run', () {
    expect(
      validate(
        overrides: {
          'summary': {...report['summary']! as JsonObject, 'pending': 1},
        },
      ),
      isNotEmpty,
    );
    expect(
      validate(
        overrides: {
          'outcomes': [
            {...rows.first, 'actual': 'pending', 'matched': false},
            ...rows.skip(1),
          ],
        },
      ),
      isNotEmpty,
    );
  });

  test('the compressed report is bounded after decoding', () async {
    final root = testFolder('compressed-report-');
    final file = File.fromUri(root.uri.resolve('nested/report.json.gz'));
    await writeConformanceReport(file, report);
    final text = await readBoundedTextFile(file, compressed: true);
    expect(jsonDecode(text), report);
    await expectLater(
      readBoundedTextFile(file, compressed: true, maxBytes: text.length - 1),
      throwsFormatException,
    );
  });

  test('only declared host shared objects match a fixture exception', () {
    final rules = StatusFile.parse(
      '@shared-object/ffi_test_functions: Skip # [out-of-scope] host library',
    );
    StatusRule? lookup(UpstreamCase test) => rules.match(
      test.id,
      mode: mode,
      environment: ConformanceEnvironment.hardware,
      fixtures: test.fixtureSelectors,
    );
    expect(lookup(example('ffi')), isNull);
    expect(
      lookup(
        example('vm/dart', {
          'sharedObjects': ['ffi_test_functions'],
        }),
      )?.expectsSkip,
      isTrue,
    );
    expect(
      lookup(
        example('ffi', {
          'sharedObjects': ['another_library'],
        }),
      ),
      isNull,
    );
  });

  test('unsupported VM experiments apply only to requesting variants', () {
    final rules = StatusFile.parse(
      '@vm-option/--experimental-shared-data: Skip # [out-of-scope] beta',
    );
    StatusRule? lookup(List<String> flags) => rules.match(
      'ffi/example',
      mode: mode,
      environment: ConformanceEnvironment.hardware,
      fixtures: example('ffi', {'vmOptions': flags}).fixtureSelectors,
    );
    expect(lookup(['--experimental-shared-data'])?.expectsSkip, isTrue);
    expect(lookup(['--experimental_shared_data'])?.expectsSkip, isTrue);
    expect(lookup(['--no-experimental-shared-data']), isNull);
    expect(lookup([]), isNull);
  });

  test('ARM IL requires matching graph evidence and also runs on device', () {
    final test = example('vm/dart', {'requiresIL': true});
    expect(
      test.asRuntimeTest(Directory.current).disposition,
      TestDisposition.runnable,
    );
    expect(mode.configurationDefine, endsWith('-arm'));
    final match = <String, Object?>{
      'id': test.id,
      'outcome': 'pass',
      'matches': 2,
      'graphSha256': 'a' * 64,
    };
    List<String> check(List<JsonObject> results, {String? snapshot}) =>
        ilProblems(
          cases: [test, example('language')],
          report: {
            'schema': 1,
            'mode': 'aot',
            'inventorySha256': pinnedSuiteDigests[mode],
            'kernelSha256': 'b' * 64,
            'snapshotSha256': snapshot ?? 'c' * 64,
            'platformSha256': 'd' * 64,
            'results': results,
          },
          kernelSha256: 'b' * 64,
          snapshotSha256: 'c' * 64,
          platformSha256: 'd' * 64,
        );
    expect(check([match]), isEmpty);
    expect(check([]), isNotEmpty);
    expect(check([match, match]), isNotEmpty);
    expect(check([match], snapshot: 'e' * 64), isNotEmpty);
    expect(
      check([
        {...match, 'matches': 0},
      ]),
      isNotEmpty,
    );
    expect(
      check([
        {...match, 'outcome': 'fail'},
      ]),
      isNotEmpty,
    );
    expect(
      check([
        {...match, 'outcome': 'no-matchers', 'matches': 0},
      ]),
      isNotEmpty,
    );
  });

  test('progress only resumes clean whole batches of the same SDK', () async {
    final dir = testFolder('progress-test-');
    final file = File.fromUri(dir.uri.resolve('batch.jsonl'));
    final tests = cases.map((c) => c.asRuntimeTest(dir)).toList();
    const timeout = Duration(seconds: 1);
    final key = batchFingerprint(tests, timeout, mode);
    expect(
      batchFingerprint(tests.reversed.toList(), timeout, mode),
      isNot(key),
    );
    expect(
      batchFingerprint(tests, const Duration(seconds: 2), mode),
      isNot(key),
    );
    expect(batchFingerprint(tests, timeout, ConformanceMode.jit), isNot(key));
    final record = {
      'inventorySha256': pinnedSuiteDigests[mode],
      'environment': 'hardware',
      'mode': mode.name,
      'fingerprint': key,
      'outcomes': rows,
    };
    Future<Map<String, Map<String, BatchResult>>> load({
      String sdk = 'd',
      bool reportOnly = false,
    }) => readDeviceProgress(
      file: file,
      inventoryDigest: pinnedSuiteDigests[mode]!,
      sdkManifestDigest: sdk * 64,
      reportOnly: reportOnly,
      mode: mode,
      environment: ConformanceEnvironment.hardware,
    );
    final line = '${jsonEncode(record)}\n';
    await file.writeAsString(line);
    expect((await load())[key]!.keys, cases.map((e) => e.id));
    expect(await load(sdk: 'e'), isEmpty);
    final config = ConformanceRunConfig(
      dartSdk: dir,
      suites: requiredSuites.toList(),
      mode: mode,
      environment: ConformanceEnvironment.hardware,
      perTestTimeout: timeout,
      batchSize: 1,
    );
    final previous = await load();
    final changedOrder = tests.reversed.toList();
    expect(resumeBatches(changedOrder, previous, config).single, tests);
    final subset = tests.skip(1).toList();
    expect(resumeBatches(subset, previous, config), hasLength(subset.length));
    final changed = [
      ...tests.take(tests.length - 1),
      example(tests.last.suite, {
        'vmOptions': ['--scavenger_tasks=1'],
      }).asRuntimeTest(dir),
    ];
    expect(resumeBatches(changed, previous, config), hasLength(tests.length));
    await file.writeAsString(
      jsonEncode({
        ...record,
        'outcomes': [
          {
            ...rows.first,
            'actual': 'fail',
            'matched': false,
            'error': 'original error',
          },
          ...rows.skip(1),
        ],
      }),
    );
    expect(await load(), isEmpty);
    final failed = (await load(reportOnly: true))[key]!.values.first;
    expect(failed.actual, ActualOutcome.fail);
    expect(failed.error, 'original error');
    expect(await load(sdk: 'e', reportOnly: true), isEmpty);
    for (final outcome in ['crash', 'compile-error', 'timeout', 'pass']) {
      final row = {
        ...rows.first,
        'actual': outcome,
        'matched': false,
        'error': 'interrupted',
      }..remove('batch');
      await file.writeAsString(
        jsonEncode({
          ...record,
          'sdkManifestSha256': 'd' * 64,
          'outcomes': [row],
        }),
      );
      expect(await load(), isEmpty);
      expect(await load(sdk: 'e', reportOnly: true), isEmpty);
      final diagnostic = await load(reportOnly: true);
      if (outcome == 'pass') {
        expect(diagnostic, isEmpty);
      } else {
        final result = diagnostic[key]!.values.single;
        expect(result.actual.wireName, outcome);
        expect(result.receipt, isNull);
        expect(result.error, 'interrupted');
      }
    }
    await file.writeAsString(line + line);
    await expectLater(load(), throwsFormatException);
    for (final invalid in [
      rows.skip(1).toList(),
      [
        {...rows.first, 'actual': 'fail'},
        ...rows.skip(1),
      ],
      [
        {...rows.first, 'batch': null},
        ...rows.skip(1),
      ],
    ]) {
      await file.writeAsString(jsonEncode({...record, 'outcomes': invalid}));
      expect(await load(), isEmpty);
    }
    await file.writeAsString(jsonEncode({...record, 'mode': 'jit'}));
    await expectLater(load(), throwsFormatException);
  });

  test(
    'readDeviceProgress rejects duplicate run_id and duplicate test IDs across lines',
    () async {
      final dir = testFolder('progress-dup-');
      final file = File.fromUri(dir.uri.resolve('progress.jsonl'));
      final firstTest = example('corelib').asRuntimeTest(dir);
      final secondTest = example('language').asRuntimeTest(dir);
      const timeout = Duration(seconds: 1);
      final key1 = batchFingerprint([firstTest], timeout, mode);
      final key2 = batchFingerprint([secondTest], timeout, mode);
      String line(String key, TestCase test, String runId) => jsonEncode({
        'inventorySha256': pinnedSuiteDigests[mode],
        'sdkManifestSha256': 'd' * 64,
        'environment': 'hardware',
        'mode': mode.name,
        'fingerprint': key,
        'outcomes': [
          {
            'id': test.id,
            'suite': test.suite,
            'actual': 'pass',
            'disposition': 'runnable',
            'expected': ['Pass'],
            'matched': true,
            'batch': {
              'run_id': runId,
              'artifact_sha256': 'b' * 64,
              'sdk_manifest_sha256': 'd' * 64,
              'count': 1,
            },
          },
        ],
      });
      Future<Map<String, Map<String, BatchResult>>> load() =>
          readDeviceProgress(
            file: file,
            inventoryDigest: pinnedSuiteDigests[mode]!,
            sdkManifestDigest: 'd' * 64,
            mode: mode,
            environment: ConformanceEnvironment.hardware,
          );

      // Distinct fingerprints and test IDs, but duplicate run_id across lines.
      await file.writeAsString(
        '${line(key1, firstTest, '1' * 32)}\n${line(key2, secondTest, '1' * 32)}\n',
      );
      await expectLater(
        load(),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Duplicate device progress'),
          ),
        ),
      );

      // Distinct fingerprints? Same test ID with different run_id across lines.
      final secondAlt = example('corelib', {
        'vmOptions': ['--scavenger_tasks=1'],
      }).asRuntimeTest(dir);
      final key1Alt = batchFingerprint([secondAlt], timeout, mode);
      expect(key1Alt, isNot(key1));
      await file.writeAsString(
        '${line(key1, firstTest, '1' * 32)}\n${line(key1Alt, secondAlt, '2' * 32)}\n',
      );
      await expectLater(
        load(),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('Duplicate device progress'),
          ),
        ),
      );
    },
  );

  test(
    'resumeBatches preserves bisected batch fingerprints and reportOnly skips unreceipted outcomes',
    () async {
      final dir = testFolder('progress-bisect-');
      final file = File.fromUri(dir.uri.resolve('progress.jsonl'));
      final allTests = [
        for (final suite in ['corelib', 'language', 'lib'])
          example(suite).asRuntimeTest(dir),
      ];
      const timeout = Duration(seconds: 1);
      final left = [allTests[0]];
      final right = [allTests[2]];
      final leftKey = batchFingerprint(left, timeout, mode);
      final rightKey = batchFingerprint(right, timeout, mode);
      final recordLines = [
        jsonEncode({
          'inventorySha256': pinnedSuiteDigests[mode],
          'sdkManifestSha256': 'd' * 64,
          'environment': 'hardware',
          'mode': mode.name,
          'fingerprint': leftKey,
          'outcomes': [
            {
              'id': allTests[0].id,
              'suite': allTests[0].suite,
              'actual': 'pass',
              'disposition': 'runnable',
              'expected': ['Pass'],
              'matched': true,
              'batch': {
                'run_id': '1' * 32,
                'artifact_sha256': 'b' * 64,
                'sdk_manifest_sha256': 'd' * 64,
                'count': 1,
              },
            },
          ],
        }),
        // Unreceipted pass must never be credited even in reportOnly mode.
        jsonEncode({
          'inventorySha256': pinnedSuiteDigests[mode],
          'sdkManifestSha256': 'd' * 64,
          'environment': 'hardware',
          'mode': mode.name,
          'fingerprint': batchFingerprint([allTests[1]], timeout, mode),
          'outcomes': [
            {
              'id': allTests[1].id,
              'suite': allTests[1].suite,
              'actual': 'pass',
              'disposition': 'runnable',
              'expected': ['Pass'],
              'matched': true,
            },
          ],
        }),
        jsonEncode({
          'inventorySha256': pinnedSuiteDigests[mode],
          'sdkManifestSha256': 'd' * 64,
          'environment': 'hardware',
          'mode': mode.name,
          'fingerprint': rightKey,
          'outcomes': [
            {
              'id': allTests[2].id,
              'suite': allTests[2].suite,
              'actual': 'pass',
              'disposition': 'runnable',
              'expected': ['Pass'],
              'matched': true,
              'batch': {
                'run_id': '2' * 32,
                'artifact_sha256': 'b' * 64,
                'sdk_manifest_sha256': 'd' * 64,
                'count': 1,
              },
            },
          ],
        }),
      ];
      await file.writeAsString('${recordLines.join('\n')}\n');

      final completed = await readDeviceProgress(
        file: file,
        inventoryDigest: pinnedSuiteDigests[mode]!,
        sdkManifestDigest: 'd' * 64,
        mode: mode,
        environment: ConformanceEnvironment.hardware,
        reportOnly: true,
      );
      expect(completed.keys, unorderedEquals([leftKey, rightKey]));
      final config = ConformanceRunConfig(
        dartSdk: dir,
        suites: const ['corelib', 'language', 'lib'],
        mode: mode,
        environment: ConformanceEnvironment.hardware,
        perTestTimeout: timeout,
        batchSize: 3,
      );
      final batches = resumeBatches(allTests, completed, config).toList();
      expect(batches.map((b) => b.map((t) => t.id).toList()).toList(), [
        [allTests[0].id],
        [allTests[2].id],
        [allTests[1].id],
      ]);
    },
  );

  test('dropping co19 fails even if another suite replaces its count', () {
    final problems = validate(
      overrides: {
        'suites': requiredSuites.where((s) => s != 'co19').toList(),
        'outcomes': [...rows.where((r) => r['suite'] != 'co19'), rows.first],
      },
    );
    expect(
      problems,
      contains(contains('Missing 1 results including co19/example_test')),
    );
    expect(problems, contains(contains('Duplicate result')));
    expect(
      validate(
        overrides: {
          'suites': [...requiredSuites, 'unknown'],
        },
      ),
      contains(contains('Unknown result')),
    );
  });

  test('checks each expected result and the terminal batch independently', () {
    for (final bad in <JsonObject>[
      {'actual': 'fail'},
      {'actual': 'skipped'},
      {'matched': false},
      {'batch': null},
      {'category': 'resource-limit'},
      {'disposition': 'unsupported-directive'},
      {
        'batch': {...rows.first['batch']! as JsonObject, 'count': 1},
      },
      {
        'batch': {
          ...rows.first['batch']! as JsonObject,
          'sdk_manifest_sha256': 'e' * 64,
        },
      },
    ]) {
      expect(
        validate(
          overrides: {
            'outcomes': [
              {...rows.first, ...bad},
              ...rows.skip(1),
            ],
          },
        ),
        isNotEmpty,
        reason: '$bad',
      );
    }
    expect(
      validate(
        overrides: {
          'shard': {'index': 1, 'count': 2},
        },
      ),
      isNotEmpty,
    );
    expect(validate(overrides: {'inventorySha256': 'c' * 64}), isNotEmpty);
    expect(
      validate(
        status:
            'language/missing_test: Skip # [out-of-scope] not part of this SDK',
      ),
      isNotEmpty,
    );
  });

  test(
    'an intentional process exit requires one matching start and explicit exit(0)',
    () {
      const id = 'co19/LibTest/io/exit/exit_A01_t03';
      final profile = example('co19', {
        'id': id,
      }).asRuntimeTest(Directory.current);
      expect(profile.requiresOwnApp, isTrue);
      const start = BatchTestStart(index: 0, id: id);
      final output = jsonEncode({
        'outcome': 'pass',
        'reason': null,
        'exit_code': 0,
        'run_id': 'a' * 32,
        'artifact_sha256': 'b' * 64,
        'sdk_manifest_sha256': 'c' * 64,
      });
      BatchProcessExit? check({
        TestCase? test,
        String? verdict,
        int code = 0,
        BatchExecutionOutcome? result,
      }) => verifiedProcessExit(
        test: test ?? profile,
        execution: result ?? const BatchCrashed(events: [start]),
        exitCode: code,
        output: verdict ?? output,
      );
      expect(check()!.receipt.count, 1);
      expect(
        check(test: example('co19').asRuntimeTest(Directory.current)),
        isNull,
      );
      expect(check(verdict: output.replaceFirst('"exit_code":0,', '')), isNull);
      expect(
        check(verdict: output.replaceFirst('"exit_code":0', '"exit_code":1')),
        isNull,
      );
      expect(check(code: 1), isNull);
      expect(check(result: const BatchTimedOut(events: [start])), isNull);
      expect(check(result: const BatchCrashed(events: [])), isNull);
      expect(check(result: const BatchCrashed(events: [start, start])), isNull);
      expect(
        check(
          result: const BatchCrashed(
            events: [BatchTestStart(index: 0, id: 'other')],
          ),
        ),
        isNull,
      );
      expect(
        () => check(verdict: output.replaceFirst('"pass"', '"fail"')),
        throwsA(isA<ConformanceInfrastructureException>()),
      );
    },
  );

  test('a forged terminal line or failed cleanup cannot issue a receipt', () {
    final valid =
        '{"outcome":"pass","reason":null,"run_id":"${'f' * 32}","artifact_sha256":"${'a' * 64}","sdk_manifest_sha256":"${'d' * 64}"}';
    expect(readDeviceReceipt('other output\n$valid\n', 7).count, 7);
    for (final bad in [
      '',
      valid.replaceFirst('pass', 'fail'),
      '$valid\nmore output',
      valid.replaceFirst('f' * 32, 'bad'),
      valid.replaceFirst('d' * 64, 'bad'),
    ]) {
      expect(
        () => readDeviceReceipt(bad, 7),
        throwsA(isA<ConformanceInfrastructureException>()),
      );
    }
  });

  test('multitest resources use the original directory and pinned bytes', () {
    final root = testFolder('ctr-source-');
    final resource = File.fromUri(root.uri.resolve('tests/lib/input.dat'));
    resource.parent.createSync(recursive: true);
    resource.writeAsStringSync('original');
    final test = example('lib', {
      'origin': 'tests/lib/example_test.dart',
      'path': 'out/expanded/example_test_01.dart',
      'resources': ['input.dat'],
      'resourceSha256': {
        'input.dat': sha256.convert(resource.readAsBytesSync()).toString(),
      },
    });
    expect(
      test.asRuntimeTest(root, loadResources: true).resourceData['input.dat'],
      base64.encode(utf8.encode('original')),
    );
    resource.writeAsStringSync('changed');
    expect(
      () => test.asRuntimeTest(root, loadResources: true),
      throwsFormatException,
    );
  });

  test('known SDK crashes run alone and still need normal completion', () {
    final crash = example('language', {
      'expected': ['Crash'],
    }).asRuntimeTest(Directory.current);
    final ordinary = example('lib').asRuntimeTest(Directory.current);
    expect(crash.disposition, TestDisposition.runnable);
    expect(crash.dispositionReason, contains('status Crash'));
    expect(crash.expectsRuntimeError, isFalse);
    expect(conformanceBatches([ordinary, crash], 50).map((b) => b.length), [
      1,
      1,
    ]);
    expect(
      example('vm/dart', {
        'kind': 'crash',
      }).asRuntimeTest(Directory.current).disposition,
      TestDisposition.unsupportedDirective,
    );
  });

  test('only documented non-operative SDK switches can be omitted', () {
    TestCase profile(JsonObject fields) =>
        example('vm/dart', fields).asRuntimeTest(Directory.current);
    final current = profile({
      'requirements': ['checked-implicit-downcasts'],
      'environment': {'TSAN_OPTIONS': 'report_thread_leaks=0'},
      'vmOptions': [
        '---no_concurrent_mark',
        '--no_check_function_fingerprints',
        '--disable-exit',
        '--compile_all',
        '--no_concurrent_sweep',
      ],
    });
    expect(current.disposition, TestDisposition.runnable);
    expect(current.vmOptions, [
      '--disable-exit',
      '--compile_all',
      '--no_concurrent_sweep',
    ]);
    expect(current.dispositionReason, contains('checked-implicit-downcasts'));
    expect(current.dispositionReason, contains('TSAN_OPTIONS'));
    expect(current.dispositionReason, contains('extra leading dash'));
    expect(current.dispositionReason, contains('debug JIT'));
    final lookup = profile({
      'sharedOptions': ['-Ddart.library.io.force_staggered_ipv6_lookup=true'],
    });
    expect(lookup.disposition, TestDisposition.runnable);
    expect(lookup.sharedOptions, isEmpty);
    expect(lookup.dispositionReason, contains('staggeredLookup'));
    for (final unknown in <JsonObject>[
      {
        'sharedOptions': [
          '-Ddart.library.io.force_staggered_ipv6_lookup=false',
        ],
      },
      {
        'sharedOptions': ['-Ddart.library.io=false'],
      },
      {
        'environment': {'PATH': 'bin'},
      },
      {
        'requirements': ['unknown'],
      },
      {
        'vmOptions': ['---unknown'],
      },
      {
        'vmOptions': ['--async-igoto-threshold=43'],
      },
    ]) {
      expect(
        profile(unknown).disposition,
        TestDisposition.unsupportedDirective,
      );
    }
  });

  test('AOT stages its own debug data exclusively and JIT has no sidecar', () {
    const option = r'--save-debugging-info=$TEST_COMPILATION_DIR/debug.so';
    final test = example('vm/dart', {
      'vmOptions': [option],
    }).asRuntimeTest(Directory.current);
    expect(test.disposition, TestDisposition.runnable);
    String entry(ConformanceMode mode) =>
        generateBatchEntrypoint([test], batchToken: 'debug-mode', mode: mode);
    expect(entry(ConformanceMode.aot), contains('romfs:/debug.so'));
    expect(entry(ConformanceMode.aot), contains('createSync(exclusive: true)'));
    expect(entry(ConformanceMode.jit), isNot(contains('debug.so')));
  });

  test('expanded variants share a device upload with independent entries', () {
    final variants = [
      for (final tag in ['01', '02'])
        example('language', {
          'id': 'language/example_test/$tag',
          'multitest': tag,
          'path': 'generated/example_test_$tag.dart',
          'origin': 'tests/language/example_test.dart',
        }).asRuntimeTest(Directory.current),
    ];
    final batch = conformanceBatches(variants, 50).single;
    expect(batch.map((t) => t.id), [
      'language/example_test/01',
      'language/example_test/02',
    ]);
    final source = generateBatchEntrypoint(batch, batchToken: 'separate');
    expect(source, contains('example_test_01.dart" as t0;'));
    expect(source, contains('example_test_02.dart" as t1;'));
    expect(source, contains('_invokeEntry(t0.main,'));
    expect(source, contains('_invokeEntry(t1.main,'));
    final control = conformanceBatches(variants, 50, isolateMultitests: true);
    expect(control.map((group) => group.single.id), batch.map((t) => t.id));
  });

  test('variants and definitions are isolated and reach the CLI', () {
    final ordinary = example('corelib').asRuntimeTest(Directory.current);
    final variant = example('lib', {
      'vmOptions': [
        '--no-enable-asserts',
        '--optimization_counter_threshold=10',
        '--scavenger_tasks=-1',
        '--marker_tasks=2',
        '--inline_alloc',
        '--test_il_serialization',
        '--old_gen_heap_size=20',
        '-Denable_inlining=true',
        '--disable-dart-dev',
        '--enable_type_checks',
      ],
      'sharedOptions': ['-Dfoo=bar', '-Dempty='],
      'experiments': ['augmentations', 'enhanced-parts'],
      'kind': 'runtimeError',
    }).asRuntimeTest(Directory.current);
    final multi = example('language', {
      'multitest': '01',
    }).asRuntimeTest(Directory.current);
    expect(variant.expectsRuntimeError, isTrue);
    expect(variant.disposition, TestDisposition.runnable);
    expect(variant.dispositionReason, contains('CTR launches the VM directly'));
    expect(variant.dispositionReason, contains('--enable_type_checks'));
    expect(variant.vmOptions, isNot(contains('--disable-dart-dev')));
    expect(
      conformanceBatches([ordinary, variant, multi], 50).map((b) => b.length),
      [1, 1, 1],
    );
    final args = buildDartbrewBatchArgs(
      config: ConformanceRunConfig(
        dartSdk: Directory.current,
        suites: const ['lib'],
        mode: mode,
        environment: ConformanceEnvironment.hardware,
        inventoryPath: 'cases.json',
      ),
      profile: variant,
      entrypoint: File('a.dart'),
      packageConfigPath: 'config.json',
    );
    expect(
      args,
      containsAll([
        '--verdict',
        '--no-enable-asserts',
        '--vm-option=--optimization_counter_threshold=10',
        '--vm-option=--scavenger_tasks=-1',
        '--vm-option=--marker_tasks=2',
        '--vm-option=--inline_alloc',
        '--vm-option=--test_il_serialization',
        '--vm-option=--old_gen_heap_size=20',
        '-Denable_inlining=true',
        '--enable-experiment=augmentations,enhanced-parts',
        '-Dfoo=bar',
        '-Dempty=',
      ]),
    );
    for (final options in <JsonObject>[
      {
        'vmOptions': ['-Ddart.library.io=false'],
      },
      {
        'vmOptions': ['--ignore-unrecognized-flags'],
      },
      {
        'vmOptions': ['--old_gen_heap_size=1000'],
      },
      {
        'vmOptions': ['--marker_tasks=1000'],
      },
      {
        'vmOptions': ['--scavenger_tasks=-2'],
      },
      {
        'vmOptions': ['--experimental-shared-data'],
      },
      {
        'sharedOptions': ['-Ddart.library.io=false'],
      },
      {
        'environment': {'FOO': 'x'},
      },
    ]) {
      expect(
        example('lib', options).asRuntimeTest(Directory.current).disposition,
        TestDisposition.unsupportedDirective,
      );
    }
  });

  test('a constant evaluation context is not a front-end crash', () {
    const path = 'tests/language/example_test.dart';
    final test = example('language', {
      'kind': 'compileError',
      'diagnostics': [
        {
          'source': 'cfe',
          'warning': false,
          'path': path,
          'line': 11,
          'column': 14,
          'message': 'Constant evaluation error:',
        },
      ],
    });
    const output =
        '$path:11:14: Error: Constant evaluation error:\n'
        '$path:27:5: Context: Unhandled exception: 2';
    expect(matchesNegative(test, 254, output), isTrue);
    expect(
      matchesNegative(test, 254, '$output\nUnhandled exception: 2'),
      isFalse,
    );
    expect(matchesNegative(test, 255, output), isFalse);
    expect(matchesNegative(test, 254, '$output\nCompilation crashed'), isFalse);
  });

  test('a missing Dart library must be named by an exact CFE expectation', () {
    const path = 'tests/language/example_test.dart';
    const missing =
        "Dart library 'dart:nonexisting/nonexisting.dart' "
        'is not available on this platform.';
    UpstreamCase sample(String message) => example('language', {
      'kind': 'compileError',
      'diagnostics': [
        {
          'source': 'cfe',
          'warning': false,
          'path': path,
          'line': 8,
          'column': 8,
          'message': message,
        },
      ],
    });
    const output = '$path:8:8: Error: $missing';
    final test = sample(missing);
    expect(matchesNegative(test, 254, output), isTrue);
    expect(matchesNegative(sample('unspecified'), 254, output), isFalse);
    expect(
      matchesNegative(
        sample('unspecified'),
        254,
        output.substring(0, output.length - 1),
      ),
      isFalse,
    );
    for (final bad in [
      output.replaceFirst('8:8:', '8:3:'),
      output.replaceFirst(path, 'other.dart'),
      output.replaceFirst('nonexisting/nonexisting.dart', 'mirrors'),
      '$output\nError: $missing',
      '$output\nUnhandled exception',
      '$output\n$path:9:2: Error: Error when reading another file',
    ]) {
      expect(matchesNegative(test, 254, bad), isFalse, reason: bad);
    }
  });

  test('a missing import must be intentional and match its path and site', () {
    const id = 'co19/Language/Libraries_and_Scripts/Imports/invalid_uri_t02';
    const dir = 'tests/co19/src/Language/Libraries_and_Scripts/Imports';
    const path = '$dir/invalid_uri_t02.dart';
    final test = example('co19', {
      'id': id,
      'path': path,
      'kind': 'compileError',
      'diagnostics': [
        {
          'source': 'cfe',
          'warning': false,
          'path': path,
          'line': 13,
          'column': 8,
          'message': 'unspecified',
        },
      ],
    });
    const output =
        "$path:13:8: Error: Error when reading "
        "'$dir/IntentionallyMissingFile.dart': No such file or directory";
    expect(matchesNegative(test, 254, output), isTrue);
    expect(matchesNegative(test, 255, output), isFalse);
    for (final bad in [
      output.replaceFirst('IntentionallyMissingFile', 'unexpected'),
      output.replaceFirst('13:8', '14:8'),
      output.replaceFirst('No such file or directory', 'Permission denied'),
      '$output\nUnhandled exception',
      '$output\n$path:13:9: Error: Error when reading another file',
      '$path:13:8: Error: Unexpected token',
    ]) {
      expect(matchesNegative(test, 254, bad), isFalse, reason: bad);
    }
    final other = UpstreamCase({...test.data, 'id': '$id/other'});
    expect(matchesNegative(other, 254, output), isFalse);
  });

  test('an intentionally absent import in an expanded multitest', () {
    const dir = 'out/ReleaseARM/generated_tests/language/library';
    const path = '$dir/library_test_01.dart';
    final test = example('language', {
      'id': 'language/library/library_test/01',
      'path': path,
      'multitest': '01',
      'kind': 'compileError',
    });
    const output =
        "$path:8:8: Error: Error when reading "
        "'$dir/nonexistent_library.dart': No such file or directory";
    expect(matchesNegative(test, 254, output), isTrue);
    expect(
      matchesNegative(test, 254, output.replaceFirst(':8:', ':9:')),
      isFalse,
    );
    expect(matchesNegative(test, 254, '$output\n$output'), isFalse);
  });

  test('negative diagnostics must be from the right file and line', () {
    final negative = example('language', {
      'kind': 'compileError',
      'diagnostics': [
        {
          'source': 'cfe',
          'warning': false,
          'path': 'tests/language/example_test.dart',
          'line': 7,
          'column': 3,
          'message': 'unspecified',
        },
      ],
    });
    const output =
        'tests/language/example_test.dart:7:8: Error: Expected a name';
    expect(matchesNegative(negative, 254, output), isTrue);
    expect(matchesNegative(negative, 255, output), isFalse);
    expect(
      matchesNegative(negative, 254, output.replaceFirst(':7:', ':8:')),
      isFalse,
    );
    expect(
      matchesNegative(negative, 254, output.replaceFirst('example', 'other')),
      isFalse,
    );
    expect(
      matchesNegative(negative, 254, '$output\nUnhandled exception'),
      isFalse,
    );
    expect(
      matchesNegative(
        negative,
        254,
        '$output\nError when reading another file',
      ),
      isFalse,
    );
    final exact = example('language', {
      'diagnostics': [
        {...negative.cfeErrors.single, 'message': 'Expected a name'},
      ],
    });
    expect(matchesNegative(exact, 254, output), isFalse);
    expect(
      matchesNegative(exact, 254, output.replaceFirst(':8:', ':3:')),
      isTrue,
    );
    final kernel = 'a' * 64, platform = 'b' * 64;
    List<String> check(JsonObject row) => negativeProblems(
      cases: [negative],
      mode: mode,
      kernelSha256: kernel,
      platformSha256: platform,
      report: {
        'schema': 1,
        'mode': 'aot',
        'inventorySha256': pinnedSuiteDigests[mode],
        'kernelSha256': kernel,
        'platformSha256': platform,
        'results': [
          {'id': negative.id, ...row},
        ],
      },
    );
    expect(check({'outcome': 'compile-error', 'exitCode': 254}), isEmpty);
    expect(check({'outcome': 'compile-error', 'exitCode': 255}), isNotEmpty);
    expect(check({'outcome': 'mismatch', 'exitCode': 254}), isNotEmpty);
    expect(check({'outcome': 'upstream-excluded'}), isNotEmpty);
  });
}

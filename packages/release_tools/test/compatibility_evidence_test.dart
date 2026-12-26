import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:release_tools/src/compatibility_evidence.dart';
import 'package:release_tools/src/conformance/bounded_file.dart';
import 'package:release_tools/src/conformance/device_progress.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:release_tools/src/conformance/qualification.dart';
import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:release_tools/src/fixture_receipt.dart';
import 'package:test/test.dart';

void main() {
  final sdk = 'a' * 64;
  final compile = 'b' * 64;
  final goldens = {
    'exit_code': ['exit:3', 'partial line'],
    'platform': ['os:ctr', 'stderr line'],
    'romfs': ['asset'],
    'ffi_interop': [
      'abi-oracle:true:true:true:true',
      'exec-features:luma-required:luma-required',
    ],
  };
  var sequence = 0;
  JsonObject device(QualificationEnvironment environment) {
    final key = environment.key;
    final hardware = environment != QualificationEnvironment.azaharAot;
    final jit = environment == QualificationEnvironment.consoleJit;

    JsonObject receipt(
      String name, {
      int? passed,
      bool missing = false,
      List<String>? lines,
      String? artifact,
    }) {
      final id = (++sequence).toRadixString(16).padLeft(32, '0');
      return {
        'mode': jit ? 'jit' : 'aot',
        'environment': hardware ? 'hardware' : 'azahar',
        'schema': 2,
        'fixture': passed == null ? name : '$name-test',
        'sdk_manifest_sha256': sdk,
        'run_id': id,
        'build_id': id * 2,
        'artifact_sha256': artifact ?? id * 2,
        'outcome': name == 'exit_code' ? 'fail' : 'pass',
        'cleanup': 'pass',
        'command_exit': name == 'exit_code' ? 3 : (missing ? 1 : 0),
        if (name == 'exit_code') 'exit_code': 3,
        if (name == 'platform') 'stderr': ['stderr line'],
        if (passed != null) ...{
          'test_exit_code': missing ? 1 : 0,
          'tests_passed': passed,
          'tests_failed': missing ? 1 : 0,
          'tests_skipped': 0,
          if (missing)
            'errors': ['PathNotFoundException: missing-qualification-file.txt'],
        },
        'stdout': ?lines,
      };
    }

    JsonObject row(JsonObject runs) => {'result': 'pass', 'runs': runs};
    return {
      'environment': key,
      'sdk_manifest_sha256': sdk,
      'fixtures': <String, Object?>{
        for (final entry in goldens.entries)
          entry.key: row({
            'program': receipt(
              entry.key,
              lines: goldenOutput(entry.key, entry.value, console: hardware),
            ),
          }),
        'standard_input': row({
          'program': receipt(
            'standard_input',
            lines: ['1:café', '2:雪', 'eof:2'],
          ),
          'test': receipt('standard_input', passed: 1),
        }),
        'dartbrew_test': row({'test': receipt('dartbrew_test', passed: 2)}),
        'created_project_test': row({
          'template': receipt('created_project_test', passed: 3),
          'missing_file': receipt(
            'created_project_test',
            passed: 0,
            missing: true,
          ),
        }),
        'package_entry': row({
          'compile_sha256': compile,
          for (final args in argumentVariants.entries)
            args.key: receipt(
              'package_entry',
              artifact: compile,
              lines: packageOutput(args.value),
            ),
          'test': receipt('package_entry', passed: 2),
        }),
        'network_stack': row({
          'network': receipt('network_stack', lines: networkOutput),
        }),
        'snake': row({
          'test': {
            ...receipt('snake', passed: 2),
            'test_path': 'test/io_test.dart',
            'entry_point': hardware
                ? 'test/paired_io.dart'
                : 'test/io_test.dart',
            'test_source_sha256': snakeIoSha256,
          },
        }),
        if (hardware) ...{
          'hooks_sqlite': row({
            'sqlite': receipt('hooks_sqlite', lines: sqliteOutput),
          }),
          'scheduling_probe': row({
            'probe': receipt(
              'scheduling_probe',
              lines: [
                'schedule:workers=2 progress=8 pulses=24 '
                    'jitter_us=99999 echoes=20 slowest_us=199999',
              ],
            ),
          }),
          'resource_probe': row({
            'probe': receipt(
              'resource_probe',
              lines: [
                'memory:baseline=130084864 peak=130097152 retained=23592960',
                'children:live=32 peak=130105344',
                'threads:initial=8 peak=12 quota=32',
                'oom:true:true',
                'isolates:true:true:true',
              ],
            ),
          }),
        } else
          'hooks_sqlite': {
            'result': 'not_applicable',
            'reason': 'Requires Luma3DS',
          },
        if (jit)
          'kernel_uri': row({
            'kernel': receipt('kernel_uri', lines: kernelOutput),
          }),
      },
    };
  }

  late Map<String, JsonObject> evidence;
  JsonObject rows(String key) => evidence[key]!['fixtures']! as JsonObject;
  JsonObject run(String name, String route, {String key = 'console_jit'}) {
    final row = rows(key)[name]! as JsonObject;
    return (row['runs']! as JsonObject)[route]! as JsonObject;
  }

  void reset() {
    evidence = {
      for (final e in QualificationEnvironment.values) e.key: device(e),
    };
  }

  setUp(reset);
  List<String> check() =>
      deviceEvidenceProblems(evidence, {sdk}, goldens: goldens);

  test('one SDK can qualify three fully independent sets of receipts', () {
    expect(check(), isEmpty);
    evidence['console_jit']!['sdk_manifest_sha256'] = 'e' * 64;
    expect(check(), isNotEmpty);
  });

  test('all three environments must pass both original snake tests', () {
    run('snake', 'test')['test_source_sha256'] = '1' * 64;
    expect(check(), contains(contains('source differs')));
    reset();
    run('snake', 'test')['entry_point'] = 'test/other.dart';
    expect(check(), isNotEmpty);
    reset();
    run('snake', 'test')['tests_passed'] = 1;
    expect(check(), isNotEmpty);
    reset();
    run('snake', 'test', key: 'azahar_aot')['test_path'] =
        'test/other_test.dart';
    expect(check(), isNotEmpty);
  });

  test(
    'terminal input must survive run and test, in order and through EOF',
    () {
      for (final lines in [
        ['1:雪', '2:café', 'eof:2'],
        ['1:café', '2:雪'],
      ]) {
        run('standard_input', 'program')['stdout'] = lines;
        expect(check(), contains(contains('standard_input/program')));
        reset();
      }
      run('standard_input', 'test')['tests_passed'] = 0;
      expect(check(), isNotEmpty);
    },
  );

  test('each feature needs its own terminal, artifact and environment', () {
    for (final entry in <String, Object?>{
      'mode': 'aot',
      'environment': 'azahar',
      'cleanup': null,
      'reason': 'timeout',
      'outcome': 'fail',
      'artifact_sha256': 'broken',
      'sdk_manifest_sha256': 'e' * 64,
      'run_id': run('platform', 'program')['run_id'],
      'stdout': ['wrong bytes'],
    }.entries) {
      run('romfs', 'program')[entry.key] = entry.key == 'run_id'
          ? run('platform', 'program')['run_id']
          : entry.value;
      expect(check(), isNotEmpty, reason: entry.key);
      reset();
    }
    run('exit_code', 'program')['exit_code'] = 0;
    expect(check(), isNotEmpty);
  });

  test(
    'package parity binds all argument variants and a separate test build',
    () {
      for (final route in argumentVariants.keys) {
        run('package_entry', route)['artifact_sha256'] = 'f' * 64;
        expect(check(), isNotEmpty);
        reset();
      }
      for (final entry in <String, Object?>{
        'artifact_sha256': compile,
        'tests_skipped': 1,
        'tests_failed': 1,
        'tests_passed': 1,
        'run_id': run('package_entry', 'run')['run_id'],
      }.entries) {
        final testRun = run('package_entry', 'test');
        testRun[entry.key] = entry.key == 'run_id'
            ? run('package_entry', 'run')['run_id']
            : entry.value;
        expect(check(), isNotEmpty, reason: entry.key);
        reset();
      }
      run('package_entry', 'unicode')['stdout'] = packageOutput([]);
      expect(check(), isNotEmpty);
    },
  );

  test('independent hardware proofs cannot be replaced by emulator checks', () {
    for (final name in [
      'snake',
      'network_stack',
      'hooks_sqlite',
      'kernel_uri',
      'resource_probe',
      'scheduling_probe',
      'ffi_interop',
    ]) {
      rows('console_jit').remove(name);
      expect(check(), isNotEmpty, reason: name);
      reset();
    }
    run('ffi_interop', 'program')['stdout'] = goldens['ffi_interop'];
    expect(check(), isNotEmpty);
  });

  test('requires busy workers, complete samples and both latency bounds', () {
    for (final replacement in {
      'workers=2': 'workers=1',
      'progress=8': 'progress=1',
      'pulses=24': 'pulses=19',
      'jitter_us=99999': 'jitter_us=100000',
      'echoes=20': 'echoes=19',
      'slowest_us=199999': 'slowest_us=200000',
    }.entries) {
      final probe = run('scheduling_probe', 'probe', key: 'console_aot');
      final sample = (probe['stdout']! as List<String>).single;
      probe['stdout'] = [
        sample.replaceFirst(replacement.key, replacement.value),
      ];
      expect(check(), isNotEmpty, reason: replacement.value);
      reset();
    }
  });

  test(
    'the template error must be an ordinary missing file, and limits must be measured',
    () {
      run('created_project_test', 'missing_file')['errors'] = [
        'UnsupportedError',
      ];
      expect(check(), isNotEmpty);
      reset();
      run('resource_probe', 'probe')['stdout'] = [
        'oom:true:true',
        'isolates:true:true:true',
      ];
      expect(check(), isNotEmpty);
    },
  );

  test(
    'summarizeIlReport and summarizeNegativeReport compute exact totals',
    () {
      final il = summarizeIlReport({
        'mode': 'aot',
        'inventorySha256': 'a' * 64,
        'kernelSha256': 'b' * 64,
        'snapshotSha256': 'c' * 64,
        'platformSha256': 'd' * 64,
        'results': [
          {'id': '1', 'outcome': 'pass'},
          {'id': '2', 'outcome': 'fail'},
        ],
      }, reportSha256: 'e' * 64);
      expect(il['passed'], 1);
      expect(il['total'], 2);
      expect(il['report_sha256'], 'e' * 64);

      final negative = summarizeNegativeReport({
        'mode': 'aot',
        'inventorySha256': 'a' * 64,
        'kernelSha256': 'b' * 64,
        'platformSha256': 'd' * 64,
        'results': [
          {'id': '1', 'outcome': 'compile-error'},
          {'id': '2', 'outcome': 'upstream-excluded'},
          {'id': '3', 'outcome': 'mismatch'},
        ],
      }, reportSha256: 'f' * 64);
      expect(negative['matched'], 1);
      expect(negative['excluded'], 1);
      expect(negative['mismatches'], 1);
      expect(negative['total'], 3);
    },
  );

  test(
    'negativeReportProblems rejects forged compile-error and excluded rows even with mismatches',
    () {
      final caseA = UpstreamCase({
        'id': 'language/a',
        'suite': 'language',
        'path': 'tests/language/a.dart',
        'kind': 'compileError',
      });
      final caseB = UpstreamCase({
        'id': 'language/b',
        'suite': 'language',
        'path': 'tests/language/b.dart',
        'kind': 'compileError',
        'expected': ['SkipByDesign'],
      });
      List<String> check(List<JsonObject> results) => negativeReportProblems(
        cases: [caseA, caseB],
        mode: ConformanceMode.aot,
        report: {
          'schema': 1,
          'mode': 'aot',
          'inventorySha256': pinnedSuiteDigests[ConformanceMode.aot],
          'kernelSha256': 'a' * 64,
          'platformSha256': 'b' * 64,
          'results': results,
        },
        kernelSha256: 'a' * 64,
        platformSha256: 'b' * 64,
        allowMismatches: true,
      );
      expect(
        check([
          {'id': 'language/a', 'outcome': 'mismatch', 'exitCode': 254},
          {
            'id': 'language/b',
            'outcome': 'upstream-excluded',
            'reason': 'Pinned SDK status SkipByDesign',
          },
        ]),
        isEmpty,
      );
      expect(
        check([
          {'id': 'language/a', 'outcome': 'compile-error', 'exitCode': 0},
          {'id': 'language/b', 'outcome': 'mismatch', 'exitCode': 254},
        ]),
        contains(contains('language/a')),
      );
      expect(
        check([
          {
            'id': 'language/a',
            'outcome': 'upstream-excluded',
            'reason': 'fake',
          },
          {'id': 'language/b', 'outcome': 'mismatch', 'exitCode': 254},
        ]),
        contains(contains('language/a')),
      );
    },
  );

  test(
    'readBoundedTextFile enforces maxBytes during gzip chunk expansion',
    () async {
      final dir = Directory.systemTemp.createTempSync('gzip-bound-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, 'bomb.json.gz'))
        ..writeAsBytesSync(gzip.encode(utf8.encode('a' * 200000)));
      expect(file.lengthSync(), lessThan(4096));
      await expectLater(
        readBoundedTextFile(file, compressed: true, maxBytes: 4096),
        throwsFormatException,
      );
    },
  );

  test(
    'readDeviceProgress skips blank lines and rejects wrong field types with FormatException',
    () async {
      final dir = Directory.systemTemp.createTempSync('progress-type-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final inv = 'a' * 64;
      final sdkSha = 'b' * 64;
      final file = File(p.join(dir.path, 'progress.jsonl'))
        ..writeAsStringSync(
          '\n   \n${jsonEncode({
            'inventorySha256': inv,
            'sdkManifestSha256': sdkSha,
            'mode': 'aot',
            'environment': 'hardware',
            'fingerprint': 'c' * 64,
            'outcomes': [
              {
                'id': 'corelib/test',
                'actual': 'pass',
                'matched': true,
                'disposition': 'runnable',
                'duration_ms': 'not-an-int',
                'batch': {'run_id': '1' * 32, 'artifact_sha256': 'd' * 64, 'sdk_manifest_sha256': sdkSha, 'count': 1},
              },
            ],
          })}\n',
        );
      await expectLater(
        readDeviceProgress(
          file: file,
          inventoryDigest: inv,
          sdkManifestDigest: sdkSha,
          mode: ConformanceMode.aot,
          environment: ConformanceEnvironment.hardware,
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'verifiedSource resolves symlinked SDK root and reads canonical file',
    () {
      final dir = Directory.systemTemp.createTempSync('sdk-link-test-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final realSdk = Directory(p.join(dir.path, 'real'))..createSync();
      final source = File(p.join(realSdk.path, 'tests', 'corelib', 'a.dart'))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      final linkPath = p.join(dir.path, 'linked');
      if (Platform.isWindows) {
        final result = Process.runSync('cmd', [
          '/c',
          'mklink',
          '/J',
          linkPath,
          realSdk.path,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        addTearDown(() {
          final link = Link(linkPath);
          if (link.existsSync()) link.deleteSync();
        });
      } else {
        Link(linkPath).createSync(realSdk.path);
      }
      final testCase = UpstreamCase({
        'id': 'corelib/a',
        'suite': 'corelib',
        'path': 'tests/corelib/a.dart',
        'kind': 'pass',
        'sourceSha256': sha256.convert(source.readAsBytesSync()).toString(),
      });
      expect(testCase.verifiedSource(Directory(linkPath)).existsSync(), isTrue);
    },
  );
}

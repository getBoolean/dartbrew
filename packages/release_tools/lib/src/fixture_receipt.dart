import 'dart:convert';

import 'conformance/qualification.dart';
import 'conformance/upstream_inventory.dart';

/// Bind the stream, on-disk executable and extracted SDK to the same run.
JsonObject fixtureReceipt({
  required JsonObject identity,
  required JsonObject verdict,
  required String artifact,
  required String sdkManifest,
  required String mode,
  required String environment,
  required int commandExit,
  required List<String> output,
  int expectedExit = 0,
  ({int passed, int failed})? tests,
}) {
  final runId = identity['run_id'];
  if (!isRunId(runId) ||
      verdict['run_id'] != runId ||
      identity['environment'] != environment ||
      identity['mode'] != mode ||
      identity['schema'] != 2 ||
      !isDigest(identity['build_id']) ||
      !isDigest(artifact) ||
      identity['artifact_sha256'] != artifact ||
      verdict['artifact_sha256'] != artifact ||
      !isDigest(sdkManifest) ||
      verdict['sdk_manifest_sha256'] != sdkManifest) {
    throw const FormatException('Device identity, application or SDK mismatch');
  }
  if (verdict['cleanup'] != 'pass' || verdict['reason'] != null) {
    throw const FormatException('Missing clean terminal evidence');
  }
  for (final key in const [
    'environment',
    'mode',
    'schema',
    'build_id',
    'fixture',
  ]) {
    if (verdict.containsKey(key) && verdict[key] != identity[key]) {
      throw FormatException('Verdict $key differs from run identity');
    }
  }
  final receipt = {...identity, ...verdict, 'command_exit': commandExit};
  if (tests != null) {
    final exit = tests.failed == 0 ? 0 : 1;
    if (commandExit != exit ||
        verdict['test_exit_code'] != exit ||
        verdict['outcome'] != 'pass' ||
        (verdict['exit_code'] ?? 0) != 0) {
      throw const FormatException('Unexpected test or program exit');
    }
    return {...receipt, ..._testCounts(output, tests)};
  }
  if (commandExit != expectedExit ||
      (verdict['exit_code'] ?? 0) != expectedExit ||
      verdict['outcome'] != (expectedExit == 0 ? 'pass' : 'fail') ||
      verdict.containsKey('test_exit_code') ||
      output.isEmpty) {
    throw const FormatException('Unexpected program exit or missing verdict');
  }
  final stream = jsonDecode(output.last);
  if (stream is! JsonObject ||
      stream.length != verdict.length - 1 ||
      stream.containsKey('cleanup') ||
      !stream.keys.every(
        (key) => verdict.containsKey(key) && verdict[key] == stream[key],
      )) {
    throw const FormatException('Console verdict differs from on-disk receipt');
  }
  return {...receipt, 'stdout': output.take(output.length - 1).toList()};
}

JsonObject _testCounts(
  List<String> output,
  ({int passed, int failed}) expected,
) {
  final events = [for (final line in output) jsonDecode(line) as JsonObject];
  if (events.isEmpty ||
      events.first['type'] != 'start' ||
      events.last['type'] != 'done' ||
      events.last['success'] != (expected.failed == 0) ||
      events.where((e) => e['type'] == 'done').length != 1) {
    throw const FormatException('Incomplete test event stream');
  }
  final ids = <int>{};
  final finished = <int>{};
  var passed = 0;
  var failed = 0;
  var skipped = 0;
  final errors = <String>[];
  for (final event in events) {
    switch (event['type']) {
      case 'testStart':
        if (event['test'] case {'id': final int id} when ids.add(id)) continue;
        throw const FormatException('Missing or duplicate test ID');
      case 'testDone':
        final id = event['testID'];
        if (id is! int || !ids.contains(id) || !finished.add(id)) {
          throw const FormatException('Unpaired test result');
        }
        if (event['skipped'] == true) {
          skipped++;
        } else if (event['result'] == 'success') {
          if (event['hidden'] != true) passed++;
        } else if (event['result'] == 'failure' || event['result'] == 'error') {
          failed++;
        } else {
          throw const FormatException('Missing test result');
        }
      case 'error':
        errors.add('${event['error']}');
    }
  }
  if (ids.length != finished.length ||
      passed != expected.passed ||
      failed != expected.failed ||
      skipped != 0 ||
      (failed == 0 && errors.isNotEmpty)) {
    throw FormatException(
      'Incomplete or unexpected test results ($passed passed, $failed failed, $skipped skipped)',
    );
  }
  return {
    'tests_passed': passed,
    'tests_failed': failed,
    'tests_skipped': skipped,
    if (errors.isNotEmpty) 'errors': errors,
  };
}

/// Where a release is qualified; every feature needs a result for each.
enum QualificationEnvironment {
  consoleAot('console_aot'),
  consoleJit('console_jit'),
  azaharAot('azahar_aot');

  /// The environment's key in a feature's `results`.
  final String key;

  const QualificationEnvironment(this.key);
}

/// The remaining features use golden text under test/expected.
const projectFixtures = {
  'created_project_test',
  'dartbrew_test',
  'package_entry',
  'hooks_sqlite',
  'network_stack',
  'snake',
  'standard_input',
};

/// The original two-test file from the November 2026 console run.
const snakeIoSha256 =
    '583f2bf6a7d4db71da660c77907bc6e1a88f8fe892bc373556e2573f51817ef0';

const snakeTestPath = 'test/io_test.dart';
String snakeEntryPoint({required bool console}) =>
    console ? 'test/paired_io.dart' : snakeTestPath;

const argumentVariants = {
  'run': ['one two', '--flag', ''],
  'unicode': ['two words', 'café 雪', '', '--ctr-run=x'],
  'empty': <String>[],
};

List<String> packageOutput(List<String> args) => [
  'branch:io',
  'define:ctr||x=y',
  'asset:romfs-ok',
  'args:${jsonEncode(args)}',
];

const terminalOutput = ['1:café', '2:雪', 'eof:2'];
const networkOutput = [
  'https:verified workers:2 sum:30',
  'shelf:ready:17527',
  'shelf:received',
];
const sqliteOutput = ['sqlite:version=3055000', 'sqlite:sum=42'];
const kernelOutput = [
  'kernel-uri:reject-file',
  'kernel-uri:reject-https',
  'kernel-uri:copy',
  'kernel-uri:spawn',
  'kernel-uri:nested:42',
];

List<String> goldenOutput(
  String name,
  List<String> lines, {
  required bool console,
}) => [
  for (final line in lines)
    if (name == 'platform' && line == 'stderr line')
      ...<String>[]
    else if (console &&
        name == 'ffi_interop' &&
        line == 'exec-features:luma-required:luma-required')
      'exec-features:supported:supported'
    else
      line,
];

bool reportsMissingFile(Object? errors) =>
    errors is List<Object?> &&
    errors.length == 1 &&
    errors.single is String &&
    (errors.single as String).contains('PathNotFoundException') &&
    (errors.single as String).contains('missing-qualification-file.txt') &&
    !(errors.single as String).contains('not supported on CTR');

bool measuredScheduling(Object? raw) {
  if (raw case [final String line]) {
    final match = RegExp(
      r'^schedule:workers=2 progress=(\d+) pulses=(\d+) '
      r'jitter_us=(\d+) echoes=20 slowest_us=(\d+)$',
    ).firstMatch(line);
    if (match == null) return false;
    final values = [for (var i = 1; i <= 4; i++) int.tryParse(match[i]!) ?? -1];
    return values[0] >= 2 &&
        values[1] >= 20 &&
        values[2] >= 0 &&
        values[2] < 100000 &&
        values[3] > 0 &&
        values[3] < 200000;
  }
  return false;
}

bool measuredLimits(Object? raw) {
  if (raw is! List<Object?> || !raw.every((s) => s is String)) return false;
  final lines = raw.cast<String>();
  List<int> numbers(String pattern) {
    final matches = lines.map(RegExp(pattern).firstMatch).nonNulls.toList();
    if (matches.length != 1) return [];
    final m = matches.single;
    return [for (var i = 1; i <= m.groupCount; i++) int.tryParse(m[i]!) ?? -1];
  }

  if (lines.length != 5 ||
      !lines.contains('oom:true:true') ||
      !lines.contains('isolates:true:true:true')) {
    return false;
  }
  final mem = numbers(r'^memory:baseline=(\d+) peak=(\d+) retained=(\d+)$');
  final children = numbers(r'^children:live=32 peak=(\d+)$');
  final threads = numbers(r'^threads:initial=(\d+) peak=(\d+) quota=(\d+)$');
  return mem.length == 3 &&
      mem.first > 0 &&
      mem[1] >= mem.first &&
      mem.last > 0 &&
      children.length == 1 &&
      children.first >= mem.first &&
      threads.length == 3 &&
      threads.first > 0 &&
      threads[1] >= threads.first &&
      threads.last >= threads[1];
}

import 'dart:convert';

import 'package:release_tools/src/conformance/upstream_inventory.dart';
import 'package:release_tools/src/fixture_receipt.dart';
import 'package:test/test.dart';

void main() {
  final artifact = 'a' * 64;
  final manifest = 'b' * 64;
  final id = 'c' * 32;
  final identity = {
    'schema': 2,
    'run_id': id,
    'mode': 'aot',
    'environment': 'azahar',
    'artifact_sha256': artifact,
    'build_id': 'd' * 64,
  };
  final verdict = {
    'run_id': id,
    'outcome': 'pass',
    'reason': null,
    'cleanup': 'pass',
    'sdk_manifest_sha256': manifest,
    'artifact_sha256': artifact,
  };

  JsonObject receipt({
    JsonObject? run,
    JsonObject? device,
    List<String>? output,
    int code = 0,
    int expectedExit = 0,
    ({int passed, int failed})? tests,
  }) {
    final terminal = device ?? verdict;
    return fixtureReceipt(
      identity: run ?? identity,
      verdict: terminal,
      artifact: artifact,
      sdkManifest: manifest,
      mode: 'aot',
      environment: 'azahar',
      commandExit: code,
      expectedExit: expectedExit,
      output:
          output ??
          [
            'hello',
            jsonEncode({...terminal}..remove('cleanup')),
          ],
      tests: tests,
    );
  }

  test('retains the output and the identity of a verified run', () {
    final row = receipt();
    expect(row['stdout'], ['hello']);
    expect(row['run_id'], id);
    expect(row['cleanup'], 'pass');
  });

  test('the program exiting 3 needs exit 3 on both sides and cleanup', () {
    final fail = {...verdict, 'outcome': 'fail', 'exit_code': 3};
    expect(receipt(device: fail, code: 3, expectedExit: 3)['exit_code'], 3);
    expect(
      () => receipt(device: fail, code: 1, expectedExit: 3),
      throwsFormatException,
    );
    expect(
      () => receipt(
        device: {...fail, 'cleanup': 'fail'},
        code: 3,
        expectedExit: 3,
      ),
      throwsFormatException,
    );
    expect(() => receipt(device: fail, code: 3), throwsFormatException);
  });

  test('other modes, runs and SDKs cannot supply a missing receipt', () {
    for (final entry in {
      'schema': 1,
      'environment': 'hardware',
      'mode': 'jit',
      'build_id': null,
      'run_id': 'e' * 32,
      'artifact_sha256': 'e' * 64,
    }.entries) {
      expect(
        () => receipt(run: {...identity, entry.key: entry.value}),
        throwsFormatException,
      );
    }
    for (final entry in {
      'sdk_manifest_sha256': 'f' * 64,
      'reason': 'incomplete',
      'cleanup': null,
      'outcome': 'incomplete',
      'run_id': 'f' * 32,
      'artifact_sha256': 'f' * 64,
    }.entries) {
      expect(
        () => receipt(device: {...verdict, entry.key: entry.value}),
        throwsFormatException,
      );
    }
    expect(() => receipt(output: ['hello', '{}']), throwsFormatException);
    for (final entry in <String, Object?>{
      'build_id': 'f' * 64,
      'environment': 'hardware',
      'mode': 'jit',
      'schema': 1,
    }.entries) {
      expect(
        () => receipt(device: {...verdict, entry.key: entry.value}),
        throwsFormatException,
        reason: entry.key,
      );
    }
  });

  final events = [
    {'type': 'start'},
    {
      'type': 'testStart',
      'test': {'id': 1},
    },
    {'type': 'testDone', 'testID': 1, 'result': 'success'},
    {'type': 'done', 'success': true},
  ];
  JsonObject check(List<JsonObject> rows, {bool negative = false}) => receipt(
    device: {...verdict, 'test_exit_code': negative ? 1 : 0},
    tests: negative ? (passed: 0, failed: 1) : (passed: 1, failed: 0),
    output: rows.map(jsonEncode).toList(),
    code: negative ? 1 : 0,
  );

  test('empty, hidden and skipped tests cannot satisfy a fixture', () {
    expect(() => check([events.first, events.last]), throwsFormatException);
    for (final field in ['hidden', 'skipped']) {
      expect(
        () => check([
          events.first,
          events[1],
          {...events[2], field: true},
          events.last,
        ]),
        throwsFormatException,
      );
    }
  });

  test('counts visible successes and records deliberate error diagnostics', () {
    expect(check(events)['tests_passed'], 1);
    final failed = check([
      events.first,
      events[1],
      {'type': 'error', 'testID': 1, 'error': 'PathNotFoundException'},
      {...events[2], 'result': 'error'},
      {'type': 'done', 'success': false},
    ], negative: true);
    expect(failed['tests_failed'], 1);
    expect(failed['errors'], ['PathNotFoundException']);
  });

  test('test session success cannot hide incomplete or duplicate events', () {
    for (final rows in [
      events.skip(1).toList(),
      events.take(3).toList(),
      [...events, events.last],
      [events.first, events[2], events.last],
      [events.first, events[1], events.last],
      [...events.take(3), events[2], events.last],
      for (final field in ['hidden', 'skipped'])
        [
          events.first,
          events[1],
          {...events[2], field: true},
          events.last,
        ],
      [
        events.first,
        events[1],
        {...events[2], 'testID': 17},
        events.last,
      ],
    ]) {
      expect(() => check(rows), throwsFormatException);
    }
  });
}

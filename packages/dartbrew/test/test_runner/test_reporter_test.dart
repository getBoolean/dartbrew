import 'dart:convert';

import 'package:dartbrew/src/test_runner/reporter.dart';
import 'package:test/test.dart';

import '../support/test_events.dart';

typedef _Report = ({int code, String out, String err});

_Report _render(
  List<String> lines, {
  bool json = false,
  int suites = 1,
  int runExitCode = 0,
  String? runMessage,
  void Function(TestSession session)? before,
}) {
  final out = StringBuffer();
  final err = StringBuffer();
  final session = TestSession(
    json ? JsonRenderer(out, err, pid: 42) : CompactRenderer(out),
    elapsed: () => Duration.zero,
  )..begin(suites);
  before?.call(session);
  for (final line in lines) {
    session.addOutput(line);
  }
  final code = session.finish(runExitCode: runExitCode, runMessage: runMessage);
  return (code: code, out: out.toString(), err: err.toString());
}

/// Checks [event] against the required fields of the public JSON reporter
/// schema (`pkgs/test/doc/json_reporter.schema.json`).
void _expectProtocolEvent(Map<String, Object?> event) {
  void has(Map<Object?, Object?> map, Map<String, bool Function(Object?)> f) {
    f.forEach((key, valid) {
      expect(map.containsKey(key), isTrue, reason: '$key missing in $map');
      expect(valid(map[key]), isTrue, reason: '$key invalid in $map');
    });
  }

  bool isInt(Object? v) => v is int && v >= 0;
  bool isBool(Object? v) => v is bool;
  bool isString(Object? v) => v is String;
  bool isStringOrNull(Object? v) => v == null || v is String;
  bool isMetadata(Object? v) =>
      v is Map && v['skip'] is bool && isStringOrNull(v['skipReason']);
  bool isLine(Object? v) => v == null || (v is int && v >= 1);
  final entry = <String, bool Function(Object?)>{
    'id': isInt,
    'suiteID': isInt,
    'metadata': isMetadata,
    'line': isLine,
    'column': isLine,
    'url': isStringOrNull,
  };

  has(event, {'type': isString, 'time': isInt});
  switch (event['type']) {
    case 'start':
      has(event, {
        'protocolVersion': (v) => v is String && v.startsWith('0.1.'),
        'runnerVersion': isStringOrNull,
        'pid': isInt,
      });
    case 'allSuites':
      has(event, {'count': isInt});
    case 'suite':
      has(event['suite'] as Map, {
        'id': isInt,
        'platform': isStringOrNull,
        'path': isString,
      });
    case 'group':
      has(event['group'] as Map, {
        ...entry,
        'name': isStringOrNull,
        'testCount': isInt,
      });
    case 'testStart':
      has(event['test'] as Map, {
        ...entry,
        'name': isString,
        'groupIDs': (v) => v is List && v.every(isInt),
      });
    case 'print':
      has(event, {
        'testID': isInt,
        'message': isString,
        'messageType': (v) => v == 'print' || v == 'skip',
      });
    case 'error':
      has(event, {
        'testID': isInt,
        'error': isString,
        'stackTrace': isString,
        'isFailure': isBool,
      });
    case 'testDone':
      has(event, {
        'testID': isInt,
        'result': (v) => const ['success', 'failure', 'error'].contains(v),
        'hidden': isBool,
        'skipped': isBool,
      });
    case 'done':
      has(event, {'success': isBool});
    default:
      fail('Unexpected event type in $event');
  }
}

void main() {
  test('three passing tests end with "All tests passed!" and exit 0', () {
    final r = _render(RecordedStream.passing(3).lines);

    expect(r.code, 0);
    final lines = const LineSplitter().convert(r.out);
    expect(lines, [
      '00:00 +0: test/a_test.dart: test 1',
      '00:00 +1: test/a_test.dart: test 2',
      '00:00 +2: test/a_test.dart: test 3',
      '00:00 +3: All tests passed!',
    ]);
  });

  test('a subprocess spawn names processes as unsupported, 1 passed 1 '
      'failed, exit 1', () {
    final r = _render(RecordedStream.unsupportedProcess().lines);

    expect(r.code, 1);
    expect(
      r.out,
      contains(
        '00:00 +1 -1: test/proc_test.dart: spawns [E]\n'
        '  processes is not supported on CTR.\n'
        '  ProcessException: Process is not supported on CTR (dart:io)',
      ),
    );
    expect(r.out, endsWith('00:00 +1 -1: Some tests failed.\n'));
  });

  test('assertion failures are never attributed to an area', () {
    final stream = RecordedStream();
    final suite = stream.suite('test/a_test.dart');
    final id = stream.start(suite, 'compares');
    stream
      ..error(
        id,
        'Expected: <8>',
        isFailure: true,
        stackTrace: 'dart:io/file_impl.dart  _File._openSync',
      )
      ..testDone(id, 'failure')
      ..done();
    final r = _render(stream.lines);

    expect(r.out, isNot(contains('not supported')));
    expect(r.code, 1);
  });

  test('a test using spawnHybridUri is not classified as unsupported', () {
    final stream = RecordedStream();
    final suite = stream.suite('test/hybrid_test.dart');
    final id = stream.start(suite, 'talks to the host');
    stream
      ..error(
        id,
        "Unsupported operation: Can't connect to the test runner.\n"
        'spawnHybridUri() is currently only supported within "dart test".',
        stackTrace:
            'package:test_api/src/scaffolding/spawn_hybrid.dart 109:10  '
            'spawnHybridUri',
      )
      ..testDone(id, 'error')
      ..done();
    final r = _render(stream.lines);

    expect(r.out, isNot(contains('is not supported on CTR')));
    expect(r.code, 1);
  });

  test('KTD10 fallback: a stream ending without done during the third of '
      'five tests fails the remaining three with the area from the last '
      'output', () {
    final names = ['one', 'two', 'three', 'four', 'five'];
    final stream = RecordedStream();
    final suite = stream.suite('test/a_test.dart');
    stream
      ..plan(suite, names)
      ..pass(suite, 'one')
      ..pass(suite, 'two')
      ..start(suite, 'three');
    final r = _render([
      ...stream.lines,
      "Failed to resolve native function 'Process_Start'",
    ], runMessage: 'lost connection');

    expect(r.code, 1);
    expect(r.out, contains('test/a_test.dart: three [E]'));
    expect(r.out, contains('test/a_test.dart: four [E]'));
    expect(r.out, contains('test/a_test.dart: five [E]'));
    expect(
      r.out,
      contains(
        'test/a_test.dart: three [E]\n'
        '  processes is not supported on CTR. The test program stopped after:',
      ),
    );
    expect(
      r.out,
      contains(
        'test/a_test.dart: four [E]\n'
        '  Did not run: the test program stopped during "three": lost '
        'connection',
      ),
    );
    expect(r.out, endsWith('+2 -3: Some tests failed.\n'));
  });

  test('a stopped run with no attributable output fails the remaining tests '
      'with the run\'s reason', () {
    final stream = RecordedStream();
    final suite = stream.suite('test/a_test.dart');
    stream
      ..plan(suite, ['one', 'two'])
      ..start(suite, 'one');
    final r = _render(stream.lines, runMessage: 'lost connection');

    expect(r.code, 1);
    expect(r.out, isNot(contains('not supported')));
    expect(
      r.out,
      contains('The test program stopped before this test finished: lost '),
    );
    expect(r.out, endsWith('+0 -2: Some tests failed.\n'));
  });

  test('a run that fails after done still fails', () {
    final r = _render(
      RecordedStream.passing(1).lines,
      runExitCode: 255,
      runMessage: 'uncaught error',
    );
    expect(r.code, 1);
    expect(r.out, contains('failed after its tests finished: uncaught error'));
  });

  test('--reporter json follows the public protocol with host-added start, '
      'allSuites and done, and drops dartbrew.plan', () {
    final lines = RecordedStream.unsupportedProcess().lines;
    final r = _render([...lines, 'a print outside any test'], json: true);

    expect(r.code, 1);
    final events = [
      for (final line in const LineSplitter().convert(r.out))
        jsonDecode(line) as Map<String, Object?>,
    ];
    events.forEach(_expectProtocolEvent);
    expect(events.first, {
      'type': 'start',
      'protocolVersion': '0.1.1',
      'runnerVersion': null,
      'pid': 42,
      'time': 0,
    });
    expect(events[1], {'type': 'allSuites', 'count': 1, 'time': 0});
    expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    expect(events.map((e) => e['type']), isNot(contains('dartbrew.plan')));
    expect(
      events.where((e) => e['type'] == 'error').single['error'],
      startsWith('processes is not supported on CTR.\n'),
    );
    expect(r.err, 'a print outside any test\n');
  });

  test('host load errors are reported like dart test and keep IDs unique', () {
    final out = StringBuffer();
    final session = TestSession(
      JsonRenderer(out, StringBuffer(), pid: 1),
      elapsed: () => Duration.zero,
    )..begin(2);
    session.loadError('test/bad_test.dart', "bad_test.dart:1:5: Error: ';'");
    expect(session.nextId, 2);
    session
      ..addOutput(
        // A device stream generated with firstId: 2.
        (RecordedStream(firstId: 2)..suite('test/a_test.dart')).lines.single,
      )
      ..finish();
    final events = [
      for (final line in const LineSplitter().convert(out.toString()))
        jsonDecode(line) as Map<String, Object?>,
    ];
    events.forEach(_expectProtocolEvent);
    final error = events.firstWhere((e) => e['type'] == 'error');
    expect(error['error'], startsWith('Failed to load "test/bad_test.dart":'));
    final compact = _render(
      [],
      before: (s) => s.loadError('test/bad_test.dart', 'Error: oops'),
    );
    expect(compact.out, contains('+0 -1: loading test/bad_test.dart [E]'));
  });

  test('no tests ran exits 79', () {
    final stream = RecordedStream();
    stream
      ..plan(stream.suite('test/a_test.dart'), [])
      ..done();
    final r = _render(stream.lines);
    expect(r.code, noTestsRanExitCode);
    expect(r.out, endsWith('No tests ran.\n'));
  });

  group('a stopped session', () {
    TestSession stopped(TestRenderer renderer) {
      final stream = RecordedStream();
      final suite = stream.suite('test/a_test.dart');
      stream.start(suite, 'one');
      return TestSession(renderer, elapsed: () => Duration.zero)
        ..begin(1)
        ..addOutput(stream.lines.join('\n'))
        ..stop();
    }

    test('ends the JSON report with an unsuccessful done event', () {
      final out = StringBuffer();
      stopped(JsonRenderer(out, StringBuffer(), pid: 42));
      final events = [
        for (final line in const LineSplitter().convert('$out'))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('adds nothing to the compact report', () {
      final out = StringBuffer();
      stopped(CompactRenderer(out));
      expect('$out', '00:00 +0: test/a_test.dart: one\n');
    });

    test('reports nothing more, and finishing it fails', () {
      final out = StringBuffer();
      final session = stopped(JsonRenderer(out, StringBuffer(), pid: 42));
      final reported = '$out';
      session
        ..addOutput('more output')
        ..stop();
      expect(session.finish(), 1);
      expect('$out', reported);
    });
  });

  test('prints and plain output appear in the compact report', () {
    final stream = RecordedStream();
    final suite = stream.suite('test/a_test.dart');
    final id = stream.start(suite, 'talks');
    stream
      ..printed(id, 'hello from the test')
      ..testDone(id, 'success')
      ..done();
    final r = _render(['boot noise', ...stream.lines]);
    expect(r.out, startsWith('boot noise\n'));
    expect(r.out, contains('hello from the test\n'));
    expect(r.code, 0);
  });

  group('expanded, failures-only, silent, and color reporters', () {
    List<String> mixedStream() {
      final stream = RecordedStream();
      final suite = stream.suite('test/a_test.dart');
      stream.plan(suite, ['passes', 'fails']);
      final passId = stream.start(suite, 'passes');
      stream
        ..printed(passId, 'passing log')
        ..testDone(passId, 'success');
      final skipId = stream.start(suite, 'skipped');
      stream.testDone(skipId, 'success', skipped: true);
      final failId = stream.start(suite, 'fails');
      stream
        ..printed(failId, 'failing log')
        ..error(failId, 'boom', isFailure: true)
        ..testDone(failId, 'failure');
      stream.done();
      return stream.lines;
    }

    test('ExpandedRenderer emits skip [S] and error [E] markers', () {
      final out = StringBuffer();
      final session = TestSession(
        ExpandedRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      session.addOutput(mixedStream().join('\n'));
      expect(session.finish(), 1);
      final report = '$out';
      expect(report, contains('test/a_test.dart: passes'));
      expect(report, contains('test/a_test.dart: skipped [S]'));
      expect(report, contains('test/a_test.dart: fails [E]'));
      expect(report, contains('failing log'));
    });

    test(
      'FailuresOnlyRenderer hides passing tests and prints failing ones',
      () {
        final out = StringBuffer();
        final session = TestSession(
          FailuresOnlyRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        session.addOutput(mixedStream().join('\n'));
        expect(session.finish(), 1);
        final report = '$out';
        expect(report, isNot(contains('passes')));
        expect(report, isNot(contains('passing log')));
        expect(report, isNot(contains('skipped')));
        expect(report, contains('failing log'));
        expect(report, contains('test/a_test.dart: fails [E]'));
        expect(report, endsWith('+1 ~1 -1: Some tests failed.\n'));
      },
    );

    test('SilentRenderer emits nothing while keeping accurate exit code', () {
      final session = TestSession(
        const SilentRenderer(),
        elapsed: () => Duration.zero,
      )..begin(1);
      session.addOutput(mixedStream().join('\n'));
      expect(session.finish(), 1);
    });

    test('color: true emits ANSI color escapes on counts and markers', () {
      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out, color: true),
        elapsed: () => Duration.zero,
      )..begin(1);
      session.addOutput(mixedStream().join('\n'));
      session.finish();
      final report = '$out';
      expect(report, contains('\x1B[32m+1\x1B[0m'));
      expect(report, contains('\x1B[31m[E]\x1B[0m'));
    });

    test('malformed DARTBREW_TEST marker payloads do not crash renderers and '
        'TestSession clears pending buffers on testDone', () {
      for (final renderer in [
        CompactRenderer(StringBuffer()),
        ExpandedRenderer(StringBuffer()),
        FailuresOnlyRenderer(StringBuffer()),
        const SilentRenderer(),
        JsonRenderer(StringBuffer(), StringBuffer(), pid: 1),
      ]) {
        final session = TestSession(renderer, elapsed: () => Duration.zero)
          ..begin(1);
        session.addOutput(
          'DARTBREW_TEST {"type":"testStart"}\n'
          'DARTBREW_TEST {"type":"print","suite":"not-a-map","group":1,"test":true}\n',
        );
        session.addOutput(mixedStream().join('\n'));
        expect(session.finish(), 1);
        for (final record in session.tests.values) {
          expect(record.pendingErrors, isEmpty);
          expect(record.pendingPrints, isEmpty);
        }
      }
    });
  });

  group('unsupported CTR area attribution through TestSession', () {
    List<String> failingSuiteWithError(String error) => [
      'DARTBREW_TEST ${jsonEncode({
        'type': 'suite',
        'suite': {'id': 0, 'platform': 'ctr', 'path': 'test/a_test.dart'},
      })}',
      'DARTBREW_TEST ${jsonEncode({
        'type': 'testStart',
        'test': {'id': 1, 'name': 'case', 'suiteID': 0, 'groupIDs': <int>[]},
      })}',
      'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': error, 'stackTrace': '', 'isFailure': false})}',
      'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'error', 'skipped': false, 'hidden': false})}',
      'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': false})}',
    ];

    final unsupportedCases = <String, String>{
      "Failed to resolve native function 'Process_Start' in "
              "'_ProcessImpl._startNative'":
          'processes',
      'ProcessException: Process is not supported on CTR (dart:io)\n'
              '  Command: ls':
          'processes',
      "FileSystemException: Cannot create link to target 'b', path = 'a' "
              '(OS Error: Link is not supported on CTR (dart:io), errno = 38)':
          'links',
      'FileSystemException: File system watching is not supported on this '
              'platform':
          'file system watching',
      'IsolateSpawnException: Unable to spawn isolate: '
              'Isolate.spawnUri is not supported on CTR':
          'Isolate.spawnUri',
      "IsolateSpawnException: Unable to canonicalize uri "
              "'file:///missing.dart': no library tag handler found.":
          'Isolate.spawnUri',
      'Unsupported operation: Isolate.spawnUri': 'Isolate.spawnUri',
      "Invalid argument(s): Failed to load dynamic library 'libx.so'": 'FFI',
      'Unsupported operation: Platform_OperatingSystem is not supported on '
              'CTR (dart:io)\n#0      _ProcessImpl._start':
          'processes',
      'Unsupported operation: Foo_Bar is not supported on CTR (dart:io)':
          'dart:io',
    };

    unsupportedCases.forEach((error, area) {
      test('attributes "${error.split('\n').first}" to $area', () {
        final r = _render(failingSuiteWithError(error));
        expect(r.code, 1);
        expect(r.out, contains('  $area is not supported on CTR.\n'));
      });
    });

    final workingIoAndOrdinaryCases = <String>[
      'Expected: <8>\n  Actual: <7>',
      'Bad state: boom',
      'lost connection',
      "PathNotFoundException: Cannot open file, path = 'x' (OS Error: No "
          'such file or directory, errno = 2)\n#0      _File.open',
      '#0      _RandomAccessFile.readSync\n#1 _StdIOUtils',
      '#0      _ProcessUtils._exit',
      'OSError: EIO\n#0      ProcessInfo_CurrentRSS (dart:io)',
      'IsolateSpawnException: Unable to spawn isolate: Bad state: boom',
      "Unsupported operation: Can't connect to the test runner.\n"
          'spawnHybridUri() is currently only supported within "dart test".',
      "SocketException: Connection refused (OS Error: Connection refused, "
          'errno = 111), address = 127.0.0.1, port = 9\n'
          '#0      _NativeSocket.startConnect',
      'HandshakeException: Handshake error in client (OS Error:\n'
          '\tCERTIFICATE_VERIFY_FAILED: self signed certificate)\n'
          '#0      _SecureFilterImpl._handshake',
      'HttpException: Connection closed before full header was received\n'
          '#0      _HttpClient._openUrl',
      'WebSocketException: Connection to http://127.0.0.1:8080/ws was not '
          'upgraded to websocket',
    ];

    for (final error in workingIoAndOrdinaryCases) {
      test(
        'does not attribute "${error.split('\n').first}" to an unsupported area',
        () {
          final r = _render(failingSuiteWithError(error));
          expect(r.code, 1);
          expect(r.out, isNot(contains('is not supported on CTR')));
        },
      );
    }
  });

  group('late post-testDone and unassociated error handling', () {
    List<String> lateErrorStream({
      required bool skipped,
      required bool hidden,
      required String result,
      bool priorError = false,
      bool secondLateError = false,
    }) => [
      'DARTBREW_TEST ${jsonEncode({
        'type': 'suite',
        'time': 0,
        'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
      })}',
      'DARTBREW_TEST ${jsonEncode({
        'type': 'testStart',
        'time': 1,
        'test': {
          'id': 1,
          'name': hidden ? '(tearDownAll)' : 'case',
          'suiteID': 0,
          'groupIDs': <int>[],
          'metadata': {'skip': skipped, 'skipReason': null},
          'line': null,
          'column': null,
          'url': null,
        },
      })}',
      if (priorError)
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'initial failure', 'stackTrace': '', 'isFailure': false})}',
      'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': result, 'skipped': skipped, 'hidden': hidden})}',
      'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'late async error', 'stackTrace': '', 'isFailure': false})}',
      if (secondLateError)
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'second late async error', 'stackTrace': '', 'isFailure': false})}',
      'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
    ];

    test('passing test receiving late errors fails once across Compact, '
        'Expanded, FailuresOnly, and Json renderers', () {
      final lines = lateErrorStream(
        skipped: false,
        hidden: false,
        result: 'success',
        secondLateError: true,
      );

      for (final (name, makeRenderer) in [
        ('CompactRenderer', (StringBuffer o) => CompactRenderer(o)),
        ('ExpandedRenderer', (StringBuffer o) => ExpandedRenderer(o)),
        ('FailuresOnlyRenderer', (StringBuffer o) => FailuresOnlyRenderer(o)),
      ]) {
        final out = StringBuffer();
        final session = TestSession(
          makeRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lines) {
          session.addOutput(line);
        }
        final code = session.finish();
        expect(code, 1, reason: name);
        expect(session.passed, 0, reason: name);
        expect(session.failed, 1, reason: name);
        expect('$out', contains('test/a_test.dart: case [E]'), reason: name);
        expect('$out', contains('late async error'), reason: name);
        expect('$out', contains('second late async error'), reason: name);
        expect(
          '$out',
          endsWith('00:00 +0 -1: Some tests failed.\n'),
          reason: name,
        );
      }

      final jsonOut = StringBuffer();
      final jsonSession = TestSession(
        JsonRenderer(jsonOut, StringBuffer(), pid: 42),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in lines) {
        jsonSession.addOutput(line);
      }
      final jsonCode = jsonSession.finish();
      expect(jsonCode, 1);
      expect(jsonSession.passed, 0);
      expect(jsonSession.failed, 1);
      final events = [
        for (final line in const LineSplitter().convert('$jsonOut'))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test(
      'skipped test receiving a late error decrements skipped and fails',
      () {
        final out = StringBuffer();
        final session = TestSession(
          CompactRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lateErrorStream(
          skipped: true,
          hidden: false,
          result: 'success',
        )) {
          session.addOutput(line);
        }
        expect(session.finish(), 1);
        expect(session.skipped, 0);
        expect(session.passed, 0);
        expect(session.failed, 1);
        expect('$out', endsWith('00:00 +0 -1: Some tests failed.\n'));
      },
    );

    test(
      'hidden setUpAll/tearDownAll test receiving a late error fails without '
      'decrementing passed',
      () {
        final out = StringBuffer();
        final session = TestSession(
          CompactRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lateErrorStream(
          skipped: false,
          hidden: true,
          result: 'success',
        )) {
          session.addOutput(line);
        }
        expect(session.finish(), 1);
        expect(session.passed, 0);
        expect(session.failed, 1);
        expect('$out', contains('(tearDownAll) [E]'));
        expect('$out', endsWith('00:00 +0 -1: Some tests failed.\n'));
      },
    );

    test('already-failed test receiving a late error keeps failed at 1', () {
      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in lateErrorStream(
        skipped: false,
        hidden: false,
        result: 'error',
        priorError: true,
      )) {
        session.addOutput(line);
      }
      expect(session.finish(), 1);
      expect(session.passed, 0);
      expect(session.failed, 1);
      expect('$out', contains('initial failure'));
      expect('$out', contains('late async error'));
      expect('$out', endsWith('00:00 +0 -1: Some tests failed.\n'));
    });

    test('error with unknown testID exits 1 and prints [E] across line '
        'renderers and JSON success: false', () {
      final lines = [
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 99, 'error': 'orphan async error', 'stackTrace': 'line 1', 'isFailure': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      for (final (name, makeRenderer) in [
        ('CompactRenderer', (StringBuffer o) => CompactRenderer(o)),
        ('ExpandedRenderer', (StringBuffer o) => ExpandedRenderer(o)),
        ('FailuresOnlyRenderer', (StringBuffer o) => FailuresOnlyRenderer(o)),
      ]) {
        final out = StringBuffer();
        final session = TestSession(
          makeRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lines) {
          session.addOutput(line);
        }
        expect(session.finish(), 1, reason: name);
        expect('$out', contains('Unknown test (ID 99) [E]'), reason: name);
        expect('$out', contains('orphan async error'), reason: name);
        expect('$out', contains('  line 1'), reason: name);
      }

      final r = _render(lines, json: true);
      expect(r.code, 1);
      final events = [
        for (final line in const LineSplitter().convert(r.out))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('pre-testDone error followed by testDone(result: success) fails '
        'across Compact, FailuresOnly, and Json renderers', () {
      final lines = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'case',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'pre-done error', 'stackTrace': '', 'isFailure': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      for (final (name, makeRenderer) in [
        ('CompactRenderer', (StringBuffer o) => CompactRenderer(o)),
        ('FailuresOnlyRenderer', (StringBuffer o) => FailuresOnlyRenderer(o)),
      ]) {
        final out = StringBuffer();
        final session = TestSession(
          makeRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lines) {
          session.addOutput(line);
        }
        expect(session.finish(), 1, reason: name);
        expect(session.passed, 0, reason: name);
        expect(session.failed, 1, reason: name);
        expect('$out', contains('test/a_test.dart: case [E]'), reason: name);
        expect('$out', contains('pre-done error'), reason: name);
        expect(
          '$out',
          endsWith('00:00 +0 -1: Some tests failed.\n'),
          reason: name,
        );
      }

      final jsonOut = StringBuffer();
      final jsonSession = TestSession(
        JsonRenderer(jsonOut, StringBuffer(), pid: 42),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in lines) {
        jsonSession.addOutput(line);
      }
      expect(jsonSession.finish(), 1);
      expect(jsonSession.passed, 0);
      expect(jsonSession.failed, 1);
      final events = [
        for (final line in const LineSplitter().convert('$jsonOut'))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(
        events.singleWhere((e) => e['type'] == 'testDone')['result'],
        'error',
      );
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('duplicate testStart reusing an active ID preserves pending errors '
        'and forces exit 1', () {
      String testStartEvent(int id, String name) =>
          'DARTBREW_TEST ${jsonEncode({
            'type': 'testStart',
            'time': 1,
            'test': {
              'id': id,
              'name': name,
              'suiteID': 0,
              'groupIDs': <int>[],
              'metadata': {'skip': false, 'skipReason': null},
              'line': null,
              'column': null,
              'url': null,
            },
          })}';

      final withPendingError = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        testStartEvent(1, 'original'),
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'kept error', 'stackTrace': '', 'isFailure': false})}',
        testStartEvent(1, 'replacement'),
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in withPendingError) {
        session.addOutput(line);
      }
      expect(session.finish(), 1);
      expect(session.passed, 0);
      expect(session.failed, 1);
      expect('$out', contains('test/a_test.dart: original [E]'));
      expect('$out', isNot(contains('replacement')));
      expect('$out', contains('kept error'));

      final unfinishedLines = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        testStartEvent(1, 'original'),
        testStartEvent(1, 'replacement'),
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      final unfinishedOut = StringBuffer();
      final unfinishedSession = TestSession(
        JsonRenderer(unfinishedOut, StringBuffer(), pid: 42),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in unfinishedLines) {
        unfinishedSession.addOutput(line);
      }
      expect(unfinishedSession.finish(), 1);
      final events = [
        for (final line in const LineSplitter().convert('$unfinishedOut'))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.where((e) => e['type'] == 'testStart'), hasLength(1));
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('premature done fails unfinished tests and flushes pending errors', () {
      final lines = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'pass',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 2,
          'test': {
            'id': 2,
            'name': 'aborted',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 2, 'error': 'buffered failure', 'stackTrace': '', 'isFailure': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      final out = StringBuffer();
      final session = TestSession(
        CompactRenderer(out),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in lines) {
        session.addOutput(line);
      }
      expect(session.finish(), 1);
      expect(session.passed, 1);
      expect(session.failed, 1);
      expect('$out', contains('test/a_test.dart: aborted [E]'));
      expect('$out', contains('buffered failure'));

      final jsonOut = StringBuffer();
      final jsonSession = TestSession(
        JsonRenderer(jsonOut, StringBuffer(), pid: 42),
        elapsed: () => Duration.zero,
      )..begin(1);
      for (final line in lines) {
        jsonSession.addOutput(line);
      }
      expect(jsonSession.finish(), 1);
      final events = [
        for (final line in const LineSplitter().convert('$jsonOut'))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('done with success false fails even after passing tests', () {
      final r = _render([
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'pass',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': false})}',
      ], json: true);
      expect(r.code, 1);
      final events = [
        for (final line in const LineSplitter().convert(r.out))
          jsonDecode(line) as Map<String, Object?>,
      ];
      expect(events.last, {'type': 'done', 'success': false, 'time': 0});
    });

    test('duplicate testStart on completed ID and orphan/duplicate failing '
        'testDone exit 1 without emitting duplicate testDone events', () {
      String testStartEvent(int id, String name) =>
          'DARTBREW_TEST ${jsonEncode({
            'type': 'testStart',
            'time': 1,
            'test': {
              'id': id,
              'name': name,
              'suiteID': 0,
              'groupIDs': <int>[],
              'metadata': {'skip': false, 'skipReason': null},
              'line': null,
              'column': null,
              'url': null,
            },
          })}';
      final suite =
          'DARTBREW_TEST ${jsonEncode({
            'type': 'suite',
            'time': 0,
            'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
          })}';

      final dupCompleted = _render([
        suite,
        testStartEvent(1, 'done-test'),
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        testStartEvent(1, 'reused-test'),
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ], json: true);
      expect(dupCompleted.code, 1);
      final dupCompletedEvents = [
        for (final line in const LineSplitter().convert(dupCompleted.out))
          jsonDecode(line) as Map<String, Object?>,
      ];
      expect(
        dupCompletedEvents.where((e) => e['type'] == 'testStart'),
        hasLength(1),
      );
      expect(dupCompletedEvents.last, {
        'type': 'done',
        'success': false,
        'time': 0,
      });

      final orphanAndDupDone = _render([
        suite,
        testStartEvent(1, 'ok'),
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'error', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 99, 'result': 'failure', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ], json: true);
      expect(orphanAndDupDone.code, 1);
      final orphanEvents = [
        for (final line in const LineSplitter().convert(orphanAndDupDone.out))
          jsonDecode(line) as Map<String, Object?>,
      ];
      expect(orphanEvents.where((e) => e['type'] == 'testDone'), hasLength(1));
      expect(orphanEvents.last, {'type': 'done', 'success': false, 'time': 0});
    });
  });

  group('event parsing, early crashes, hidden tests, and summaries', () {
    test('malformed DARTBREW_TEST lines fall back to plain text output', () {
      const malformed = [
        'DARTBREW_TEST {not-json',
        'DARTBREW_TEST [1,2,3]',
        'DARTBREW_TEST {}',
        'DARTBREW_TEST {"type":123}',
      ];
      final compact = _render([
        ...malformed,
        ...RecordedStream.passing(1).lines,
      ]);
      expect(compact.code, 0);
      for (final line in malformed) {
        expect(compact.out, contains('$line\n'));
      }

      final jsonReport = _render([
        ...malformed,
        ...RecordedStream.passing(1).lines,
      ], json: true);
      expect(jsonReport.code, 0);
      for (final line in malformed) {
        expect(jsonReport.err, contains('$line\n'));
      }
    });

    test(
      'early crash before any plan or testStart emits a note and exits 1',
      () {
        final r = _render([], runMessage: 'boot failed');
        expect(r.code, 1);
        expect(
          r.out,
          contains(
            'The test program stopped before reporting results: boot failed',
          ),
        );
      },
    );

    test('crash between tests with remaining planned tests fails them without '
        'during clause', () {
      final stream = RecordedStream();
      final suite = stream.suite('test/a_test.dart');
      stream
        ..plan(suite, ['one', 'two', 'three'])
        ..pass(suite, 'one');
      final r = _render(stream.lines, runMessage: 'lost connection');
      expect(r.code, 1);
      expect(
        r.out,
        contains('Did not run: the test program stopped: lost connection'),
      );
      expect(r.out, isNot(contains('during ')));
      expect(r.out, endsWith('+1 -2: Some tests failed.\n'));
    });

    test('hidden setUpAll/tearDownAll tests are excluded from passed and do '
        'not mask exit 79', () {
      final lines = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/a_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': '(setUpAll)',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': true})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];
      final r = _render(lines);
      expect(r.code, noTestsRanExitCode);
      expect(r.out, endsWith('00:00 +0: No tests ran.\n'));
    });

    test(
      'summary reports "All tests skipped." when only skipped tests ran',
      () {
        final stream = RecordedStream();
        final suite = stream.suite('test/a_test.dart');
        final id = stream.start(suite, 'later');
        stream
          ..testDone(id, 'success', skipped: true)
          ..done();
        final r = _render(stream.lines);
        expect(r.code, 0);
        expect(r.out, endsWith('00:00 +0 ~1: All tests skipped.\n'));
      },
    );

    test(
      'summary reports "All other tests passed!" when passed and skipped',
      () {
        final stream = RecordedStream();
        final suite = stream.suite('test/a_test.dart');
        final passId = stream.start(suite, 'now');
        stream.testDone(passId, 'success');
        final skipId = stream.start(suite, 'later');
        stream
          ..testDone(skipId, 'success', skipped: true)
          ..done();
        final r = _render(stream.lines);
        expect(r.code, 0);
        expect(r.out, endsWith('00:00 +1 ~1: All other tests passed!\n'));
      },
    );
  });

  group('dartbrew.retry handling', () {
    test('clears pendingErrors for an active test so a failing first attempt '
        'followed by a passing retry succeeds and drops dartbrew.retry from '
        'JSON output', () {
      final lines = [
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/flaky_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'flaky',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'attempt 1 boom', 'stackTrace': '', 'isFailure': true})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'print', 'testID': 1, 'messageType': 'print', 'message': 'Retry: flaky'})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'dartbrew.retry', 'testID': 1})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ];

      for (final (name, makeRenderer) in [
        ('CompactRenderer', (StringBuffer o) => CompactRenderer(o)),
        ('ExpandedRenderer', (StringBuffer o) => ExpandedRenderer(o)),
        ('FailuresOnlyRenderer', (StringBuffer o) => FailuresOnlyRenderer(o)),
      ]) {
        final out = StringBuffer();
        final session = TestSession(
          makeRenderer(out),
          elapsed: () => Duration.zero,
        )..begin(1);
        for (final line in lines) {
          session.addOutput(line);
        }
        expect(session.finish(), 0, reason: name);
        expect(session.passed, 1, reason: name);
        expect(session.failed, 0, reason: name);
        expect('$out', isNot(contains('[E]')), reason: name);
        expect('$out', isNot(contains('attempt 1 boom')), reason: name);
      }

      final jsonReport = _render(lines, json: true);
      expect(jsonReport.code, 0);
      final events = [
        for (final line in const LineSplitter().convert(jsonReport.out))
          jsonDecode(line) as Map<String, Object?>,
      ];
      events.forEach(_expectProtocolEvent);
      expect(events.map((e) => e['type']), isNot(contains('dartbrew.retry')));
      expect(
        events.singleWhere((e) => e['type'] == 'testDone')['result'],
        'success',
      );
      expect(events.last, {'type': 'done', 'success': true, 'time': 0});
    });

    test('still fails when the retry attempt emits another error', () {
      final r = _render([
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/flaky_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'flaky',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'attempt 1', 'stackTrace': '', 'isFailure': true})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'dartbrew.retry', 'testID': 1})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'attempt 2', 'stackTrace': '', 'isFailure': true})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'success', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': true})}',
      ]);
      expect(r.code, 1);
      expect(r.out, isNot(contains('attempt 1')));
      expect(r.out, contains('attempt 2'));
    });

    test('ignores dartbrew.retry arriving after testDone', () {
      final r = _render([
        'DARTBREW_TEST ${jsonEncode({
          'type': 'suite',
          'time': 0,
          'suite': {'id': 0, 'platform': 'vm', 'path': 'test/flaky_test.dart'},
        })}',
        'DARTBREW_TEST ${jsonEncode({
          'type': 'testStart',
          'time': 1,
          'test': {
            'id': 1,
            'name': 'flaky',
            'suiteID': 0,
            'groupIDs': <int>[],
            'metadata': {'skip': false, 'skipReason': null},
            'line': null,
            'column': null,
            'url': null,
          },
        })}',
        'DARTBREW_TEST ${jsonEncode({'type': 'error', 'testID': 1, 'error': 'real failure', 'stackTrace': '', 'isFailure': true})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'testDone', 'testID': 1, 'result': 'failure', 'skipped': false, 'hidden': false})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'dartbrew.retry', 'testID': 1})}',
        'DARTBREW_TEST ${jsonEncode({'type': 'done', 'success': false})}',
      ]);
      expect(r.code, 1);
      expect(r.out, contains('real failure'));
    });
  });
}

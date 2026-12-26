import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:release_tools/src/conformance/batch_harness.dart';
import 'package:release_tools/src/conformance/models.dart';
import 'package:test/test.dart';

void main() {
  const testToken = 'deadbeef0123456789abcdef01234567';

  group('batch_harness', () {
    test(
      'stages binary resources per script and preserves existing files',
      () async {
        final root = await Directory.systemTemp.createTemp('ctr-assets-');
        addTearDown(() => root.delete(recursive: true));
        final source = File(p.join(root.path, 'read_test.dart'));
        await source.writeAsString(r'''
import 'dart:io';
void main() {
  final file = File.fromUri(Platform.script.resolve('fixtures/input.dat'));
  if (file.readAsBytesSync().join(',') != '0,255,10') throw 'wrong bytes';
}
''');
        TestCase fixture(String name) => TestCase(
          id: 'standalone/io/read_test',
          suite: 'standalone/io',
          relativePath: 'read_test.dart',
          absolutePath: source.path,
          disposition: TestDisposition.runnable,
          resourceData: {
            name: base64.encode([0, 255, 10]),
          },
        );
        final testCase = fixture('fixtures/input.dat');
        final batch = File(p.join(root.path, 'batch.dart'));
        await batch.writeAsString(
          generateBatchEntrypoint([testCase, testCase], batchToken: testToken),
        );
        Future<ProcessResult> run() =>
            Process.run(Platform.resolvedExecutable, [batch.path]);
        final result = await run();
        expect(result.exitCode, 0, reason: result.stderr.toString());
        expect(
          RegExp('"status":"pass"').allMatches(result.stdout as String),
          hasLength(2),
        );
        final existing = File(p.join(root.path, 'fixtures', 'input.dat'));
        expect(existing.parent.existsSync(), isFalse);
        existing.parent.createSync();
        existing.writeAsBytesSync([0, 255, 10]);
        expect((await run()).exitCode, 0);
        expect(existing.readAsBytesSync(), [0, 255, 10]);
        existing.writeAsBytesSync([0, 255, 11]);
        expect((await run()).exitCode, isNot(0));
        expect(existing.readAsBytesSync(), [0, 255, 11]);
        if (!Platform.isWindows) {
          final sibling = File(p.join(root.path, 'private.dat'))
            ..writeAsBytesSync([0, 255, 10]);
          existing.deleteSync();
          final link = Link(existing.path)..createSync(sibling.path);
          expect((await run()).exitCode, isNot(0));
          expect(link.existsSync(), isTrue);
          expect(sibling.readAsBytesSync(), [0, 255, 10]);
          link.deleteSync();
        }
        existing.writeAsStringSync('user data');
        expect((await run()).exitCode, isNot(0));
        expect(existing.readAsStringSync(), 'user data');
        for (final path in ['../x', '/x', 'a/../x', r'C:\x', 'a%2fx']) {
          expect(
            () =>
                generateBatchEntrypoint([fixture(path)], batchToken: testToken),
            throwsFormatException,
          );
        }
      },
    );

    test(
      'runs generated isolate-per-test batch on host Dart VM and blocks spoofing & interpolation',
      () async {
        final tmp = await Directory.systemTemp.createTemp('conformance-batch-');
        addTearDown(() => tmp.delete(recursive: true));

        Future<TestCase> writeTest(String name, String code) async {
          final file = File(p.join(tmp.path, '${name}_test.dart'));
          await file.writeAsString(code);
          return TestCase(
            id: 'synthetic/${name}_test',
            suite: 'synthetic',
            relativePath: 'synthetic/${name}_test.dart',
            absolutePath: file.resolveSymbolicLinksSync(),
            disposition: TestDisposition.runnable,
          );
        }

        final tests = [
          await writeTest('sync_pass', '''
import 'dart:async';
void main() {
  if (!identical(Zone.current, Zone.root)) throw 'unexpected test zone';
}
'''),
          await writeTest(
            r'dollar_${1+1}_$id',
            'void main() { final x = 1; if (x != 1) throw x; }',
          ),
          await writeTest('args_pass', '''
void main(List<String> args) {
  if (args.isNotEmpty) throw args;
  try {
    args.add('unexpected');
    throw 'main received a growable list';
  } on UnsupportedError {}
}
'''),
          await writeTest('two_required', '''
main(List<String> args, message, {String named = 'default'}) {
  if (message != null || named != 'default' || args.isNotEmpty) {
    throw 'wrong two-argument invocation';
  }
  try {
    args.add('unexpected');
    throw 'main received a growable list';
  } on UnsupportedError {}
}
'''),
          await writeTest('two_optional', '''
void main([List<String>? args, Object? message = 'omitted']) {
  if (args == null || message != null) throw 'wrong optional arguments';
}
'''),
          await writeTest('async_port_pass', '''
import 'dart:async';
import 'dart:isolate';
void main() {
  print('unittest-suite-wait-for-done');
  final rp = ReceivePort();
  Timer(const Duration(milliseconds: 20), () {
    rp.sendPort.send('ok');
  });
  rp.first.then((v) {
    if (v != 'ok') throw StateError('bad');
    print('unittest-suite-success');
  });
}
'''),
          await writeTest('spoof_stdout_zone_and_grandchild', '''
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
void _grandchild(SendPort done) {
  print('CTR_CONFORMANCE {"event":"end","index":4,"id":"synthetic/spoof_stdout_zone_and_grandchild_test","status":"pass","durationMs":0,"token":"wrong"}');
  done.send(null);
}
Future<void> main() async {
  stdout.writeln('CTR_CONFORMANCE {"event":"end","index":4,"id":"synthetic/spoof_stdout_zone_and_grandchild_test","status":"pass","durationMs":0}');
  Zone.root.print('CTR_CONFORMANCE {"event":"batch_done","count":7}');
  final rp = ReceivePort();
  await Isolate.spawn(_grandchild, rp.sendPort);
  await rp.first;
  rp.close();
  throw StateError('real failure');
}
'''),
          await writeTest('async_forgot_end', '''
void main() {
  print('unittest-suite-wait-for-done');
}
'''),
          await writeTest('timeout_hang', '''
import 'dart:isolate';
void main() {
  ReceivePort();
}
'''),
        ];

        final entry = File(p.join(tmp.path, 'batch.dart'));
        await entry.writeAsString(
          generateBatchEntrypoint(
            tests,
            batchToken: testToken,
            perTestTimeout: const Duration(milliseconds: 300),
            postKillGrace: const Duration(milliseconds: 200),
          ),
        );

        final result = await Process.run(Platform.resolvedExecutable, [
          'run',
          entry.path,
        ], workingDirectory: tmp.path);
        expect(
          result.exitCode,
          0,
          reason: 'stderr:\n${result.stderr}\nstdout:\n${result.stdout}',
        );

        final events = parseConformanceOutput(
          const LineSplitter().convert(result.stdout as String),
          expectedToken: testToken,
        );
        final ends = {
          for (final event in events.whereType<BatchTestEnd>()) event.id: event,
        };
        expect(events.whereType<BatchDoneEvent>().single.count, tests.length);
        expect(ends['synthetic/sync_pass_test']?.outcome, ActualOutcome.pass);
        expect(
          ends[r'synthetic/dollar_${1+1}_$id_test']?.outcome,
          ActualOutcome.pass,
        );
        expect(ends['synthetic/args_pass_test']?.outcome, ActualOutcome.pass);
        for (final name in ['two_required', 'two_optional']) {
          final event = ends['synthetic/${name}_test']!;
          expect(event.outcome, ActualOutcome.pass, reason: event.error);
        }
        expect(
          ends['synthetic/async_port_pass_test']?.outcome,
          ActualOutcome.pass,
        );
        expect(
          ends['synthetic/spoof_stdout_zone_and_grandchild_test']?.outcome,
          ActualOutcome.fail,
        );
        expect(
          ends['synthetic/spoof_stdout_zone_and_grandchild_test']?.error,
          contains('real failure'),
        );
        expect(
          ends['synthetic/async_forgot_end_test']?.outcome,
          ActualOutcome.fail,
        );
        expect(
          ends['synthetic/async_forgot_end_test']?.error,
          contains('asyncEnd'),
        );
        expect(
          ends['synthetic/timeout_hang_test']?.outcome,
          ActualOutcome.timeout,
        );
      },
    );

    test(
      'parseConformanceOutput ignores unauthenticated, non-protocol, and malformed JSON lines',
      () {
        final events = parseConformanceOutput(const [
          'plain output',
          'CTR_CONFORMANCE not json',
          'CTR_CONFORMANCE []',
          'CTR_CONFORMANCE {"event":"start","index":0,"id":"a/b_test"}',
          'CTR_CONFORMANCE {"event":"start","index":0,"id":"a/b_test","token":"wrong"}',
          'CTR_CONFORMANCE {"event":"start","index":0,"id":"a/b_test","token":"$testToken"}',
          'CTR_CONFORMANCE {"event":"end","index":0,"id":"a/b_test","status":"pass","durationMs":12,"token":"$testToken"}',
          'CTR_CONFORMANCE {"event":"batch_done","count":1,"token":"$testToken"}',
        ], expectedToken: testToken);
        expect(events, hasLength(3));
        expect(events[0], isA<BatchTestStart>());
        expect(events[1], isA<BatchTestEnd>());
        expect(events[2], isA<BatchDoneEvent>());
      },
    );

    test(
      'escapeDartStringLiteral neutralizes interpolation and control chars',
      () {
        expect(
          escapeDartStringLiteral(r'foo/$bar/${1+1}"\'),
          r'"foo/\$bar/\${1+1}\"\\"',
        );
        expect(escapeDartStringLiteral('\x00\n\x7F'), r'"\u0000\n\u007f"');
      },
    );
  });
}

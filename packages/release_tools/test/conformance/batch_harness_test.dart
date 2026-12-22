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
          await writeTest(
            'sync_pass',
            'void main() { final x = 2 + 2; if (x != 4) throw x; }',
          ),
          await writeTest(
            r'dollar_${1+1}_$id',
            'void main() { final x = 1; if (x != 1) throw x; }',
          ),
          await writeTest(
            'args_pass',
            'void main(List<String> args) { if (args.isNotEmpty) throw args; }',
          ),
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

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/process/build_tool_worker.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

Future<void> _runUntilIsolateDeath((String, int) args) async {
  await BuildProcesses.scoped(startProcess, (scope) async {
    final process = await scope.start(Platform.resolvedExecutable, [
      args.$1,
      args.$2.toString(),
    ]);
    await process.exitCode;
  });
}

void main() {
  test('killing the builder isolate reaps its live tools', () async {
    final work = testFolder('dartbrew-owner-death-');
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final tool = File(p.join(work.path, 'witness.dart'));
    await tool.writeAsString("""
import 'dart:io';
Future<void> main(List<String> args) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, int.parse(args.single));
  await socket.drain<void>();
  socket.destroy();
}
""");
    final exited = ReceivePort();
    addTearDown(exited.close);
    final builder = await Isolate.spawn(_runUntilIsolateDeath, (
      tool.path,
      server.port,
    ), onExit: exited.sendPort);
    addTearDown(() => builder.kill(priority: Isolate.immediate));
    final socket = await server.first.timeout(const Duration(seconds: 20));
    addTearDown(socket.destroy);
    final disconnected = socket.drain<void>();
    builder.kill(priority: Isolate.immediate);
    await exited.first.timeout(const Duration(seconds: 3));
    await disconnected.timeout(const Duration(seconds: 3));
  }, skip: !Platform.isWindows);

  test(
    'parallel tools retain argv, cwd, environment and separate byte streams',
    () async {
      final work = testFolder('dartbrew-worker-');
      final tool = File(p.join(work.path, 'echo.dart'));
      await tool.writeAsString('''
import 'dart:convert';
import 'dart:io';
void main(List<String> args) {
  stdout.add([0, 255, ...utf8.encode(args.single)]);
  stderr.write(Platform.environment['WORKER_LABEL']);
  exitCode = File('echo.dart').existsSync() ? 17 : 18;
}
''');
      await BuildProcesses.scoped(startProcess, (scope) async {
        await expectLater(
          scope.start(p.join(work.path, 'absent'), []),
          throwsA(isA<ProcessException>()),
        );
        await Future.wait([
          for (final label in ['one & two', 'three "four"'])
            () async {
              final child = await scope.start(
                Platform.resolvedExecutable,
                [tool.path, label],
                workingDirectory: work.path,
                environment: {'WORKER_LABEL': label},
              );
              final (out, err, code) = await (
                child.stdout.expand((bytes) => bytes).toList(),
                utf8.decodeStream(child.stderr),
                child.exitCode,
              ).wait;
              expect(out, [0, 255, ...utf8.encode(label)]);
              expect(err, label);
              expect(code, 17);
            }(),
        ]);
      });
    },
  );

  test(
    'interrupt reaps an orphaned descendant holding the build pipes',
    () async {
      final work = testFolder('dartbrew-process-tree-');
      final witness = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(witness.close);
      final disconnected = witness.first.then((socket) async {
        try {
          await socket.drain<void>();
        } finally {
          socket.destroy();
        }
      });
      final grandchild = File(p.join(work.path, 'grandchild.dart'));
      await grandchild.writeAsString('''
import 'dart:io';
Future<void> main(List<String> args) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, int.parse(args.single));
  stdout.writeln('ready');
  await stdout.flush();
  await Future<void>.delayed(const Duration(seconds: 10));
  socket.destroy();
}
''');
      final parent = File(p.join(work.path, 'parent.dart'));
      await parent.writeAsString('''
import 'dart:io';
Future<void> main(List<String> args) async {
  await Process.start(Platform.resolvedExecutable,args,mode: ProcessStartMode.inheritStdio);
  exit(0);
}
''');
      final interrupts = StreamController<Object?>(sync: true);
      addTearDown(interrupts.close);
      final elapsed = Stopwatch();
      final run = BuildProcesses.scoped(startProcess, (processes) async {
        final child = await processes.start(Platform.resolvedExecutable, [
          parent.path,
          grandchild.path,
          '${witness.port}',
        ]);
        final ready = Completer<void>();
        final output = child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .forEach((line) {
              if (line == 'ready') ready.complete();
            });
        await ready.future;
        // The driver exited while its descendant still owns the output pipe.
        // A journal observer sees that exit and disposal cannot signal its PID.
        expect(await child.exitCode.timeout(const Duration(seconds: 4)), 0);
        expect(child.kill(), isFalse);
        elapsed.start();
        interrupts.add(null);
        await Future.wait([output, child.stderr.drain<void>(), child.exitCode]);
      }, interrupts: interrupts.stream);
      await expectLater(
        run,
        throwsA(
          isA<DartbrewException>().having((e) => e.exitCode, 'exit code', 130),
        ),
      );
      expect(elapsed.isRunning, isTrue);
      await disconnected.timeout(const Duration(seconds: 2));
      expect(elapsed.elapsed, lessThan(const Duration(seconds: 8)));
    },
  );

  test(
    'BuildToolWorker signals individual children and rejects sigint',
    () async {
      final work = testFolder('dartbrew-worker-signal-');
      final sleeper = File(p.join(work.path, 'sleep.dart'));
      await sleeper.writeAsString('''
import 'dart:io';
import 'dart:isolate';
Future<void> main() async {
  final hold = ReceivePort();
  stdout.writeln('ready');
  await stdout.flush();
  await hold.first;
}
''');
      final worker = await BuildToolWorker.open();
      addTearDown(worker.close);

      Future<void> waitReady(Process child) async {
        await child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .firstWhere((line) => line == 'ready')
            .timeout(const Duration(seconds: 15));
      }

      final child1 = await worker.start(Platform.resolvedExecutable, [
        sleeper.path,
      ]);
      final child2 = await worker.start(Platform.resolvedExecutable, [
        sleeper.path,
      ]);
      await Future.wait([waitReady(child1), waitReady(child2)]);

      expect(child1.kill(ProcessSignal.sigint), isFalse);
      expect(child1.kill(ProcessSignal.sigterm), isTrue);
      await child1.exitCode.timeout(const Duration(seconds: 10));

      // child2 must still be alive after child1 is terminated.
      expect(child2.kill(ProcessSignal.sigkill), isTrue);
      await child2.exitCode.timeout(const Duration(seconds: 10));

      // Once exited, kill returns false.
      expect(child2.kill(ProcessSignal.sigterm), isFalse);
    },
  );

  test(
    'nested BuildProcesses.scoped preserves parent worker and runs commands',
    () async {
      final work = testFolder('dartbrew-nested-scope-');
      final script = File(p.join(work.path, 'out.dart'));
      await script.writeAsString('''
import 'dart:io';
void main(List<String> args) {
  final mode = args.single;
  if (mode == 'ok') {
    stdout.write('hello-stdout');
  } else if (mode == 'err-stderr') {
    stdout.write('ignored');
    stderr.write('boom-stderr');
    exitCode = 5;
  } else {
    stdout.write('boom-stdout');
    exitCode = 6;
  }
}
''');
      await BuildProcesses.scoped(startProcess, (outer) async {
        final innerOut = await BuildProcesses.scoped(
          startProcess,
          (inner) =>
              inner.run(Platform.resolvedExecutable, [script.path, 'ok']),
          parent: outer,
        );
        expect(innerOut, 'hello-stdout');

        // Outer scope remains usable after the inner scope exits.
        final outerOut = await outer.run(Platform.resolvedExecutable, [
          script.path,
          'ok',
        ]);
        expect(outerOut, 'hello-stdout');

        await expectLater(
          outer.run(Platform.resolvedExecutable, [script.path, 'err-stderr']),
          throwsA(
            isA<ProcessException>()
                .having((e) => e.errorCode, 'errorCode', 5)
                .having((e) => e.message, 'message', 'boom-stderr'),
          ),
        );
        await expectLater(
          outer.run(Platform.resolvedExecutable, [script.path, 'err-stdout']),
          throwsA(
            isA<ProcessException>()
                .having((e) => e.errorCode, 'errorCode', 6)
                .having((e) => e.message, 'message', 'boom-stdout'),
          ),
        );
      });
    },
  );
}

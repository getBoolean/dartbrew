import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/process/managed_process.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

final class _FakeProcess implements Process {
  final signals = <ProcessSignal>[];
  final _exitCompleter = Completer<int>();
  final bool ignoreSigterm;

  _FakeProcess({this.ignoreSigterm = false});

  @override
  int get pid => 999999;

  @override
  Stream<List<int>> get stdout => const Stream.empty();

  @override
  Stream<List<int>> get stderr => const Stream.empty();

  @override
  IOSink get stdin => throw UnsupportedError('unused');

  @override
  Future<int> get exitCode => _exitCompleter.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (_exitCompleter.isCompleted) return false;
    if (signal == ProcessSignal.sigkill || !ignoreSigterm) {
      _exitCompleter.complete(signal == ProcessSignal.sigkill ? 137 : 0);
    }
    return true;
  }
}

Future<bool> _isProcessAlive(int pid) async {
  if (Platform.isWindows) {
    final result = await Process.run('tasklist', [
      '/FI',
      'PID eq $pid',
      '/NH',
      '/FO',
      'CSV',
    ]);
    final out = result.stdout.toString();
    return out.contains('"$pid"');
  }
  try {
    return Process.killPid(pid, ProcessSignal.sigcont);
  } on ProcessException {
    return false;
  }
}

Future<void> _waitForProcessExit(int pid, Duration timeout) async {
  final deadline = Stopwatch()..start();
  while (deadline.elapsed < timeout) {
    if (!await _isProcessAlive(pid)) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('Process $pid was still alive after $timeout');
}

void main() {
  test(
    'stops cleanly on SIGTERM without escalating when child exits',
    () async {
      final fake = _FakeProcess();
      final managed = await ManagedProcess.start(
        'stub',
        const [],
        start:
            (
              _,
              _, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => fake,
      );
      expect(managed.isRunning, isTrue);

      await managed.stop(gracePeriod: const Duration(milliseconds: 100));
      await managed.stop(gracePeriod: const Duration(milliseconds: 100));

      expect(fake.signals, [ProcessSignal.sigterm]);
      expect(managed.isRunning, isFalse);
    },
  );

  test('escalates to SIGKILL when child ignores SIGTERM', () async {
    final fake = _FakeProcess(ignoreSigterm: true);
    final managed = await ManagedProcess.start(
      'stub',
      const [],
      start:
          (
            _,
            _, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async => fake,
    );

    await managed.stop(gracePeriod: const Duration(milliseconds: 60));

    expect(fake.signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    expect(await managed.exitCode, 137);
    expect(managed.isRunning, isFalse);
  });

  test('terminates parent and spawned descendant process tree', () async {
    final dir = testFolder('managed-tree-');
    final readyFile = File(p.join(dir.path, 'grandchild.pid'));
    final script = File(p.join(dir.path, 'parent.dart'))
      ..writeAsStringSync('''
import 'dart:async';
import 'dart:io';

Future<void> main(List<String> args) async {
  final readyPath = args.first;
  final child = await Process.start(
    Platform.resolvedExecutable,
    [args[1], readyPath],
  );
  await Future<void>.delayed(const Duration(seconds: 60));
  child.kill();
}
''');
    final childScript = File(p.join(dir.path, 'child.dart'))
      ..writeAsStringSync('''
import 'dart:async';
import 'dart:io';

Future<void> main(List<String> args) async {
  final file = File(args.first);
  file.writeAsStringSync('\$pid');
  await Future<void>.delayed(const Duration(seconds: 60));
}
''');

    final managed = await ManagedProcess.start(Platform.resolvedExecutable, [
      script.path,
      readyFile.path,
      childScript.path,
    ]);
    // Drain output so child never blocks.
    final outSub = managed.process.stdout
        .transform(utf8.decoder)
        .listen((_) {});
    final errSub = managed.process.stderr
        .transform(utf8.decoder)
        .listen((_) {});
    addTearDown(() async {
      await managed.stop();
      await outSub.cancel();
      await errSub.cancel();
    });

    final deadline = Stopwatch()..start();
    while (!readyFile.existsSync() || readyFile.readAsStringSync().isEmpty) {
      if (deadline.elapsed > const Duration(seconds: 15)) {
        fail('Timed out waiting for grandchild PID file.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final grandchildPid = int.parse(readyFile.readAsStringSync().trim());
    expect(await _isProcessAlive(grandchildPid), isTrue);

    await managed.stop(gracePeriod: const Duration(milliseconds: 150));

    expect(managed.isRunning, isFalse);
    if (Platform.isWindows) {
      await _waitForProcessExit(grandchildPid, const Duration(seconds: 5));
    } else {
      // Clean up Unix grandchild if not inside a process group.
      if (await _isProcessAlive(grandchildPid)) {
        Process.killPid(grandchildPid, ProcessSignal.sigkill);
      }
    }
  });

  test('starts and stops fast-exiting real child without failing on Job '
      'assignment race', () async {
    final managed = await ManagedProcess.start(Platform.resolvedExecutable, [
      '--version',
    ]);
    final outSub = managed.process.stdout
        .transform(utf8.decoder)
        .listen((_) {});
    final errSub = managed.process.stderr
        .transform(utf8.decoder)
        .listen((_) {});
    addTearDown(() async {
      await outSub.cancel();
      await errSub.cancel();
    });
    expect(await managed.exitCode, 0);
    await managed.stop();
    expect(managed.isRunning, isFalse);
  });
}

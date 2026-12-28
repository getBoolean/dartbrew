// Opt-in integration with the real host VM driver from
// `make -C runtime/ctr host-vm`; it never represents execution on CTR.
//
// CTR_HOST_VM names the driver, CTR_TEST_SDK the patched SDK checkout and
// CTR_TEST_PLATFORM its CTR VM platform dill. CTR_TEST_BASE_PLATFORM, the
// same-source ordinary VM platform, enables the missing-hooks case, and
// CTR_TEST_TMP chooses where programs are compiled.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/stream.dart';
import 'package:dartbrew/src/device/verdict.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/test_folder.dart';

final _environment = Platform.environment;

/// How long the driver may take to deliver the periodic callback and to exit.
const _driverDeadline = Duration(seconds: 20);
const _compileTimeout = Duration(minutes: 3);

/// The marker the uncancelled periodic program prints before it is stopped.
const _periodicRecord = '"text":"periodic"';

/// Compiles [body] for the host VM, runs it under the driver and returns the
/// verdict of its journal with the driver's exit code.
///
/// With [stop], the driver is asked to stop once the program's periodic
/// callback has reached stdout.
Future<({Verdict verdict, int exitCode})> runProgram(
  String body, {
  bool stop = false,
  String? platform,
  String? vmFlag,
  List<String> args = const [],
}) async {
  final sdk = _environment['CTR_TEST_SDK']!;
  final directory = _environment['CTR_TEST_TMP'] != null
      ? await Directory(_environment['CTR_TEST_TMP']!).createTemp('ctr-async-')
      : testFolder('ctr-async-');
  if (_environment['CTR_TEST_TMP'] != null) {
    addTearDown(() => directory.delete(recursive: true));
  }
  final source = File(p.join(directory.path, 'application.dart'))
    ..writeAsStringSync("import 'dart:async';\n$body");
  final kernel = p.join(directory.path, 'application.dill');
  final compile =
      await Process.run(p.join(sdk, 'tools/sdks/dart-sdk/bin/dart'), [
        p.join(sdk, 'pkg/vm/bin/gen_kernel.dart'),
        '--platform=${platform ?? _environment['CTR_TEST_PLATFORM']!}',
        '--output=$kernel',
        source.path,
      ]).timeout(_compileTimeout);
  expect(compile.exitCode, 0, reason: '${compile.stdout}${compile.stderr}');

  final identity = RunIdentity(
    schema: args.isEmpty ? 1 : 2,
    runId: newRunId(),
    fixture: 'async',
    mode: BuildMode.jit,
    compatibility: 'a' * 64,
    artifactSha256: 'a' * 64,
    buildId: 'a' * 64,
    environment: RunEnvironment.host,
    arguments: args,
  );
  final config = File(p.join(directory.path, 'run.cfg'))
    ..writeAsStringSync(identity.runConfig());
  final journal = File(p.join(directory.path, 'journal.log'));

  final hostVm = _environment['CTR_HOST_VM']!;
  final vmExe = File(hostVm).existsSync()
      ? p.normalize(p.absolute(hostVm))
      : hostVm;
  final process = await Process.start(
    vmExe,
    [kernel, config.path, journal.path, if (stop) 'stop-on-input'],
    workingDirectory: directory.path,
    environment: {'CTR_TEST_VM_FLAG': ?vmFlag},
  );
  final stdoutText = StringBuffer();
  final stderrText = StringBuffer();
  final periodicSeen = Completer<void>();
  final stdoutDone = process.stdout.transform(utf8.decoder).forEach((text) {
    stdoutText.write(text);
    if (!periodicSeen.isCompleted &&
        stdoutText.toString().contains(_periodicRecord)) {
      periodicSeen.complete();
    }
  });
  final stderrDone = process.stderr
      .transform(utf8.decoder)
      .forEach(stderrText.write);
  try {
    if (stop) {
      await Future.any([
        periodicSeen.future,
        process.exitCode.then(
          (_) => fail('VM exited before periodic callback: $stderrText'),
        ),
      ]).timeout(
        _driverDeadline,
        onTimeout: () => fail(
          'VM did not deliver a periodic callback before the hang deadline',
        ),
      );
      process.stdin.writeln();
      await process.stdin.flush();
    }
    final exitCode = await process.exitCode.timeout(_driverDeadline);
    await (stdoutDone, stderrDone).wait;
    expect(exitCode, isIn([0, 1, 2]), reason: '$stdoutText$stderrText');
    final verdict = _verdictOf(identity, journal.readAsBytesSync());
    expect(verdict.reason, isNull);
    return (verdict: verdict, exitCode: exitCode);
  } finally {
    process.kill();
    await process.stdin.close();
  }
}

Verdict _verdictOf(RunIdentity identity, List<int> journal) {
  final parser = RuntimeLineParser();
  final accumulator = VerdictAccumulator(identity);
  [...parser.feed(journal), ...parser.close()].forEach(accumulator.add);
  return accumulator.finish();
}

void main() {
  group(
    'host VM',
    skip: _environment['CTR_HOST_VM'] == null
        ? 'set CTR_HOST_VM, CTR_TEST_SDK and CTR_TEST_PLATFORM for real VM '
              'checks'
        : false,
    timeout: const Timeout(Duration(minutes: 5)),
    () {
      test(
        'forwards UTF-8 application args through run config to main',
        () async {
          const expected = [
            'hello world',
            '',
            '--ctr-run=x',
            'caf\u00e9',
            '\u{1F600}',
          ];
          final run = await runProgram(r'''
import 'dart:convert';
void main(List<String> args) {
  print(jsonEncode(args));
}
''', args: expected);
          expect(run.exitCode, 0, reason: run.verdict.output.join('\n'));
          expect(run.verdict.outcome, Outcome.pass);
          expect(jsonDecode(run.verdict.output.single), expected);
        },
      );

      test(
        'enforces the child isolate cap and releases slots on exit',
        () async {
          final run = await runProgram(r'''
import 'dart:isolate';

Future<void> _holdOpen(SendPort ready) async {
  final stop = ReceivePort();
  ready.send(stop.sendPort);
  await stop.first;
  stop.close();
}

Future<void> main() async {
  final readyPorts = <ReceivePort>[];
  final exitPorts = <ReceivePort>[];
  final stopSenders = <SendPort>[];
  try {
    for (var i = 0; i < 32; i++) {
      final ready = ReceivePort();
      final exited = ReceivePort();
      readyPorts.add(ready);
      exitPorts.add(exited);
      await Isolate.spawn(_holdOpen, ready.sendPort, onExit: exited.sendPort);
      stopSenders.add(await ready.first as SendPort);
    }
    try {
      final extra = ReceivePort();
      try {
        await Isolate.spawn(_holdOpen, extra.sendPort);
      } finally {
        extra.close();
      }
      throw StateError('expected child isolate cap rejection');
    } on IsolateSpawnException {
      print('cap-enforced');
    }
  } finally {
    for (final sender in stopSenders) {
      sender.send(null);
    }
    for (final exited in exitPorts) {
      await exited.first;
      exited.close();
    }
    for (final ready in readyPorts) {
      ready.close();
    }
  }
  final recycled = await Isolate.run(() => 'slot-reused');
  print(recycled);
}
''');
          expect(run.exitCode, 0, reason: run.verdict.output.join('\n'));
          expect(run.verdict.outcome, Outcome.pass);
          expect(run.verdict.output, ['cap-enforced', 'slot-reused']);
        },
      );

      test(
        'spawnUri accepts a local kernel and rejects invalid inputs',
        () async {
          final run = await runProgram(r'''
import 'dart:io';
import 'dart:isolate';

Future<void> main(List<String> args, [Object? message]) async {
  if (message is SendPort) {
    final result = await Isolate.run(() => 6 * 7);
    message.send('${args.single}:$result');
    return;
  }
  final kernel = File.fromUri(Platform.script);
  final child = File('${kernel.parent.path}/child with spaces.dill');
  final reply = ReceivePort();
  try {
    for (final uri in [
      child.uri,
      Uri.parse('https://example.invalid/example.dill'),
      Uri.parse('file://remote/example.dill'),
      child.uri.replace(query: 'ignored'),
      child.uri.replace(fragment: 'ignored'),
    ]) {
      try {
        await Isolate.spawnUri(uri, const [], null);
        throw StateError('Accepted unexpected URI: $uri');
      } on IsolateSpawnException {
        continue;
      } on UnsupportedError {
        if (uri == child.uri) rethrow;
      }
    }
    child.writeAsStringSync('void main() {}');
    try {
      await Isolate.spawnUri(child.uri, const [], null);
      throw StateError('Expected precompiled kernel');
    } on IsolateSpawnException {
      print('rejected invalid inputs');
    }
    kernel.copySync(child.path);
    await Isolate.spawnUri(child.uri, ['loaded'], reply.sendPort);
    print(await reply.first);
  } finally {
    reply.close();
  }
}
''');
          expect(run.exitCode, 0, reason: run.verdict.output.join('\n'));
          expect(run.verdict.output, ['rejected invalid inputs', 'loaded:42']);
        },
      );

      test(
        'runs microtasks, zero timers and delayed timers in order',
        () async {
          final run = await runProgram(r'''
void main(List<String> args) {
  if (args.isNotEmpty) throw StateError('unexpected arguments');
  print('main');
  scheduleMicrotask(() => print('microtask'));
  Timer(Duration.zero, () => print('zero-first'));
  Timer(Duration.zero, () => print('zero-second'));
  final cancelled = Timer(const Duration(days: 1), () => throw StateError('cancelled'));
  Timer(const Duration(milliseconds: 1), () { cancelled.cancel(); print('delayed'); });
}
''');
          expect(run.exitCode, 0);
          expect(run.verdict.output, [
            'main',
            'microtask',
            'zero-first',
            'zero-second',
            'delayed',
          ]);
        },
      );

      test(
        'cancelling the last periodic timer lets the program exit',
        () async {
          final run = await runProgram(r'''
void main() {
  Timer.periodic(const Duration(milliseconds: 1), (timer) {
    print('tick'); timer.cancel();
  });
}
''');
          expect(run.exitCode, 0);
          expect(run.verdict.output, ['tick']);
        },
      );

      test('an uncancelled periodic timer runs until stopped', () async {
        final run = await runProgram(r'''
void main() {
  var first = true;
  Timer.periodic(const Duration(milliseconds: 1), (timer) {
    if (first) { first = false; print('periodic'); }
  });
}
''', stop: true);
        expect(run.exitCode, 2);
        expect(run.verdict.outcome, Outcome.incomplete);
        expect(run.verdict.output, ['periodic']);
      });

      test('an asynchronous error fails with its stack', () async {
        final run = await runProgram(r'''
void main() {
  Timer.run(() => throw StateError('async failure'));
}
''');
        expect(run.exitCode, 1);
        expect(run.verdict.outcome, Outcome.fail);
        final output = run.verdict.output.join('\n');
        expect(output, contains('async failure'));
        expect(output, contains('application.dart'));
      });

      for (final flag in [null, '--link_natives_lazily']) {
        test('dart:io reads its own file with VM flag $flag', () async {
          final run = await runProgram(r'''
import 'dart:io';
void main() {
  final dir = Directory.current.createTempSync('io-probe-');
  try {
    final file = File('${dir.path}/probe')..writeAsStringSync('io-ready');
    print(file.readAsStringSync());
  } finally {
    dir.deleteSync(recursive: true);
  }
}
''', vmFlag: flag);
          expect(run.exitCode, 0);
          expect(run.verdict.outcome, Outcome.pass);
          expect(run.verdict.output, ['io-ready']);
        });
      }

      // The SDK's ordinary VM platform has no private CTR library.
      test(
        'missing private hooks fail and clean up the partial bootstrap',
        skip: _environment['CTR_TEST_BASE_PLATFORM'] == null
            ? 'set CTR_TEST_BASE_PLATFORM to the same-source ordinary VM '
                  'platform'
            : false,
        () async {
          final run = await runProgram(
            'void main() {}',
            platform: _environment['CTR_TEST_BASE_PLATFORM'],
          );
          expect(run.exitCode, 1);
          expect(run.verdict.outcome, Outcome.fail);
          expect(run.verdict.output.join('\n'), contains('dart:_ctr'));
        },
      );

      test(
        'split-JIT loads verified external --no-link-platform kernel and rejects tampering',
        () async {
          final sdk = _environment['CTR_TEST_SDK']!;
          final platformPath = _environment['CTR_TEST_PLATFORM']!;
          final directory = _environment['CTR_TEST_TMP'] != null
              ? await Directory(
                  _environment['CTR_TEST_TMP']!,
                ).createTemp('ctr-split-jit-')
              : testFolder('ctr-split-jit-');
          if (_environment['CTR_TEST_TMP'] != null) {
            addTearDown(() => directory.delete(recursive: true));
          }
          final source = File(p.join(directory.path, 'application.dart'))
            ..writeAsStringSync(r'''
import 'dart:isolate';
Future<void> main() async {
  print('split-main-ok');
  print(await Isolate.run(() => 'worker-ok'));
}
''');
          final kernelFile = File(p.join(directory.path, 'application.dill'));
          final compile =
              await Process.run(p.join(sdk, 'tools/sdks/dart-sdk/bin/dart'), [
                p.join(sdk, 'pkg/vm/bin/gen_kernel.dart'),
                '--no-link-platform',
                '--platform=$platformPath',
                '--output=${kernelFile.path}',
                source.path,
              ]).timeout(_compileTimeout);
          expect(
            compile.exitCode,
            0,
            reason: '${compile.stdout}${compile.stderr}',
          );

          final dillBytes = kernelFile.readAsBytesSync();
          final dillSha256 = sha256.convert(dillBytes).toString();
          final inbox = Directory(p.join(directory.path, 'inbox'))
            ..createSync();
          final staged = File(p.join(inbox.path, '$dillSha256.dill'))
            ..writeAsBytesSync(dillBytes);
          final identity = RunIdentity(
            schema: 1,
            runId: newRunId(),
            fixture: 'split_fixture',
            mode: BuildMode.jit,
            compatibility: 'a' * 64,
            artifactSha256: dillSha256,
            buildId: 'b' * 64,
            environment: RunEnvironment.host,
          );
          final config = File(p.join(directory.path, 'run.cfg'))
            ..writeAsStringSync(identity.runConfig());
          final journal = File(p.join(directory.path, 'journal.log'));

          final valid = await Process.run(
            _environment['CTR_HOST_VM']!,
            [platformPath, config.path, journal.path],
            environment: {'CTR_TEST_EXTERNAL_INBOX': inbox.path},
          ).timeout(_driverDeadline);
          expect(valid.exitCode, 0, reason: '${valid.stdout}${valid.stderr}');
          final verdict = _verdictOf(identity, journal.readAsBytesSync());
          expect(verdict.outcome, Outcome.pass);
          expect(verdict.output, ['split-main-ok', 'worker-ok']);

          final tampered = List<int>.from(dillBytes);
          tampered[tampered.length - 1] ^= 0x01;
          staged.writeAsBytesSync(tampered);
          final tamperedJournal = File(p.join(directory.path, 'tampered.log'));
          final rejected = await Process.run(
            _environment['CTR_HOST_VM']!,
            [platformPath, config.path, tamperedJournal.path],
            environment: {'CTR_TEST_EXTERNAL_INBOX': inbox.path},
          ).timeout(_driverDeadline);
          expect(rejected.exitCode, 1);
        },
      );
    },
  );
}

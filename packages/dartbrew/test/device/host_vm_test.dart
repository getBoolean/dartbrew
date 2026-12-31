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
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/run_identity.dart';
import 'package:dartbrew/src/device/stream.dart';
import 'package:dartbrew/src/device/tls_session.dart';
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
  String? romfsRoot,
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
    environment: {
      'CTR_TEST_VM_FLAG': ?vmFlag,
      'CTR_TEST_ROMFS_ROOT': ?romfsRoot,
    },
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

Future<Directory> _scratchDir(String prefix) async {
  final directory = _environment['CTR_TEST_TMP'] != null
      ? await Directory(_environment['CTR_TEST_TMP']!).createTemp(prefix)
      : testFolder(prefix);
  if (_environment['CTR_TEST_TMP'] != null) {
    addTearDown(() => directory.delete(recursive: true));
  }
  return directory;
}

Future<File> _compileSelfContainedKernel(
  Directory directory,
  String name,
  String sourceText,
) async {
  final sdk = _environment['CTR_TEST_SDK']!;
  final platformPath = _environment['CTR_TEST_PLATFORM']!;
  final source = File(p.join(directory.path, '$name.dart'))
    ..writeAsStringSync(sourceText);
  final output = File(p.join(directory.path, '$name.dill'));
  final compile =
      await Process.run(p.join(sdk, 'tools/sdks/dart-sdk/bin/dart'), [
        p.join(sdk, 'pkg/vm/bin/gen_kernel.dart'),
        '--platform=$platformPath',
        '--output=${output.path}',
        source.path,
      ]).timeout(_compileTimeout);
  expect(compile.exitCode, 0, reason: '${compile.stdout}${compile.stderr}');
  return output;
}

Future<File> _compileNoLinkPlatform(
  Directory directory,
  String name,
  String sourceText,
) async {
  final sdk = _environment['CTR_TEST_SDK']!;
  final platformPath = _environment['CTR_TEST_PLATFORM']!;
  final source = File(p.join(directory.path, '$name.dart'))
    ..writeAsStringSync(sourceText);
  final output = File(p.join(directory.path, '$name.dill'));
  final compile =
      await Process.run(p.join(sdk, 'tools/sdks/dart-sdk/bin/dart'), [
        p.join(sdk, 'pkg/vm/bin/gen_kernel.dart'),
        '--no-link-platform',
        '--platform=$platformPath',
        '--output=${output.path}',
        source.path,
      ]).timeout(_compileTimeout);
  expect(compile.exitCode, 0, reason: '${compile.stdout}${compile.stderr}');
  return output;
}

Uri _toWsUri(String httpUri) {
  final uri = Uri.parse(httpUri);
  final normalizedPath = uri.path.endsWith('/') ? uri.path : '${uri.path}/';
  final wsScheme = uri.scheme == 'https' ? 'wss' : 'ws';
  return uri.replace(scheme: wsScheme, path: '${normalizedPath}ws');
}

final class _VmServiceClient {
  _VmServiceClient._(this._socket, {HttpClient? httpClient})
    : _httpClient = httpClient {
    _subscription = _socket.listen(
      (Object? raw) {
        if (raw is! String) return;
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, Object?>) return;
        final id = decoded['id'];
        if (id is int) {
          final completer = _pending.remove(id);
          if (completer != null && !completer.isCompleted) {
            completer.complete(decoded);
          }
        }
      },
      onDone: () {
        for (final completer in _pending.values) {
          if (!completer.isCompleted) {
            completer.completeError(StateError('VM service socket closed'));
          }
        }
        _pending.clear();
      },
      onError: (Object error, StackTrace stack) {
        for (final completer in _pending.values) {
          if (!completer.isCompleted) {
            completer.completeError(error, stack);
          }
        }
        _pending.clear();
      },
    );
  }

  final WebSocket _socket;
  final HttpClient? _httpClient;
  late final StreamSubscription<Object?> _subscription;
  final Map<int, Completer<Map<String, Object?>>> _pending = {};
  var _nextId = 1;

  static Future<_VmServiceClient> connect(
    String httpUri, {
    String? tlsSha256,
  }) async {
    HttpClient? client;
    if (tlsSha256 != null) {
      client = createPinnedHttpClient(fingerprintSha256: tlsSha256);
    }
    try {
      final socket = await WebSocket.connect(
        _toWsUri(httpUri).toString(),
        customClient: client,
      ).timeout(_driverDeadline);
      return _VmServiceClient._(socket, httpClient: client);
    } catch (_) {
      client?.close(force: true);
      rethrow;
    }
  }

  Future<Map<String, Object?>> call(
    String method, [
    Map<String, Object?>? params,
  ]) async {
    final id = _nextId++;
    final completer = Completer<Map<String, Object?>>();
    _pending[id] = completer;
    _socket.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': ?params,
      }),
    );
    return completer.future.timeout(_driverDeadline);
  }

  Future<void> close() async {
    await _subscription.cancel();
    await _socket.close();
    _httpClient?.close(force: true);
  }
}

final class _VmServiceSession {
  _VmServiceSession(this.process, this.journal) {
    _stdoutDone = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(stdoutLines.add);
    _stderrDone = process.stderr.listen(
      (chunk) {
        for (final line in _parser.feed(chunk)) {
          _onSinkLine(line);
        }
      },
      onDone: () {
        for (final line in _parser.close()) {
          _onSinkLine(line);
        }
      },
    );
  }

  final Process process;
  final File journal;
  final RuntimeLineParser _parser = RuntimeLineParser();
  final List<String> stdoutLines = [];
  final List<Map<String, Object?>> sinkRecords = [];
  final List<String> isolateStates = [];
  final List<String> outputs = [];
  int vmServiceCount = 0;
  final Completer<String> vmServiceUri = Completer<String>();
  final Completer<String?> vmServiceTlsSha256 = Completer<String?>();
  final List<({String text, Completer<void> completer})> _outputWaiters = [];
  final List<({int count, Completer<void> completer})> _stateWaiters = [];
  late final StreamSubscription<String> _stdoutDone;
  late final StreamSubscription<List<int>> _stderrDone;

  void _onSinkLine(RuntimeLine line) {
    if (line is! RuntimeRecord) return;
    final decoded = line.fields;
    sinkRecords.add(decoded);
    final event = decoded['event'];
    if (event == 'vm_service') {
      vmServiceCount++;
      final uri = decoded['uri'];
      if (uri is String && !vmServiceUri.isCompleted) {
        vmServiceUri.complete(uri);
        final tlsSha256 = decoded['tls_sha256'];
        vmServiceTlsSha256.complete(tlsSha256 is String ? tlsSha256 : null);
      }
    } else if (event == 'isolate_state') {
      final state = decoded['state'];
      if (state is String) {
        isolateStates.add(state);
        _stateWaiters.removeWhere((waiter) {
          if (isolateStates.length >= waiter.count) {
            if (!waiter.completer.isCompleted) waiter.completer.complete();
            return true;
          }
          return false;
        });
      }
    } else if (event == 'output') {
      final text = decoded['text'];
      if (text is String) {
        outputs.add(text);
        _outputWaiters.removeWhere((waiter) {
          if (text.contains(waiter.text)) {
            if (!waiter.completer.isCompleted) waiter.completer.complete();
            return true;
          }
          return false;
        });
      }
    }
  }

  Future<void> waitForOutput(String text) {
    if (outputs.any((line) => line.contains(text))) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _outputWaiters.add((text: text, completer: completer));
    return completer.future.timeout(_driverDeadline);
  }

  Future<void> waitForStateCount(int count) {
    if (isolateStates.length >= count) {
      return Future<void>.value();
    }
    final completer = Completer<void>();
    _stateWaiters.add((count: count, completer: completer));
    return completer.future.timeout(_driverDeadline);
  }

  Future<int> finish() async {
    final code = await process.exitCode.timeout(_driverDeadline);
    await _stdoutDone.cancel();
    await _stderrDone.cancel();
    return code;
  }

  Future<void> dispose() async {
    process.kill();
    await _stdoutDone.cancel();
    await _stderrDone.cancel();
  }
}

Future<_VmServiceSession> _startVmServiceHost(
  Directory tempDir,
  File appKernel, {
  bool stayResident = true,
  bool embedded = false,
  bool tls = false,
}) async {
  final platformPath = _environment['CTR_TEST_PLATFORM']!;
  final journal = File(p.join(tempDir.path, 'journal.log'));
  final hostVm = _environment['CTR_HOST_VM']!;
  final vmExe = File(hostVm).existsSync()
      ? p.normalize(p.absolute(hostVm))
      : hostVm;
  final process = await Process.start(vmExe, [
    '--vm-service',
    platformPath,
    appKernel.path,
    tempDir.path,
    journal.path,
    if (stayResident) '--stay-resident',
    if (embedded) '--embedded',
    if (tls) '--tls',
  ], workingDirectory: tempDir.path);
  return _VmServiceSession(process, journal);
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

      test(
        'vm-service supports split-JIT restart, exitCode reset, child kill, validation, and exit',
        () async {
          final tempDir = await _scratchDir('ctr-vms-split-');
          final outsideDir = await _scratchDir('ctr-vms-outside-');
          final gen1 = await _compileNoLinkPlatform(tempDir, 'gen1', r'''
import 'dart:io';
import 'dart:isolate';

Future<void> _child(SendPort ready) async {
  final hold = ReceivePort();
  ready.send(hold.sendPort);
  await hold.first;
  hold.close();
}

Future<void> main() async {
  final ready = ReceivePort();
  await Isolate.spawn(_child, ready.sendPort);
  await ready.first;
  ready.close();
  exitCode = 42;
  print('gen1-ready');
  await ReceivePort().first;
}
''');
          final gen2 = await _compileNoLinkPlatform(tempDir, 'gen2', r'''
import 'dart:io';

void main() {
  print('gen2-exitCode=$exitCode');
}
''');
          final outsideKernel = File(p.join(outsideDir.path, 'outside.dill'))
            ..writeAsBytesSync(gen2.readAsBytesSync());
          final symlinkKernel = Link(p.join(tempDir.path, 'evil_link.dill'))
            ..createSync(outsideKernel.path);
          final badMagic = File(p.join(tempDir.path, 'bad_magic.dill'))
            ..writeAsBytesSync(const [1, 2, 3, 4, 5, 6, 7, 8]);

          final session = await _startVmServiceHost(tempDir, gen1);
          _VmServiceClient? client;
          try {
            final uri = await session.vmServiceUri.future.timeout(
              _driverDeadline,
            );
            expect(uri, startsWith('http://127.0.0.1:'));
            await session.waitForOutput('gen1-ready');
            expect(session.isolateStates, contains('running'));

            // Sink-only events never leak to stdout or the run journal.
            for (final line in session.stdoutLines) {
              expect(line, isNot(contains('"event":"vm_service"')));
              expect(line, isNot(contains('"event":"isolate_state"')));
              expect(line, isNot(contains(uri)));
            }
            final journalBefore = session.journal.readAsStringSync();
            expect(journalBefore, isNot(contains('"event":"vm_service"')));
            expect(journalBefore, isNot(contains('"event":"isolate_state"')));
            expect(journalBefore, isNot(contains(uri)));

            client = await _VmServiceClient.connect(uri);

            for (final badParams in <Map<String, Object?>>[
              const {},
              const {'kernelPath': ''},
              {'kernelPath': outsideKernel.path},
              {'kernelPath': p.join(tempDir.path, '..', 'gen2.dill')},
              {'kernelPath': symlinkKernel.path},
              {'kernelPath': badMagic.path},
            ]) {
              final response = await client.call(
                'ext.dartbrew.restart',
                badParams,
              );
              final error = response['error'];
              expect(
                error,
                isA<Map<String, Object?>>(),
                reason: 'Expected error for params=$badParams, got $response',
              );
              expect((error as Map<String, Object?>)['code'], -32602);
            }

            // Valid restart kills gen1's active child isolate, resets exitCode
            // to 0, runs gen2, and transitions cleanly to idle (stay-resident).
            final statesBeforeRestart = session.isolateStates.length;
            final restartResp = await client.call('ext.dartbrew.restart', {
              'kernelPath': gen2.path,
            });
            expect(
              restartResp['result'],
              isA<Map<String, Object?>>(),
              reason: 'Unexpected restart response: $restartResp',
            );
            await session.waitForOutput('gen2-exitCode=0');
            await session.waitForStateCount(statesBeforeRestart + 2);
            expect(session.isolateStates, contains('idle'));

            final exitResp = await client.call('ext.dartbrew.exit');
            expect(
              exitResp['result'],
              isA<Map<String, Object?>>(),
              reason: 'Unexpected exit response: $exitResp',
            );
            final exitCode = await session.finish();
            expect(exitCode, 0);

            final journalText = session.journal.readAsStringSync();
            expect(journalText, isNot(contains('"event":"vm_service"')));
            expect(journalText, isNot(contains('"event":"isolate_state"')));
            expect(journalText, isNot(contains(uri)));
            for (final line in session.stdoutLines) {
              expect(line, isNot(contains('"event":"vm_service"')));
              expect(line, isNot(contains('"event":"isolate_state"')));
              expect(line, isNot(contains(uri)));
            }
          } finally {
            await client?.close();
            await session.dispose();
          }
        },
      );

      test(
        'vm-service supports --embedded 2-subprogram concatenated kernel and restart',
        () async {
          final tempDir = await _scratchDir('ctr-vms-embedded-');
          final gen1 = await _compileNoLinkPlatform(tempDir, 'emb1', r'''
import 'dart:isolate';

Future<void> main() async {
  print('embedded-gen1');
  await ReceivePort().first;
}
''');
          final gen2 = await _compileNoLinkPlatform(tempDir, 'emb2', r'''
void main() {
  print('embedded-gen2');
}
''');
          final session = await _startVmServiceHost(
            tempDir,
            gen1,
            embedded: true,
          );
          _VmServiceClient? client;
          try {
            final uri = await session.vmServiceUri.future.timeout(
              _driverDeadline,
            );
            await session.waitForOutput('embedded-gen1');

            client = await _VmServiceClient.connect(uri);
            final statesBefore = session.isolateStates.length;
            final restartResp = await client.call('ext.dartbrew.restart', {
              'kernelPath': gen2.path,
            });
            expect(
              restartResp['result'],
              isA<Map<String, Object?>>(),
              reason: 'Unexpected restart response: $restartResp',
            );
            await session.waitForOutput('embedded-gen2');
            await session.waitForStateCount(statesBefore + 2);
            expect(session.isolateStates.last, 'idle');

            final exitResp = await client.call('ext.dartbrew.exit');
            expect(exitResp['result'], isA<Map<String, Object?>>());
            expect(await session.finish(), 0);

            final journalText = session.journal.readAsStringSync();
            expect(journalText, isNot(contains('"event":"vm_service"')));
            expect(journalText, isNot(contains('"event":"isolate_state"')));
            expect(journalText, isNot(contains(uri)));
            for (final line in session.stdoutLines) {
              expect(line, isNot(contains('"event":"vm_service"')));
              expect(line, isNot(contains('"event":"isolate_state"')));
              expect(line, isNot(contains(uri)));
            }
          } finally {
            await client?.close();
            await session.dispose();
          }
        },
      );

      test('vm-service host rejects invalid --port values', () async {
        final tempDir = await _scratchDir('ctr-vms-port-');
        final gen = await _compileNoLinkPlatform(
          tempDir,
          'noop',
          'void main() {}',
        );
        final platformPath = _environment['CTR_TEST_PLATFORM']!;
        final hostVm = _environment['CTR_HOST_VM']!;
        final vmExe = File(hostVm).existsSync()
            ? p.normalize(p.absolute(hostVm))
            : hostVm;
        final journal = File(p.join(tempDir.path, 'journal.log'));
        for (final badPort in const ['', 'abc', '-1', '65536', '12x', ' 80']) {
          final result = await Process.run(vmExe, [
            '--vm-service',
            platformPath,
            gen.path,
            tempDir.path,
            journal.path,
            '--port=$badPort',
          ]).timeout(_driverDeadline);
          expect(
            result.exitCode,
            isNot(0),
            reason: 'Expected nonzero exit for --port=$badPort',
          );
        }
      });

      test(
        'configures Isolate package URIs and spawns package: kernel from CTR_TEST_ROMFS_ROOT',
        () async {
          final romfs = await _scratchDir('ctr-romfs-pkg-');
          final worker = await _compileSelfContainedKernel(romfs, 'worker', r'''
import 'dart:isolate';
void main(List<String> args, Object? message) {
  if (message is SendPort) {
    message.send('worker:${args.single}');
  }
}
''');
          final libDir = Directory(p.join(romfs.path, 'lib'))..createSync();
          worker.copySync(p.join(libDir.path, 'worker.dill'));
          worker.copySync(p.join(libDir.path, 'my worker.dill'));
          final configDir = Directory(p.join(romfs.path, '.dart_tool'))
            ..createSync();
          File(p.join(configDir.path, 'package_config.json')).writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {'name': 'app', 'rootUri': 'romfs:/', 'packageUri': 'lib/'},
              ],
            }),
          );

          final run = await runProgram(r'''
import 'dart:isolate';

Future<void> main() async {
  print('cfg=${Isolate.packageConfigSync}');
  print('known=${Isolate.resolvePackageUriSync(Uri.parse("package:app/worker.dill"))}');
  print('spaced=${Isolate.resolvePackageUriSync(Uri.parse("package:app/my%20worker.dill"))}');
  print('passthrough=${Isolate.resolvePackageUriSync(Uri.parse("file:///tmp/x.dill"))}');
  for (final bad in [
    'package:unknown/a.dill',
    'package://host/app/a.dill',
    'package:app',
    'package:/a.dill',
    'package:app/http://evil',
    'package:app/../secret.dill',
    'package:app/%2e%2e/secret.dill',
    'package:app/a%2fb.dill',
    'package:app//lib/worker.dill',
    'package:app//worker.dill',
    'package:app/a?q=1',
    'package:app/a#frag',
  ]) {
    if (Isolate.resolvePackageUriSync(Uri.parse(bad)) != null) {
      throw StateError('Expected null for $bad');
    }
  }
  print('bad-null');

  final reply = ReceivePort();
  try {
    for (final badSpawn in [
      'package:unknown/worker.dill',
      'package:app/../escape.dill',
      'package:app/a%2fb.dill',
      'romfs:/../escape.dill',
    ]) {
      try {
        await Isolate.spawnUri(Uri.parse(badSpawn), const [], null);
        throw StateError('Accepted invalid spawnUri: $badSpawn');
      } on IsolateSpawnException {
        continue;
      } on UnsupportedError {
        continue;
      } on ArgumentError {
        continue;
      } on FormatException {
        continue;
      }
    }
    await Isolate.spawnUri(
      Uri.parse('package:app/worker.dill'),
      ['ok'],
      reply.sendPort,
    );
    print(await reply.first);
    final spacedReply = ReceivePort();
    try {
      await Isolate.spawnUri(
        Uri.parse('package:app/my%20worker.dill'),
        ['spaced'],
        spacedReply.sendPort,
      );
      print(await spacedReply.first);
    } finally {
      spacedReply.close();
    }
  } finally {
    reply.close();
  }
}
''', romfsRoot: romfs.path);
          expect(run.exitCode, 0, reason: run.verdict.output.join('\n'));
          expect(run.verdict.outcome, Outcome.pass);
          expect(run.verdict.output, [
            'cfg=romfs:/.dart_tool/package_config.json',
            'known=romfs:/lib/worker.dill',
            'spaced=romfs:/lib/my%20worker.dill',
            'passthrough=file:///tmp/x.dill',
            'bad-null',
            'worker:ok',
            'worker:spaced',
          ]);
        },
      );

      test(
        'spawnUri loads single-program and concatenated kernels under tight old-gen heap',
        () async {
          final romfs = await _scratchDir('ctr-spawn-tight-');
          final singleWorker = await _compileSelfContainedKernel(
            romfs,
            'worker_single',
            r'''
import 'dart:isolate';
void main(List<String> args, Object? message) {
  if (message is SendPort) {
    message.send('single:${args.single}');
  }
}
''',
          );
          final appOnly = await _compileNoLinkPlatform(romfs, 'worker_app', r'''
import 'dart:isolate';
void main(List<String> args, Object? message) {
  if (message is SendPort) {
    message.send('concat:${args.single}');
  }
}
''');
          final libDir = Directory(p.join(romfs.path, 'lib'))..createSync();
          singleWorker.copySync(p.join(libDir.path, 'single.dill'));
          final concatFile = File(p.join(libDir.path, 'concat.dill'));
          final platformBytes = File(
            _environment['CTR_TEST_PLATFORM']!,
          ).readAsBytesSync();
          final appBytes = appOnly.readAsBytesSync();
          concatFile.writeAsBytesSync([...platformBytes, ...appBytes]);
          final configDir = Directory(p.join(romfs.path, '.dart_tool'))
            ..createSync();
          File(p.join(configDir.path, 'package_config.json')).writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {'name': 'app', 'rootUri': 'romfs:/', 'packageUri': 'lib/'},
              ],
            }),
          );

          final run = await runProgram(
            r'''
import 'dart:isolate';
Future<void> main() async {
  for (final pair in [
    ('package:app/single.dill', 's'),
    ('package:app/concat.dill', 'c'),
  ]) {
    final reply = ReceivePort();
    try {
      await Isolate.spawnUri(Uri.parse(pair.$1), [pair.$2], reply.sendPort);
      print(await reply.first);
    } finally {
      reply.close();
    }
  }
}
''',
            romfsRoot: romfs.path,
            vmFlag: '--old_gen_heap_size=14',
          );
          expect(run.exitCode, 0, reason: run.verdict.output.join('\n'));
          expect(run.verdict.outcome, Outcome.pass);
          expect(run.verdict.output, ['single:s', 'concat:c']);
        },
      );

      test(
        'vm-service supports session-pinned TLS over https/wss, restart, and rejects wrong pin',
        () async {
          final tempDir = await _scratchDir('ctr-vms-tls-');
          final gen1 = await _compileNoLinkPlatform(tempDir, 'tls1', r'''
import 'dart:isolate';

Future<void> main() async {
  print('tls-gen1');
  await ReceivePort().first;
}
''');
          final gen2 = await _compileNoLinkPlatform(tempDir, 'tls2', r'''
void main() {
  print('tls-gen2');
}
''');
          final session = await _startVmServiceHost(tempDir, gen1, tls: true);
          _VmServiceClient? client;
          try {
            final uri = await session.vmServiceUri.future.timeout(
              _driverDeadline,
            );
            final tlsSha256 = await session.vmServiceTlsSha256.future.timeout(
              _driverDeadline,
            );
            expect(uri, startsWith('https://127.0.0.1:'));
            expect(tlsSha256, isNotNull);
            expect(isValidTlsFingerprint(tlsSha256!), isTrue);
            await session.waitForOutput('tls-gen1');

            final wrongPin = tlsSha256 == '0' * 64 ? 'f' * 64 : '0' * 64;
            await expectLater(
              _VmServiceClient.connect(uri, tlsSha256: wrongPin),
              throwsA(
                anyOf(
                  isA<HandshakeException>(),
                  isA<SocketException>(),
                  isA<WebSocketException>(),
                ),
              ),
            );

            // Raw TCP garbage + immediate destroy AND genuine Linux SO_LINGER
            // TCP RST mid-TLS-handshake must not kill the VM Service listener.
            final parsedUri = Uri.parse(uri);
            final garbage = await Socket.connect(
              parsedUri.host,
              parsedUri.port,
            );
            garbage.add(const [0x16, 0x03, 0x01, 0x00, 0x05, 0xde, 0xad]);
            garbage.destroy();

            final rstProbe = await Socket.connect(
              parsedUri.host,
              parsedUri.port,
            );
            if (Platform.isLinux) {
              rstProbe.setRawOption(
                RawSocketOption(
                  1, // SOL_SOCKET
                  13, // SO_LINGER
                  Uint8List.fromList([1, 0, 0, 0, 0, 0, 0, 0]),
                ),
              );
            }
            const cipherSuites = [0xc0, 0x2b, 0xc0, 0x23, 0xcc, 0xa9];
            const extensions = [
              0x00,
              0x0a,
              0x00,
              0x04,
              0x00,
              0x02,
              0x00,
              0x17,
              0x00,
              0x0b,
              0x00,
              0x02,
              0x01,
              0x00,
              0x00,
              0x0d,
              0x00,
              0x04,
              0x00,
              0x02,
              0x04,
              0x03,
            ];
            final helloBody = <int>[
              0x03,
              0x03,
              ...List.filled(32, 0x22),
              0x00,
              0x00,
              cipherSuites.length,
              ...cipherSuites,
              0x01,
              0x00,
              0x00,
              extensions.length,
              ...extensions,
            ];
            final hsLen = helloBody.length;
            final recLen = hsLen + 4;
            rstProbe.add([
              0x16,
              0x03,
              0x01,
              (recLen >> 8) & 0xff,
              recLen & 0xff,
              0x01,
              (hsLen >> 16) & 0xff,
              (hsLen >> 8) & 0xff,
              hsLen & 0xff,
              ...helloBody,
            ]);
            await rstProbe.flush();
            rstProbe.destroy();

            client = await _VmServiceClient.connect(uri, tlsSha256: tlsSha256);
            // Calling _yieldControlToDDS triggers a second server-state
            // notification with 127.0.0.1; server_announced must suppress it.
            await client.call('_yieldControlToDDS', {
              'uri': 'http://127.0.0.1:12345/',
            });
            final statesBefore = session.isolateStates.length;
            final restartResp = await client.call('ext.dartbrew.restart', {
              'kernelPath': gen2.path,
            });
            expect(
              restartResp['result'],
              isA<Map<String, Object?>>(),
              reason: 'Unexpected restart response: $restartResp',
            );
            await session.waitForOutput('tls-gen2');
            await session.waitForStateCount(statesBefore + 2);
            expect(session.isolateStates.last, 'idle');

            final exitResp = await client.call('ext.dartbrew.exit');
            expect(exitResp['result'], isA<Map<String, Object?>>());
            expect(await session.finish(), 0);
            expect(session.vmServiceCount, 1);
          } finally {
            await client?.close();
            await session.dispose();
          }
        },
      );
    },
  );
}

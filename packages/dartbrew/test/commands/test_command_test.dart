import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/commands/test.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/targets/ctr/azahar.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/project_pubspec.dart'
    show maxPubspecBytes;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_console.dart';
import '../support/fake_sdk.dart';
import '../support/test_events.dart';
import '../support/test_folder.dart';

const _deadlines = RunDeadlines(
  connect: Duration(milliseconds: 600),
  idle: Duration(milliseconds: 400),
);

typedef _Result = ({int? code, String out, String err, String project});

/// A stage that exits on cancellation or reports a natural failure after a
/// short deadline, so a missed interrupt does not hang the regression test.
class _WaitingStage implements Process {
  final _exit = Completer<int>();
  late final Timer _deadline;
  bool killed = false;

  _WaitingStage() {
    _deadline = Timer(
      const Duration(milliseconds: 300),
      () => _exit.complete(42),
    );
  }

  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    if (_exit.isCompleted) return false;
    killed = true;
    _deadline.cancel();
    _exit.complete(1);
    return true;
  }

  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => Stream.value(utf8.encode('stage diagnostic'));
  @override
  Never noSuchMethod(Invocation invocation) =>
      super.noSuchMethod(invocation) as Never;
}

String _project(Map<String, String> files) {
  final root = testFolder('dartbrew-test-');
  final files0 = {'pubspec.yaml': 'name: hello\n', ...files};
  files0.forEach((path, contents) {
    File(p.join(root.path, path))
      ..createSync(recursive: true)
      ..writeAsStringSync(contents);
  });
  return root.resolveSymbolicLinksSync();
}

const _testFile = "import 'package:test/test.dart';\nvoid main() {}\n";

Future<int> _freeTcpPort() async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close();
  return port;
}

/// A console that plays [stream]'s lines as output records and ends the run
/// normally.
Future<FakeConsole> _console(RecordedStream stream) async {
  final console = await FakeConsole.start(
    script: (app) async {
      app.begin();
      for (final line in stream.lines) {
        app.output(line);
      }
      app
        ..cleanup('pass')
        ..terminal('pass');
      await app.close();
    },
  );
  addTearDown(console.close);
  return console;
}

Future<_Result> _test(
  String project,
  List<String> args, {
  FakeConsole? console,
  AzaharHost? azaharHost,
  ProcessStarter start = startBuildStub,
  String command = 'test',
  StringBuffer? out,
  Stream<Object?> Function()? interrupts,
  Future<void> Function(int exitCode)? exitProcess,
  FakeSdk? sdk,
}) async {
  final activeSdk = sdk ?? ctrBuildSdk();
  out ??= StringBuffer();
  final err = StringBuffer();
  NetloaderClient transport() => NetloaderClient(
    port: console?.port ?? 1,
    receiveAddress: InternetAddress.loopbackIPv4,
    broadcastAddress: InternetAddress.loopbackIPv4,
    interfaceAddresses: () async => [InternetAddress.loopbackIPv4],
  );
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      testCommand(
        environment: activeSdk.environment,
        start: start,
        transport: transport,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        azaharHost: azaharHost,
        interrupts: interrupts,
        exitProcess: exitProcess ?? (_) => fail('exitProcess called'),
        out: out,
        err: err,
      ),
    )
    ..addCommand(
      runCommand(
        environment: activeSdk.environment,
        start: start,
        transport: transport,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        out: out,
        err: err,
      ),
    );
  final code = await runner.run([
    command,
    '--sdk',
    activeSdk.root.path,
    '--project-directory',
    project,
    '--host-port',
    '${await _freeTcpPort()}',
    '-d',
    '127.0.0.1',
    ...args,
  ]);
  return (code: code, out: '$out', err: '$err', project: project);
}

String _entrypoint(String project) => File(
  p.join(project, '.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
).readAsStringSync();

/// Wraps [startBuildStub] so the kernel stage fails for [bad] and for any
/// entrypoint importing it, like a syntax error in that file.
ProcessStarter _failingKernelFor(String bad) {
  final script = File(p.join(testFolder('dartbrew-kfail-').path, 'k.dart'))
    ..writeAsStringSync('''
import 'dart:io';
void main() {
  stderr.writeln("$bad:2:1: Error: Expected ';' after this.");
  exitCode = 254;
}
''');
  return (
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    ProcessStartMode mode = ProcessStartMode.normal,
  }) {
    final entry = arguments.isEmpty ? '' : arguments.last;
    final failing =
        p.basenameWithoutExtension(executable) == 'kernel' &&
        (p.basename(entry) == bad ||
            (entry.endsWith('dartbrew_test.dart') &&
                File(entry).readAsStringSync().contains(bad)));
    if (failing) {
      return Process.start(Platform.resolvedExecutable, [
        script.path,
      ], workingDirectory: workingDirectory);
    }
    return startBuildStub(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      mode: mode,
    );
  };
}

void main() {
  test('three passing tests on the console report "All tests passed!" and '
      'exit 0; the app is a test build of the project', () async {
    final project = _project({
      'test/a_test.dart': _testFile,
      'test/nested/b_test.dart': _testFile,
      'test/helper.dart': '',
    });
    final console = await _console(RecordedStream.passing(3));
    final r = await _test(project, [], console: console);

    expect(r.code, 0, reason: r.err);
    expect(r.out, endsWith('+3: All tests passed!\n'));
    expect((await console.uploaded).name, 'dartbrew-hello-test-jit.3dsx');
    final source = _entrypoint(project);
    expect(source, contains('test/a_test.dart" as t0;'));
    expect(source, contains('test/nested/b_test.dart" as t1;'));
    expect(source, isNot(contains('helper.dart')));
  });

  test('one pure test and one subprocess spawn report processes as '
      'unsupported, 1 passed 1 failed, exit 1', () async {
    final project = _project({'test/proc_test.dart': _testFile});
    final console = await _console(RecordedStream.unsupportedProcess());
    final r = await _test(project, [], console: console);

    expect(r.code, 1);
    expect(r.out, contains('proc_test.dart: spawns [E]'));
    expect(r.out, contains('processes is not supported on CTR'));
    expect(r.out, endsWith('+1 -1: Some tests failed.\n'));
  });

  test('a test program that calls exit(3) after its tests makes test exit '
      '3 and says so', () async {
    final project = _project({'test/a_test.dart': _testFile});
    final stream = RecordedStream.passing(1);
    final console = await FakeConsole.start(
      script: (app) async {
        app.begin();
        stream.lines.forEach(app.output);
        app
          ..cleanup('pass')
          ..terminal('fail', exitCode: 3);
        await app.close();
      },
    );
    addTearDown(console.close);
    final r = await _test(project, [], console: console);

    expect(r.code, 3);
    expect(r.out, contains('exit code 3'));
  });

  test('a run that stops without done fails the unfinished tests', () async {
    final project = _project({'test/a_test.dart': _testFile});
    final stream = RecordedStream();
    final suite = stream.suite('test/a_test.dart');
    stream
      ..plan(suite, ['one', 'two', 'three'])
      ..pass(suite, 'one')
      ..start(suite, 'two');
    final console = await FakeConsole.start(
      script: (app) async {
        app.begin();
        stream.lines.forEach(app.output);
        app.output("Failed to resolve native function 'Process_Start'");
        await app.close(); // No terminal record: the VM died.
      },
    );
    addTearDown(console.close);
    final r = await _test(project, [], console: console);

    expect(r.code, 1);
    expect(r.out, contains('processes is not supported on CTR'));
    expect(r.out, endsWith('+1 -2: Some tests failed.\n'));
  });

  test('--name and --plain-name are baked into the entrypoint', () async {
    final project = _project({'test/a_test.dart': _testFile});
    final console = await _console(RecordedStream.passing(1));
    final r = await _test(project, [
      '--name',
      'parse',
      '--plain-name',
      'int, really',
      'test/a_test.dart',
    ], console: console);

    expect(r.code, 0, reason: r.err);
    final source = _entrypoint(project);
    expect(source, contains('RegExp("parse"),'));
    expect(source, contains('"int, really",'));
  });

  test(
    '--verdict records the device identity without corrupting reporter events',
    () async {
      for (final fail in [false, true]) {
        final project = _project({'test/a_test.dart': _testFile});
        final console = await _console(
          fail
              ? RecordedStream.unsupportedProcess()
              : RecordedStream.passing(2),
        );
        final r = await _test(project, [
          '--reporter',
          'json',
          '--verdict',
        ], console: console);
        expect(r.code, fail ? 1 : 0, reason: r.err);
        final events = const LineSplitter()
            .convert(r.out)
            .map((line) => jsonDecode(line) as Map<String, Object?>);
        expect(events.every((event) => event.containsKey('type')), isTrue);
        expect(events.last['type'], 'done');
        expect(events.last['success'], !fail);
        final dir = p.join(
          project,
          '.dart_tool',
          'dartbrew',
          'test',
          'ctr',
          'jit',
        );
        Map<String, Object?> load(String name) =>
            jsonDecode(File(p.join(dir, name)).readAsStringSync())
                as Map<String, Object?>;
        final id = load('run.json');
        final verdict = load('verdict.json');
        expect(verdict['cleanup'], 'pass');
        expect(verdict['test_exit_code'], r.code);
        expect(verdict['run_id'], (await console.uploaded).identity('run_id'));
        expect(verdict['run_id'], id['run_id']);
        expect(verdict['artifact_sha256'], id['artifact_sha256']);
        expect(
          verdict['sdk_manifest_sha256'],
          matches(RegExp(r'^[a-f0-9]{64}$')),
        );
      }
    },
  );

  test('--reporter json writes protocol events to stdout', () async {
    final project = _project({'test/a_test.dart': _testFile});
    final console = await _console(RecordedStream.passing(2));
    final r = await _test(project, ['--reporter', 'json'], console: console);

    expect(r.code, 0, reason: r.err);
    final lines = r.out.trim().split('\n');
    expect(
      lines.first,
      startsWith('{"type":"start","protocolVersion":"0.1.1"'),
    );
    expect(lines[1], startsWith('{"type":"allSuites","count":1'));
    expect(lines.last, startsWith('{"type":"done","success":true'));
  });

  group('--reporter json ends with done', () {
    Map<String, Object?> lastEvent(String out) =>
        jsonDecode(const LineSplitter().convert(out).last)
            as Map<String, Object?>;

    test('when a test fails', () async {
      final project = _project({'test/proc_test.dart': _testFile});
      final console = await _console(RecordedStream.unsupportedProcess());
      final r = await _test(project, ['-r', 'json'], console: console);

      expect(r.code, 1);
      expect(lastEvent(r.out), containsPair('type', 'done'));
      expect(lastEvent(r.out), containsPair('success', false));
    });

    test('when the device drops mid-run', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final stream = RecordedStream();
      final suite = stream.suite('test/a_test.dart');
      stream
        ..plan(suite, ['one', 'two'])
        ..start(suite, 'one');
      final console = await FakeConsole.start(
        script: (app) async {
          app.begin();
          stream.lines.forEach(app.output);
          await app.close();
        },
      );
      addTearDown(console.close);
      final r = await _test(project, ['-r', 'json'], console: console);

      expect(r.code, 1);
      expect(lastEvent(r.out), containsPair('type', 'done'));
      expect(lastEvent(r.out), containsPair('success', false));
    });

    test(
      'when the app cannot be sent, keeping the message and exit code',
      () async {
        final project = _project({'test/a_test.dart': _testFile});
        final r = await _test(project, ['-r', 'json']);

        expect(r.code, 1);
        expect(r.err, contains('Could not connect to the netloader'));
        expect(lastEvent(r.out), {
          'type': 'done',
          'success': false,
          'time': isA<int>(),
        });
      },
    );

    test('when the build fails', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final out = StringBuffer();
      await expectLater(
        _test(
          project,
          ['-r', 'json'],
          start: _failingKernelFor('dartbrew_test.dart'),
          out: out,
        ),
        throwsA(isA<StageFailure>()),
      );
      expect(lastEvent('$out'), containsPair('type', 'done'));
      expect(lastEvent('$out'), containsPair('success', false));
    });

    for (final stage in ['packages', 'link']) {
      test(
        'interrupt during $stage startup reaps child before reporter exits',
        () async {
          final project = _project({'test/a_test.dart': _testFile});
          final interrupts = StreamController<Object?>(sync: true);
          addTearDown(interrupts.close);
          late _WaitingStage child;
          final exit = Completer<(int, bool)>();
          final result = await _test(
            project,
            ['-r', 'json'],
            interrupts: () => interrupts.stream,
            exitProcess: (code) async => exit.complete((code, child.killed)),
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  final selected = stage == 'packages'
                      ? args.isNotEmpty && args.first == 'pub'
                      : args.contains('--gc-sections');
                  if (selected) {
                    child = _WaitingStage();
                    interrupts.add(null);
                    await Future<void>(() {});
                    return child;
                  }
                  return startBuildStub(
                    exe,
                    args,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    mode: mode,
                  );
                },
          );
          expect(result.code, 130);
          expect(await exit.future, (130, true));
          expect(lastEvent(result.out), containsPair('type', 'done'));
          expect(result.err, isNot(contains('Sending ')));
          final work = p.join(
            project,
            '.dart_tool',
            'dartbrew',
            'test',
            'ctr',
            'jit',
            'work',
          );
          expect(
            File(p.join(work, '$stage.log')).readAsStringSync(),
            contains('stage diagnostic'),
          );
        },
      );
    }

    for (final duringStart in [true, false]) {
      test(
        'interrupt disposes Azahar before exit (during startup: $duringStart)',
        () async {
          final project = _project({'test/a_test.dart': _testFile});
          final script = File(p.join(project, 'emulator.dart'))
            ..writeAsStringSync(
              "import 'dart:async'; void main() { Timer(const Duration(minutes: 1), () {}); }",
            );
          final interrupts = StreamController<Object?>(sync: true);
          addTearDown(interrupts.close);
          Process? emulator;
          bool reaped = false;
          addTearDown(() => emulator?.kill());
          final status = Completer<(int, bool)>();
          final result = await _test(
            project,
            ['-r', 'json', '-d', 'azahar', '--azahar', script.path],
            azaharHost: AzaharHost(
              operatingSystem: Platform.operatingSystem,
              environment: {'DARTBREW_AZAHAR_SDMC': p.join(project, 'sdmc')},
              currentDirectory: project,
            ),
            interrupts: () => interrupts.stream,
            exitProcess: (code) async => status.complete((code, reaped)),
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  if (exe != script.path) {
                    return startBuildStub(
                      exe,
                      args,
                      workingDirectory: workingDirectory,
                      environment: environment,
                      mode: mode,
                    );
                  }
                  final child = emulator = await Process.start(
                    Platform.resolvedExecutable,
                    [script.path],
                  );
                  child.exitCode.then((_) => reaped = true);
                  if (duringStart) {
                    interrupts.add(null);
                  } else {
                    Timer.run(() => interrupts.add(null));
                  }
                  return child;
                },
          );
          expect(await status.future, (130, true));
          expect(result.code, 130);
        },
      );
    }

    test('interrupting native compilation cleans staging before exit', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final interrupts = StreamController<Object?>();
      addTearDown(interrupts.close);
      final exit = Completer<({int code, bool staged})>();
      Directory? staging;
      final result = await _test(
        project,
        ['-r', 'json'],
        interrupts: () => interrupts.stream,
        exitProcess: (code) async {
          exit.complete((code: code, staged: staging!.existsSync()));
        },
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              if (args.length == 1 &&
                  args.single.startsWith('@') &&
                  staging == null) {
                final response = File(args.single.substring(1));
                staging = response.parent.parent;
                final script = File(p.join(project, 'pending.dart'))
                  ..writeAsStringSync(
                    'Future<void> main() => Future<void>.delayed(const Duration(seconds: 20));',
                  );
                final child = await Process.start(Platform.resolvedExecutable, [
                  script.path,
                ]);
                interrupts.add(null);
                return child;
              }
              return startBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
              );
            },
      );
      expect(result.code, 130);
      expect(await exit.future, (code: 130, staged: false));
      expect(lastEvent(result.out), containsPair('type', 'done'));
    });

    test('when the user interrupts the run, then exits 130', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final interrupts = StreamController<Object?>();
      final stream = RecordedStream();
      final suite = stream.suite('test/a_test.dart');
      stream
        ..plan(suite, ['one', 'two'])
        ..start(suite, 'one');
      final console = await FakeConsole.start(
        script: (app) async {
          app.begin();
          stream.lines.forEach(app.output);
          await app.socket.flush();
          interrupts.add(null);
        },
      );
      addTearDown(console.close);
      final exits = <int>[];
      final r = await _test(
        project,
        ['-r', 'json'],
        console: console,
        interrupts: () => interrupts.stream,
        exitProcess: (code) async => exits.add(code),
      );

      expect(exits, [130]);
      final done = [
        for (final line in const LineSplitter().convert(r.out))
          if (line.startsWith('{"type":"done"')) line,
      ];
      expect(done, hasLength(1));
      expect(lastEvent(r.out), containsPair('type', 'done'));
      expect(lastEvent(r.out), containsPair('success', false));
    });

    test('compact output gains nothing when the app cannot be sent', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final r = await _test(project, []);

      expect(r.code, 1);
      expect(r.out, isEmpty);
    });
  });

  test('a syntax error in one of three files is a load error; the other two '
      'run and the command exits 1', () async {
    final project = _project({
      'test/a_test.dart': _testFile,
      'test/bad_test.dart': 'void main() {',
      'test/c_test.dart': _testFile,
    });
    // The rebuilt entrypoint numbers its events after the host load error.
    final stream = RecordedStream(firstId: 2);
    final a = stream.suite('test/a_test.dart');
    final c = stream.suite('test/c_test.dart');
    stream
      ..plan(a, ['a'])
      ..plan(c, ['c'])
      ..pass(a, 'a')
      ..pass(c, 'c')
      ..done();
    final console = await _console(stream);
    final r = await _test(
      project,
      [],
      console: console,
      start: _failingKernelFor('bad_test.dart'),
    );

    expect(r.code, 1, reason: r.err);
    expect(
      r.out,
      contains(
        '+0 -1: loading test/bad_test.dart [E]\n'
        '  Failed to load "test/bad_test.dart":\n',
      ),
    );
    expect(r.out, contains("Error: Expected ';' after this."));
    expect(r.out, contains('test/a_test.dart: a'));
    expect(r.out, contains('test/c_test.dart: c'));
    expect(r.out, endsWith('+2 -1: Some tests failed.\n'));
    final source = _entrypoint(project);
    expect(source, isNot(contains('bad_test.dart')));
    expect(source, contains('int _nextId = 2;'));
  });

  test('a kernel failure no single file explains is rethrown', () async {
    final project = _project({'test/a_test.dart': _testFile});
    await expectLater(
      _test(project, [], start: _failingKernelFor('dartbrew_test.dart')),
      throwsA(
        isA<StageFailure>()
            .having((e) => e.stage, 'stage', 'kernel')
            .having((e) => e.message, 'message', startsWith('kernel failed')),
      ),
    );
  });

  test('test and run build into separate directories, so neither deletes '
      "the other's build", () async {
    final project = _project({
      'test/a_test.dart': _testFile,
      'bin/main.dart': 'void main() {}',
    });
    final testApp = File(
      p.join(
        project,
        '.dart_tool/dartbrew/test/ctr/jit/dartbrew-hello-test-jit.3dsx',
      ),
    );
    final runApp = File(
      p.join(
        project,
        '.dart_tool/dartbrew/run/ctr/jit/dartbrew-hello-jit.3dsx',
      ),
    );

    Future<void> build(String command) async {
      final console = await _console(RecordedStream.passing(1));
      final r = await _test(project, [], console: console, command: command);
      expect(r.code, 0, reason: r.err);
    }

    await build('test');
    expect(testApp.existsSync(), isTrue);
    await build('run');
    expect(runApp.existsSync(), isTrue);
    expect(testApp.existsSync(), isTrue, reason: 'run kept the test build');
    await build('test');
    expect(runApp.existsSync(), isTrue, reason: 'test kept the run build');
  });

  test('no test files exits 79', () async {
    final project = _project({'test/helper.dart': ''});
    final r = await _test(project, []);

    expect(r.code, 79);
    expect(r.err, contains('No test files were found'));
  });

  test('a test_api outside the tested range warns', () async {
    final project = _project({
      'test/a_test.dart': _testFile,
      'pubspec.lock':
          'packages:\n  test_api:\n    dependency: transitive\n'
          '    source: hosted\n    version: "0.8.0"\n',
    });
    final console = await _console(RecordedStream.passing(1));
    final r = await _test(project, [], console: console);

    expect(r.code, 0, reason: r.err);
    expect(r.err, contains('Warning: this project resolves test_api 0.8.0'));
  });

  test('a test path outside the project is a usage error', () async {
    final project = _project({'test/a_test.dart': _testFile});
    await expectLater(_test(project, ['..']), throwsA(isA<UsageException>()));
  });

  test(
    'the per-file kernel checks use the platform and packages of the build',
    () async {
      final project = _project({
        'test/a_test.dart': _testFile,
        'test/bad_test.dart': '',
      });
      final console = await _console(RecordedStream.passing(1));
      await _test(
        project,
        [],
        console: console,
        start: _failingKernelFor('bad_test.dart'),
      );
      final checks = File(
        p.join(
          project,
          '.dart_tool',
          'dartbrew',
          'test',
          'check',
          'commands.json',
        ),
      ).readAsStringSync();
      expect(checks, contains('--platform='));
      expect(checks, contains('--packages='));
      expect(checks, contains('--enable-asserts'));
      expect(checks, contains('check-0'));
      expect(checks, contains('check-1'));
    },
  );

  group('Phase 1 test CLI parity', () {
    test('enables asserts by default and honors --no-enable-asserts', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final console1 = await _console(RecordedStream.passing(1));
      final r1 = await _test(project, [], console: console1);
      expect(r1.code, 0, reason: r1.err);
      final work = p.join(
        project,
        '.dart_tool',
        'dartbrew',
        'test',
        'ctr',
        'jit',
        'work',
        'commands.json',
      );
      expect(File(work).readAsStringSync(), contains('--enable-asserts'));

      final console2 = await _console(RecordedStream.passing(1));
      final r2 = await _test(project, [
        '--no-enable-asserts',
      ], console: console2);
      expect(r2.code, 0, reason: r2.err);
      expect(
        File(work).readAsStringSync(),
        isNot(contains('--enable-asserts')),
      );
    });

    test('validates --tags, --exclude-tags, --timeout, and seed; supports '
        'per-suite query params and rejects ?line=/?col=', () async {
      final project = _project({'test/a_test.dart': _testFile});
      await expectLater(
        _test(project, ['-t', 'bad &&']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['-x', '(unclosed']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['--timeout', 'notaduration']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['--timeout', '30S']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['--test-randomize-ordering-seed', '-1']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['test/a_test.dart?line=10']),
        throwsA(isA<UsageException>()),
      );
      await expectLater(
        _test(project, ['test/a_test.dart?col=3']),
        throwsA(isA<UsageException>()),
      );

      final console = await _console(RecordedStream.passing(1));
      final r = await _test(project, [
        '-t',
        'unit && !slow',
        '-x',
        'flaky',
        '--timeout',
        '2x',
        '--run-timeout',
        '30',
        '--fail-fast',
        '--run-skipped',
        '--no-chain-stack-traces',
        '--test-randomize-ordering-seed',
        '123',
        '-r',
        'silent',
        '--no-color',
        'test/a_test.dart?name=foo&plain-name=bar',
      ], console: console);
      expect(r.code, 0, reason: r.err);
      expect(r.out, isEmpty);
      final generated = File(
        p.join(project, '.dart_tool', 'dartbrew', 'test', 'dartbrew_test.dart'),
      ).readAsStringSync();
      expect(generated, contains('BooleanSelector.parse("unit && !slow")'));
      expect(generated, contains('BooleanSelector.parse("flaky")'));
      expect(generated, contains('Timeout.parse("2x")'));
      expect(generated, contains('const bool _failFast = true;'));
      expect(generated, contains('const bool _runSkipped = true;'));
      expect(generated, contains('const bool _baseChainStackTraces = false;'));
      expect(generated, contains('math.Random(123)'));
      expect(generated, contains('RegExp("foo")'));
      expect(generated, contains('"bar"'));
    });

    test(
      'loads dart_test.yaml, warns on unsupported desktop-only keys, '
      'supports 1m30s timeouts, and lets CLI flags override scalar options',
      () async {
        final project = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': '''
timeout: 1m30s
include_tags: fast
exclude_tags: flaky
fail_fast: true
reporter: failures-only
concurrency: 4
pause_after_load: true
override_platforms:
  vm: {}
tags:
  slow:
    timeout: 2x
presets:
  ci:
    reporter: expanded
''',
        });
        final console = await _console(RecordedStream.passing(1));
        final r = await _test(project, ['-r', 'expanded'], console: console);
        expect(r.code, 0, reason: r.err);
        expect(
          r.err,
          contains('Warning: unsupported dart_test.yaml option "concurrency"'),
        );
        expect(
          r.err,
          contains(
            'Warning: unsupported dart_test.yaml option "pause_after_load"',
          ),
        );
        expect(
          r.err,
          contains(
            'Warning: unsupported dart_test.yaml option "override_platforms"',
          ),
        );
        expect(
          r.err,
          isNot(contains('unsupported dart_test.yaml option "tags"')),
        );
        expect(
          r.err,
          isNot(contains('unsupported dart_test.yaml option "presets"')),
        );
        final generated = File(
          p.join(
            project,
            '.dart_tool',
            'dartbrew',
            'test',
            'dartbrew_test.dart',
          ),
        ).readAsStringSync();
        expect(generated, contains('Timeout.parse("1m30s")'));
        expect(generated, contains('BooleanSelector.parse("fast")'));
        expect(generated, contains('BooleanSelector.parse("flaky")'));
        expect(generated, contains('const bool _failFast = true;'));
        expect(r.out, contains('All tests passed!'));

        // Invalid dart_test.yaml timeout throws FormatException (not UsageException).
        final badYamlProject = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': 'timeout: 30S\n',
        });
        await expectLater(
          _test(badYamlProject, []),
          throwsA(isA<FormatException>()),
        );

        // Non-string top-level keys and YAML alias amplification bombs are rejected.
        final complexKeyProject = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': '? [a, b]\n: 1\n',
        });
        await expectLater(
          _test(complexKeyProject, []),
          throwsA(isA<FormatException>()),
        );

        final chunk = 'a' * 4096;
        final aliases = List.filled(300, '*s').join(', ');
        final aliasBombProject = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': '_s: &s "$chunk"\nplain_names: [$aliases]\n',
        });
        await expectLater(
          _test(aliasBombProject, []),
          throwsA(isA<FormatException>()),
        );

        // Exponential YAML alias DAG in a mapping key is rejected BEFORE loadYaml.
        final dagLines = <String>['a0: &a0 [1, 1]'];
        for (var i = 1; i <= 35; i++) {
          dagLines.add('a$i: &a$i [*a${i - 1}, *a${i - 1}]');
        }
        dagLines.add('? *a35');
        dagLines.add(': 1');
        final dagProject = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': '${dagLines.join('\n')}\n',
        });
        await expectLater(
          _test(dagProject, []),
          throwsA(isA<FormatException>()),
        );

        // Regression tests for YAML anchor/alias scanner bypasses and deep
        // collection nesting stack-overflow bombs.
        for (final bypassYaml in [
          'x: a"\na0: &a0 [1, 1]\n',
          "x: a'\na0: &a0 [1, 1]\n",
          'x:\n- k: |\n  a0: &a0 [1, 1]\n',
          'x: |\n  "\na0: &a0 [1, 1]\n',
          'x: foo\n  "\na0: &a0 [1, 1]\n',
          '[foo\n" , &a0 [1, 1]] # "\n',
          '[!" ", &a0 [1, 1]] # "\n',
          '{# ["\na0: &a0 [1, 1]}\n',
          '["k"#["\n, &a0 [1, 1]]\n',
          '%X ["\n---\na0: &a0 [1, 1]\n',
          '{"a"\n:&a [1, 1]}\n',
          '\uFEFF a0: &a0 [1, 1]\n',
          'a0: !<tag:yaml.org,2002:seq> &a0 [1, 1]\n',
          'a0: !<tag:yaml.org,2002:seq>&a0 [1, 1]\n',
          '{"a":! &a0 [1, 1]}\n',
          '--- &a0 [1, 1]\n',
          '{"a":#\n&a [1, 1]}\n',
          'x: foo\n  [bar\n? &a\n  - 1\n: 1\n',
          'a:\n  foo\n  \'bar\'\nx: &a 1\n',
          'a:#: &a [1, 1]\n',
          'a:": &a [1, 1] # "\n',
          "a:': &a [1, 1] # '\n",
          'a: [x:": &a [1, 1], y: x"]\n',
          '-]#: &a [1, 1]\n',
          '-,": &a [1, 1] # "\n',
          '{"a":&a [1, 1]}\n',
          '{"a" :&a [1, 1]}\n',
          '{[1]:&a [1, 1]}\n',
          "\uFEFF--- 'a: &a [1, 1] #'\n",
          "foo\n'a: [&a [1, 1]] #'\n",
          "foo\n\n  'b: [&a [1, 1]] #'\n",
          "foo\n  -\n  'b: [&a [1, 1]] #'\n",
          '${'[ # ]\n' * 200}\n',
          '${': ' * 40}1\n',
          '${': '}${'- ' * 40}1\n',
          '${'- ' * 16}|\n${'\t' * 130}- 1\n',
          '${'[' * 140}${']' * 140}\n',
          '${'- ' * 40}1\n',
        ]) {
          final bypassProject = _project({
            'test/a_test.dart': _testFile,
            'dart_test.yaml': bypassYaml,
          });
          await expectLater(
            _test(bypassProject, []),
            throwsA(isA<FormatException>()),
            reason: 'bypassYaml=${jsonEncode(bypassYaml)}',
          );
        }

        // Deeply nested/chained BooleanSelector expressions are rejected
        // before BooleanSelector.parse can overflow the stack.
        for (final deepSelector in [
          '${'(' * 80}a${')' * 80}',
          '${'!' * 80}a',
          '${'/*' * 80}a',
          'a' * 1025,
        ]) {
          final deepProject = _project({
            'test/a_test.dart': _testFile,
            'dart_test.yaml': 'include_tags: "$deepSelector"\n',
          });
          await expectLater(
            _test(deepProject, []),
            throwsA(isA<FormatException>()),
            reason: 'deepSelector.length=${deepSelector.length}',
          );
        }

        // Sibling pubspec.yaml YAML nesting/alias bombs are also rejected.
        final badPubspecProject = _project({
          'pubspec.yaml': '${'[ # ]\n' * 200}\n',
          'test/a_test.dart': _testFile,
        });
        await expectLater(
          _test(badPubspecProject, []),
          throwsA(isA<FormatException>()),
        );

        // Unquoted && in include_tags and quoted &/* remain accepted.
        final validAmpProject = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml':
              'include_tags: unit && !slow\nplain_names: ["*star", "&amp"]\n',
        });
        final consoleAmp = await _console(RecordedStream.passing(1));
        final rAmp = await _test(validAmpProject, [], console: consoleAmp);
        expect(rAmp.code, 0, reason: rAmp.err);

        // Distinct raw forms resolving to the same directory selection and
        // overlapping explicit suite paths are deduplicated.
        final dedupProject = _project({
          'test/a_test.dart': _testFile,
          'test/b_test.dart': _testFile,
        });
        final consoleDedup = await _console(RecordedStream.passing(1));
        final rDedup = await _test(dedupProject, [
          'test?plain-name=foo',
          './test?plain-name=foo',
        ], console: consoleDedup);
        expect(rDedup.code, 0, reason: rDedup.err);
        final dedupSource = File(
          p.join(
            dedupProject,
            '.dart_tool',
            'dartbrew',
            'test',
            'dartbrew_test.dart',
          ),
        ).readAsStringSync();
        expect(
          RegExp(
            r'import "\.\./\.\./\.\./test/a_test\.dart"',
          ).allMatches(dedupSource),
          hasLength(1),
        );

        final consoleOverlap = await _console(RecordedStream.passing(1));
        final rOverlap = await _test(dedupProject, [
          'test',
          './test',
          'test/a_test.dart',
        ], console: consoleOverlap);
        expect(rOverlap.code, 0, reason: rOverlap.err);
        final overlapSource = File(
          p.join(
            dedupProject,
            '.dart_tool',
            'dartbrew',
            'test',
            'dartbrew_test.dart',
          ),
        ).readAsStringSync();
        expect(
          RegExp(
            r'import "\.\./\.\./\.\./test/a_test\.dart"',
          ).allMatches(overlapSource),
          hasLength(1),
        );
      },
    );

    test(
      'rejects symlinked/junctioned dart_test.yaml, test dirs, test files, and escaping paths',
      () async {
        void createDirLink(String linkPath, String targetPath) {
          if (Platform.isWindows) {
            final res = Process.runSync('cmd', [
              '/c',
              'mklink',
              '/J',
              linkPath,
              targetPath,
            ]);
            expect(res.exitCode, 0, reason: '${res.stdout}\n${res.stderr}');
          } else {
            Link(linkPath).createSync(targetPath);
          }
          addTearDown(() {
            if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(linkPath).deleteSync();
            }
          });
        }

        final outside = testFolder('dartbrew-test-outside-');
        final outsideTest = File(p.join(outside.path, 'outside_test.dart'))
          ..writeAsStringSync(_testFile);
        final outsideYaml = File(p.join(outside.path, 'dart_test.yaml'))
          ..writeAsStringSync('reporter: expanded\n');

        // 1. Symlinked/junctioned dart_test.yaml
        final yamlProject = _project({'test/a_test.dart': _testFile});
        createDirLink(p.join(yamlProject, 'dart_test.yaml'), outside.path);
        await expectLater(
          _test(yamlProject, []),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('regular file'),
            ),
          ),
        );

        final yamlFileProject = _project({'test/a_test.dart': _testFile});
        var createdYamlLink = false;
        try {
          Link(
            p.join(yamlFileProject, 'dart_test.yaml'),
          ).createSync(outsideYaml.path);
          createdYamlLink = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
          // Unprivileged Windows without Developer Mode only permits junctions.
        }
        if (createdYamlLink) {
          addTearDown(() {
            final lp = p.join(yamlFileProject, 'dart_test.yaml');
            if (FileSystemEntity.typeSync(lp, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(lp).deleteSync();
            }
          });
          await expectLater(
            _test(yamlFileProject, []),
            throwsA(isA<FormatException>()),
          );
        }

        // 2. Symlinked/junctioned test/ directory (default discovery and explicit)
        final linkedTestDirProject = _project({});
        createDirLink(p.join(linkedTestDirProject, 'test'), outside.path);
        for (final paths in [
          <String>[],
          ['test'],
          ['test/outside_test.dart'],
        ]) {
          await expectLater(
            _test(linkedTestDirProject, paths),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('symbolic links'),
              ),
            ),
            reason: 'paths=$paths',
          );
        }

        // 3. Symlinked/junctioned subdirectory inside test/
        final nestedLinkProject = _project({'test/a_test.dart': _testFile});
        createDirLink(p.join(nestedLinkProject, 'test', 'sub'), outside.path);
        for (final paths in [
          <String>[],
          ['test/sub'],
          ['test/sub/outside_test.dart'],
        ]) {
          await expectLater(
            _test(nestedLinkProject, paths),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('symbolic links'),
              ),
            ),
            reason: 'nested paths=$paths',
          );
        }

        // 4. Symlinked test file inside test/ when host permits
        final linkedFileProject = _project({'test/a_test.dart': _testFile});
        final linkedFilePath = p.join(linkedFileProject, 'test', 'b_test.dart');
        var createdTestFileLink = false;
        try {
          Link(linkedFilePath).createSync(outsideTest.path);
          createdTestFileLink = true;
        } on FileSystemException catch (error) {
          if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
          // Unprivileged Windows without Developer Mode only permits junctions.
        }
        if (createdTestFileLink) {
          addTearDown(() {
            if (FileSystemEntity.typeSync(linkedFilePath, followLinks: false) ==
                FileSystemEntityType.link) {
              Link(linkedFilePath).deleteSync();
            }
          });
          await expectLater(
            _test(linkedFileProject, []),
            throwsA(isA<UsageException>()),
          );
          await expectLater(
            _test(linkedFileProject, ['test/b_test.dart']),
            throwsA(isA<UsageException>()),
          );
        }

        // 5. Explicit test path escaping the project root
        final escapeProject = _project({'test/a_test.dart': _testFile});
        for (final escaping in ['../outside_test.dart', outsideTest.path]) {
          await expectLater(
            _test(escapeProject, [escaping]),
            throwsA(
              isA<UsageException>().having(
                (e) => e.message,
                'message',
                contains('inside the project directory'),
              ),
            ),
            reason: 'escaping=$escaping',
          );
        }
      },
    );

    test('forwards stderr lines from test process to session', () async {
      final project = _project({'test/a_test.dart': _testFile});
      final stream = RecordedStream.passing(1);
      final console = await FakeConsole.start(
        script: (app) async {
          app
            ..begin()
            ..output('from stderr', stream: 'stderr');
          stream.lines.forEach(app.output);
          app
            ..cleanup('pass')
            ..terminal('pass');
          await app.close();
        },
      );
      addTearDown(console.close);
      final r = await _test(project, [], console: console);
      expect(r.code, 0, reason: r.err);
      expect(r.out, contains('from stderr'));
    });

    test('--build-only skips device/port, warms build cache for test, and '
        '--build-only --verdict exits 64', () async {
      final sdk = ctrBuildSdk();
      final project = _project({'test/a_test.dart': _testFile});
      writeFreshPackageManifests(project, packageName: 'hello');
      final counts = <String, int>{};
      Future<Process> depStub(
        String exe,
        List<String> args, {
        String? workingDirectory,
        Map<String, String>? environment,
        ProcessStartMode mode = ProcessStartMode.normal,
      }) => startDepfileBuildStub(
        exe,
        args,
        workingDirectory: workingDirectory,
        environment: environment,
        mode: mode,
        counts: counts,
      );

      final pre = await _test(
        project,
        [
          '--build-only',
          '-d',
          'azahar',
          '--azahar',
          p.join(project, 'does-not-exist-azahar'),
        ],
        sdk: sdk,
        start: depStub,
      );
      expect(pre.code, 0, reason: pre.err);
      expect(pre.out, isEmpty);
      expect(counts['kernel'], 1);

      final console = await _console(RecordedStream.passing(1));
      final launched = await _test(
        project,
        ['--offline', '--mode', 'aot'],
        sdk: sdk,
        console: console,
        start: depStub,
      );
      expect(launched.code, 0, reason: launched.err);
      expect(counts['kernel'], 1);

      await expectLater(
        _test(project, ['--build-only', '--verdict'], sdk: sdk),
        throwsA(isA<UsageException>()),
      );
    });

    test(
      'when all files fail kernel compilation, reports all load errors, skips '
      'device launch, and emits JSON done(success: false)',
      () async {
        final project = _project({
          'test/bad1_test.dart': 'void main() {',
          'test/bad2_test.dart': 'void main() {',
        });
        final script =
            File(p.join(testFolder('dartbrew-allfail-').path, 'kfail.dart'))
              ..writeAsStringSync('''
import 'dart:io';
void main(List<String> args) {
  stderr.writeln("\${args.last}:1:1: Error: syntax error");
  exitCode = 254;
}
''');
        final console = await FakeConsole.start(
          script: (app) async {
            fail('device must not be contacted when all files fail to compile');
          },
        );
        addTearDown(console.close);
        final r = await _test(
          project,
          ['-r', 'json'],
          console: console,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) {
                if (p.basenameWithoutExtension(exe) == 'kernel') {
                  return Process.start(Platform.resolvedExecutable, [
                    script.path,
                    ...args,
                  ], workingDirectory: workingDirectory);
                }
                return startBuildStub(
                  exe,
                  args,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                );
              },
        );
        expect(r.code, 1);
        final events = [
          for (final line in const LineSplitter().convert(r.out))
            jsonDecode(line) as Map<String, Object?>,
        ];
        final errors = events
            .where((e) => e['type'] == 'error')
            .map((e) => e['error']! as String)
            .toList();
        expect(errors, hasLength(2));
        expect(errors.join('\n'), contains('bad1_test.dart'));
        expect(errors.join('\n'), contains('bad2_test.dart'));
        expect(events.last, containsPair('type', 'done'));
        expect(events.last, containsPair('success', false));
        expect(r.err, isNot(contains('Sending ')));
      },
    );

    test('dart_test.yaml edge cases: empty/comment-only, non-map, oversized, '
        'invalid regex/reporter/field types', () async {
      // Empty and comment-only files are accepted cleanly.
      for (final content in ['', '# only a comment\n   \n']) {
        final project = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': content,
        });
        final console = await _console(RecordedStream.passing(1));
        final r = await _test(project, [], console: console);
        expect(r.code, 0, reason: r.err);
      }

      // Invalid YAML shapes and values throw FormatException.
      for (final (label, content) in [
        ('non-map', '- item\n'),
        ('oversized', 'a: "${'x' * (maxPubspecBytes + 1)}"\n'),
        ('invalid names regex', 'names:\n  - "[unclosed"\n'),
        ('invalid reporter', 'reporter: unknown\n'),
        ('non-string timeout', 'timeout: 30\n'),
        ('non-bool fail_fast', 'fail_fast: "yes"\n'),
        ('non-string list entry', 'names:\n  - 123\n'),
        ('non-list/string plain_names', 'plain_names: 42\n'),
        ('non-list/string paths', 'paths:\n  a: b\n'),
      ]) {
        final project = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': content,
        });
        await expectLater(
          _test(project, []),
          throwsA(isA<FormatException>()),
          reason: label,
        );
      }
    });

    test(
      'dart_test.yaml applies paths, names, plain_names, run_skipped, '
      'chain_stack_traces and merges include_tags additively with --tags',
      () async {
        final project = _project({
          'test/a_test.dart': _testFile,
          'test/b_test.dart': _testFile,
          'dart_test.yaml': '''
paths:
  - test/a_test.dart
names:
  - "^alpha"
plain_names:
  - "needle"
include_tags: fast
exclude_tags: slow
run_skipped: true
chain_stack_traces: false
timeout: 1m 30s
''',
        });
        final console = await _console(RecordedStream.passing(1));
        final r = await _test(project, [
          '--tags',
          'unit',
          '--exclude-tags',
          'flaky',
        ], console: console);
        expect(r.code, 0, reason: r.err);
        final generated = _entrypoint(project);
        expect(generated, contains('test/a_test.dart'));
        expect(generated, isNot(contains('test/b_test.dart')));
        expect(generated, contains('RegExp("^alpha")'));
        expect(generated, contains('"needle"'));
        expect(generated, contains('BooleanSelector.parse("fast")'));
        expect(generated, contains('BooleanSelector.parse("unit")'));
        expect(generated, contains('BooleanSelector.parse("slow")'));
        expect(generated, contains('BooleanSelector.parse("flaky")'));
        expect(generated, contains('const bool _runSkipped = true;'));
        expect(
          generated,
          contains('const bool _baseChainStackTraces = false;'),
        );
        expect(generated, contains('Timeout.parse("1m 30s")'));
      },
    );

    test(
      'selection edges: random/overflow seed, ?full-name=, unknown/malformed '
      'queries, none/0x timeouts, invalid --name regex, missing path vs empty dir',
      () async {
        final project = _project({'test/a_test.dart': _testFile});

        // --test-randomize-ordering-seed=random prints a notice and embeds seed.
        final console1 = await _console(RecordedStream.passing(1));
        final rRandom = await _test(project, [
          '--test-randomize-ordering-seed=random',
          '--timeout',
          'none',
        ], console: console1);
        expect(rRandom.code, 0, reason: rRandom.err);
        expect(
          rRandom.err,
          contains('Shuffling test order with --test-randomize-ordering-seed='),
        );
        expect(_entrypoint(project), contains('math.Random('));
        expect(_entrypoint(project), contains('Timeout.parse("none")'));

        // ?full-name= parses cleanly.
        final console2 = await _console(RecordedStream.passing(1));
        final rFull = await _test(project, [
          'test/a_test.dart?full-name=group%20test',
        ], console: console2);
        expect(rFull.code, 0, reason: rFull.err);
        expect(_entrypoint(project), contains('"group test"'));

        // Invalid CLI selection cases throw UsageException.
        for (final badArgs in [
          ['--test-randomize-ordering-seed', '4294967296'],
          ['--timeout', '0x'],
          ['--name', '[unclosed'],
          ['test/a_test.dart?full-name=a&full-name=b'],
          ['test/a_test.dart?unknown=1'],
          ['?name=foo'],
          ['test/a_test.dart?name=(bad'],
          ['test/does_not_exist_test.dart'],
        ]) {
          await expectLater(
            _test(project, badArgs),
            throwsA(isA<UsageException>()),
            reason: 'args=$badArgs',
          );
        }

        // Empty explicit test directory exits 79 (distinct from non-existent path).
        final emptyDirProject = _project({'test/sub/.keep': ''});
        final rEmpty = await _test(emptyDirProject, ['test/sub']);
        expect(rEmpty.code, 79);
      },
    );

    test(
      'dart_test.yaml supports on_platform for ctr/vm/arm only, recursive '
      'add_presets diamond inheritance, --preset/-P, tags, and CLI precedence',
      () async {
        final project = _project({
          'test/a_test.dart': _testFile,
          'dart_test.yaml': '''
timeout: 10s
retry: 0
skip: "root skip"
add_tags: [root_tag]
on_platform:
  ctr:
    timeout: 20s
    retry: 1
    skip: false
    add_tags: [ctr_tag]
  vm && !browser:
    timeout: 30s
  arm:
    verbose_trace: true
  linux:
    timeout: 99s
    skip: "linux only"
  posix:
    timeout: 88s
  browser:
    timeout: 77s
presets:
  base:
    retry: 2
    add_tags: [base_tag]
    fold_stack_frames:
      except: [helper_pkg]
  left:
    add_presets: [base]
    retry: 3
    add_tags: [left_tag]
  right:
    add_presets: [base]
    timeout: 45s
    add_tags: [right_tag]
  top:
    add_presets: [left, right]
    chain_stack_traces: false
    reporter: expanded
    tags:
      slow:
        timeout: 2m
        retry: 4
        add_tags: [slow_tag]
''',
        });

        // Unknown --preset throws UsageException (exit 64).
        await expectLater(
          _test(project, ['-P', 'missing']),
          throwsA(isA<UsageException>()),
        );

        // With --preset top: diamond base is applied once (left's retry: 3
        // wins over base's retry: 2; right's timeout: 45s wins over vm's 30s).
        final console = await _console(RecordedStream.passing(1));
        final r = await _test(project, [
          '--preset',
          'top',
          '--timeout',
          '55s',
        ], console: console);
        expect(r.code, 0, reason: r.err);
        final generated = _entrypoint(project);
        expect(generated, contains('Timeout.parse("55s")'));
        expect(generated, isNot(contains('99s')));
        expect(generated, isNot(contains('88s')));
        expect(generated, isNot(contains('77s')));
        expect(generated, contains('const int? _baseRetry = 3;'));
        expect(generated, contains('const bool _baseSkip = false;'));
        expect(generated, contains('const bool _baseVerboseTrace = true;'));
        expect(
          generated,
          contains('const bool _baseChainStackTraces = false;'),
        );
        expect(generated, contains('"helper_pkg"'));
        expect(generated, contains('root_tag'));
        expect(generated, contains('ctr_tag'));
        expect(generated, contains('base_tag'));
        expect(generated, contains('left_tag'));
        expect(generated, contains('right_tag'));
        expect(generated, contains('BooleanSelector.parse("slow")'));
        expect(generated, contains('slow_tag'));
        // Base tag is applied only once (diamond deduplication).
        expect(RegExp('"base_tag"').allMatches(generated), hasLength(1));
      },
    );

    test('CLI --timeout, --timeout none, and --no-chain-stack-traces override '
        'dart_test.yaml tags: rules', () async {
      final project = _project({
        'test/a_test.dart': _testFile,
        'dart_test.yaml': '''
timeout: 10s
chain_stack_traces: true
tags:
  slow:
    timeout: 2m
    retry: 4
    add_tags: [slow_tag]
    chain_stack_traces: true
''',
      });

      // Without CLI overrides, tag rules keep timeout and chain_stack_traces.
      final c1 = await _console(RecordedStream.passing(1));
      final r1 = await _test(project, [], console: c1);
      expect(r1.code, 0, reason: r1.err);
      final defaultSource = _entrypoint(project);
      expect(defaultSource, contains('Timeout.parse("2m")'));
      expect(defaultSource, contains('chainStackTraces: true'));

      // --timeout 55s --no-chain-stack-traces strip those fields from tags.
      final c2 = await _console(RecordedStream.passing(1));
      final r2 = await _test(project, [
        '--timeout',
        '55s',
        '--no-chain-stack-traces',
      ], console: c2);
      expect(r2.code, 0, reason: r2.err);
      final overriddenSource = _entrypoint(project);
      expect(overriddenSource, contains('Timeout.parse("55s")'));
      expect(overriddenSource, isNot(contains('Timeout.parse("2m")')));
      expect(
        overriddenSource,
        contains('const bool _baseChainStackTraces = false;'),
      );
      expect(overriddenSource, isNot(contains('chainStackTraces: true')));
      expect(overriddenSource, contains('retry: 4'));
      expect(overriddenSource, contains('slow_tag'));

      // --timeout none also overrides tag rule timeouts.
      final c3 = await _console(RecordedStream.passing(1));
      final r3 = await _test(project, ['--timeout', 'none'], console: c3);
      expect(r3.code, 0, reason: r3.err);
      final noneSource = _entrypoint(project);
      expect(noneSource, contains('Timeout.parse("none")'));
      expect(noneSource, isNot(contains('Timeout.parse("2m")')));
    });

    test(
      'dart_test.yaml rejects preset cycles, dangling add_presets, nested '
      'presets maps, fold_stack_frames conflicts, invalid tags, and depth > 8',
      () async {
        final invalidConfigs = <(String, String)>[
          (
            'direct cycle',
            '''
presets:
  a:
    add_presets: [a]
''',
          ),
          (
            'indirect cycle',
            '''
presets:
  a:
    add_presets: [b]
  b:
    add_presets: [a]
''',
          ),
          (
            'unknown add_presets',
            '''
presets:
  a:
    add_presets: [missing]
''',
          ),
          (
            'nested presets inside preset',
            '''
presets:
  a:
    presets:
      b:
        retry: 1
''',
          ),
          (
            'fold_stack_frames both except and only',
            '''
fold_stack_frames:
  except: [a]
  only: [b]
''',
          ),
          (
            'fold_stack_frames unknown key',
            '''
fold_stack_frames:
  other: [a]
''',
          ),
          (
            'fold_stack_frames invalid package',
            '''
fold_stack_frames:
  only: ["bad-pkg"]
''',
          ),
          ('negative retry', 'retry: -1\n'),
          ('non-int retry', 'retry: "2"\n'),
          ('invalid add_tags name', 'add_tags: ["1bad"]\n'),
          (
            'invalid tag selector identifier',
            '''
tags:
  "1bad":
    retry: 1
''',
          ),
          (
            'invalid preset name',
            '''
presets:
  "bad name":
    retry: 1
''',
          ),
          (
            'nesting depth > 8',
            'a: {b: {c: {d: {e: {f: {g: {h: {i: 1}}}}}}}}\n',
          ),
        ];

        for (final (label, yaml) in invalidConfigs) {
          final project = _project({
            'test/a_test.dart': _testFile,
            'dart_test.yaml': yaml,
          });
          await expectLater(
            _test(project, []),
            throwsA(isA<FormatException>()),
            reason: label,
          );
        }
      },
    );
  });

  group('--allow-insecure-hybrid gate', () {
    test(
      'omits hybrid coordinate on plaintext LAN console unless '
      '--allow-insecure-hybrid is passed, and never writes token to receipts',
      () async {
        final project = _project({'test/a_test.dart': _testFile});
        final stream = RecordedStream();
        final suite = stream.suite('test/a_test.dart');
        final id = stream.start(suite, 'pure');
        stream
          ..testDone(id, 'success')
          ..done();

        List<String>? decodeArgs(List<String> argv) {
          final tokenArg = argv
              .where((a) => a.startsWith('--ctr-args='))
              .firstOrNull;
          if (tokenArg == null) return null;
          final encoded = tokenArg.substring('--ctr-args='.length);
          final padded = encoded.padRight(
            encoded.length + (4 - encoded.length % 4) % 4,
            '=',
          );
          return (jsonDecode(utf8.decode(base64Url.decode(padded))) as List)
              .cast<String>();
        }

        // Default TLS enables hybrid with 4-part coordinate.
        final tlsConsole = await _console(stream);
        final withTls = await _test(project, [
          '--verdict',
        ], console: tlsConsole);
        expect(withTls.code, 0, reason: withTls.err);
        expect(tlsConsole.uploads, hasLength(1));
        final tlsDecoded = decodeArgs(tlsConsole.uploads.single.argv);
        expect(tlsDecoded, isNotNull);
        final tlsHybridArg = tlsDecoded!.singleWhere(
          (a) => a.startsWith('--dartbrew-hybrid='),
        );
        final tlsParts = tlsHybridArg
            .substring('--dartbrew-hybrid='.length)
            .split(':');
        expect(tlsParts, hasLength(4));
        expect(tlsParts[0], 'peer');
        expect(int.parse(tlsParts[1]), inInclusiveRange(1, 65535));
        expect(tlsParts[2], matches(RegExp(r'^[0-9a-f]{64}$')));
        expect(tlsParts[3], tlsConsole.uploads.single.hostTls);
        final entrypointWithTls = _entrypoint(project);

        // With --no-tls and without --allow-insecure-hybrid: no hybrid coordinate.
        final withoutFlagConsole = await _console(stream);
        final withoutFlag = await _test(project, [
          '--no-tls',
          '--verdict',
        ], console: withoutFlagConsole);
        expect(withoutFlag.code, 0, reason: withoutFlag.err);
        expect(withoutFlagConsole.uploads, hasLength(1));
        expect(decodeArgs(withoutFlagConsole.uploads.single.argv), isNull);
        expect(_entrypoint(project), entrypointWithTls);
        final entrypointWithout = _entrypoint(project);

        // With --no-tls and --allow-insecure-hybrid: 3-part peer coordinate
        // passed for runtime resolution, token never persisted to run.json or verdict.json.
        final withFlagConsole = await _console(stream);
        final withFlag = await _test(project, [
          '--no-tls',
          '--allow-insecure-hybrid',
          '--verdict',
        ], console: withFlagConsole);
        expect(withFlag.code, 0, reason: withFlag.err);
        expect(_entrypoint(project), entrypointWithout);
        final decoded = decodeArgs(withFlagConsole.uploads.single.argv);
        expect(decoded, isNotNull);
        final hybridArg = decoded!.singleWhere(
          (a) => a.startsWith('--dartbrew-hybrid='),
        );
        final parts = hybridArg
            .substring('--dartbrew-hybrid='.length)
            .split(':');
        expect(parts, hasLength(3));
        expect(parts[0], 'peer');
        expect(int.parse(parts[1]), inInclusiveRange(1, 65535));
        expect(parts[2], matches(RegExp(r'^[0-9a-f]{64}$')));

        final outDir = p.join(
          project,
          '.dart_tool',
          'dartbrew',
          'test',
          'ctr',
          'jit',
        );
        final runJson = File(p.join(outDir, 'run.json')).readAsStringSync();
        final verdictJson = File(
          p.join(outDir, 'verdict.json'),
        ).readAsStringSync();
        expect(runJson, isNot(contains(parts[2])));
        expect(verdictJson, isNot(contains(parts[2])));
      },
    );
  });
}

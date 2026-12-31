import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/commands/devices.dart';
import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/targets/ctr/azahar.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_console.dart';
import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

const _deadlines = RunDeadlines(
  connect: Duration(milliseconds: 600),
  idle: Duration(milliseconds: 400),
);

final class _Run {
  final int? code;
  final String out;
  final String err;
  final int hostPort;
  final String project;
  _Run(this.code, this.out, this.err, this.hostPort, this.project);

  String get output => p.join(project, '.dart_tool/dartbrew/run/ctr/jit');
}

String _project() {
  final root = testFolder('dartbrew-run-');
  File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: hello\n');
  File(p.join(root.path, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() => print("hello:42");');
  return root.path;
}

NetloaderClient _loopbackClient({required int port, int replyPort = 0}) =>
    NetloaderClient(
      port: port,
      replyPort: replyPort,
      receiveAddress: InternetAddress.loopbackIPv4,
      broadcastAddress: InternetAddress.loopbackIPv4,
      interfaceAddresses: () async => [InternetAddress.loopbackIPv4],
    );

/// Runs `dartbrew run` against a fake SDK with [transport] and a free
/// loopback host port.
Future<_Run> _run(
  DeviceTransport transport,
  List<String> args, {
  String? project,
  ProcessStarter start = startBuildStub,
  FakeSdk? sdk,
  DeviceTransport Function()? linkTransport,
}) async {
  final activeSdk = sdk ?? ctrBuildSdk();
  final root = project ?? _project();
  final hostPort = await freeTcpPort();
  final out = StringBuffer();
  final err = StringBuffer();
  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      runCommand(
        environment: activeSdk.environment,
        start: start,
        transport: () => transport,
        linkTransport: linkTransport ?? _unusedLinkTransport,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 100),
        out: out,
        err: err,
      ),
    );
  final code = await runner.run([
    'run',
    '--sdk',
    activeSdk.root.path,
    '--project-directory',
    root,
    '--host-port',
    '$hostPort',
    ...args,
  ]);
  return _Run(code, out.toString(), err.toString(), hostPort, root);
}

DeviceTransport _unusedLinkTransport() =>
    throw StateError('No link transport configured for this test');

void _createDirectoryLink(String linkPath, String targetPath) {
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

bool _tryCreateFileSymlink(String linkPath, String targetPath) {
  try {
    Link(linkPath).createSync(targetPath);
  } on FileSystemException catch (error) {
    if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
    return false;
  }
  addTearDown(() {
    if (FileSystemEntity.typeSync(linkPath, followLinks: false) ==
        FileSystemEntityType.link) {
      Link(linkPath).deleteSync();
    }
  });
  return true;
}

/// Starts a fake console that plays [script] and is closed after the test.
Future<FakeConsole> _console([LauncherScript? script]) async {
  final console = await FakeConsole.start(script: script);
  addTearDown(console.close);
  return console;
}

Future<void> _passing(FakeLauncher app) async {
  app
    ..begin()
    ..output('hello:42')
    ..cleanup('pass')
    ..terminal('pass');
  await app.close();
}

/// Sends a keepalive every 100 ms until the host drops the connection or
/// [limit] passes.
Future<void> _keepalives(FakeLauncher app, Duration limit) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < limit) {
    try {
      app.keepalive();
      await app.socket.flush();
    } catch (_) {
      return; // The host dropped the connection.
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// Starts a fake console and its discovery responder on one port number,
/// TCP and UDP, as a real netloader uses.
///
/// The UDP port is allocated first and the console takes the same number for
/// TCP. Windows can refuse that (errno 10013) when the number falls in a
/// range reserved for TCP only, such as Hyper-V's excluded port ranges, so a
/// refused number is held open until the end, making the next allocation
/// pick a different one, and the next number is tried.
Future<FakeConsole> _discoverableConsole(
  int replyPort,
  LauncherScript script,
) async {
  final refused = <RawDatagramSocket>[];
  try {
    for (var attempt = 1; ; attempt++) {
      final responder = await fakeDiscoveryResponder(replyPort);
      try {
        final console = await FakeConsole.start(
          script: script,
          port: responder.port,
        );
        addTearDown(console.close);
        addTearDown(responder.close);
        return console;
      } on SocketException {
        refused.add(responder);
        if (attempt == 1000) rethrow;
      }
    }
  } finally {
    for (final socket in refused) {
      socket.close();
    }
  }
}

/// Emits fixed addresses, standing in for several consoles answering.
final class _FixedDiscovery implements DeviceTransport {
  final List<String> addresses;
  _FixedDiscovery(this.addresses);

  @override
  Stream<InternetAddress> discover(Duration wait) =>
      Stream.fromIterable(addresses.map(InternetAddress.new));

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) => throw StateError('no upload expected');
}

void main() {
  test('overlapping runs keep the first build directory intact', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    final a = await _console(_passing);
    final b = await _console(_passing);
    final entered = Completer<void>();
    final release = Completer<void>();
    final secondBeforeLock = Completer<void>();
    var firstReleased = false;
    var secondEnteredBuild = false;
    final marker = File(
      p.join(project, '.dart_tool/dartbrew/run/ctr/jit/work/active'),
    );
    final first = _run(
      _loopbackClient(port: a.port),
      ['-d', '127.0.0.1'],
      project: project,
      sdk: sdk,
      start:
          (
            tool,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            if (!entered.isCompleted && marker.parent.existsSync()) {
              marker.writeAsStringSync('unpublished kernel');
              entered.complete();
              await release.future;
              expect(marker.readAsStringSync(), 'unpublished kernel');
              marker.deleteSync();
            }
            return startBuildStub(
              tool,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
            );
          },
    );
    await entered.future.timeout(const Duration(seconds: 10));
    final second = _run(
      _loopbackClient(port: b.port),
      ['--build-only', '--link', '-d', '127.0.0.1'],
      project: project,
      sdk: sdk,
      linkTransport: () {
        if (!secondBeforeLock.isCompleted) secondBeforeLock.complete();
        return _FakeReturningTransport(
          _loopbackClient(port: b.port),
          onWait: (_) {},
        );
      },
      start:
          (
            tool,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            secondEnteredBuild = true;
            expect(
              firstReleased,
              isTrue,
              reason: 'second build started before first released the lock',
            );
            expect(
              marker.existsSync(),
              isFalse,
              reason: 'second build saw first build marker',
            );
            return startBuildStub(
              tool,
              args,
              workingDirectory: workingDirectory,
              environment: environment,
              mode: mode,
            );
          },
    );
    try {
      await secondBeforeLock.future.timeout(const Duration(seconds: 10));
      expect(secondEnteredBuild, isFalse);
      expect(marker.existsSync(), isTrue);
    } finally {
      firstReleased = true;
      release.complete();
    }
    for (final run in await Future.wait([first, second])) {
      expect(run.code, 0, reason: run.err);
    }
    expect(secondEnteredBuild, isTrue);
    expect(marker.existsSync(), isFalse);
  });

  test('a passing program prints its output and exits 0; the upload carries '
      'the identity, the host port and a stable name; JIT skips the '
      'snapshot stage', () async {
    final console = await _console(_passing);
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 0, reason: r.err);
    expect(r.out, 'hello:42\n');
    final upload = await console.uploaded;
    expect(upload.name, 'dartbrew-hello-jit.3dsx');
    expect(upload.argv.first, 'sdmc:/3ds/dartbrew-hello-jit.3dsx');
    expect(upload.hostPort, r.hostPort);
    expect(upload.argv, contains('--ctr-host-port=${r.hostPort}'));
    expect(upload.identity('schema'), '2');
    expect(upload.identity('environment'), 'hardware');
    expect(upload.identity('mode'), isNull);
    expect(stubProgramIdentity(upload.name)['mode'], 'jit');
    expect(upload.identity('run_id'), matches(RegExp(r'^[0-9a-f]{32}$')));
    final app = File(p.join(r.output, 'dartbrew-hello-jit.3dsx'));
    expect(upload.payload, app.readAsBytesSync());
    expect(
      upload.identity('artifact_sha256'),
      sha256.convert(app.readAsBytesSync()).toString(),
    );
    final stages = [
      for (final c
          in jsonDecode(
                File(p.join(r.output, 'work/commands.json')).readAsStringSync(),
              )
              as List)
        (c as Map)['stage'],
    ];
    expect(stages, contains('kernel'));
    expect(stages, isNot(contains('snapshot')));
    expect(File(p.join(r.project, 'run.json')).existsSync(), isFalse);
  });

  test('AE1: an uncaught exception prints the error and stack and exits '
      '255', () async {
    final console = await _console((app) async {
      app
        ..begin()
        ..output(
          'Unhandled exception:\nBad state: boom\n'
          '#0      main (file:///bin/main.dart:1:20)',
        )
        ..cleanup('fail')
        ..terminal('fail');
      await app.close();
    });
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 255);
    expect(r.out, contains('Bad state: boom'));
    expect(r.out, contains('#0      main (file:///bin/main.dart:1:20)'));
  });

  test('exit(3) on the console makes run exit 3 and the verdict carries '
      'it', () async {
    final console = await _console((app) async {
      app
        ..begin()
        ..cleanup('pass')
        ..terminal('fail', exitCode: 3);
      await app.close();
    });
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      '--verdict',
    ]);

    expect(r.code, 3);
    final lines = const LineSplitter().convert(r.out);
    final verdict = jsonDecode(lines.last) as Map<String, Object?>;
    expect(verdict['outcome'], 'fail');
    expect(verdict['exit_code'], 3);
  });

  test('AE2: a connection closed after begin is a lost connection', () async {
    final console = await _console((app) async {
      app.begin();
      await app.close();
    });
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 1);
    expect(r.err, contains('lost connection'));
  });

  test('AE2: a connection that goes silent without closing is lost after '
      'the idle deadline', () async {
    final console = await _console((app) async {
      app.begin();
      await app.socket.flush();
    });
    final watch = Stopwatch()..start();
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 1);
    expect(r.err, contains('lost connection'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 20)));
  });

  test('keepalives during a long quiet program keep the run alive', () async {
    final console = await _console((app) async {
      app.begin();
      // Quiet for twice the idle deadline, with keepalives.
      await _keepalives(app, const Duration(milliseconds: 800));
      app
        ..output('done')
        ..cleanup('pass')
        ..terminal('pass');
      await app.close();
    });
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 0, reason: r.err);
    expect(r.out, 'done\n');
  });

  test('an acknowledged upload never followed by a connection names the '
      'host firewall and the port', () async {
    final console = await _console();
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);

    expect(r.code, 1);
    expect(r.err, contains('firewall'));
    expect(r.err, contains('port ${r.hostPort}'));
  });

  test('--timeout stops a run that never ends', () async {
    final console = await _console((app) async {
      app.begin();
      await _keepalives(app, const Duration(seconds: 10));
    });
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      '--timeout',
      '1',
      '--verdict',
    ]);

    expect(r.code, 1);
    expect(r.err, contains('timed out'));
    final verdict =
        jsonDecode(const LineSplitter().convert(r.out).last)
            as Map<String, Object?>;
    expect(verdict['outcome'], 'incomplete');
    expect(verdict['stream_end'], 'userTimeout');
    expect(
      jsonDecode(File(p.join(r.output, 'verdict.json')).readAsStringSync()),
      {...verdict, 'cleanup': null},
    );
  });

  test('AE5: no console answering within --wait exits 1 with guidance to '
      'press Y', () async {
    final r = await _run(
      _loopbackClient(port: await freeUdpPort(), replyPort: 0),
      ['--wait', '0.3'],
    );

    expect(r.code, 1);
    expect(r.err, contains('Open the netloader in Homebrew Launcher'));
    expect(r.err, contains('No console answered within 0.3 s'));
    expect(r.err, contains('press Y'));
  });

  test('a console found by discovery receives the upload', () async {
    final replyPort = await freeUdpPort();
    final console = await _discoverableConsole(replyPort, _passing);

    final r = await _run(
      _loopbackClient(port: console.port, replyPort: replyPort),
      ['-d', 'console', '--wait', '5'],
    );

    expect(r.code, 0, reason: r.err);
    expect(r.out, 'hello:42\n');
  });

  test('two consoles answering discovery exits 64 and lists both', () async {
    final r = await _run(_FixedDiscovery(['192.0.2.10', '192.0.2.11']), [
      '--wait',
      '1',
    ]);

    expect(r.code, 64);
    expect(r.err, contains('192.0.2.10'));
    expect(r.err, contains('192.0.2.11'));
    expect(r.err, contains('-d'));
  });

  test('a busy host port exits 1 naming the port and --host-port', () async {
    final console = await _console(_passing);
    final busy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(busy.close);
    final sdk = ctrBuildSdk();
    final err = StringBuffer();
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        runCommand(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          out: StringBuffer(),
          err: err,
        ),
      );
    final code = await runner.run([
      'run',
      '--sdk',
      sdk.root.path,
      '--project-directory',
      _project(),
      '--host-port',
      '${busy.port}',
      '-d',
      '127.0.0.1',
    ]);

    expect(code, 1);
    expect(
      err.toString(),
      contains('Could not listen on TCP port ${busy.port}'),
    );
    expect(err.toString(), contains('--host-port'));
  });

  test(
    'an upload the console refuses exits 1 with the netloader message',
    () async {
      final r = await _run(_loopbackClient(port: await freeTcpPort()), [
        '-d',
        '127.0.0.1',
      ]);

      expect(r.code, 1);
      expect(
        r.err,
        contains('Could not connect to the netloader at 127.0.0.1:'),
      );
      expect(r.err, contains('press Y'));
    },
  );

  test('an Azahar that cannot be started exits 1 naming it', () async {
    final root = _project();
    final azahar = File(p.join(root, 'azahar.exe'))..writeAsStringSync('');
    final sdk = ctrBuildSdk();
    final err = StringBuffer();
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        runCommand(
          environment: sdk.environment,
          start:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) {
                if (executable == azahar.path) {
                  throw ProcessException(executable, arguments, 'not allowed');
                }
                return startBuildStub(
                  executable,
                  arguments,
                  workingDirectory: workingDirectory,
                  environment: environment,
                  mode: mode,
                );
              },
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          azaharHost: AzaharHost(
            environment: {'DARTBREW_AZAHAR_SDMC': p.join(root, 'sdmc')},
            operatingSystem: Platform.operatingSystem,
            currentDirectory: root,
          ),
          out: StringBuffer(),
          err: err,
        ),
      );
    final code = await runner.run([
      'run',
      '--sdk',
      sdk.root.path,
      '--project-directory',
      root,
      '--host-port',
      '${await freeTcpPort()}',
      '-d',
      'azahar',
      '--azahar',
      azahar.path,
    ]);

    expect(code, 1);
    expect(
      err.toString(),
      contains('Could not start Azahar at ${azahar.path}: not allowed'),
    );
  });

  test('--verdict prints a verdict matching the built app and writes '
      'run.json', () async {
    final console = await _console(_passing);
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      '--verdict',
    ]);

    expect(r.code, 0, reason: r.err);
    final lines = const LineSplitter().convert(r.out);
    expect(lines.first, 'hello:42');
    final verdict = jsonDecode(lines.last) as Map<String, Object?>;
    expect(
      jsonDecode(File(p.join(r.output, 'verdict.json')).readAsStringSync()),
      {...verdict, 'cleanup': 'pass'},
    );
    final upload = await console.uploaded;
    final app = File(p.join(r.output, 'dartbrew-hello-jit.3dsx'));
    expect(verdict, {
      'outcome': 'pass',
      'reason': null,
      'run_id': upload.identity('run_id'),
      'artifact_sha256': sha256.convert(app.readAsBytesSync()).toString(),
      'sdk_manifest_sha256': matches(RegExp(r'^[a-f0-9]{64}$')),
    });
    final identity =
        jsonDecode(File(p.join(r.output, 'run.json')).readAsStringSync())
            as Map<String, Object?>;
    expect(identity['run_id'], verdict['run_id']);
    expect(identity['artifact_sha256'], verdict['artifact_sha256']);
    expect(identity['schema'], 2);
  });

  test('forwards 1:1 dart run program arguments after the entrypoint via '
      '--ctr-args= and forwards -D defines before it', () async {
    final console = await _console(_passing);
    final root = _project();
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      '-DLABEL=alpha',
      '--define=LABEL=beta',
      p.join(root, 'bin', 'main.dart'),
      'hello world',
      '',
      '--ctr-run=x',
      '--mode',
      'aot',
      'café',
    ], project: root);

    expect(r.code, 0, reason: r.err);
    final upload = await console.uploaded;
    final argToken = upload.argv.singleWhere(
      (token) => token.startsWith('--ctr-args='),
    );
    final encoded = argToken.substring('--ctr-args='.length);
    final decoded = jsonDecode(
      utf8.decode(base64Url.decode(base64Url.normalize(encoded))),
    );
    expect(decoded, [
      'hello world',
      '',
      '--ctr-run=x',
      '--mode',
      'aot',
      'café',
    ]);
    // Still JIT because `--mode aot` appeared after the entrypoint as an app
    // argument, matching `dart run`.
    expect(upload.identity('mode'), isNull);
    expect(stubProgramIdentity(upload.name)['mode'], 'jit');
    final commands =
        jsonDecode(
              File(p.join(r.output, 'work/commands.json')).readAsStringSync(),
            )
            as List;
    final kernel =
        commands.singleWhere((c) => (c as Map)['stage'] == 'kernel') as Map;
    expect(kernel['arguments'], contains('-DLABEL=beta'));
  });

  test('one optional delimiter separates the program arguments', () async {
    final console = await _console(_passing);
    final root = _project();
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      p.join(root, 'bin', 'main.dart'),
      '--',
      '--',
      'é雪',
      '',
      '--ctr-host-port=9',
      'two words',
    ], project: root);
    expect(r.code, 0, reason: r.err);
    final token = (await console.uploaded).argv.singleWhere(
      (arg) => arg.startsWith('--ctr-args='),
    );
    final payload = token.substring('--ctr-args='.length);
    expect(
      jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(payload)))),
      ['--', 'é雪', '', '--ctr-host-port=9', 'two words'],
    );
  });

  test('omits --ctr-args= when no program arguments are passed', () async {
    final console = await _console(_passing);
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
    ]);
    expect(r.code, 0, reason: r.err);
    final upload = await console.uploaded;
    expect(
      upload.argv.where((token) => token.startsWith('--ctr-args=')),
      isEmpty,
    );
  });

  test('rejects oversized program arguments before building', () async {
    final console = await _console(_passing);
    final root = _project();
    final r = await _run(_loopbackClient(port: console.port), [
      '-d',
      '127.0.0.1',
      p.join(root, 'bin', 'main.dart'),
      'x' * 2048,
    ], project: root);
    expect(r.code, 1);
    expect(r.err, contains('Encoded program arguments'));
    expect(Directory(r.output).existsSync(), isFalse);
  });

  test(
    'routes stderr output records to err while stdout stays on out',
    () async {
      final console = await _console((app) async {
        app
          ..begin()
          ..output('stdout line')
          ..output('stderr line', stream: 'stderr')
          ..cleanup('pass')
          ..terminal('pass');
        await app.close();
      });
      final r = await _run(_loopbackClient(port: console.port), [
        '-d',
        '127.0.0.1',
      ]);
      expect(r.code, 0, reason: r.err);
      expect(r.out, 'stdout line\n');
      expect(r.err, contains('stderr line\n'));
    },
  );

  test(
    'default target prefers bin/<pubspec_name>.dart over bin/main.dart',
    () async {
      final console = await _console(_passing);
      final root = _project();
      final named = File(p.join(root, 'bin', 'hello.dart'))
        ..writeAsStringSync('void main() => print("named");');
      final r = await _run(_loopbackClient(port: console.port), [
        '-d',
        '127.0.0.1',
      ], project: root);
      expect(r.code, 0, reason: r.err);
      final commands =
          jsonDecode(
                File(p.join(r.output, 'work/commands.json')).readAsStringSync(),
              )
              as List;
      final kernel =
          commands.singleWhere((c) => (c as Map)['stage'] == 'kernel') as Map;
      expect(kernel['arguments'], contains(named.resolveSymbolicLinksSync()));
    },
  );

  test(
    ':<executable> and <package>:<executable> targets resolve cleanly',
    () async {
      final root = _project();
      final tool = File(p.join(root, 'bin', 'tool.dart'))
        ..writeAsStringSync('void main() {}');
      final depRoot = testFolder('dartbrew-dep-');
      final depBin = File(p.join(depRoot.path, 'bin', 'helper.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      final pkgConfig = File(p.join(depRoot.path, 'custom_package_config.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {
                'name': 'my_dep',
                'rootUri': depRoot.uri.toString(),
                'packageUri': 'lib/',
              },
            ],
          }),
        );

      final console1 = await _console(_passing);
      final r1 = await _run(_loopbackClient(port: console1.port), [
        '-d',
        '127.0.0.1',
        ':tool',
        'arg1',
      ], project: root);
      expect(r1.code, 0, reason: r1.err);
      final commands1 =
          jsonDecode(
                File(
                  p.join(r1.output, 'work/commands.json'),
                ).readAsStringSync(),
              )
              as List;
      final kernel1 =
          commands1.singleWhere((c) => (c as Map)['stage'] == 'kernel') as Map;
      expect(kernel1['arguments'], contains(tool.resolveSymbolicLinksSync()));

      final console2 = await _console(_passing);
      final r2 = await _run(_loopbackClient(port: console2.port), [
        '-d',
        '127.0.0.1',
        '-p',
        pkgConfig.path,
        '--enable-asserts',
        '--verbosity',
        'warning',
        'my_dep:helper',
      ], project: root);
      expect(r2.code, 0, reason: r2.err);
      final commands2 =
          jsonDecode(
                File(
                  p.join(r2.output, 'work/commands.json'),
                ).readAsStringSync(),
              )
              as List;
      final kernel2 =
          commands2.singleWhere((c) => (c as Map)['stage'] == 'kernel') as Map;
      expect(kernel2['arguments'], contains(depBin.resolveSymbolicLinksSync()));
      expect(kernel2['arguments'], contains('--enable-asserts'));
      expect(kernel2['arguments'], contains('--verbosity=warning'));

      // Missing executable throws UsageException (not FileSystemException).
      final console3 = await _console(_passing);
      await expectLater(
        _run(_loopbackClient(port: console3.port), [
          '-d',
          '127.0.0.1',
          '-p',
          pkgConfig.path,
          'my_dep:missing_exec',
        ], project: root),
        throwsA(isA<UsageException>()),
      );

      // Unsafe rootUri (UNC/remote host, scheme-relative, query/fragment) is
      // rejected with FormatException before touching the filesystem.
      for (final badUri in [
        'file://attacker.example/share/pkg',
        '//attacker.example/share/pkg',
        'file:///tmp/pkg?x=1',
        'file:///tmp/pkg#frag',
        'https://attacker.example/pkg',
      ]) {
        final badConfig = File(p.join(depRoot.path, 'bad_config.json'))
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {'name': 'evil', 'rootUri': badUri, 'packageUri': 'lib/'},
              ],
            }),
          );
        final consoleBad = await _console(_passing);
        await expectLater(
          _run(_loopbackClient(port: consoleBad.port), [
            '-d',
            '127.0.0.1',
            '-p',
            badConfig.path,
            'evil:run',
          ], project: root),
          throwsA(isA<FormatException>()),
          reason: 'badUri=$badUri',
        );
      }
    },
  );

  test(
    'run rejects symlinked or escaping package_config.json and bin executables',
    () async {
      final console = await _console(_passing);
      final transport = _loopbackClient(port: console.port);
      final outside = testFolder('dartbrew-run-outside-');
      final outsideExec = File(p.join(outside.path, 'escape.dart'))
        ..writeAsStringSync('void main() {}');
      final outsideMain = File(p.join(outside.path, 'main.dart'))
        ..writeAsStringSync('void main() {}');
      final outsideHelper = File(p.join(outside.path, 'helper.dart'))
        ..writeAsStringSync('void main() {}');
      final outsideCfg = File(p.join(outside.path, 'package_config.json'))
        ..writeAsStringSync('{"configVersion":2,"packages":[]}');

      // 1. Default target whose bin/ directory escapes the project via junction/symlink.
      final escapeDefaultProject = testFolder('dartbrew-run-escape-default-');
      File(
        p.join(escapeDefaultProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: hello\n');
      _createDirectoryLink(
        p.join(escapeDefaultProject.path, 'bin'),
        outside.path,
      );
      await expectLater(
        _run(transport, [
          '-d',
          '127.0.0.1',
        ], project: escapeDefaultProject.path),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            contains('inside the project directory'),
          ),
        ),
      );

      // 2. `:exec` rejects a junctioned/symlinked bin/ directory.
      await expectLater(
        _run(transport, [
          '-d',
          '127.0.0.1',
          ':escape',
        ], project: escapeDefaultProject.path),
        throwsA(
          isA<UsageException>().having(
            (e) => e.message,
            'message',
            contains('symbolic link'),
          ),
        ),
      );

      // 3. `:exec` rejects a symlinked bin/<exec>.dart file when host permits.
      final fileLinkProject = testFolder('dartbrew-run-filelink-');
      File(
        p.join(fileLinkProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: hello\n');
      final fileLinkBin = Directory(p.join(fileLinkProject.path, 'bin'))
        ..createSync();
      if (_tryCreateFileSymlink(
        p.join(fileLinkBin.path, 'escape.dart'),
        outsideExec.path,
      )) {
        await expectLater(
          _run(transport, [
            '-d',
            '127.0.0.1',
            ':escape',
          ], project: fileLinkProject.path),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('symbolic link'),
            ),
          ),
        );
      }

      // 4. `pkg:exec` rejects a junctioned/symlinked `.dart_tool` directory.
      final linkedToolProject = testFolder('dartbrew-run-linked-tool-');
      File(
        p.join(linkedToolProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: hello\n');
      _createDirectoryLink(
        p.join(linkedToolProject.path, '.dart_tool'),
        outside.path,
      );
      await expectLater(
        _run(transport, [
          '-d',
          '127.0.0.1',
          'my_dep:helper',
        ], project: linkedToolProject.path),
        throwsA(isA<FileSystemException>()),
      );

      // 5. `pkg:exec` rejects a symlinked `.dart_tool/package_config.json`.
      final linkedCfgProject = testFolder('dartbrew-run-linked-cfg-');
      File(
        p.join(linkedCfgProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: hello\n');
      final dartTool = Directory(p.join(linkedCfgProject.path, '.dart_tool'))
        ..createSync();
      if (_tryCreateFileSymlink(
        p.join(dartTool.path, 'package_config.json'),
        outsideCfg.path,
      )) {
        await expectLater(
          _run(transport, [
            '-d',
            '127.0.0.1',
            'my_dep:helper',
          ], project: linkedCfgProject.path),
          throwsA(anyOf(isA<UsageException>(), isA<FileSystemException>())),
        );
      }

      // 6. `pkg:exec` rejects a junctioned/symlinked package `bin/` directory.
      final depRoot = testFolder('dartbrew-run-dep-');
      File(
        p.join(depRoot.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: my_dep\n');
      _createDirectoryLink(p.join(depRoot.path, 'bin'), outside.path);
      final depPkgConfig = File(p.join(outside.path, 'dep_config.json'))
        ..writeAsStringSync(
          jsonEncode({
            'configVersion': 2,
            'packages': [
              {
                'name': 'my_dep',
                'rootUri': depRoot.uri.toString(),
                'packageUri': 'lib/',
              },
            ],
          }),
        );
      final callerProject = _project();
      await expectLater(
        _run(transport, [
          '-d',
          '127.0.0.1',
          '-p',
          depPkgConfig.path,
          'my_dep:helper',
        ], project: callerProject),
        throwsA(isA<FormatException>()),
      );

      // 7. `pkg:exec` rejects a symlinked package `bin/<exec>.dart` file when host permits.
      final depFileLinkRoot = testFolder('dartbrew-run-dep-filelink-');
      final depFileLinkBin = Directory(p.join(depFileLinkRoot.path, 'bin'))
        ..createSync();
      if (_tryCreateFileSymlink(
        p.join(depFileLinkBin.path, 'helper.dart'),
        outsideHelper.path,
      )) {
        final depFileLinkCfg =
            File(p.join(outside.path, 'dep_filelink_config.json'))
              ..writeAsStringSync(
                jsonEncode({
                  'configVersion': 2,
                  'packages': [
                    {
                      'name': 'my_dep',
                      'rootUri': depFileLinkRoot.uri.toString(),
                      'packageUri': 'lib/',
                    },
                  ],
                }),
              );
        await expectLater(
          _run(transport, [
            '-d',
            '127.0.0.1',
            '-p',
            depFileLinkCfg.path,
            'my_dep:helper',
          ], project: callerProject),
          throwsA(isA<FormatException>()),
        );
      }

      // Sanity check unused fixture files stay untouched.
      expect(outsideMain.existsSync(), isTrue);
    },
  );

  test(
    'relative file target resolves inside explicit --project-directory',
    () async {
      final console = await _console(_passing);
      final root = _project();
      final r = await _run(_loopbackClient(port: console.port), [
        '-d',
        '127.0.0.1',
        'bin/main.dart',
      ], project: root);
      expect(r.code, 0, reason: r.err);
    },
  );

  test('--link rejects Azahar with a usage error', () async {
    final console = await _console(_passing);
    await expectLater(
      _run(_loopbackClient(port: console.port), ['--link', '-d', 'azahar']),
      throwsA(
        isA<UsageException>().having(
          (error) => error.message,
          'message',
          contains('--link needs a console.'),
        ),
      ),
    );
  });

  test(
    'devices --link and run --link use injected ReturningTransport',
    () async {
      final console = await _console(_passing);
      final waited = <String>[];
      final fakeLink = _FakeReturningTransport(
        _loopbackClient(port: console.port),
        onWait: (id) => waited.add(id),
      );
      final out = StringBuffer();
      final err = StringBuffer();
      final devicesRunner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          devicesCommand(linkTransport: () => fakeLink, out: out, err: err),
        );
      expect(await devicesRunner.run(['devices', '--link', '--wait', '1']), 0);
      expect(out.toString(), contains('127.0.0.1'));

      final sdk = ctrBuildSdk();
      final runOut = StringBuffer();
      final runErr = StringBuffer();
      final runRunner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start: startBuildStub,
            linkTransport: () => fakeLink,
            listenAddress: InternetAddress.loopbackIPv4,
            deadlines: _deadlines,
            out: runOut,
            err: runErr,
          ),
        );
      expect(
        await runRunner.run([
          'run',
          '--link',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          _project(),
          '-d',
          '127.0.0.1',
        ]),
        0,
        reason: runErr.toString(),
      );
      expect(waited, hasLength(1));

      runErr.clear();
      expect(
        await runRunner.run([
          'run',
          '--link',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          _project(),
          '-d',
          '127.0.0.1',
          'bin/main.dart',
          '--',
          'x' * 600,
        ]),
        1,
      );
      expect(runErr.toString(), contains('Rosalina loader block'));
    },
  );

  test(
    'run --link with SplitKernelTransport builds .dill and binds verdict to it',
    () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      String? uploadedRunnerPath;
      String? uploadedKernelPath;
      final waited = <String>[];
      final fakeSplitLink = _FakeSplitKernelTransport(
        onUpload: (runner, kernel, arguments) async {
          uploadedRunnerPath = runner.path;
          uploadedKernelPath = kernel.path;
          final values = <String, String>{};
          int? port;
          String? hostTls;
          for (final token in arguments) {
            if (token.startsWith('--ctr-run=')) {
              final pair = token.substring('--ctr-run='.length);
              final eq = pair.indexOf('=');
              values[pair.substring(0, eq)] = pair.substring(eq + 1);
            } else if (token.startsWith('--ctr-host-port=')) {
              port = int.parse(token.substring('--ctr-host-port='.length));
            } else if (token.startsWith('--ctr-host-tls=')) {
              hostTls = token.substring('--ctr-host-tls='.length);
            }
          }
          final socket = hostTls != null
              ? await connectPinnedSecureSocket(
                  InternetAddress.loopbackIPv4,
                  port!,
                  fingerprintSha256: hostTls,
                )
              : await Socket.connect(InternetAddress.loopbackIPv4, port!);
          final linked = stubProgramIdentity(p.basename(uploadedRunnerPath!));
          final runId = values['run_id']!;
          socket.writeln(
            'CTR_RUNTIME ${jsonEncode({'event': 'begin', 'schema': int.parse(values['schema']!), 'run_id': runId, 'fixture': values['fixture'] ?? linked['fixture'], 'mode': values['mode'] ?? linked['mode'], 'compatibility': values['compatibility'] ?? linked['compatibility'], 'artifact_sha256': values['artifact_sha256'], 'build_id': values['build_id'] ?? linked['build_id'], 'environment': values['environment']})}',
          );
          socket.writeln(
            'CTR_RUNTIME ${jsonEncode({'event': 'assert', 'run_id': runId, 'name': 'cleanup', 'status': 'pass'})}',
          );
          socket.writeln(
            'CTR_RUNTIME ${jsonEncode({'event': 'terminal', 'run_id': runId, 'outcome': 'pass', 'assertions': 1})}',
          );
          await socket.flush();
          await socket.close();
        },
        onWait: waited.add,
      );
      final runOut = StringBuffer();
      final runErr = StringBuffer();
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start: startBuildStub,
            linkTransport: () => fakeSplitLink,
            listenAddress: InternetAddress.loopbackIPv4,
            deadlines: _deadlines,
            out: runOut,
            err: runErr,
          ),
        );
      expect(
        await runner.run([
          'run',
          '--link',
          '--verdict',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          project,
          '-d',
          '127.0.0.1',
        ]),
        0,
        reason: runErr.toString(),
      );
      expect(uploadedRunnerPath, endsWith('runner.3dsx'));
      expect(uploadedKernelPath, endsWith('.dill'));
      final outputDir = p.join(project, '.dart_tool/dartbrew/run/ctr/jit');
      final kernelDigest = sha256
          .convert(File(uploadedKernelPath!).readAsBytesSync())
          .toString();
      final runJson =
          jsonDecode(File(p.join(outputDir, 'run.json')).readAsStringSync())
              as Map<String, Object?>;
      final verdictJson =
          jsonDecode(File(p.join(outputDir, 'verdict.json')).readAsStringSync())
              as Map<String, Object?>;
      expect(runJson['artifact_sha256'], kernelDigest);
      expect(verdictJson['artifact_sha256'], kernelDigest);
      expect(waited, [runJson['run_id']]);
    },
  );

  test('--build-only skips device/port, warms build cache for run, and '
      '--build-only --verdict exits 64', () async {
    final sdk = ctrBuildSdk();
    final project = _project();
    writeFreshPackageManifests(project, packageName: 'hello');
    final counts = <String, int>{};
    var transportCreated = false;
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

    final console = await _console(_passing);
    final hostPort = await freeTcpPort();
    final runOut = StringBuffer();
    final runErr = StringBuffer();
    final runner = CommandRunner<int>('dartbrew', '')
      ..addCommand(
        runCommand(
          environment: sdk.environment,
          start: depStub,
          transport: () {
            transportCreated = true;
            return _loopbackClient(port: console.port);
          },
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          out: runOut,
          err: runErr,
        ),
      );
    expect(
      await runner.run([
        'run',
        '--build-only',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        project,
        '-d',
        'azahar',
        '--azahar',
        p.join(project, 'does-not-exist-azahar'),
      ]),
      0,
      reason: runErr.toString(),
    );
    expect(transportCreated, isFalse);
    expect(runOut.toString(), isEmpty);
    expect(counts['kernel'], 1);

    expect(
      await runner.run([
        'run',
        '--offline',
        '--mode',
        'aot',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        project,
        '-d',
        '127.0.0.1',
        '--host-port',
        '$hostPort',
      ]),
      0,
      reason: runErr.toString(),
    );
    expect(transportCreated, isTrue);
    expect(counts['kernel'], 1);

    await expectLater(
      runner.run([
        'run',
        '--build-only',
        '--verdict',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        project,
      ]),
      throwsA(isA<UsageException>()),
    );
  });

  group('run target resolution and option validation', () {
    test(
      'auto-runs dart pub get [--offline] when package_config.json is absent',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final depRoot = testFolder('dartbrew-autopub-dep-');
        final depBin = File(p.join(depRoot.path, 'bin', 'helper.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('void main() {}');
        final pubGetCalls = <List<String>>[];

        Future<Process> pubStub(
          String exe,
          List<String> args, {
          String? workingDirectory,
          Map<String, String>? environment,
          ProcessStartMode mode = ProcessStartMode.normal,
        }) async {
          if (args.isNotEmpty && args.first == 'pub') {
            pubGetCalls.add(List.of(args));
            writeFreshPackageManifests(
              workingDirectory!,
              packageName: 'hello',
              extraPackages: {'my_dep': depRoot.path},
            );
            return _StubExitProcess(0);
          }
          return startBuildStub(
            exe,
            args,
            workingDirectory: workingDirectory,
            environment: environment,
            mode: mode,
          );
        }

        final console = await _console(_passing);
        final r1 = await _run(
          _loopbackClient(port: console.port),
          ['-d', '127.0.0.1', 'my_dep:helper'],
          project: project,
          sdk: sdk,
          start: pubStub,
        );
        expect(r1.code, 0, reason: r1.err);
        expect(pubGetCalls, [
          ['pub', 'get'],
        ]);
        final commands1 =
            jsonDecode(
                  File(
                    p.join(r1.output, 'work/commands.json'),
                  ).readAsStringSync(),
                )
                as List;
        final kernel1 =
            commands1.singleWhere((c) => (c as Map)['stage'] == 'kernel')
                as Map;
        expect(
          kernel1['arguments'],
          contains(depBin.resolveSymbolicLinksSync()),
        );

        // Remove package_config.json and verify --offline is forwarded.
        File(p.join(project, '.dart_tool', 'package_config.json')).deleteSync();
        final console2 = await _console(_passing);
        final r2 = await _run(
          _loopbackClient(port: console2.port),
          ['-d', '127.0.0.1', '--offline', 'my_dep:helper'],
          project: project,
          sdk: sdk,
          start: pubStub,
        );
        expect(r2.code, 0, reason: r2.err);
        expect(pubGetCalls.last, ['pub', 'get', '--offline']);

        // Non-zero pub get exit code throws ProcessException.
        File(p.join(project, '.dart_tool', 'package_config.json')).deleteSync();
        await expectLater(
          _run(
            _loopbackClient(port: console2.port),
            ['-d', '127.0.0.1', 'my_dep:helper'],
            project: project,
            sdk: sdk,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  if (args.isNotEmpty && args.first == 'pub') {
                    return _StubExitProcess(69);
                  }
                  return startBuildStub(
                    exe,
                    args,
                    workingDirectory: workingDirectory,
                    environment: environment,
                    mode: mode,
                  );
                },
          ),
          throwsA(
            isA<ProcessException>().having((e) => e.errorCode, 'errorCode', 69),
          ),
        );

        // Missing pubspec.yaml and missing package_config.json throws UsageException.
        final noPubspec = testFolder('dartbrew-no-pubspec-');
        await expectLater(
          _run(
            _loopbackClient(port: console2.port),
            ['-d', '127.0.0.1', 'my_dep:helper'],
            project: noPubspec.path,
            sdk: sdk,
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('package_config.json'),
            ),
          ),
        );
      },
    );

    test(
      'bare target disambiguates local file from package executable',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final depRoot = testFolder('dartbrew-bare-dep-');
        final depBin = File(p.join(depRoot.path, 'bin', 'my_dep.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('void main() {}');
        final pkgConfig = File(p.join(depRoot.path, 'pkg_config.json'))
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {
                  'name': 'my_dep',
                  'rootUri': depRoot.uri.toString(),
                  'packageUri': 'lib/',
                },
              ],
            }),
          );

        // Without local file `my_dep`, resolves package executable `my_dep:my_dep`.
        final console1 = await _console(_passing);
        final rPkg = await _run(
          _loopbackClient(port: console1.port),
          ['-d', '127.0.0.1', '-p', pkgConfig.path, 'my_dep'],
          project: project,
          sdk: sdk,
        );
        expect(rPkg.code, 0, reason: rPkg.err);
        final commandsPkg =
            jsonDecode(
                  File(
                    p.join(rPkg.output, 'work/commands.json'),
                  ).readAsStringSync(),
                )
                as List;
        final kernelPkg =
            commandsPkg.singleWhere((c) => (c as Map)['stage'] == 'kernel')
                as Map;
        expect(
          kernelPkg['arguments'],
          contains(depBin.resolveSymbolicLinksSync()),
        );

        // With local file `my_dep`, resolves local file instead of package.
        final localFile = File(p.join(project, 'my_dep'))
          ..writeAsStringSync('void main() {}');
        final console2 = await _console(_passing);
        final rFile = await _run(
          _loopbackClient(port: console2.port),
          ['-d', '127.0.0.1', '-p', pkgConfig.path, 'my_dep'],
          project: project,
          sdk: sdk,
        );
        expect(rFile.code, 0, reason: rFile.err);
        final commandsFile =
            jsonDecode(
                  File(
                    p.join(rFile.output, 'work/commands.json'),
                  ).readAsStringSync(),
                )
                as List;
        final kernelFile =
            commandsFile.singleWhere((c) => (c as Map)['stage'] == 'kernel')
                as Map;
        expect(
          kernelFile['arguments'],
          contains(localFile.resolveSymbolicLinksSync()),
        );
      },
    );

    test(
      'absolute entrypoint auto-discovers owning project without --project-directory',
      () async {
        final sdk = ctrBuildSdk();
        final root = _project();
        final entry = File(p.join(root, 'bin', 'main.dart'));
        final console = await _console(_passing);
        final hostPort = await freeTcpPort();
        final out = StringBuffer();
        final err = StringBuffer();
        final runner = CommandRunner<int>('dartbrew', '')
          ..addCommand(
            runCommand(
              environment: sdk.environment,
              start: startBuildStub,
              transport: () => _loopbackClient(port: console.port),
              listenAddress: InternetAddress.loopbackIPv4,
              deadlines: _deadlines,
              settle: const Duration(milliseconds: 100),
              out: out,
              err: err,
            ),
          );
        final code = await runner.run([
          'run',
          '--sdk',
          sdk.root.path,
          '--host-port',
          '$hostPort',
          '-d',
          '127.0.0.1',
          entry.path,
        ]);
        expect(code, 0, reason: err.toString());
        expect(out.toString(), 'hello:42\n');
        expect(
          File(
            p.join(
              root,
              '.dart_tool/dartbrew/run/ctr/jit/dartbrew-hello-jit.3dsx',
            ),
          ).existsSync(),
          isTrue,
        );
      },
    );

    test(
      'rejects unknown package, missing package root, missing default entrypoint, and malformed targets',
      () async {
        final sdk = ctrBuildSdk();
        final project = _project();
        final missingRoot = p.join(
          testFolder('dartbrew-missing-pkgroot-').path,
          'gone',
        );
        final pkgConfig = File(p.join(project, 'custom_pkg_config.json'))
          ..writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                {
                  'name': 'ghost',
                  'rootUri': Directory(missingRoot).uri.toString(),
                  'packageUri': 'lib/',
                },
              ],
            }),
          );
        final console = await _console(_passing);
        final transport = _loopbackClient(port: console.port);

        // Unknown package.
        await expectLater(
          _run(
            transport,
            ['-d', '127.0.0.1', '-p', pkgConfig.path, 'unknown_pkg:tool'],
            project: project,
            sdk: sdk,
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('Could not find package "unknown_pkg"'),
            ),
          ),
        );

        // Existing package entry whose root directory does not exist.
        await expectLater(
          _run(
            transport,
            ['-d', '127.0.0.1', '-p', pkgConfig.path, 'ghost:tool'],
            project: project,
            sdk: sdk,
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('root does not exist'),
            ),
          ),
        );

        // Missing default entrypoint.
        final emptyProject = testFolder('dartbrew-empty-bin-');
        File(
          p.join(emptyProject.path, 'pubspec.yaml'),
        ).writeAsStringSync('name: empty_app\n');
        await expectLater(
          _run(
            transport,
            ['-d', '127.0.0.1'],
            project: emptyProject.path,
            sdk: sdk,
          ),
          throwsA(
            isA<UsageException>().having(
              (e) => e.message,
              'message',
              contains('No entrypoint at'),
            ),
          ),
        );

        // Malformed targets.
        for (final bad in [
          'pkg:',
          ':',
          'a:b:c',
          '',
          'bad\x00target',
          'BAD:exec',
          'pkg:bad!exec',
        ]) {
          await expectLater(
            _run(
              transport,
              ['-d', '127.0.0.1', bad],
              project: project,
              sdk: sdk,
            ),
            throwsA(isA<UsageException>()),
            reason: 'target=$bad',
          );
        }
      },
    );

    test('DeviceRunSettings.parse rejects invalid numeric bounds', () async {
      final sdk = ctrBuildSdk();
      final project = _project();
      final console = await _console(_passing);
      final transport = _loopbackClient(port: console.port);

      Future<void> expectUsage(List<String> args, String reason) => expectLater(
        () async {
          final runner = CommandRunner<int>('dartbrew', '')
            ..addCommand(
              runCommand(
                environment: sdk.environment,
                start: startBuildStub,
                transport: () => transport,
                listenAddress: InternetAddress.loopbackIPv4,
                deadlines: _deadlines,
                out: StringBuffer(),
                err: StringBuffer(),
              ),
            );
          await runner.run([
            'run',
            '--sdk',
            sdk.root.path,
            '--project-directory',
            project,
            ...args,
          ]);
        }(),
        throwsA(isA<UsageException>()),
        reason: reason,
      );

      for (final badPort in ['0', '65536', 'abc']) {
        await expectUsage(['--host-port', badPort], '--host-port $badPort');
      }
      for (final badTimeout in ['0', '-1', 'NaN', 'Infinity']) {
        await expectUsage([
          '--host-port',
          '${await freeTcpPort()}',
          '--timeout',
          badTimeout,
        ], '--timeout $badTimeout');
      }
      await expectUsage([
        '--host-port',
        '${await freeTcpPort()}',
        '--wait',
        '-1',
      ], '--wait -1');
    });
  });
}

final class _StubExitProcess implements Process {
  @override
  final Future<int> exitCode;
  _StubExitProcess(int code) : exitCode = Future.value(code);
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  int get pid => 0;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) => false;
}

final class _FakeSplitKernelTransport implements SplitKernelTransport {
  final Future<void> Function(File runner, File kernel, List<String> arguments)
  onUpload;
  final void Function(String runId) onWait;

  _FakeSplitKernelTransport({required this.onUpload, required this.onWait});

  @override
  String discoveryPrompt(Duration wait) => 'Looking for fake split link.';

  @override
  String notFoundMessage(Duration wait) => 'No fake split link.';

  @override
  Stream<InternetAddress> discover(Duration wait) =>
      Stream.value(InternetAddress.loopbackIPv4);

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) => throw UnsupportedError('Expected split JIT upload');

  @override
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) => onUpload(runner, kernel, arguments);

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    onWait(runId);
  }
}

final class _FakeReturningTransport implements ReturningTransport {
  final NetloaderClient _inner;
  final void Function(String runId) onWait;

  _FakeReturningTransport(this._inner, {required this.onWait});

  @override
  String discoveryPrompt(Duration wait) => 'Looking for fake link.';

  @override
  String notFoundMessage(Duration wait) => 'No fake link.';

  @override
  Stream<InternetAddress> discover(Duration wait) =>
      Stream.value(InternetAddress.loopbackIPv4);

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) =>
      _inner.upload(device, app, arguments: arguments, onProgress: onProgress);

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    onWait(runId);
  }
}

import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartbrew/src/commands/run.dart';
import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/hot_reload/debug_log_formatter.dart';
import 'package:dartbrew/src/hot_reload/hot_reload_session.dart';
import 'package:dartbrew/src/hot_reload/project_file_watcher.dart';
import 'package:dartbrew/src/hot_reload/terminal_key_controller.dart';
import 'package:dartbrew/src/hot_reload/vm_service_client.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/hot_reload/watch_supervisor.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/frontend_session.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_console.dart';
import '../support/test_folder.dart';

String _createProject() {
  final dir = testFolder('run-hot-reload-');
  File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync('name: hello\n');
  File(p.join(dir.path, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() {}\n');
  return dir.resolveSymbolicLinksSync();
}

NetloaderClient _loopbackClient({required int port}) => NetloaderClient(
  port: port,
  replyPort: 0,
  receiveAddress: InternetAddress.loopbackIPv4,
  broadcastAddress: InternetAddress.loopbackIPv4,
  interfaceAddresses: () async => [InternetAddress.loopbackIPv4],
);

final class _NoopFrontend implements FrontendSessionHandle {
  final String outputDill;
  _NoopFrontend(this.outputDill);

  @override
  Future<void> accept() async {}
  @override
  Future<void> close() async {}
  @override
  Future<FrontendCompileResult> compile(String entry) async {
    File(outputDill)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('dill');
    return FrontendCompileResult(
      outputPath: outputDill,
      errorCount: 0,
      diagnostics: const [],
      addedSources: const [],
      removedSources: const [],
    );
  }

  @override
  Future<void> quit() async {}
  @override
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) => compile(entry);
  @override
  Future<void> reject() async {}
  @override
  Future<void> reset() async {}
}

final class _NoopVmClient implements VmServiceClientHandle {
  final _logs = StreamController<DebugLogEntry>.broadcast();
  final _done = StreamController<void>.broadcast();
  final _doneCompleter = Completer<void>();
  @override
  Future<Uri> createDevFs(String name) async =>
      Uri.parse('file:///dartbrew/tmp/t/');
  @override
  Future<void> deleteDevFs(String name) async {}
  @override
  Future<void> dispose() async {
    if (!_doneCompleter.isCompleted) _doneCompleter.complete();
    await _logs.close();
    await _done.close();
  }

  @override
  Future<String?> findMainIsolateId() async => 'isolates/main';
  @override
  Future<void> hotRestart(String kernelPath) async {}
  @override
  Stream<DebugLogEntry> get logs => _logs.stream;
  @override
  Stream<void> get onDone => _done.stream;
  @override
  Future<void> get done => _doneCompleter.future;
  @override
  bool get isClosed => _doneCompleter.isCompleted;
  @override
  bool get isViaDds => false;
  @override
  VmServiceUri? get ddsHandoffUri => null;
  @override
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) async {}
  @override
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) async => const HotReloadSucceeded();
  void Function()? onRequestExit;
  @override
  Future<void> requestExit() async {
    onRequestExit?.call();
  }
}

final class _NoopTerminal implements TerminalControllerHandle {
  final _actions = StreamController<TerminalAction>.broadcast();
  void press(TerminalAction action) => _actions.add(action);
  @override
  Stream<TerminalAction> get actions => _actions.stream;
  @override
  Future<void> dispose() => _actions.close();
}

final class _HangingProcess implements Process {
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exitCode = Completer<int>();
  final _stdinSink = IOSink(StreamController<List<int>>().sink);
  bool killed = false;

  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  IOSink get stdin => _stdinSink;
  @override
  Future<int> get exitCode => _exitCode.future;
  @override
  int get pid => 55555;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    unawaited(_stdout.close());
    unawaited(_stderr.close());
    if (!_exitCode.isCompleted) _exitCode.complete(-15);
    return true;
  }
}

Future<({int? code, String out, String err, List<String> argv})> _runWith({
  required bool hasTerminal,
  required List<String> args,
  bool provideHotReload = false,
}) async {
  final sdk = ctrBuildSdk();
  final project = _createProject();
  final hostPort = await freeTcpPort();
  final out = StringBuffer();
  final err = StringBuffer();
  final console = await FakeConsole.start(
    script: (launcher) async {
      launcher.begin();
      launcher.output('ok');
      launcher.cleanup('pass');
      launcher.terminal('pass', exitCode: 0);
      await launcher.close();
    },
  );
  addTearDown(console.close);

  HotReloadSession? session;
  if (provideHotReload) {
    session = HotReloadSession(
      out: out,
      err: err,
      isTty: hasTerminal,
      startFrontend:
          ({
            required NativeSdk sdk,
            required String outputDill,
            File? packageConfig,
            BuildOptions options = const BuildOptions(),
            String? nativeAssets,
            String? workingDirectory,
            Map<String, String>? environment,
            ProcessStarter start = startProcess,
          }) async => _NoopFrontend(outputDill),
      connectVmService: (VmServiceUri _) async => _NoopVmClient(),
      inspectKernel:
          (
            NativeSdk _, {
            required String kernelPath,
            String? writeNativeSymbols,
            Map<String, String>? environment,
            ProcessStarter start = startProcess,
          }) async {},
      createTerminal: _NoopTerminal.new,
    );
  }

  final runner = CommandRunner<int>('dartbrew', '')
    ..addCommand(
      runCommand(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: const RunDeadlines(
          connect: Duration(seconds: 2),
          idle: Duration(seconds: 2),
        ),
        settle: const Duration(milliseconds: 50),
        hasTerminal: () => hasTerminal,
        hotReloadSession: session,
        out: out,
        err: err,
      ),
    );

  final code = await runner.run([
    'run',
    '--sdk',
    sdk.root.path,
    '--project-directory',
    project,
    '--host-port',
    '$hostPort',
    '-d',
    '127.0.0.1',
    ...args,
  ]);
  final argv = console.uploads.isEmpty
      ? const <String>[]
      : console.uploads.first.argv;
  return (code: code, out: out.toString(), err: err.toString(), argv: argv);
}

void main() {
  test('TTY defaults to hot reload enabled (adds --ctr-vm-service)', () async {
    final res = await _runWith(
      hasTerminal: true,
      args: const [],
      provideHotReload: true,
    );
    expect(res.code, 0, reason: res.err);
    expect(res.argv.any((a) => a.startsWith('--ctr-vm-service=')), isTrue);
  });

  test('non-TTY defaults to hot reload disabled', () async {
    final res = await _runWith(
      hasTerminal: false,
      args: const [],
      provideHotReload: true,
    );
    expect(res.code, 0, reason: res.err);
    expect(res.argv.any((a) => a.startsWith('--ctr-vm-service=')), isFalse);
  });

  test('--no-hot-reload disables hot reload even on a TTY', () async {
    final res = await _runWith(
      hasTerminal: true,
      args: const ['--no-hot-reload'],
      provideHotReload: true,
    );
    expect(res.code, 0, reason: res.err);
    expect(res.argv.any((a) => a.startsWith('--ctr-vm-service=')), isFalse);
  });

  test(
    'explicit --hot-reload --vm-service-port --watch passes flags',
    () async {
      final res = await _runWith(
        hasTerminal: false,
        args: const ['--hot-reload', '--watch', '--vm-service-port', '9001'],
        provideHotReload: true,
      );
      expect(res.code, 0, reason: res.err);
      expect(res.argv, contains('--ctr-vm-service=9001'));
      expect(res.argv, contains('--ctr-stay-resident'));
    },
  );

  test(
    '--watch alone on non-TTY enables hot reload and stay-resident',
    () async {
      final res = await _runWith(
        hasTerminal: false,
        args: const ['--watch'],
        provideHotReload: true,
      );
      expect(res.code, 0, reason: res.err);
      expect(res.argv, contains('--ctr-vm-service=0'));
      expect(res.argv, contains('--ctr-stay-resident'));
    },
  );

  test('--vm-service-port alone on non-TTY enables hot reload', () async {
    final res = await _runWith(
      hasTerminal: false,
      args: const ['--vm-service-port', '9001'],
      provideHotReload: true,
    );
    expect(res.code, 0, reason: res.err);
    expect(res.argv, contains('--ctr-vm-service=9001'));
  });

  for (final conflict in const [
    ['--hot-reload', '--mode', 'aot'],
    ['--watch', '--mode', 'aot'],
    ['--vm-service-port', '8181', '--mode', 'aot'],
    ['--hot-reload', '-d', 'azahar'],
    ['--watch', '-d', 'azahar'],
    ['--vm-service-port', '8181', '-d', 'azahar'],
    ['--hot-reload', '--verdict'],
    ['--watch', '--verdict'],
    ['--vm-service-port', '8181', '--verdict'],
    ['--hot-reload', '--build-only'],
    ['--watch', '--build-only'],
    ['--vm-service-port', '8181', '--build-only'],
    ['--no-hot-reload', '--watch'],
    ['--no-hot-reload', '--vm-service-port', '9001'],
  ]) {
    test('rejects conflicting flags ${conflict.join(' ')}', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start: startBuildStub,
            hasTerminal: () => true,
            out: StringBuffer(),
            err: StringBuffer(),
          ),
        );
      await expectLater(
        runner.run([
          'run',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          project,
          ...conflict,
        ]),
        throwsA(isA<UsageException>()),
      );
    });
  }

  for (final invalidPort in const ['abc', '-1', '65536', '999999']) {
    test('rejects invalid --vm-service-port $invalidPort', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start: startBuildStub,
            hasTerminal: () => true,
            out: StringBuffer(),
            err: StringBuffer(),
          ),
        );
      await expectLater(
        runner.run([
          'run',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          project,
          '--vm-service-port',
          invalidPort,
        ]),
        throwsA(isA<UsageException>()),
      );
    });
  }

  for (final autoDisableArgs in const [
    ['--verdict'],
    ['--build-only'],
    ['--mode', 'aot'],
  ]) {
    test(
      'TTY auto-disables hot reload for ${autoDisableArgs.join(' ')}',
      () async {
        final res = await _runWith(
          hasTerminal: true,
          args: autoDisableArgs,
          provideHotReload: true,
        );
        expect(res.code, 0, reason: res.err);
        expect(res.argv.any((a) => a.startsWith('--ctr-vm-service=')), isFalse);
      },
    );
  }

  test('real DeviceRunner BuildProcesses exits 0 on first Ctrl-C and 130 on '
      'second Ctrl-C during build', () async {
    for (final (:doubleQuit, :expectedCode) in const [
      (doubleQuit: false, expectedCode: 0),
      (doubleQuit: true, expectedCode: 130),
    ]) {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final hostPort = await freeTcpPort();
      final processStarted = Completer<void>();
      final spawned = _HangingProcess();
      final terminal = _NoopTerminal();
      final console = await FakeConsole.start(
        script: (launcher) async {
          await launcher.close();
        },
      );
      addTearDown(console.close);

      final out = StringBuffer();
      final err = StringBuffer();
      final session = HotReloadSession(
        out: out,
        err: err,
        isTty: false,
        startFrontend:
            ({
              required NativeSdk sdk,
              required String outputDill,
              File? packageConfig,
              BuildOptions options = const BuildOptions(),
              String? nativeAssets,
              String? workingDirectory,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async => _NoopFrontend(outputDill),
        connectVmService: (VmServiceUri _) async => _NoopVmClient(),
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createTerminal: () => terminal,
      );

      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start:
                (
                  exe,
                  args, {
                  workingDirectory,
                  environment,
                  mode = ProcessStartMode.normal,
                }) async {
                  if (!processStarted.isCompleted) {
                    processStarted.complete();
                  }
                  return spawned;
                },
            transport: () => _loopbackClient(port: console.port),
            listenAddress: InternetAddress.loopbackIPv4,
            deadlines: const RunDeadlines(
              connect: Duration(seconds: 2),
              idle: Duration(seconds: 2),
            ),
            settle: const Duration(milliseconds: 50),
            hasTerminal: () => true,
            hotReloadSession: session,
            out: out,
            err: err,
          ),
        );

      final runFuture = runner.run([
        'run',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        project,
        '--host-port',
        '$hostPort',
        '-d',
        '127.0.0.1',
      ]);

      await processStarted.future;
      terminal.press(TerminalAction.quit);
      if (doubleQuit) {
        terminal.press(TerminalAction.forceQuit);
      }

      expect(await runFuture, expectedCode);
      expect(spawned.killed, isTrue);
    }
  });

  test(
    '--link --watch routes through WatchSupervisor with no opt-out flag',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final hostPort = await freeTcpPort();
      final out = StringBuffer();
      final err = StringBuffer();
      final watcher = _NoopWatcher();
      final terminal = _NoopTerminal();
      final clients = <_NoopVmClient>[];
      final exitHandlers = <void Function()>[];
      var supervisorRan = false;
      var consoleSession = 0;
      final vmPorts = [await freeTcpPort(), await freeTcpPort()];
      final cycle1Ready = Completer<void>();
      final cycle2Ready = Completer<void>();

      final console = await FakeConsole.start(
        script: (launcher) async {
          final idx = consoleSession++;
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          final hostTls = launcher.upload.hostTls;
          launcher.record({
            'event': 'vm_service',
            'uri': hostTls != null
                ? 'https://127.0.0.1:${vmPorts[idx]}/tok$idx/'
                : 'http://127.0.0.1:${vmPorts[idx]}/tok$idx/',
            'tls_sha256': ?hostTls,
          });
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('ok-$idx');
          if (idx == 0 && !cycle1Ready.isCompleted) {
            cycle1Ready.complete();
          }
          if (idx == 1 && !cycle2Ready.isCompleted) {
            cycle2Ready.complete();
          }
        },
      );
      addTearDown(console.close);

      final supervisor = WatchSupervisor(
        out: out,
        err: err,
        isTty: false,
        startFrontend:
            ({
              required NativeSdk sdk,
              required String outputDill,
              File? packageConfig,
              BuildOptions options = const BuildOptions(),
              String? nativeAssets,
              String? workingDirectory,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async => _NoopFrontend(outputDill),
        connectVmService: (_) async {
          supervisorRan = true;
          final idx = clients.length;
          final client = _NoopVmClient()
            ..onRequestExit = () => exitHandlers[idx]();
          clients.add(client);
          return client;
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => watcher,
        createTerminal: () => terminal,
      );

      final runner = CommandRunner<int>('dartbrew', '')
        ..addCommand(
          runCommand(
            environment: sdk.environment,
            start: startBuildStub,
            linkTransport: () =>
                _NoopReturningTransport(_loopbackClient(port: console.port)),
            listenAddress: InternetAddress.loopbackIPv4,
            deadlines: const RunDeadlines(
              connect: Duration(seconds: 2),
              idle: Duration(seconds: 2),
            ),
            settle: const Duration(milliseconds: 20),
            hasTerminal: () => false,
            watchSupervisor: supervisor,
            out: out,
            err: err,
          ),
        );

      final runFuture = runner.run([
        'run',
        '--sdk',
        sdk.root.path,
        '--project-directory',
        project,
        '--host-port',
        '$hostPort',
        '--link',
        '--watch',
        '-d',
        '127.0.0.1',
      ]);

      await cycle1Ready.future;
      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const ['assets/x.bin'],
        ),
      );
      await cycle2Ready.future;
      expect(supervisorRan, isTrue);
      expect(console.uploads, hasLength(2));

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);

      // No opt-out flag exists.
      await expectLater(
        runner.run([
          'run',
          '--sdk',
          sdk.root.path,
          '--project-directory',
          project,
          '--link',
          '--watch',
          '--no-auto-rebuild',
          '-d',
          '127.0.0.1',
        ]),
        throwsA(isA<UsageException>()),
      );
    },
  );
}

final class _NoopWatcher implements ProjectWatcherHandle {
  final _changes = StreamController<FileChangeBatch>.broadcast();
  @override
  Future<void> get ready => Future.value();
  @override
  Stream<FileChangeBatch> get changes => _changes.stream;
  @override
  void refreshRebuildPrefixes() {}
  void emit(FileChangeBatch batch) => _changes.add(batch);
  @override
  Future<void> dispose() => _changes.close();
}

final class _NoopReturningTransport implements ReturningTransport {
  final NetloaderClient _inner;
  _NoopReturningTransport(this._inner);
  @override
  Stream<InternetAddress> discover(Duration wait) => _inner.discover(wait);
  @override
  String discoveryPrompt(Duration wait) => 'Waiting...';
  @override
  String notFoundMessage(Duration wait) => 'Not found.';
  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) =>
      _inner.upload(device, app, arguments: arguments, onProgress: onProgress);
  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {}
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/src/device/device.dart';
import 'package:dartbrew/src/device/device_choice.dart';
import 'package:dartbrew/src/device/device_runner.dart';
import 'package:dartbrew/src/device/transport.dart';
import 'package:dartbrew/src/errors.dart';
import 'package:dartbrew/src/hot_reload/debug_log_formatter.dart';
import 'package:dartbrew/src/hot_reload/devtools_session.dart';
import 'package:dartbrew/src/hot_reload/hot_reload_session.dart';
import 'package:dartbrew/src/hot_reload/project_file_watcher.dart';
import 'package:dartbrew/src/hot_reload/terminal_key_controller.dart';
import 'package:dartbrew/src/hot_reload/vm_service_client.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:dartbrew/src/hot_reload/watch_supervisor.dart';
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/process/stage_runner.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/frontend_session.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart' show BuildMode;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_console.dart';
import '../support/test_folder.dart';

const _testTokenA = 'token_cycle_1';
const _testTokenB = 'token_cycle_2';
const _deadlines = RunDeadlines(
  connect: Duration(seconds: 2),
  idle: Duration(seconds: 5),
);

final class _SpySink implements StringSink {
  final _buffer = StringBuffer();
  final _waiters = <({String needle, int count, Completer<void> completer})>[];

  Future<void> waitFor(String needle, {int count = 1}) {
    if (_countOccurrences(_buffer.toString(), needle) >= count) {
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add((needle: needle, count: count, completer: completer));
    return completer.future;
  }

  static int _countOccurrences(String text, String needle) {
    var count = 0;
    var index = 0;
    while (true) {
      final found = text.indexOf(needle, index);
      if (found == -1) return count;
      count++;
      index = found + needle.length;
    }
  }

  void _check() {
    final text = _buffer.toString();
    _waiters.removeWhere((waiter) {
      if (_countOccurrences(text, waiter.needle) >= waiter.count) {
        if (!waiter.completer.isCompleted) waiter.completer.complete();
        return true;
      }
      return false;
    });
  }

  @override
  void write(Object? object) {
    _buffer.write(object);
    _check();
  }

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) {
    _buffer.writeAll(objects, separator);
    _check();
  }

  @override
  void writeCharCode(int charCode) {
    _buffer.writeCharCode(charCode);
    _check();
  }

  @override
  void writeln([Object? object = '']) {
    _buffer.writeln(object);
    _check();
  }

  @override
  String toString() => _buffer.toString();
}

/// Uses a single-subscription StreamController so any second listener throws
/// StateError just like real dart:io stdin.
final class _SingleSubTerminal implements TerminalControllerHandle {
  final _actions = StreamController<TerminalAction>();
  var disposed = false;

  @override
  Stream<TerminalAction> get actions => _actions.stream;

  void press(TerminalAction action) => _actions.add(action);

  @override
  Future<void> dispose() async {
    disposed = true;
    await _actions.close();
  }
}

final class _FakeWatcher implements ProjectWatcherHandle {
  final _changes = StreamController<FileChangeBatch>.broadcast();
  var disposed = false;
  var refreshCalls = 0;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<FileChangeBatch> get changes => _changes.stream;

  @override
  void refreshRebuildPrefixes() {
    refreshCalls++;
  }

  void emit(FileChangeBatch batch) => _changes.add(batch);

  @override
  Future<void> dispose() async {
    disposed = true;
    await _changes.close();
  }
}

final class _FakeFrontend implements FrontendSessionHandle {
  final String outputDill;
  final Future<FrontendCompileResult> Function(String outputDill)? onCompile;
  final List<String> calls = [];
  bool quitCalled = false;
  bool closeCalled = false;

  _FakeFrontend(this.outputDill, {this.onCompile});

  @override
  Future<FrontendCompileResult> compile(String entry) async {
    calls.add('compile');
    if (onCompile case final handler?) {
      return handler(outputDill);
    }
    File(outputDill)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('dill');
    return FrontendCompileResult(
      outputPath: outputDill,
      errorCount: 0,
      diagnostics: const [],
      addedSources: [Uri.parse(entry)],
      removedSources: const [],
    );
  }

  @override
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) async {
    calls.add('recompile');
    File(outputDill)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('dill-recompiled');
    return FrontendCompileResult(
      outputPath: outputDill,
      errorCount: 0,
      diagnostics: const [],
      addedSources: const [],
      removedSources: const [],
    );
  }

  @override
  Future<void> accept() async => calls.add('accept');

  @override
  Future<void> reject() async => calls.add('reject');

  @override
  Future<void> reset() async => calls.add('reset');

  @override
  Future<void> quit() async {
    quitCalled = true;
    calls.add('quit');
  }

  @override
  Future<void> close() async {
    closeCalled = true;
    calls.add('close');
  }
}

final class _FakeVmClient implements VmServiceClientHandle {
  final _logs = StreamController<DebugLogEntry>.broadcast();
  final _done = StreamController<void>.broadcast();
  final _doneCompleter = Completer<void>();
  final List<String> calls = [];
  void Function()? onRequestExit;
  Completer<void>? reloadStarted;
  Completer<void>? blockReload;
  Completer<void>? reloadCompleted;
  Completer<void>? exitRequested;
  bool disposed = false;

  @override
  Stream<DebugLogEntry> get logs => _logs.stream;

  @override
  Stream<void> get onDone => _done.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  bool get isClosed => disposed || _doneCompleter.isCompleted;

  @override
  bool get isViaDds => false;

  @override
  VmServiceUri? get ddsHandoffUri => null;

  @override
  Future<String?> findMainIsolateId() async => 'isolates/main';

  @override
  Future<Uri> createDevFs(String name) async =>
      Uri.parse('file:///dartbrew/tmp/t/');

  @override
  Future<void> deleteDevFs(String name) async => calls.add('deleteDevFs:$name');

  @override
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) async => calls.add('putDevFsFile:$relativePath');

  @override
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) async {
    calls.add('reloadKernel');
    if (reloadStarted case final started? when !started.isCompleted) {
      started.complete();
    }
    if (blockReload case final gate?) {
      blockReload = null;
      await gate.future;
    }
    if (reloadCompleted case final done? when !done.isCompleted) {
      done.complete();
    }
    return const HotReloadSucceeded();
  }

  @override
  Future<void> hotRestart(String kernelPath) async => calls.add('hotRestart');

  @override
  Future<void> requestExit() async {
    calls.add('requestExit');
    if (exitRequested case final done? when !done.isCompleted) {
      done.complete();
    }
    onRequestExit?.call();
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    if (!_doneCompleter.isCompleted) _doneCompleter.complete();
    await _logs.close();
    if (!_done.isClosed) await _done.close();
  }
}

final class _FakeReturningTransport implements ReturningTransport {
  final NetloaderClient _inner;
  final List<InternetAddress> discoverAddresses;
  final Future<void> Function(InternetAddress device, String runId)?
  onWaitForReturn;
  final Future<void> Function(
    InternetAddress device,
    File app,
    List<String> arguments,
    void Function(int sent, int total)? onProgress,
  )?
  onUpload;
  int discoverCalls = 0;
  int uploadCalls = 0;
  int waitCalls = 0;
  final List<String> events = [];

  _FakeReturningTransport(
    this._inner, {
    this.discoverAddresses = const [],
    this.onWaitForReturn,
    this.onUpload,
  });

  @override
  Stream<InternetAddress> discover(Duration wait) {
    discoverCalls++;
    events.add('discover');
    if (discoverAddresses.isNotEmpty) {
      return Stream.fromIterable(discoverAddresses);
    }
    return _inner.discover(wait);
  }

  @override
  String discoveryPrompt(Duration wait) => 'Waiting for paired console...';

  @override
  String notFoundMessage(Duration wait) => 'No paired console found.';

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    uploadCalls++;
    events.add('upload:$uploadCalls:${device.address}');
    if (onUpload case final handler?) {
      await handler(device, app, arguments, onProgress);
      return;
    }
    await _inner.upload(
      device,
      app,
      arguments: arguments,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    waitCalls++;
    events.add('waitForReturn:$waitCalls');
    if (onWaitForReturn case final handler?) {
      await handler(device, runId);
      return;
    }
  }
}

final class _FakeDevToolsProcess implements Process {
  final List<String> args;
  final _stdout = StreamController<List<int>>();
  final _stderr = StreamController<List<int>>();
  final _exit = Completer<int>();
  final signals = <ProcessSignal>[];

  _FakeDevToolsProcess(this.args);

  @override
  int get pid => 9999;
  @override
  Stream<List<int>> get stdout => _stdout.stream;
  @override
  Stream<List<int>> get stderr => _stderr.stream;
  @override
  IOSink get stdin => throw UnsupportedError('unused');
  @override
  Future<int> get exitCode => _exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    if (!_exit.isCompleted) {
      unawaited(_stdout.close());
      unawaited(_stderr.close());
      _exit.complete(0);
    }
    return true;
  }
}

NetloaderClient _loopbackClient({required int port}) => NetloaderClient(
  port: port,
  replyPort: 0,
  receiveAddress: InternetAddress.loopbackIPv4,
  broadcastAddress: InternetAddress.loopbackIPv4,
  interfaceAddresses: () async => [InternetAddress.loopbackIPv4],
);

({String root, String entry}) _createProject({
  String pubspec = 'name: demo\n',
}) {
  final dir = testFolder('watch-supervisor-');
  File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  final entry = File(p.join(dir.path, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() {}\n');
  return (root: dir.resolveSymbolicLinksSync(), entry: entry.path);
}

void main() {
  test(
    'asset, C, and pubspec.yaml changes trigger exit -> verified return -> '
    'rebuild -> relaunch reusing one TerminalKeyController and one watcher',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      var createTerminalCalls = 0;
      var createWatcherCalls = 0;
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      final exitRequested = Completer<void>();
      final firstClientReady = Completer<void>();
      final vmPorts = [await freeTcpPort(), await freeTcpPort()];
      final hostPort = await freeTcpPort();
      var consoleSession = 0;
      final returnGate = Completer<void>();

      final console = await FakeConsole.start(
        script: (launcher) async {
          final index = consoleSession++;
          final vmPort = vmPorts[index];
          final token = index == 0 ? _testTokenA : _testTokenB;
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPort, token);
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('cycle-${index + 1}-ready');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(
        _loopbackClient(port: console.port),
        onWaitForReturn: (device, runId) async {
          if (consoleSession == 1) {
            await returnGate.future;
          }
        },
      );
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(outputDill),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
          if (index == 0) {
            client.exitRequested = exitRequested;
          }
          clients.add(client);
          if (index == 0 && !firstClientReady.isCompleted) {
            firstClientReady.complete();
          }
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
        createWatcher: (_) {
          createWatcherCalls++;
          return watcher;
        },
        createTerminal: () {
          createTerminalCalls++;
          return terminal;
        },
      );

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );

      await out.waitFor('cycle-1-ready');
      await firstClientReady.future;

      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const [
            'assets/sprite.bin',
            'native/helper.c',
            'pubspec.yaml',
          ],
        ),
      );
      await exitRequested.future;
      expect(link.uploadCalls, 1, reason: 'must not re-upload before return');

      returnGate.complete();
      await out.waitFor('cycle-2-ready');

      expect(link.events, [
        'upload:1:127.0.0.1',
        'waitForReturn:1',
        'upload:2:127.0.0.1',
      ]);
      expect(watcher.refreshCalls, greaterThanOrEqualTo(1));
      expect(createTerminalCalls, 1);
      expect(createWatcherCalls, 1);

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
      expect(terminal.disposed, isTrue);
      expect(watcher.disposed, isTrue);
      expect(link.waitCalls, 2);
    },
  );

  test(
    'new @Native symbol during reload triggers serialized rebuild and relaunch',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      final sym1ClientReady = Completer<void>();
      var inspectCount = 0;
      final hostPort = await freeTcpPort();
      final vmPorts = [await freeTcpPort(), await freeTcpPort()];
      var consoleSession = 0;

      final console = await FakeConsole.start(
        script: (launcher) async {
          final index = consoleSession++;
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPorts[index], 'tok$index');
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('sym-cycle-${index + 1}');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(_loopbackClient(port: console.port));
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(outputDill),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
          clients.add(client);
          if (index == 0 && !sym1ClientReady.isCompleted) {
            sym1ClientReady.complete();
          }
          return client;
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {
              inspectCount++;
              if (writeNativeSymbols != null) {
                final symbols = inspectCount == 2
                    ? ['existing_sym', 'new_native_sym']
                    : ['existing_sym'];
                File(
                  writeNativeSymbols,
                ).writeAsStringSync(jsonEncode({'symbols': symbols}));
              }
            },
        createWatcher: (_) => watcher,
        createTerminal: () => terminal,
      );

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );
      await out.waitFor('sym-cycle-1');
      await sym1ClientReady.future;
      terminal.press(TerminalAction.hotReload);
      await out.waitFor('sym-cycle-2');

      expect(err.toString(), contains('new_native_sym'));
      expect(clients[0].calls, contains('requestExit'));
      expect(link.uploadCalls, 2);
      expect(link.waitCalls, 1);

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
    },
  );

  test('pubspec.lock self-write during build does not cause spurious rebuild, '
      'while unrelated edits during build are preserved', () async {
    final sdk = ctrBuildSdk();
    final project = _createProject();
    final lockFile = File(p.join(project.root, 'pubspec.lock'));
    lockFile.writeAsStringSync('packages: v1\n');
    final out = _SpySink();
    final err = _SpySink();
    final terminal = _SingleSubTerminal();
    final watcher = _FakeWatcher();
    final clients = <_FakeVmClient>[];
    final exitHandlers = <void Function()>[];
    final lockClient1Ready = Completer<void>();
    var compileCount = 0;
    final compileStarted = Completer<void>();
    final releaseCompile = Completer<void>();
    final hostPort = await freeTcpPort();
    final vmPort = await freeTcpPort();

    final console = await FakeConsole.start(
      script: (launcher) async {
        exitHandlers.add(() {
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          unawaited(launcher.close());
        });
        launcher.begin();
        launcher.vmService(vmPort, 'locktok');
        launcher.record({'event': 'isolate_state', 'state': 'running'});
        launcher.output('lock-cycle-ready');
      },
    );
    addTearDown(console.close);

    final link = _FakeReturningTransport(_loopbackClient(port: console.port));
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
      linkTransport: () => link,
      listenAddress: InternetAddress.loopbackIPv4,
      deadlines: _deadlines,
      settle: const Duration(milliseconds: 20),
    );
    final settings = DeviceRunSettings(
      mode: BuildMode.jit,
      device: DeviceChoice.tryParse('127.0.0.1')!,
      paired: true,
      wait: const Duration(seconds: 2),
      timeout: null,
      hostPort: hostPort,
      project: project.root,
      offline: true,
      sdkPath: sdk.root.path,
    );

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
          }) async => _FakeFrontend(
            outputDill,
            onCompile: (path) async {
              compileCount++;
              // Simulate pub get rewriting pubspec.lock during build.
              lockFile.writeAsStringSync('packages: v2\n');
              if (!compileStarted.isCompleted) compileStarted.complete();
              await releaseCompile.future;
              File(path)
                ..parent.createSync(recursive: true)
                ..writeAsStringSync('dill');
              return FrontendCompileResult(
                outputPath: path,
                errorCount: 0,
                diagnostics: const [],
                addedSources: [Uri.file(project.entry)],
                removedSources: const [],
              );
            },
          ),
      connectVmService: (_) async {
        final index = clients.length;
        final client = _FakeVmClient()
          ..onRequestExit = () => exitHandlers[index]();
        clients.add(client);
        if (index == 0 && !lockClient1Ready.isCompleted) {
          lockClient1Ready.complete();
        }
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

    final runFuture = supervisor.run(
      runner: runner,
      settings: settings,
      entry: project.entry,
    );

    await compileStarted.future;
    // Emit pubspec.lock during build -> must be suppressed.
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['pubspec.lock'],
      ),
    );
    releaseCompile.complete();
    await out.waitFor('lock-cycle-ready');
    await lockClient1Ready.future;

    // Debounced event arriving after build finishes with identical bytes ->
    // still suppressed.
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['pubspec.lock'],
      ),
    );

    // Wait for a reload round-trip to prove no rebuild was triggered.
    final reloaded = Completer<void>();
    clients[0].reloadCompleted = reloaded;
    terminal.press(TerminalAction.hotReload);
    await reloaded.future;
    expect(compileCount, 1);
    expect(link.uploadCalls, 1);

    // A genuine user edit to pubspec.lock afterwards MUST trigger a rebuild.
    lockFile.writeAsStringSync('packages: v3\n');
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['pubspec.lock'],
      ),
    );
    await out.waitFor('lock-cycle-ready', count: 2);
    expect(compileCount, 2);
    expect(link.uploadCalls, 2);

    terminal.press(TerminalAction.quit);
    expect(await runFuture, 0);
  });

  test(
    'failed build stays alive in watch mode, retries on next save, and exits '
    'cleanly on q',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      var compileAttempt = 0;
      final hostPort = await freeTcpPort();
      final vmPort = await freeTcpPort();

      final console = await FakeConsole.start(
        script: (launcher) async {
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPort, 'retrytok');
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('recovered-ok');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(_loopbackClient(port: console.port));
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(
              outputDill,
              onCompile: (path) async {
                compileAttempt++;
                if (compileAttempt == 1) {
                  return const FrontendCompileResult(
                    outputPath: '',
                    errorCount: 1,
                    diagnostics: ['syntax error on line 1'],
                    addedSources: [],
                    removedSources: [],
                  );
                }
                File(path)
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync('dill');
                return FrontendCompileResult(
                  outputPath: path,
                  errorCount: 0,
                  diagnostics: const [],
                  addedSources: [Uri.file(project.entry)],
                  removedSources: const [],
                );
              },
            ),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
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

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );

      await err.waitFor('Waiting for file changes to rebuild');
      expect(err.toString(), contains('syntax error on line 1'));
      expect(link.uploadCalls, 0);

      watcher.emit(
        FileChangeBatch(
          dartFiles: const ['bin/main.dart'],
          rebuildRequiredFiles: const [],
        ),
      );
      await out.waitFor('recovered-ok');
      expect(compileAttempt, 2);
      expect(link.uploadCalls, 1);

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
    },
  );

  test(
    'multiple rebuild edits during build coalesce into one follow-up rebuild',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      final coalesceClient2Ready = Completer<void>();
      var compileAttempt = 0;
      final firstCompileStarted = Completer<void>();
      final releaseFirstCompile = Completer<void>();
      final hostPort = await freeTcpPort();
      final vmPorts = [await freeTcpPort(), await freeTcpPort()];
      var consoleSession = 0;

      final console = await FakeConsole.start(
        script: (launcher) async {
          final index = consoleSession++;
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPorts[index], 'ctok$index');
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('coalesce-cycle-${index + 1}');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(_loopbackClient(port: console.port));
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(
              outputDill,
              onCompile: (path) async {
                compileAttempt++;
                if (compileAttempt == 1) {
                  if (!firstCompileStarted.isCompleted) {
                    firstCompileStarted.complete();
                  }
                  await releaseFirstCompile.future;
                }
                File(path)
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync('dill');
                return FrontendCompileResult(
                  outputPath: path,
                  errorCount: 0,
                  diagnostics: const [],
                  addedSources: [Uri.file(project.entry)],
                  removedSources: const [],
                );
              },
            ),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
          clients.add(client);
          if (index == 1 && !coalesceClient2Ready.isCompleted) {
            coalesceClient2Ready.complete();
          }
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

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );

      await firstCompileStarted.future;
      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const ['assets/a.png'],
        ),
      );
      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const ['assets/b.png'],
        ),
      );
      watcher.emit(
        FileChangeBatch(
          dartFiles: const ['bin/main.dart'],
          rebuildRequiredFiles: const ['native/c.c'],
        ),
      );
      releaseFirstCompile.complete();

      await out.waitFor('coalesce-cycle-2');
      await coalesceClient2Ready.future;
      // Verify cycle 2 stays alive and no cycle 3 is started.
      final reloaded = Completer<void>();
      clients[1].reloadCompleted = reloaded;
      terminal.press(TerminalAction.hotReload);
      await reloaded.future;

      expect(compileAttempt, 2);
      expect(link.uploadCalls, 2);

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
    },
  );

  test('returnConfirmed == false aborts loudly without re-uploading', () async {
    final sdk = ctrBuildSdk();
    final project = _createProject();
    final out = _SpySink();
    final err = _SpySink();
    final terminal = _SingleSubTerminal();
    final watcher = _FakeWatcher();
    final clients = <_FakeVmClient>[];
    final exitHandlers = <void Function()>[];
    final hostPort = await freeTcpPort();
    final vmPort = await freeTcpPort();

    final console = await FakeConsole.start(
      script: (launcher) async {
        exitHandlers.add(() {
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          unawaited(launcher.close());
        });
        launcher.begin();
        launcher.vmService(vmPort, 'unconfirmed');
        launcher.record({'event': 'isolate_state', 'state': 'running'});
        launcher.output('unconfirmed-cycle-1');
      },
    );
    addTearDown(console.close);

    final link = _FakeReturningTransport(
      _loopbackClient(port: console.port),
      onWaitForReturn: (device, runId) async {
        throw const DartbrewException(
          1,
          'Console did not confirm return to dartbrew-link.',
        );
      },
    );
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
      linkTransport: () => link,
      listenAddress: InternetAddress.loopbackIPv4,
      deadlines: _deadlines,
      settle: const Duration(milliseconds: 20),
    );
    final settings = DeviceRunSettings(
      mode: BuildMode.jit,
      device: DeviceChoice.tryParse('127.0.0.1')!,
      paired: true,
      wait: const Duration(seconds: 2),
      timeout: null,
      hostPort: hostPort,
      project: project.root,
      offline: true,
      sdkPath: sdk.root.path,
    );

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
          }) async => _FakeFrontend(outputDill),
      connectVmService: (_) async {
        final index = clients.length;
        final client = _FakeVmClient()
          ..onRequestExit = () => exitHandlers[index]();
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

    final runFuture = supervisor.run(
      runner: runner,
      settings: settings,
      entry: project.entry,
    );
    await out.waitFor('unconfirmed-cycle-1');
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['assets/logo.png'],
      ),
    );

    final exitCode = await runFuture;
    expect(exitCode, isNot(0));
    expect(link.uploadCalls, 1);
    expect(err.toString(), contains('Console did not confirm return'));
  });

  test('upload failure aborts loudly without retrying upload', () async {
    final sdk = ctrBuildSdk();
    final project = _createProject();
    final out = _SpySink();
    final err = _SpySink();
    final terminal = _SingleSubTerminal();
    final watcher = _FakeWatcher();
    final hostPort = await freeTcpPort();

    final console = await FakeConsole.start(
      script: (launcher) async {
        await launcher.close();
      },
    );
    addTearDown(console.close);

    final link = _FakeReturningTransport(
      _loopbackClient(port: console.port),
      onUpload: (device, app, arguments, onProgress) async {
        throw const DartbrewException(1, 'Upload dropped mid-transfer.');
      },
    );
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
      linkTransport: () => link,
      listenAddress: InternetAddress.loopbackIPv4,
      deadlines: _deadlines,
      settle: const Duration(milliseconds: 20),
    );
    final settings = DeviceRunSettings(
      mode: BuildMode.jit,
      device: DeviceChoice.tryParse('127.0.0.1')!,
      paired: true,
      wait: const Duration(seconds: 2),
      timeout: null,
      hostPort: hostPort,
      project: project.root,
      offline: true,
      sdkPath: sdk.root.path,
    );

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
          }) async => _FakeFrontend(outputDill),
      connectVmService: (_) async => _FakeVmClient(),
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

    final exitCode = await supervisor.run(
      runner: runner,
      settings: settings,
      entry: project.entry,
    );
    expect(exitCode, isNot(0));
    expect(link.uploadCalls, 1);
    expect(err.toString(), contains('Upload dropped mid-transfer'));
  });

  test('DiscoverConsole pins ConsoleAt across rebuild cycles and restarts '
      'active DevToolsSession with cycle 2 VM Service URI', () async {
    final sdk = ctrBuildSdk();
    final project = _createProject();
    final out = _SpySink();
    final err = _SpySink();
    final terminal = _SingleSubTerminal();
    final watcher = _FakeWatcher();
    final clients = <_FakeVmClient>[];
    final exitHandlers = <void Function()>[];
    final spawnedDevTools = <_FakeDevToolsProcess>[];
    final devTools = DevToolsSession(
      gracePeriod: const Duration(milliseconds: 50),
      start:
          (
            exe,
            args, {
            workingDirectory,
            environment,
            mode = ProcessStartMode.normal,
          }) async {
            final proc = _FakeDevToolsProcess(args);
            spawnedDevTools.add(proc);
            return proc;
          },
    );
    final vmPortA = await freeTcpPort();
    final vmPortB = await freeTcpPort();
    final hostPort = await freeTcpPort();
    var consoleSession = 0;

    final console = await FakeConsole.start(
      script: (launcher) async {
        final index = consoleSession++;
        final vmPort = index == 0 ? vmPortA : vmPortB;
        final token = index == 0 ? _testTokenA : _testTokenB;
        exitHandlers.add(() {
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          unawaited(launcher.close());
        });
        launcher.begin();
        launcher.vmService(vmPort, token);
        launcher.record({'event': 'isolate_state', 'state': 'running'});
        launcher.output('pinned-cycle-${index + 1}');
      },
    );
    addTearDown(console.close);

    final link = _FakeReturningTransport(
      _loopbackClient(port: console.port),
      discoverAddresses: [InternetAddress.loopbackIPv4],
    );
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
      linkTransport: () => link,
      listenAddress: InternetAddress.loopbackIPv4,
      deadlines: _deadlines,
      settle: const Duration(milliseconds: 20),
    );
    final settings = DeviceRunSettings(
      mode: BuildMode.jit,
      device: const DiscoverConsole(),
      paired: true,
      wait: const Duration(seconds: 2),
      timeout: null,
      hostPort: hostPort,
      project: project.root,
      offline: true,
      sdkPath: sdk.root.path,
    );

    final supervisor = WatchSupervisor(
      out: out,
      err: err,
      isTty: false,
      devTools: devTools,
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
          }) async => _FakeFrontend(outputDill),
      connectVmService: (_) async {
        final index = clients.length;
        final client = _FakeVmClient()
          ..onRequestExit = () => exitHandlers[index]();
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

    final runFuture = supervisor.run(
      runner: runner,
      settings: settings,
      entry: project.entry,
    );
    await out.waitFor('pinned-cycle-1');

    // Open DevTools on cycle 1.
    final devToolsStarted = out.waitFor('DevTools started');
    terminal.press(TerminalAction.openDevTools);
    await devToolsStarted;
    expect(spawnedDevTools, hasLength(1));
    expect(
      spawnedDevTools.single.args,
      anyElement(
        matches(RegExp('^http://127\\.0\\.0\\.1:\\d+/$_testTokenA/\$')),
      ),
    );
    expect(
      spawnedDevTools.single.args,
      isNot(contains('http://127.0.0.1:$vmPortA/$_testTokenA/')),
    );
    expect(
      out.toString(),
      contains('DevTools started for https://127.0.0.1:$vmPortA/$_testTokenA/'),
    );

    // Trigger rebuild to cycle 2.
    final devToolsRestarted = out.waitFor('DevTools restarted');
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['native/audio.c'],
      ),
    );
    await out.waitFor('pinned-cycle-2');
    await devToolsRestarted;

    expect(link.discoverCalls, 1);
    expect(link.uploadCalls, 2);
    expect(spawnedDevTools, hasLength(2));
    expect(
      spawnedDevTools[1].args,
      anyElement(
        matches(RegExp('^http://127\\.0\\.0\\.1:\\d+/$_testTokenB/\$')),
      ),
    );
    expect(
      spawnedDevTools[1].args,
      isNot(contains('http://127.0.0.1:$vmPortB/$_testTokenB/')),
    );
    expect(
      out.toString(),
      contains(
        'DevTools restarted for https://127.0.0.1:$vmPortB/$_testTokenB/',
      ),
    );
    expect(spawnedDevTools[0].signals, [ProcessSignal.sigterm]);

    terminal.press(TerminalAction.quit);
    expect(await runFuture, 0);
    await devTools.dispose();
  });

  test(
    'owned DevToolsSession is disposed when WatchSupervisor exits',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      final spawnedDevTools = <_FakeDevToolsProcess>[];
      final vmPort = await freeTcpPort();
      final hostPort = await freeTcpPort();

      final console = await FakeConsole.start(
        script: (launcher) async {
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPort, 'ownedtok');
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('owned-ready');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(_loopbackClient(port: console.port));
      final runner = DeviceRunner(
        environment: sdk.environment,
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async {
              if (args.isNotEmpty && args.first == 'devtools') {
                final proc = _FakeDevToolsProcess(args);
                spawnedDevTools.add(proc);
                return proc;
              }
              return startBuildStub(
                exe,
                args,
                workingDirectory: workingDirectory,
                environment: environment,
                mode: mode,
              );
            },
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(outputDill),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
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

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );
      await out.waitFor('owned-ready');
      final devToolsStarted = out.waitFor('DevTools started');
      terminal.press(TerminalAction.openDevTools);
      await devToolsStarted;
      expect(spawnedDevTools, hasLength(1));

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
      expect(spawnedDevTools.single.signals, [ProcessSignal.sigterm]);
    },
  );

  test(
    'StageFailure, FormatException, and FileSystemException stay in watch mode '
    'and recover on the next save',
    () async {
      final recoverableErrors = <({String label, Object error, int code})>[
        (
          label: 'StageFailure',
          error: const StageFailure(
            'clang',
            ['-c'],
            'compile_native',
            'compile_native failed (23); see log',
            23,
          ),
          code: 23,
        ),
        (
          label: 'FormatException',
          error: const FormatException('bad pubspec format'),
          code: 65,
        ),
        (
          label: 'FileSystemException',
          error: const FileSystemException('missing config', 'pubspec.yaml'),
          code: 78,
        ),
      ];

      for (final scenario in recoverableErrors) {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final out = _SpySink();
        final err = _SpySink();
        final terminal = _SingleSubTerminal();
        final watcher = _FakeWatcher();
        final clients = <_FakeVmClient>[];
        final exitHandlers = <void Function()>[];
        var inspectCalls = 0;
        final hostPort = await freeTcpPort();
        final vmPort = await freeTcpPort();

        final console = await FakeConsole.start(
          script: (launcher) async {
            exitHandlers.add(() {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(launcher.close());
            });
            launcher.begin();
            launcher.vmService(vmPort, 'recov');
            launcher.record({'event': 'isolate_state', 'state': 'running'});
            launcher.output('recovered-${scenario.label}');
          },
        );
        addTearDown(console.close);

        final link = _FakeReturningTransport(
          _loopbackClient(port: console.port),
        );
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          linkTransport: () => link,
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 20),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          paired: true,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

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
              }) async => _FakeFrontend(outputDill),
          connectVmService: (_) async {
            final index = clients.length;
            final client = _FakeVmClient()
              ..onRequestExit = () => exitHandlers[index]();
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
              }) async {
                inspectCalls++;
                if (inspectCalls == 1) {
                  throw scenario.error;
                }
              },
          createWatcher: (_) => watcher,
          createTerminal: () => terminal,
        );

        final runFuture = supervisor.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
        );
        await err.waitFor('Build failed (exit code ${scenario.code})');
        expect(link.uploadCalls, 0, reason: scenario.label);

        watcher.emit(
          FileChangeBatch(
            dartFiles: const ['bin/main.dart'],
            rebuildRequiredFiles: const [],
          ),
        );
        await out.waitFor('recovered-${scenario.label}');
        expect(link.uploadCalls, 1, reason: scenario.label);

        terminal.press(TerminalAction.quit);
        expect(await runFuture, 0, reason: scenario.label);
      }
    },
  );

  test(
    'identical-byte pubspec.lock rewrite during build is suppressed after '
    'onInitialCompileComplete and nested pubspec files are ignored as root',
    () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final lockFile = File(p.join(project.root, 'pubspec.lock'));
      lockFile.writeAsStringSync('packages: same-bytes\n');
      final out = _SpySink();
      final err = _SpySink();
      final terminal = _SingleSubTerminal();
      final watcher = _FakeWatcher();
      final clients = <_FakeVmClient>[];
      final exitHandlers = <void Function()>[];
      final client1Ready = Completer<void>();
      var compileCount = 0;
      final hostPort = await freeTcpPort();
      final vmPort = await freeTcpPort();

      final console = await FakeConsole.start(
        script: (launcher) async {
          exitHandlers.add(() {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close());
          });
          launcher.begin();
          launcher.vmService(vmPort, 'samebytes');
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          launcher.output('same-lock-ready');
        },
      );
      addTearDown(console.close);

      final link = _FakeReturningTransport(_loopbackClient(port: console.port));
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        linkTransport: () => link,
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 20),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        paired: true,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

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
            }) async => _FakeFrontend(
              outputDill,
              onCompile: (path) async {
                compileCount++;
                // Rewrite pubspec.lock with IDENTICAL bytes.
                lockFile.writeAsStringSync('packages: same-bytes\n');
                File(path)
                  ..parent.createSync(recursive: true)
                  ..writeAsStringSync('dill');
                return FrontendCompileResult(
                  outputPath: path,
                  errorCount: 0,
                  diagnostics: const [],
                  addedSources: [Uri.file(project.entry)],
                  removedSources: const [],
                );
              },
            ),
        connectVmService: (_) async {
          final index = clients.length;
          final client = _FakeVmClient()
            ..onRequestExit = () => exitHandlers[index]();
          clients.add(client);
          if (index == 0 && !client1Ready.isCompleted) {
            client1Ready.complete();
          }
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

      final runFuture = supervisor.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
      );
      await out.waitFor('same-lock-ready');
      await client1Ready.future;

      // Nested pubspec.yaml must NOT trigger root prefix refresh.
      watcher.refreshCalls = 0;
      // Debounced identical-byte root pubspec.lock event after build completes
      // must be suppressed.
      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const ['pubspec.lock'],
        ),
      );
      final reloaded = Completer<void>();
      clients[0].reloadCompleted = reloaded;
      terminal.press(TerminalAction.hotReload);
      await reloaded.future;
      expect(compileCount, 1);
      expect(link.uploadCalls, 1);

      // Nested pubspec.yaml does not trigger root refreshRebuildPrefixes.
      watcher.emit(
        FileChangeBatch(
          dartFiles: const [],
          rebuildRequiredFiles: const ['packages/sub/pubspec.yaml'],
        ),
      );
      await out.waitFor('same-lock-ready', count: 2);
      expect(watcher.refreshCalls, 0);

      terminal.press(TerminalAction.quit);
      expect(await runFuture, 0);
    },
  );

  test(
    'pressing q with returnConfirmed == false exits non-zero and warns loudly '
    '(both active VM Service and pre-VM-Service cancel after upload)',
    () async {
      for (final withVmService in [true, false]) {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final out = _SpySink();
        final err = _SpySink();
        final terminal = _SingleSubTerminal();
        final watcher = _FakeWatcher();
        final clients = <_FakeVmClient>[];
        final exitHandlers = <void Function()>[];
        final hostPort = await freeTcpPort();
        final vmPort = await freeTcpPort();
        final uploadDone = Completer<void>();
        final returnGate = Completer<void>();
        final clientReady = Completer<void>();

        final console = await FakeConsole.start(
          script: (launcher) async {
            exitHandlers.add(() {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(launcher.close());
            });
            launcher.begin();
            if (withVmService) {
              launcher.vmService(vmPort, 'qunconf');
              launcher.record({'event': 'isolate_state', 'state': 'running'});
            }
            launcher.output('qunconf-ready');
            if (!withVmService) {
              await returnGate.future;
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              await launcher.close();
            }
          },
        );
        addTearDown(console.close);

        final link = _FakeReturningTransport(
          _loopbackClient(port: console.port),
          onUpload: (device, app, arguments, onProgress) async {
            await _loopbackClient(
              port: console.port,
            ).upload(device, app, arguments: arguments, onProgress: onProgress);
            if (!uploadDone.isCompleted) uploadDone.complete();
          },
          onWaitForReturn: (device, runId) async {
            if (!withVmService) await returnGate.future;
            throw const DartbrewException(
              1,
              'Console did not confirm return on quit.',
            );
          },
        );
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          linkTransport: () => link,
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 20),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          paired: true,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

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
              }) async => _FakeFrontend(outputDill),
          connectVmService: (_) async {
            final index = clients.length;
            final client = _FakeVmClient()
              ..onRequestExit = () => exitHandlers[index]();
            clients.add(client);
            if (!clientReady.isCompleted) clientReady.complete();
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

        final runFuture = supervisor.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
        );
        await uploadDone.future;
        await out.waitFor('qunconf-ready');
        if (withVmService) await clientReady.future;
        terminal.press(TerminalAction.quit);
        if (!withVmService) returnGate.complete();

        final exitCode = await runFuture;
        expect(exitCode, isNot(0), reason: 'withVmService=$withVmService');
        expect(
          err.toString(),
          contains('return was not confirmed'),
          reason: 'withVmService=$withVmService',
        );
      }
    },
  );

  test('rebuild-required edit arriving while reloadKernel is blocked waits for '
      'reload to finish before calling requestExit and relaunching', () async {
    final sdk = ctrBuildSdk();
    final project = _createProject();
    final out = _SpySink();
    final err = _SpySink();
    final terminal = _SingleSubTerminal();
    final watcher = _FakeWatcher();
    final clients = <_FakeVmClient>[];
    final exitHandlers = <void Function()>[];
    final reloadStarted = Completer<void>();
    final blockReload = Completer<void>();
    final client1Ready = Completer<void>();
    final hostPort = await freeTcpPort();
    final vmPorts = [await freeTcpPort(), await freeTcpPort()];
    var consoleSession = 0;

    final console = await FakeConsole.start(
      script: (launcher) async {
        final index = consoleSession++;
        exitHandlers.add(() {
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          unawaited(launcher.close());
        });
        launcher.begin();
        launcher.vmService(vmPorts[index], 'ser$index');
        launcher.record({'event': 'isolate_state', 'state': 'running'});
        launcher.output('ser-cycle-${index + 1}');
      },
    );
    addTearDown(console.close);

    final link = _FakeReturningTransport(_loopbackClient(port: console.port));
    final runner = DeviceRunner(
      environment: sdk.environment,
      start: startBuildStub,
      linkTransport: () => link,
      listenAddress: InternetAddress.loopbackIPv4,
      deadlines: _deadlines,
      settle: const Duration(milliseconds: 20),
    );
    final settings = DeviceRunSettings(
      mode: BuildMode.jit,
      device: DeviceChoice.tryParse('127.0.0.1')!,
      paired: true,
      wait: const Duration(seconds: 2),
      timeout: null,
      hostPort: hostPort,
      project: project.root,
      offline: true,
      sdkPath: sdk.root.path,
    );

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
          }) async => _FakeFrontend(outputDill),
      connectVmService: (_) async {
        final index = clients.length;
        final client = _FakeVmClient()
          ..onRequestExit = () => exitHandlers[index]();
        if (index == 0) {
          client.reloadStarted = reloadStarted;
          client.blockReload = blockReload;
        }
        clients.add(client);
        if (index == 0 && !client1Ready.isCompleted) {
          client1Ready.complete();
        }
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

    final runFuture = supervisor.run(
      runner: runner,
      settings: settings,
      entry: project.entry,
    );
    await out.waitFor('ser-cycle-1');
    await client1Ready.future;

    // Start reload and block inside reloadKernel.
    terminal.press(TerminalAction.hotReload);
    await reloadStarted.future;

    // Queue a rebuild-required edit while reloadKernel is in flight.
    watcher.emit(
      FileChangeBatch(
        dartFiles: const [],
        rebuildRequiredFiles: const ['native/bridge.c'],
      ),
    );
    // Give the event loop a turn and confirm requestExit has NOT fired yet.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(clients[0].calls, isNot(contains('requestExit')));

    // Release reloadKernel -> reload finishes -> requestExit -> return -> cycle 2.
    blockReload.complete();
    await out.waitFor('ser-cycle-2');
    expect(
      clients[0].calls,
      containsAllInOrder(['reloadKernel', 'requestExit']),
    );
    expect(link.waitCalls, 1);
    expect(link.uploadCalls, 2);

    terminal.press(TerminalAction.quit);
    expect(await runFuture, 0);
  });
}

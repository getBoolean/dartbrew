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
import 'package:dartbrew/src/process/process.dart';
import 'package:dartbrew/src/sdk/sdk.dart';
import 'package:dartbrew/src/targets/ctr/build_options.dart';
import 'package:dartbrew/src/targets/ctr/frontend_session.dart';
import 'package:dartbrew/src/targets/ctr/netloader.dart';
import 'package:dartbrew/src/targets/ctr/pipeline.dart' show BuildMode;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../support/ctr_build_stubs.dart';
import '../support/fake_console.dart';
import '../support/fake_sdk.dart';
import '../support/test_folder.dart';

const _testToken = 'abc123token';
const _deadlines = RunDeadlines(
  connect: Duration(seconds: 2),
  idle: Duration(seconds: 5),
);

final class _SpySink implements StringSink {
  final _buffer = StringBuffer();
  Future<void> waitFor(String needle, {int count = 1}) {
    if (_countOccurrences(_buffer.toString(), needle) >= count) {
      return Future.value();
    }
    final completer = Completer<void>();
    _waiters.add((needle: needle, count: count, completer: completer));
    return completer.future;
  }

  final _waiters = <({String needle, int count, Completer<void> completer})>[];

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

final class _FakeFrontendSession implements FrontendSessionHandle {
  final String outputDill;
  final List<String> calls = [];
  final List<({String entry, List<Uri> invalidated})> recompileRequests = [];
  int compileErrorCount = 0;
  int recompileErrorCount = 0;
  List<String> diagnostics = const [];
  List<Uri> addedSources = const [];
  Completer<void>? blockNextCompile;
  Completer<void>? compileStarted;
  Completer<void>? rejectCompleted;
  Completer<void>? acceptCompleted;
  bool quitCalled = false;
  bool closeCalled = false;
  bool throwOnQuit = false;
  int _seq = 0;

  _FakeFrontendSession(this.outputDill);

  @override
  Future<FrontendCompileResult> compile(String entry) async {
    calls.add('compile');
    if (compileStarted case final done? when !done.isCompleted) {
      done.complete();
    }
    if (blockNextCompile != null) {
      final gate = blockNextCompile!;
      blockNextCompile = null;
      await gate.future;
    }
    final outFile = File(outputDill);
    outFile.parent.createSync(recursive: true);
    outFile.writeAsBytesSync(utf8.encode('dill-compile-${++_seq}'));
    return FrontendCompileResult(
      outputPath: compileErrorCount == 0 ? outputDill : '',
      errorCount: compileErrorCount,
      diagnostics: diagnostics,
      addedSources: addedSources,
      removedSources: const [],
    );
  }

  @override
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) async {
    calls.add('recompile');
    recompileRequests.add((
      entry: entry,
      invalidated: List.unmodifiable(invalidatedFiles),
    ));
    if (compileStarted case final done? when !done.isCompleted) {
      done.complete();
    }
    if (blockNextCompile != null) {
      final gate = blockNextCompile!;
      blockNextCompile = null;
      await gate.future;
    }
    final outFile = File(outputDill);
    outFile.parent.createSync(recursive: true);
    outFile.writeAsBytesSync(utf8.encode('dill-recompile-${++_seq}'));
    return FrontendCompileResult(
      outputPath: recompileErrorCount == 0 ? outputDill : '',
      errorCount: recompileErrorCount,
      diagnostics: diagnostics,
      addedSources: addedSources,
      removedSources: const [],
    );
  }

  @override
  Future<void> accept() async {
    calls.add('accept');
    if (acceptCompleted case final done? when !done.isCompleted) {
      done.complete();
    }
  }

  @override
  Future<void> reject() async {
    calls.add('reject');
    if (rejectCompleted case final done? when !done.isCompleted) {
      done.complete();
    }
  }

  @override
  Future<void> reset() async => calls.add('reset');

  @override
  Future<void> quit() async {
    quitCalled = true;
    calls.add('quit');
    if (throwOnQuit) {
      throw const FrontendSessionException('quit boom');
    }
  }

  @override
  Future<void> close() async {
    closeCalled = true;
    calls.add('close');
  }
}

final class _FakeVmServiceClient implements VmServiceClientHandle {
  late final StreamController<DebugLogEntry> logsController =
      StreamController<DebugLogEntry>.broadcast(
        onListen: () {
          if (!logsSubscribed.isCompleted) logsSubscribed.complete();
        },
      );
  final doneController = StreamController<void>.broadcast();
  final Completer<void> _doneCompleter = Completer<void>();
  final logsSubscribed = Completer<void>();
  final List<String> calls = [];
  final List<({String fsName, String relativePath, List<int> bytes})>
  devFsPuts = [];
  final List<String> reloadedPaths = [];
  final List<String> restartedPaths = [];
  Uri devFsBaseUri = Uri.parse('file:///dartbrew/tmp/dartbrew0001/');
  HotReloadOutcome reloadOutcome = const HotReloadSucceeded();
  String? mainIsolateId = 'isolates/main';
  bool disposed = false;
  bool isViaDdsValue = false;
  VmServiceUri? ddsHandoffUriValue;
  bool throwOnDeleteDevFs = false;
  bool throwOnRequestExit = false;
  Object? createDevFsError;
  bool throwOnPutDevFs = false;
  bool throwOnHotRestart = false;
  Completer<void>? reloadStarted;
  Completer<void>? blockReload;
  void Function()? onRequestExit;
  Completer<void>? reloadCompleted;
  Completer<void>? restartCompleted;
  Completer<void>? exitRequested;

  @override
  Stream<DebugLogEntry> get logs => logsController.stream;

  @override
  Stream<void> get onDone => doneController.stream;

  @override
  Future<void> get done => _doneCompleter.future;

  @override
  bool get isClosed => disposed || _doneCompleter.isCompleted;

  @override
  bool get isViaDds => isViaDdsValue;

  @override
  VmServiceUri? get ddsHandoffUri => ddsHandoffUriValue;

  @override
  Future<String?> findMainIsolateId() async {
    calls.add('findMainIsolateId');
    return mainIsolateId;
  }

  @override
  Future<Uri> createDevFs(String name) async {
    calls.add('createDevFs:$name');
    if (createDevFsError case final error?) {
      throw error;
    }
    return devFsBaseUri;
  }

  @override
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) async {
    calls.add('putDevFsFile:$fsName/$relativePath');
    if (throwOnPutDevFs) {
      throw const DartbrewException(1, 'put failed');
    }
    devFsPuts.add((fsName: fsName, relativePath: relativePath, bytes: bytes));
  }

  @override
  Future<void> deleteDevFs(String name) async {
    calls.add('deleteDevFs:$name');
    if (throwOnDeleteDevFs) {
      throw const DartbrewException(1, 'already exited');
    }
  }

  @override
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) async {
    calls.add('reloadKernel:$isolateId:$kernelPath');
    reloadedPaths.add(kernelPath);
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
    return reloadOutcome;
  }

  @override
  Future<void> hotRestart(String kernelPath) async {
    calls.add('hotRestart:$kernelPath');
    if (throwOnHotRestart) {
      throw const DartbrewException(1, 'restart failed');
    }
    restartedPaths.add(kernelPath);
    if (restartCompleted case final done? when !done.isCompleted) {
      done.complete();
    }
  }

  @override
  Future<void> requestExit() async {
    calls.add('requestExit');
    if (exitRequested case final done? when !done.isCompleted) {
      done.complete();
    }
    onRequestExit?.call();
    if (throwOnRequestExit) {
      throw const DartbrewException(1, 'vm gone');
    }
  }

  void closeRemote() {
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!doneController.isClosed) {
      doneController.add(null);
      unawaited(doneController.close());
    }
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    calls.add('dispose');
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    await logsController.close();
    if (!doneController.isClosed) {
      await doneController.close();
    }
  }
}

final class _FakeWatcher implements ProjectWatcherHandle {
  late final StreamController<FileChangeBatch> changesController =
      StreamController<FileChangeBatch>.broadcast(
        onListen: () {
          if (!subscribed.isCompleted) subscribed.complete();
        },
      );
  final Completer<void> subscribed = Completer<void>();
  bool disposed = false;
  int refreshCalls = 0;

  @override
  Future<void> get ready => Future.value();

  @override
  Stream<FileChangeBatch> get changes => changesController.stream;

  @override
  void refreshRebuildPrefixes() {
    refreshCalls++;
  }

  void emit(FileChangeBatch batch) => changesController.add(batch);

  @override
  Future<void> dispose() async {
    disposed = true;
    await changesController.close();
  }
}

final class _FakeTerminal implements TerminalControllerHandle {
  final actionsController = StreamController<TerminalAction>.broadcast();
  bool disposed = false;

  @override
  Stream<TerminalAction> get actions => actionsController.stream;

  void press(TerminalAction action) => actionsController.add(action);

  @override
  Future<void> dispose() async {
    disposed = true;
    await actionsController.close();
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
  int get pid => 9001;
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
  final dir = testFolder('hot-reload-session-');
  File(p.join(dir.path, 'pubspec.yaml')).writeAsStringSync(pubspec);
  final entry = File(p.join(dir.path, 'bin', 'main.dart'))
    ..createSync(recursive: true)
    ..writeAsStringSync('void main() {}\n');
  return (root: dir.resolveSymbolicLinksSync(), entry: entry.path);
}

final class _Harness {
  final FakeSdk sdk;
  final String project;
  final String entry;
  final _SpySink out = _SpySink();
  final _SpySink err = _SpySink();
  final _FakeVmServiceClient client = _FakeVmServiceClient();
  final _FakeWatcher watcher = _FakeWatcher();
  final _FakeTerminal terminal = _FakeTerminal();
  _FakeFrontendSession? frontend;
  List<String> inspectedSymbols = const [];
  final List<String> inspectedKernelPaths = [];
  VmServiceUri? connectedUri;
  final Completer<void> vmConnected = Completer<void>();

  _Harness({required this.sdk, required this.project, required this.entry});

  HotReloadSession createSession({
    bool isTty = true,
    bool? isErrorTty,
    DebugLogLevel logLevel = DebugLogLevel.all,
    bool showTimestamps = false,
    bool hasSharedLibraries = false,
  }) => HotReloadSession(
    out: out,
    err: err,
    isTty: isTty,
    isErrorTty: isErrorTty,
    logLevel: logLevel,
    showTimestamps: showTimestamps,
    hasSharedLibraries: hasSharedLibraries,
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
        }) async {
          final session = _FakeFrontendSession(outputDill);
          session.addedSources = [Uri.file(entry)];
          frontend = session;
          return session;
        },
    connectVmService: (uri) async {
      connectedUri = uri;
      if (!vmConnected.isCompleted) vmConnected.complete();
      return client;
    },
    inspectKernel:
        (
          NativeSdk sdk, {
          required String kernelPath,
          String? writeNativeSymbols,
          Map<String, String>? environment,
          ProcessStarter start = startProcess,
        }) async {
          inspectedKernelPaths.add(kernelPath);
          if (writeNativeSymbols != null) {
            File(writeNativeSymbols).writeAsStringSync(
              '${jsonEncode({'symbols': inspectedSymbols, 'assets': const <String>[]})}\n',
            );
          }
        },
    createWatcher: (_) => watcher,
    createTerminal: () => terminal,
  );
}

void main() {
  group('resolveDevFsKernelPath', () {
    test(
      'always produces POSIX absolute path regardless of trailing slash',
      () {
        expect(
          resolveDevFsKernelPath(
            Uri.parse('file:///dartbrew/tmp/dartbrewXXXX/'),
            'reload_1.dill',
          ),
          '/dartbrew/tmp/dartbrewXXXX/reload_1.dill',
        );
        expect(
          resolveDevFsKernelPath(
            Uri.parse('file:///dartbrew/tmp/dartbrewXXXX'),
            'restart_2.dill',
          ),
          '/dartbrew/tmp/dartbrewXXXX/restart_2.dill',
        );
      },
    );
  });

  group('HotReloadSession.run', () {
    test(
      'prints startup banner with authenticated URI, streams logs without duplicating stdout, reloads on r, handles rejection and restart, and quits cleanly',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();
        final launcherClosed = Completer<void>();

        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            launcher.record({'event': 'isolate_state', 'state': 'running'});
            launcher.output('console-stdout-once');
            launcher.output('console-stderr-once', stream: 'stderr');
            harness.client.onRequestExit = () {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(
                launcher.close().then((_) => launcherClosed.complete()),
              );
            };
          },
        );
        addTearDown(console.close);

        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession(
          logLevel: DebugLogLevel.warning,
          showTimestamps: true,
        );
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
          vmServicePort: vmPort,
          watch: true,
        );

        await harness.vmConnected.future;
        await harness.client.logsSubscribed.future;
        // Let async DevFS creation complete via an explicit reload round-trip.
        harness.client.logsController.add(
          DebugLogEntry(
            loggerName: 'app',
            message: 'suppressed info',
            level: DebugLogLevel.info.value,
            timestamp: DateTime.utc(2026, 1, 1, 12, 0, 0),
          ),
        );
        harness.client.logsController.add(
          DebugLogEntry(
            loggerName: 'app',
            message: 'visible warning',
            level: DebugLogLevel.warning.value,
            timestamp: DateTime.utc(2026, 1, 1, 12, 0, 1),
          ),
        );

        // 1. Successful reload via 'r'
        harness.frontend!.acceptCompleted = Completer<void>();
        harness.terminal.press(TerminalAction.hotReload);
        await harness.frontend!.acceptCompleted!.future;
        expect(
          harness.client.reloadedPaths.last,
          '/dartbrew/tmp/dartbrew0001/reload_1.dill',
        );
        expect(harness.frontend!.calls, contains('accept'));

        // 2. Rejected reload preserves state and prints guidance
        harness.client.reloadOutcome = const HotReloadRejected(
          'cannot change class hierarchy',
        );
        final sawReject = harness.err.waitFor("Press 'R' to hot restart.");
        harness.terminal.press(TerminalAction.hotReload);
        await sawReject;
        expect(
          harness.err.toString(),
          contains('cannot change class hierarchy'),
        );
        expect(harness.err.toString(), contains("Press 'R' to hot restart."));
        expect(harness.client.restartedPaths, isEmpty);

        // 3. Help and clear screen on TTY
        final sawClear = harness.out.waitFor('\x1B[2J\x1B[H');
        harness.terminal.press(TerminalAction.showHelp);
        harness.terminal.press(TerminalAction.clearScreen);
        await sawClear;

        // 4. Explicit restart via 'R' switches isolate generation; next 'r' queries fresh isolate ID
        harness.client.mainIsolateId = 'isolates/gen2';
        harness.frontend!.calls.clear();
        harness.frontend!.acceptCompleted = Completer<void>();
        harness.terminal.press(TerminalAction.hotRestart);
        await harness.frontend!.acceptCompleted!.future;
        expect(
          harness.client.restartedPaths.last,
          '/dartbrew/tmp/dartbrew0001/restart_3.dill',
        );
        expect(
          harness.frontend!.calls,
          containsAllInOrder(['reset', 'recompile', 'accept']),
        );
        expect(harness.frontend!.calls, isNot(contains('compile')));

        harness.frontend!.acceptCompleted = Completer<void>();
        harness.client.reloadOutcome = const HotReloadSucceeded();
        harness.terminal.press(TerminalAction.hotReload);
        await harness.frontend!.acceptCompleted!.future;
        expect(
          harness.client.calls,
          contains(
            'reloadKernel:isolates/gen2:/dartbrew/tmp/dartbrew0001/reload_4.dill',
          ),
        );

        // 4b. When no isolate is running, 'r' prints restart guidance without recompiling
        harness.client.mainIsolateId = null;
        harness.frontend!.calls.clear();
        final sawNoIsolate = harness.err.waitFor(
          "No running isolate available. Press 'R' to hot restart.",
        );
        harness.terminal.press(TerminalAction.hotReload);
        await sawNoIsolate;
        expect(harness.frontend!.calls, isEmpty);

        // 5. Graceful exit via 'q'
        harness.terminal.press(TerminalAction.quit);
        final exitCode = await runFuture;
        await launcherClosed.future;

        expect(exitCode, 0);
        final outText = harness.out.toString();
        expect(outText, contains('https://127.0.0.1:$vmPort/$_testToken/'));
        expect(outText, contains('VM Service TLS SHA-256:'));
        expect(
          RegExp('console-stdout-once').allMatches(outText).length,
          1,
          reason: 'stdout must not be duplicated via VM Service',
        );
        expect(harness.err.toString(), contains('console-stderr-once'));
        expect(outText, isNot(contains('suppressed info')));
        expect(outText, contains('[app] visible warning'));
        expect(outText, contains('\x1B[2J\x1B[H'));
        expect(harness.watcher.disposed, isTrue);
        expect(harness.terminal.disposed, isTrue);
        expect(harness.client.disposed, isTrue);
        final createdDevFs = harness.client.calls.singleWhere(
          (call) => call.startsWith('createDevFs:dartbrew_'),
        );
        final devFsName = createdDevFs.substring('createDevFs:'.length);
        expect(RegExp(r'^dartbrew_[0-9a-f]{16}$').hasMatch(devFsName), isTrue);
        expect(harness.client.calls, contains('deleteDevFs:$devFsName'));
        expect(harness.frontend!.quitCalled, isTrue);
        expect(harness.frontend!.closeCalled, isTrue);
      },
    );

    test(
      'rejects compile errors and newly introduced @Native symbols without calling reloadKernel or hotRestart',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        )..inspectedSymbols = const ['existing_fn'];
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();

        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            launcher.record({'event': 'isolate_state', 'state': 'running'});
            harness.client.onRequestExit = () {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(launcher.close());
            };
          },
        );
        addTearDown(console.close);

        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession(hasSharedLibraries: true);
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
          vmServicePort: vmPort,
          watch: true,
        );
        await harness.vmConnected.future;

        // First trigger a compile error on reload
        harness.frontend!.recompileErrorCount = 1;
        harness.frontend!.diagnostics = const [
          'lib/a.dart:3: Error: bad syntax',
        ];
        final sawSyntaxError = harness.err.waitFor('bad syntax');
        harness.terminal.press(TerminalAction.hotReload);
        await sawSyntaxError;

        // Trigger a second reload that introduces a new @Native symbol
        harness.frontend!.recompileErrorCount = 0;
        harness.inspectedSymbols = const ['existing_fn', 'brand_new_c_sym'];
        final sawReloadSymbol = harness.err.waitFor('brand_new_c_sym');
        harness.terminal.press(TerminalAction.hotReload);
        await sawReloadSymbol;

        // Trigger a restart with the same missing @Native symbol
        final sawStaticNotice = harness.err.waitFor('static state');
        final sawRestartSymbol = harness.err.waitFor(
          'brand_new_c_sym',
          count: 2,
        );
        harness.terminal.press(TerminalAction.hotRestart);
        await sawStaticNotice;
        await sawRestartSymbol;

        // Now trigger a clean reload so we know the queue has drained
        harness.inspectedSymbols = const ['existing_fn'];
        harness.frontend!.acceptCompleted = Completer<void>();
        harness.terminal.press(TerminalAction.hotReload);
        await harness.frontend!.acceptCompleted!.future;

        harness.terminal.press(TerminalAction.quit);
        expect(await runFuture, 0);

        final errText = harness.err.toString();
        expect(errText, contains('bad syntax'));
        expect(errText, contains('brand_new_c_sym'));
        expect(errText, contains('rebuild'));
        expect(errText, contains('static state'));
        expect(harness.frontend!.calls, contains('reject'));
        expect(
          harness.frontend!.calls.where((c) => c == 'reject'),
          hasLength(3),
        );
        expect(harness.client.reloadedPaths, hasLength(1));
        expect(harness.client.restartedPaths, isEmpty);
      },
    );

    test(
      'auto-restarts on save when isolate is crashed or idle, warns on rebuild-required files, and coalesces pending ops',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();
        late FakeLauncher activeLauncher;

        final console = await FakeConsole.start(
          script: (launcher) async {
            activeLauncher = launcher;
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            launcher.record({'event': 'isolate_state', 'state': 'crashed'});
            launcher.output('state-is-crashed');
            harness.client.onRequestExit = () {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(launcher.close());
            };
          },
        );
        addTearDown(console.close);

        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession();
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
          vmServicePort: vmPort,
          watch: true,
        );
        await harness.vmConnected.future;
        await harness.out.waitFor('state-is-crashed');

        // 1. Rebuild-required file warning
        harness.watcher.emit(
          FileChangeBatch(
            dartFiles: const [],
            rebuildRequiredFiles: const ['pubspec.yaml', 'native/foo.c'],
          ),
        );

        // 2. Dart edit while crashed -> auto hot restart
        harness.client.restartCompleted = Completer<void>();
        harness.watcher.emit(
          FileChangeBatch(
            dartFiles: const ['bin/main.dart'],
            rebuildRequiredFiles: const [],
          ),
        );
        await harness.client.restartCompleted!.future;
        expect(harness.client.restartedPaths, hasLength(1));

        // 3. Dart edit while idle -> auto hot restart
        final sawIdleMarker = harness.out.waitFor('state-is-idle');
        activeLauncher.record({'event': 'isolate_state', 'state': 'idle'});
        activeLauncher.output('state-is-idle');
        await activeLauncher.socket.flush();
        await sawIdleMarker;
        harness.client.restartCompleted = Completer<void>();
        harness.watcher.emit(
          FileChangeBatch(
            dartFiles: const ['bin/main.dart'],
            rebuildRequiredFiles: const [],
          ),
        );
        await harness.client.restartCompleted!.future;
        expect(harness.client.restartedPaths, hasLength(2));

        // 4. Coalescing: block first reload, queue reload + reload + restart -> only 1 pending (upgraded to restart)
        final gate = Completer<void>();
        final started = Completer<void>();
        harness.frontend!.blockNextCompile = gate;
        harness.frontend!.compileStarted = started;
        harness.client.reloadCompleted = Completer<void>();
        harness.client.restartCompleted = Completer<void>();

        harness.terminal.press(TerminalAction.hotReload);
        await started.future;
        harness.terminal.press(TerminalAction.hotReload);
        harness.terminal.press(TerminalAction.hotReload);
        harness.terminal.press(TerminalAction.hotRestart);
        gate.complete();

        await harness.client.reloadCompleted!.future;
        await harness.client.restartCompleted!.future;

        // Wait for clean quit
        harness.terminal.press(TerminalAction.quit);
        expect(await runFuture, 0);

        expect(harness.err.toString(), contains('pubspec.yaml'));
        expect(harness.err.toString(), contains('native/foo.c'));
        expect(harness.client.reloadedPaths, hasLength(1));
        expect(harness.client.restartedPaths, hasLength(3));
      },
    );

    test(
      'second SIGINT force-quits with 130 and cleans up unconditionally',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();

        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            // Intentionally never respond to requestExit
          },
        );
        addTearDown(console.close);

        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession();
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
          vmServicePort: vmPort,
          watch: true,
        );
        await harness.vmConnected.future;

        harness.terminal.press(TerminalAction.quit);
        harness.terminal.press(TerminalAction.forceQuit);

        expect(await runFuture, 130);
        expect(harness.watcher.disposed, isTrue);
        expect(harness.terminal.disposed, isTrue);
        expect(harness.client.disposed, isTrue);
        expect(harness.frontend!.quitCalled, isTrue);
      },
    );
  });

  group('HotReloadSession.attach', () {
    test(
      'runs baseline compile and accept when entry is provided, reloads, and cleans up on error',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final uri = VmServiceUri.parse(
          'http://198.51.100.42:8181/$_testToken/',
        );

        final session = harness.createSession();
        final attachFuture = session.attach(
          uri: uri,
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
          watch: true,
        );

        await harness.vmConnected.future;
        harness.client.reloadCompleted = Completer<void>();
        harness.terminal.press(TerminalAction.hotReload);
        await harness.client.reloadCompleted!.future;

        expect(
          harness.frontend!.calls.take(2).toList(),
          ['compile', 'accept'],
          reason: 'attach must establish a baseline before incremental reload',
        );
        expect(
          harness.client.calls.any(
            (call) =>
                RegExp(r'^createDevFs:dartbrew_[0-9a-f]{16}$').hasMatch(call),
          ),
          isTrue,
        );
        expect(harness.connectedUri!.httpUri, uri.httpUri);

        harness.terminal.press(TerminalAction.quit);
        expect(await attachFuture, 0);
        expect(harness.watcher.disposed, isTrue);
        expect(harness.terminal.disposed, isTrue);
        expect(harness.client.disposed, isTrue);
        expect(harness.frontend!.quitCalled, isTrue);
        expect(harness.frontend!.closeCalled, isTrue);
      },
    );

    test(
      'disposes terminal and client unconditionally when baseline compile fails',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');

        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
          isTty: true,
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
              }) async {
                final fake = _FakeFrontendSession(outputDill)
                  ..compileErrorCount = 1
                  ..diagnostics = const ['baseline compile boom'];
                harness.frontend = fake;
                return fake;
              },
          connectVmService: (_) async => harness.client,
          createWatcher: (_) => harness.watcher,
          createTerminal: () => harness.terminal,
        );

        final code = await session.attach(
          uri: uri,
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
          watch: true,
        );
        expect(code, 1);
        expect(harness.err.toString(), contains('baseline compile boom'));
        expect(harness.err.toString(), contains('Baseline compilation failed'));
        expect(harness.terminal.disposed, isTrue);
        expect(harness.client.disposed, isTrue);
        expect(harness.frontend!.closeCalled, isTrue);
      },
    );

    test(
      'double q force-quits with exit 130 even if requestExit hangs',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
        final session = harness.createSession();
        final attachFuture = session.attach(
          uri: uri,
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
        );
        await harness.vmConnected.future;
        harness.terminal.press(TerminalAction.quit);
        harness.terminal.press(TerminalAction.quit);
        expect(await attachFuture, 130);
        expect(harness.client.disposed, isTrue);
      },
    );

    test(
      'disconnect during baseline compile exits cleanly without StateError',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final gate = Completer<void>();
        final started = Completer<void>();
        final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
          isTty: true,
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
              }) async {
                final fake = _FakeFrontendSession(outputDill)
                  ..compileStarted = started
                  ..blockNextCompile = gate;
                harness.frontend = fake;
                return fake;
              },
          connectVmService: (_) async => harness.client,
          inspectKernel:
              (
                NativeSdk _, {
                required String kernelPath,
                String? writeNativeSymbols,
                Map<String, String>? environment,
                ProcessStarter start = startProcess,
              }) async {},
          createWatcher: (_) => harness.watcher,
          createTerminal: () => harness.terminal,
        );

        final attachFuture = session.attach(
          uri: uri,
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
        );
        await started.future;
        harness.client.closeRemote();
        gate.complete();
        expect(await attachFuture, 0);
      },
    );

    test('rejects frontend delta when inspectKernel, putDevFsFile, or '
        'hotRestart throws', () async {
      for (final failureMode in ['inspect', 'put', 'restart']) {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        var inspectCalls = 0;
        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
          isTty: true,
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
              }) async {
                final fake = _FakeFrontendSession(outputDill)
                  ..addedSources = [Uri.file(project.entry)];
                harness.frontend = fake;
                return fake;
              },
          connectVmService: (_) async {
            if (!harness.vmConnected.isCompleted) {
              harness.vmConnected.complete();
            }
            return harness.client;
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
                if (failureMode == 'inspect' && inspectCalls >= 2) {
                  throw const DartbrewException(1, 'inspect boom');
                }
                if (writeNativeSymbols != null) {
                  File(
                    writeNativeSymbols,
                  ).writeAsStringSync('{"symbols":[],"assets":[]}\n');
                }
              },
          createWatcher: (_) => harness.watcher,
          createTerminal: () => harness.terminal,
        );
        if (failureMode == 'put') harness.client.throwOnPutDevFs = true;
        if (failureMode == 'restart') harness.client.throwOnHotRestart = true;

        final attachFuture = session.attach(
          uri: VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/'),
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
        );
        await harness.vmConnected.future;
        final waitForError = harness.err.waitFor('Hot reload error:');
        harness.terminal.press(
          failureMode == 'restart'
              ? TerminalAction.hotRestart
              : TerminalAction.hotReload,
        );
        await waitForError;
        expect(
          harness.frontend!.calls,
          contains('reject'),
          reason: failureMode,
        );

        harness.terminal.press(TerminalAction.quit);
        expect(await attachFuture, 0);
      }
    });

    test('retains rejected edits and preserves per-URI edits made during an '
        'in-flight reload', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final fileA = p.normalize(p.join(project.root, 'lib', 'a.dart'));
      final fileB = p.normalize(p.join(project.root, 'lib', 'b.dart'));
      final session = harness.createSession();

      final attachFuture = session.attach(
        uri: VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/'),
        entry: project.entry,
        projectRoot: project.root,
        sdkPath: sdk.root.path,
        watch: true,
      );
      await harness.vmConnected.future;
      await harness.watcher.subscribed.future;

      // 1. Edit a.dart -> rejected -> edit b.dart -> recompile still includes a.dart.
      harness.client.reloadOutcome = const HotReloadRejected('enum change');
      harness.client.reloadCompleted = Completer<void>();
      harness.watcher.emit(
        FileChangeBatch(
          dartFiles: const ['lib/a.dart'],
          rebuildRequiredFiles: const [],
        ),
      );
      await harness.client.reloadCompleted!.future;
      await harness.err.waitFor('Hot reload rejected: enum change');

      harness.client.reloadOutcome = const HotReloadSucceeded();
      harness.client.reloadStarted = Completer<void>();
      harness.client.blockReload = Completer<void>();
      final gate = harness.client.blockReload!;
      harness.client.reloadCompleted = Completer<void>();
      harness.watcher.emit(
        FileChangeBatch(
          dartFiles: const ['lib/b.dart'],
          rebuildRequiredFiles: const [],
        ),
      );
      await harness.client.reloadStarted!.future;
      expect(
        harness.frontend!.recompileRequests.last.invalidated,
        containsAll([Uri.file(fileA), Uri.file(fileB)]),
      );

      // 2. Edit a.dart again while reload 2 is in flight -> reload 3 must still include a.dart.
      harness.watcher.emit(
        FileChangeBatch(
          dartFiles: const ['lib/a.dart'],
          rebuildRequiredFiles: const [],
        ),
      );
      gate.complete();
      await harness.client.reloadCompleted!.future;
      await harness.out.waitFor('Reloaded.');

      // Wait for queued reload 3 triggered by the mid-flight edit to a.dart.
      await harness.out.waitFor('Reloaded.', count: 2);
      expect(
        harness.frontend!.recompileRequests.last.invalidated,
        contains(Uri.file(fileA)),
      );
      expect(
        harness.frontend!.recompileRequests.last.invalidated,
        isNot(contains(Uri.file(fileB))),
      );

      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture, 0);
    });

    test(
      'createDevFs failure disposes client and blocks further r/R',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        harness.client.createDevFsError = const DartbrewException(
          1,
          'devfs boom',
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();
        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            await launcher.close();
          },
        );
        addTearDown(console.close);
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );
        final session = harness.createSession();
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
          vmServicePort: vmPort,
        );
        await harness.err.waitFor('VM Service setup failed');
        expect(harness.client.disposed, isTrue);
        harness.terminal.press(TerminalAction.hotReload);
        harness.terminal.press(TerminalAction.hotRestart);
        await harness.err.waitFor(
          'Hot reload is unavailable: VM Service setup failed.',
        );
        await harness.err.waitFor(
          'Hot restart is unavailable: VM Service setup failed.',
        );
        await runFuture;
      },
    );

    test(
      'suppresses benign Service connection disposed error on clean exit and '
      'reports it on non-zero exit',
      () async {
        for (final exitCode in [0, 2]) {
          final sdk = ctrBuildSdk();
          final project = _createProject();
          final harness = _Harness(
            sdk: sdk,
            project: project.root,
            entry: project.entry,
          );
          final setupGate = Completer<void>();
          final vmPort = await freeTcpPort();
          final hostPort = await freeTcpPort();
          final console = await FakeConsole.start(
            script: (launcher) async {
              launcher.begin();
              launcher.vmService(vmPort, _testToken);
              launcher.cleanup('pass');
              launcher.terminal(
                exitCode == 0 ? 'pass' : 'fail',
                exitCode: exitCode,
              );
              await launcher.close();
            },
          );
          addTearDown(console.close);
          final runner = DeviceRunner(
            environment: sdk.environment,
            start: startBuildStub,
            transport: () => _loopbackClient(port: console.port),
            listenAddress: InternetAddress.loopbackIPv4,
            deadlines: _deadlines,
            settle: const Duration(milliseconds: 50),
          );
          final settings = DeviceRunSettings(
            mode: BuildMode.jit,
            device: DeviceChoice.tryParse('127.0.0.1')!,
            wait: const Duration(seconds: 2),
            timeout: null,
            hostPort: hostPort,
            project: project.root,
            offline: true,
            sdkPath: sdk.root.path,
          );
          final session = HotReloadSession(
            out: harness.out,
            err: harness.err,
            isTty: true,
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
                }) async => _FakeFrontendSession(outputDill),
            connectVmService: (_) async {
              await setupGate.future;
              throw const DartbrewException(
                1,
                '(-32000) Service connection disposed',
              );
            },
            inspectKernel:
                (
                  NativeSdk _, {
                  required String kernelPath,
                  String? writeNativeSymbols,
                  Map<String, String>? environment,
                  ProcessStarter start = startProcess,
                }) async {},
            createTerminal: () => harness.terminal,
          );

          final runFuture = session.run(
            runner: runner,
            settings: settings,
            entry: project.entry,
            vmServicePort: vmPort,
          );
          setupGate.complete();
          expect(await runFuture, exitCode);
          if (exitCode == 0) {
            expect(
              harness.err.toString(),
              isNot(contains('Service connection disposed')),
            );
          } else {
            expect(
              harness.err.toString(),
              contains('Service connection disposed'),
            );
          }
        }
      },
    );

    test('applies isTty and isErrorTty sanitization independently', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final vmPort = await freeTcpPort();
      final hostPort = await freeTcpPort();
      final console = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.vmService(vmPort, _testToken);
          launcher.output('\x1B[32mgreen-out\x1B[0m');
          launcher.output('\x1B[31mred-err\x1B[0m', stream: 'stderr');
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          await launcher.close();
        },
      );
      addTearDown(console.close);
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 50),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );
      final session = harness.createSession(isTty: true, isErrorTty: false);
      final code = await session.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
        vmServicePort: vmPort,
      );
      expect(code, 0);
      expect(harness.out.toString(), contains('green-out'));
      expect(harness.out.toString(), isNot(contains('\x1B[32m')));
      expect(harness.err.toString(), contains('\x1B[31mred-err\x1B[0m'));
    });

    test(
      'unrelated run failure is not masked when quit was not pressed',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final hostPort = await freeTcpPort();
        final console = await FakeConsole.start(
          script: (launcher) async {
            await launcher.close();
          },
        );
        addTearDown(console.close);
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );
        final session = harness.createSession();
        final code = await session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
        );
        expect(code, isNot(0));
      },
    );
  });

  group('HotReloadSession DevTools hotkey', () {
    test('reports connecting when d pressed before VM Service URI, '
        'updates key legend, starts once, and does not dispose borrowed '
        'DevToolsSession', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final spawned = <_FakeDevToolsProcess>[];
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
              spawned.add(proc);
              return proc;
            },
      );
      addTearDown(devTools.dispose);

      final connectGate = Completer<void>();
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: false,
        devTools: devTools,
        connectVmService: (_) async {
          await connectGate.future;
          return harness.client;
        },
        createTerminal: () => harness.terminal,
      );

      final attachFuture = session.attach(uri: uri, sdkPath: sdk.root.path);
      // Verify help legend contains 'd devtools'.
      final sawHelp = harness.out.waitFor(
        'Hot reload keys: r reload | R restart | d devtools | q quit | c clear | h help',
      );
      harness.terminal.press(TerminalAction.showHelp);
      await sawHelp;

      // Press d repeatedly: spawns exactly once and reports already running.
      final sawStarted = harness.out.waitFor('DevTools started');
      harness.terminal.press(TerminalAction.openDevTools);
      await sawStarted;
      final sawRunning = harness.out.waitFor('DevTools is already running');
      harness.terminal.press(TerminalAction.openDevTools);
      await sawRunning;
      expect(spawned, hasLength(1));
      expect(spawned.single.args, [
        'devtools',
        'http://127.0.0.1:8181/$_testToken/',
      ]);

      connectGate.complete();
      await harness.client.logsSubscribed.future;
      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture, 0);
      // Borrowed DevToolsSession stays alive after HotReloadSession disposes.
      expect(devTools.isRunning, isTrue);
    });

    test(
      'reports connecting before VM Service URI arrives during run',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final hostPort = await freeTcpPort();
        final releaseConsole = Completer<void>();
        final console = await FakeConsole.start(
          script: (launcher) async {
            await releaseConsole.future;
            await launcher.close();
          },
        );
        addTearDown(console.close);
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 50),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession();
        final runFuture = session.run(
          runner: runner,
          settings: settings,
          entry: project.entry,
        );
        final sawConnecting = harness.out.waitFor('still connecting');
        harness.terminal.press(TerminalAction.openDevTools);
        await sawConnecting;
        releaseConsole.complete();
        harness.terminal.press(TerminalAction.quit);
        await runFuture;
      },
    );

    test('reports SDK unavailable when log-only attach has no sdkPath and '
        'never leaks token when DevTools launch fails', () async {
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final harness = _Harness(
        sdk: ctrBuildSdk(),
        project: _createProject().root,
        entry: _createProject().entry,
      );
      final sessionNoSdk = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: false,
        connectVmService: (_) async => harness.client,
        createTerminal: () => harness.terminal,
      );
      final noSdkFuture = sessionNoSdk.attach(uri: uri);
      await harness.client.logsSubscribed.future;
      final sawNoSdk = harness.err.waitFor('DevTools is unavailable');
      harness.terminal.press(TerminalAction.openDevTools);
      await sawNoSdk;
      harness.terminal.press(TerminalAction.quit);
      expect(await noSdkFuture, 0);

      final sdk = fakeSdk(tools: {'dart': 0});
      final failHarness = _Harness(
        sdk: sdk,
        project: _createProject().root,
        entry: _createProject().entry,
      );
      final failDevTools = DevToolsSession(
        start:
            (
              exe,
              args, {
              workingDirectory,
              environment,
              mode = ProcessStartMode.normal,
            }) async => throw ProcessException(
              exe,
              args,
              'boom http://127.0.0.1:8181/$_testToken/',
              2,
            ),
      );
      addTearDown(failDevTools.dispose);
      final failSession = HotReloadSession(
        out: failHarness.out,
        err: failHarness.err,
        isTty: false,
        devTools: failDevTools,
        connectVmService: (_) async => failHarness.client,
        createTerminal: () => failHarness.terminal,
      );
      final failFuture = failSession.attach(uri: uri, sdkPath: sdk.root.path);
      await failHarness.client.logsSubscribed.future;
      final sawFail = failHarness.err.waitFor('Failed to start DevTools');
      failHarness.terminal.press(TerminalAction.openDevTools);
      await sawFail;
      expect(failHarness.err.toString(), isNot(contains(_testToken)));
      failHarness.terminal.press(TerminalAction.quit);
      expect(await failFuture, 0);
    });

    test(
      'disposes owned DevToolsSession when HotReloadSession exits',
      () async {
        final sdk = ctrBuildSdk();
        final harness = _Harness(
          sdk: sdk,
          project: _createProject().root,
          entry: _createProject().entry,
        );
        final spawned = <_FakeDevToolsProcess>[];
        final devToolsStarted = Completer<void>();
        final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
          isTty: false,
          connectVmService: (_) async => harness.client,
          createTerminal: () => harness.terminal,
        );
        final attachFuture = session.attach(
          uri: uri,
          sdkPath: sdk.root.path,
          start:
              (
                exe,
                args, {
                workingDirectory,
                environment,
                mode = ProcessStartMode.normal,
              }) async {
                final proc = _FakeDevToolsProcess(args);
                spawned.add(proc);
                if (!devToolsStarted.isCompleted) devToolsStarted.complete();
                return proc;
              },
        );
        await harness.client.logsSubscribed.future;
        harness.terminal.press(TerminalAction.openDevTools);
        await devToolsStarted.future;
        harness.terminal.press(TerminalAction.quit);
        expect(await attachFuture, 0);
        expect(spawned, hasLength(1));
        expect(spawned.single.signals, [ProcessSignal.sigterm]);
      },
    );
  });

  group('HotReloadSession.runSupervised', () {
    test(
      'waits for verified returnConfirmed before returning RebuildRequested '
      'and aborts with SessionExited when returnConfirmed is false',
      () async {
        for (final confirmReturn in [true, false]) {
          final sdk = ctrBuildSdk();
          final project = _createProject();
          final harness = _Harness(
            sdk: sdk,
            project: project.root,
            entry: project.entry,
          );
          final vmPort = await freeTcpPort();
          final hostPort = await freeTcpPort();
          final returnGate = Completer<void>();

          final console = await FakeConsole.start(
            script: (launcher) async {
              launcher.begin();
              launcher.vmService(vmPort, _testToken);
              launcher.record({'event': 'isolate_state', 'state': 'running'});
              launcher.output('supervised-ready');
              harness.client.onRequestExit = () {
                launcher.cleanup('pass');
                launcher.terminal('pass', exitCode: 0);
                unawaited(launcher.close());
              };
            },
          );
          addTearDown(console.close);

          final baseTransport = _loopbackClient(port: console.port);
          final link = _TestReturningTransport(
            baseTransport,
            onWait: () async {
              await returnGate.future;
              if (!confirmReturn) {
                throw const DartbrewException(
                  1,
                  'Console did not confirm return.',
                );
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

          final session = HotReloadSession(
            out: harness.out,
            err: harness.err,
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
                }) async => _FakeFrontendSession(outputDill),
            connectVmService: (_) async => harness.client,
            inspectKernel:
                (
                  NativeSdk _, {
                  required String kernelPath,
                  String? writeNativeSymbols,
                  Map<String, String>? environment,
                  ProcessStarter start = startProcess,
                }) async {},
            watcher: harness.watcher,
            terminal: harness.terminal,
          );

          final future = session.runSupervised(
            runner: runner,
            settings: settings,
            entry: project.entry,
            watch: true,
            autoRebuild: true,
          );
          var finishedEarly = false;
          unawaited(future.then((_) => finishedEarly = true));

          await harness.out.waitFor('supervised-ready');
          harness.client.exitRequested = Completer<void>();
          harness.watcher.emit(
            FileChangeBatch(
              dartFiles: const [],
              rebuildRequiredFiles: const ['assets/data.bin'],
            ),
          );
          await harness.client.exitRequested!.future;
          expect(
            finishedEarly,
            isFalse,
            reason: 'must wait for return confirmation before returning',
          );

          returnGate.complete();
          final outcome = await future;
          if (confirmReturn) {
            expect(outcome, isA<RebuildRequested>());
            expect((outcome as RebuildRequested).files, ['assets/data.bin']);
          } else {
            expect(outcome, isA<SessionExited>());
            expect((outcome as SessionExited).exitCode, isNot(0));
            expect(
              harness.err.toString(),
              contains('Console did not confirm return.'),
            );
          }
          // Borrowed handles are not disposed by HotReloadSession.
          expect(harness.watcher.disposed, isFalse);
          expect(harness.terminal.disposed, isFalse);
          await harness.watcher.dispose();
          await harness.terminal.dispose();
        }
      },
    );

    test(
      'autoRebuild false keeps rebuild-required notice without exiting',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();
        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            launcher.record({'event': 'isolate_state', 'state': 'running'});
            launcher.output('non-link-ready');
            harness.client.onRequestExit = () {
              launcher.cleanup('pass');
              launcher.terminal('pass', exitCode: 0);
              unawaited(launcher.close());
            };
          },
        );
        addTearDown(console.close);
        final runner = DeviceRunner(
          environment: sdk.environment,
          start: startBuildStub,
          transport: () => _loopbackClient(port: console.port),
          listenAddress: InternetAddress.loopbackIPv4,
          deadlines: _deadlines,
          settle: const Duration(milliseconds: 20),
        );
        final settings = DeviceRunSettings(
          mode: BuildMode.jit,
          device: DeviceChoice.tryParse('127.0.0.1')!,
          wait: const Duration(seconds: 2),
          timeout: null,
          hostPort: hostPort,
          project: project.root,
          offline: true,
          sdkPath: sdk.root.path,
        );

        final session = harness.createSession();
        final future = session.runSupervised(
          runner: runner,
          settings: settings,
          entry: project.entry,
          watch: true,
          autoRebuild: false,
        );
        await harness.out.waitFor('non-link-ready');
        harness.watcher.emit(
          FileChangeBatch(
            dartFiles: const [],
            rebuildRequiredFiles: const ['assets/foo.png'],
          ),
        );
        await harness.err.waitFor('Rebuild required after changes to:');
        expect(harness.client.calls, isNot(contains('requestExit')));

        harness.terminal.press(TerminalAction.quit);
        final outcome = await future;
        expect(outcome, isA<SessionExited>());
        expect((outcome as SessionExited).exitCode, 0);
      },
    );

    test('autoRebuild with pre-VM-Service quit after upload fails loudly when '
        'returnConfirmed is false', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final hostPort = await freeTcpPort();
      final uploadDone = Completer<void>();
      final returnGate = Completer<void>();

      final console = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.output('before-vm-service');
          await returnGate.future;
          launcher.cleanup('pass');
          launcher.terminal('pass', exitCode: 0);
          await launcher.close();
        },
      );
      addTearDown(console.close);

      final baseTransport = _loopbackClient(port: console.port);
      final link = _TestReturningTransport(
        baseTransport,
        onUploadDone: () {
          if (!uploadDone.isCompleted) uploadDone.complete();
        },
        onWait: () async {
          await returnGate.future;
          throw const DartbrewException(
            1,
            'Console did not confirm return after quit.',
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

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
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
            }) async => _FakeFrontendSession(outputDill),
        connectVmService: (_) async => harness.client,
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        watcher: harness.watcher,
        terminal: harness.terminal,
      );

      final future = session.runSupervised(
        runner: runner,
        settings: settings,
        entry: project.entry,
        watch: true,
        autoRebuild: true,
      );
      await uploadDone.future;
      await harness.out.waitFor('before-vm-service');
      harness.terminal.press(TerminalAction.quit);
      returnGate.complete();
      final outcome = await future;
      expect(outcome, isA<SessionExited>());
      expect((outcome as SessionExited).exitCode, isNot(0));
      expect(
        harness.err.toString(),
        contains('Console did not confirm return after quit.'),
      );
      await harness.watcher.dispose();
      await harness.terminal.dispose();
    });

    test(
      'autoRebuild prints actionable message when VM Service setup failed on '
      'rebuild-required edit',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final vmPort = await freeTcpPort();
        final hostPort = await freeTcpPort();
        final releaseConsole = Completer<void>();

        final console = await FakeConsole.start(
          script: (launcher) async {
            launcher.begin();
            launcher.vmService(vmPort, _testToken);
            launcher.record({'event': 'isolate_state', 'state': 'running'});
            launcher.output('vm-fail-ready');
            await releaseConsole.future;
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            await launcher.close();
          },
        );
        addTearDown(console.close);

        final baseTransport = _loopbackClient(port: console.port);
        final link = _TestReturningTransport(
          baseTransport,
          onWait: () async {},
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

        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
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
              }) async => _FakeFrontendSession(outputDill),
          connectVmService: (_) async {
            throw const DartbrewException(1, 'cannot connect to VM Service');
          },
          inspectKernel:
              (
                NativeSdk _, {
                required String kernelPath,
                String? writeNativeSymbols,
                Map<String, String>? environment,
                ProcessStarter start = startProcess,
              }) async {},
          watcher: harness.watcher,
          terminal: harness.terminal,
        );

        final future = session.runSupervised(
          runner: runner,
          settings: settings,
          entry: project.entry,
          watch: true,
          autoRebuild: true,
        );
        await harness.err.waitFor('VM Service setup failed');
        harness.watcher.emit(
          FileChangeBatch(
            dartFiles: const [],
            rebuildRequiredFiles: const ['assets/icon.bin'],
          ),
        );
        await harness.err.waitFor('Auto-rebuild is unavailable');
        expect(harness.err.toString(), contains('assets/icon.bin'));
        releaseConsole.complete();
        await future;
        await harness.watcher.dispose();
        await harness.terminal.dispose();
      },
    );

    test('borrowed DevToolsSession keeps streaming stdout/stderr after cycle 1 '
        'HotReloadSession disposes', () async {
      final sdk = ctrBuildSdk();
      final harness = _Harness(
        sdk: sdk,
        project: _createProject().root,
        entry: _createProject().entry,
      );
      final spawned = <_FakeDevToolsProcess>[];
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
              spawned.add(proc);
              return proc;
            },
      );
      addTearDown(devTools.dispose);

      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final session1 = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: false,
        devTools: devTools,
        connectVmService: (_) async => harness.client,
        createTerminal: () => harness.terminal,
      );
      final attachFuture = session1.attach(uri: uri, sdkPath: sdk.root.path);
      await harness.client.logsSubscribed.future;
      final sawStarted = harness.out.waitFor('DevTools started');
      harness.terminal.press(TerminalAction.openDevTools);
      await sawStarted;
      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture, 0);

      final sawAfterDispose = harness.out.waitFor('devtools-after-cycle-1');
      final sawErrAfterDispose = harness.err.waitFor('devtools-err-after-1');
      spawned.single._stdout.add(utf8.encode('devtools-after-cycle-1\n'));
      spawned.single._stderr.add(utf8.encode('devtools-err-after-1\n'));
      await Future.wait([
        sawAfterDispose,
        sawErrAfterDispose,
      ]).timeout(const Duration(seconds: 2));
    });
  });

  group('DDS handoff and reconnect', () {
    test('run reconnects across DDS handoff for logs, reload via DDS, restart '
        'after DDS closes, and clean quit', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final vmPort = await freeTcpPort();
      final hostPort = await freeTcpPort();
      final launcherClosed = Completer<void>();
      final ddsUri = VmServiceUri.parse('http://127.0.0.1:9200/ddsTok/');
      final c1 = harness.client..ddsHandoffUriValue = ddsUri;
      final c2 = _FakeVmServiceClient()..isViaDdsValue = true;
      final c3 = _FakeVmServiceClient();
      final clients = [c1, c2, c3];
      var connectIndex = 0;
      final c2Connected = Completer<void>();
      final c3Connected = Completer<void>();

      final console = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.vmService(vmPort, _testToken);
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          c3.onRequestExit = () {
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close().then((_) => launcherClosed.complete()));
          };
        },
      );
      addTearDown(console.close);

      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 50),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration.zero],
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
            }) async {
              final fake = _FakeFrontendSession(outputDill);
              harness.frontend = fake;
              return fake;
            },
        connectVmService: (_) async {
          final idx = connectIndex++;
          final selected = clients[idx];
          if (idx == 0 && !harness.vmConnected.isCompleted) {
            harness.vmConnected.complete();
          } else if (idx == 1 && !c2Connected.isCompleted) {
            c2Connected.complete();
          } else if (idx == 2 && !c3Connected.isCompleted) {
            c3Connected.complete();
          }
          return selected;
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final runFuture = session.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
        vmServicePort: vmPort,
      );
      await harness.vmConnected.future;
      await c1.logsSubscribed.future;

      // Simulate DDS taking control and closing the direct VM Service client.
      c1.closeRemote();
      await c2Connected.future.timeout(const Duration(seconds: 2));
      await c2.logsSubscribed.future.timeout(const Duration(seconds: 2));
      c2.logsController.add(
        const DebugLogEntry(
          loggerName: 'app',
          message: 'via-dds-log',
          level: 800,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(harness.out.toString(), contains('via-dds-log'));

      final reloaded = c2.reloadCompleted = Completer<void>();
      harness.terminal.press(TerminalAction.hotReload);
      await reloaded.future.timeout(const Duration(seconds: 2));
      expect(c2.reloadedPaths, hasLength(1));

      // Simulate DDS exiting; session reconnects back to direct VM Service.
      c2.closeRemote();
      await c3Connected.future.timeout(const Duration(seconds: 2));
      final restarted = c3.restartCompleted = Completer<void>();
      harness.terminal.press(TerminalAction.hotRestart);
      await restarted.future.timeout(const Duration(seconds: 2));
      expect(c3.restartedPaths, hasLength(1));

      harness.terminal.press(TerminalAction.quit);
      expect(await runFuture.timeout(const Duration(seconds: 5)), 0);
      await launcherClosed.future.timeout(const Duration(seconds: 2));
      expect(c1.disposed, isTrue);
      expect(c2.disposed, isTrue);
      expect(c3.disposed, isTrue);
      expect(c3.calls, contains('requestExit'));
    });

    test('run quit reconnects when client is closed, and double q force-quits '
        'with exit 130', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final vmPort = await freeTcpPort();
      final hostPort = await freeTcpPort();
      final launcherClosed = Completer<void>();
      final c1 = harness.client;
      final c2 = _FakeVmServiceClient();
      final reconnectGate = Completer<void>();
      var connectIndex = 0;
      final exitDone = c2.exitRequested = Completer<void>();
      var c2DisposedAtExit = false;

      final console = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.vmService(vmPort, _testToken);
          launcher.record({'event': 'isolate_state', 'state': 'running'});
          c2.onRequestExit = () {
            c2DisposedAtExit = c2.disposed;
            launcher.cleanup('pass');
            launcher.terminal('pass', exitCode: 0);
            unawaited(launcher.close().then((_) => launcherClosed.complete()));
          };
        },
      );
      addTearDown(console.close);

      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 50),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration(seconds: 5)],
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
            }) async {
              final fake = _FakeFrontendSession(outputDill);
              harness.frontend = fake;
              return fake;
            },
        connectVmService: (_) async {
          final idx = connectIndex++;
          if (idx == 0) {
            if (!harness.vmConnected.isCompleted) {
              harness.vmConnected.complete();
            }
            return c1;
          }
          if (idx > 1) {
            fail('Unexpected extra reconnect attempt: $idx');
          }
          await reconnectGate.future;
          return c2;
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final runFuture = session.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
        vmServicePort: vmPort,
      );
      await harness.vmConnected.future;
      await c1.logsSubscribed.future;

      c1.closeRemote();
      await c1.done.timeout(const Duration(seconds: 2));
      harness.terminal.press(TerminalAction.quit);
      reconnectGate.complete();
      await exitDone.future.timeout(const Duration(seconds: 2));
      expect(await runFuture.timeout(const Duration(seconds: 5)), 0);
      await launcherClosed.future.timeout(const Duration(seconds: 2));
      expect(connectIndex, 2);
      expect(c2DisposedAtExit, isFalse);
      expect(c2.calls, contains('requestExit'));

      // Now verify double-q while reconnecting force-quits with exit 130.
      final harness2 = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final vmPort2 = await freeTcpPort();
      final hostPort2 = await freeTcpPort();
      final console2 = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.vmService(vmPort2, _testToken);
          launcher.record({'event': 'isolate_state', 'state': 'running'});
        },
      );
      addTearDown(console2.close);
      final runner2 = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console2.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 50),
      );
      final settings2 = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort2,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );
      final stuckGate = Completer<void>();
      var idx2 = 0;
      final session2 = HotReloadSession(
        out: harness2.out,
        err: harness2.err,
        isTty: true,
        reconnectBackoff: const [Duration(seconds: 5)],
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
            }) async => _FakeFrontendSession(outputDill),
        connectVmService: (_) async {
          if (idx2++ == 0) {
            if (!harness2.vmConnected.isCompleted) {
              harness2.vmConnected.complete();
            }
            return harness2.client;
          }
          await stuckGate.future;
          return _FakeVmServiceClient();
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => harness2.watcher,
        createTerminal: () => harness2.terminal,
      );
      final runFuture2 = session2.run(
        runner: runner2,
        settings: settings2,
        entry: project.entry,
        vmServicePort: vmPort2,
      );
      await harness2.vmConnected.future;
      harness2.client.closeRemote();
      harness2.terminal.press(TerminalAction.quit);
      harness2.terminal.press(TerminalAction.quit);
      expect(await runFuture2.timeout(const Duration(seconds: 5)), 130);
    });

    test('attach survives DDS handoff and DDS close, then exits 0 on direct '
        'close without handoff', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final c1 = harness.client
        ..ddsHandoffUriValue = VmServiceUri.parse(
          'http://127.0.0.1:9200/ddsTok/',
        );
      final c2 = _FakeVmServiceClient()..isViaDdsValue = true;
      final c3 = _FakeVmServiceClient();
      final clients = [c1, c2, c3];
      var idx = 0;
      final c2Connected = Completer<void>();
      final c3Connected = Completer<void>();

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration.zero],
        connectVmService: (_) async {
          final cur = idx++;
          if (cur == 0 && !harness.vmConnected.isCompleted) {
            harness.vmConnected.complete();
          } else if (cur == 1 && !c2Connected.isCompleted) {
            c2Connected.complete();
          } else if (cur == 2 && !c3Connected.isCompleted) {
            c3Connected.complete();
          }
          return clients[cur];
        },
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final attachFuture = session.attach(uri: uri);
      await harness.vmConnected.future;
      await c1.logsSubscribed.future;

      c1.closeRemote();
      await c2Connected.future.timeout(const Duration(seconds: 2));
      await c2.logsSubscribed.future.timeout(const Duration(seconds: 2));
      c2.logsController.add(
        const DebugLogEntry(
          loggerName: 'app',
          message: 'attach-via-dds',
          level: 800,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(harness.out.toString(), contains('attach-via-dds'));

      c2.closeRemote();
      await c3Connected.future.timeout(const Duration(seconds: 2));
      await c3.logsSubscribed.future.timeout(const Duration(seconds: 2));
      c3.closeRemote();
      expect(await attachFuture.timeout(const Duration(seconds: 5)), 0);
    });

    test('reconnect retries when next closes immediately and does not leave a '
        'dead client installed', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final c1 = harness.client
        ..ddsHandoffUriValue = VmServiceUri.parse(
          'http://127.0.0.1:9200/ddsTok/',
        );
      final c2Dead = _FakeVmServiceClient()
        ..isViaDdsValue = true
        ..closeRemote();
      final c3Live = _FakeVmServiceClient()..isViaDdsValue = true;
      final clients = [c1, c2Dead, c3Live];
      var idx = 0;
      final c3Connected = Completer<void>();

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration.zero, Duration.zero],
        connectVmService: (_) async {
          final cur = idx++;
          if (cur == 0 && !harness.vmConnected.isCompleted) {
            harness.vmConnected.complete();
          } else if (cur == 2 && !c3Connected.isCompleted) {
            c3Connected.complete();
          }
          return clients[cur];
        },
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final attachFuture = session.attach(uri: uri);
      await harness.vmConnected.future;
      await c1.logsSubscribed.future;
      c1.closeRemote();
      await c3Connected.future.timeout(const Duration(seconds: 2));
      await c3Live.logsSubscribed.future.timeout(const Duration(seconds: 2));
      expect(c2Dead.disposed, isTrue);

      final sawLog = harness.out.waitFor('recovered-c3');
      c3Live.logsController.add(
        const DebugLogEntry(
          loggerName: 'app',
          message: 'recovered-c3',
          level: 800,
        ),
      );
      await sawLog.timeout(const Duration(seconds: 2));
      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture.timeout(const Duration(seconds: 5)), 0);
    });

    test('createDevFs failure on closed initial client hands off to reconnect '
        'without detaching replacement or setting _vmSetupFailed', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final c1 = harness.client
        ..ddsHandoffUriValue = VmServiceUri.parse(
          'http://127.0.0.1:9200/ddsTok/',
        )
        ..closeRemote()
        ..createDevFsError = const DartbrewException(
          1,
          'Service connection disposed',
        );
      final c2 = _FakeVmServiceClient()..isViaDdsValue = true;
      final clients = [c1, c2];
      var idx = 0;
      final c2Connected = Completer<void>();

      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration.zero],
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
            }) async {
              final fake = _FakeFrontendSession(outputDill);
              harness.frontend = fake;
              return fake;
            },
        connectVmService: (_) async {
          final cur = idx++;
          if (cur == 1 && !c2Connected.isCompleted) c2Connected.complete();
          return clients[cur];
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final attachFuture = session.attach(
        uri: uri,
        entry: project.entry,
        projectRoot: project.root,
        sdkPath: sdk.root.path,
      );
      await c2Connected.future.timeout(const Duration(seconds: 2));
      await c2.logsSubscribed.future.timeout(const Duration(seconds: 2));
      expect(
        c2.calls.any(
          (call) =>
              RegExp(r'^createDevFs:dartbrew_[0-9a-f]{16}$').hasMatch(call),
        ),
        isTrue,
      );
      expect(
        harness.err.toString(),
        isNot(contains('VM Service setup failed')),
      );
      final sawLog = harness.out.waitFor('after-createDevFs-handoff');
      c2.logsController.add(
        const DebugLogEntry(
          loggerName: 'app',
          message: 'after-createDevFs-handoff',
          level: 800,
        ),
      );
      await sawLog.timeout(const Duration(seconds: 2));
      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture.timeout(const Duration(seconds: 5)), 0);
    });

    test(
      'DDS handoff during attach baseline compile does not trigger '
      'recompile before baseline accept and symbol inspection finish',
      () async {
        final sdk = ctrBuildSdk();
        final project = _createProject();
        final harness = _Harness(
          sdk: sdk,
          project: project.root,
          entry: project.entry,
        );
        final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
        final c1 = harness.client
          ..ddsHandoffUriValue = VmServiceUri.parse(
            'http://127.0.0.1:9200/ddsTok/',
          );
        final c2 = _FakeVmServiceClient()..isViaDdsValue = true;
        final clients = [c1, c2];
        var idx = 0;
        final compileStarted = Completer<void>();
        final compileGate = Completer<void>();
        final inspectStarted = Completer<void>();
        final inspectGate = Completer<void>();
        final c2Connected = Completer<void>();
        final baselineAccepted = Completer<void>();
        final recompiled = c2.reloadCompleted = Completer<void>();

        final session = HotReloadSession(
          out: harness.out,
          err: harness.err,
          isTty: true,
          reconnectBackoff: const [Duration.zero],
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
              }) async {
                final fake = _FakeFrontendSession(outputDill)
                  ..compileStarted = compileStarted
                  ..blockNextCompile = compileGate
                  ..acceptCompleted = baselineAccepted;
                harness.frontend = fake;
                return fake;
              },
          connectVmService: (_) async {
            final cur = idx++;
            if (cur == 1 && !c2Connected.isCompleted) c2Connected.complete();
            return clients[cur];
          },
          inspectKernel:
              (
                NativeSdk _, {
                required String kernelPath,
                String? writeNativeSymbols,
                Map<String, String>? environment,
                ProcessStarter start = startProcess,
              }) async {
                if (!inspectStarted.isCompleted) inspectStarted.complete();
                await inspectGate.future;
              },
          createWatcher: (_) => harness.watcher,
          createTerminal: () => harness.terminal,
        );

        final attachFuture = session.attach(
          uri: uri,
          entry: project.entry,
          projectRoot: project.root,
          sdkPath: sdk.root.path,
        );
        await compileStarted.future.timeout(const Duration(seconds: 2));
        harness.terminal.press(TerminalAction.hotReload);
        c1.closeRemote();
        await c2Connected.future.timeout(const Duration(seconds: 2));
        await c2.logsSubscribed.future.timeout(const Duration(seconds: 2));
        expect(harness.frontend!.calls, isNot(contains('recompile')));

        compileGate.complete();
        await baselineAccepted.future.timeout(const Duration(seconds: 2));
        await inspectStarted.future.timeout(const Duration(seconds: 2));
        await pumpEventQueue();
        expect(harness.frontend!.calls, isNot(contains('recompile')));

        inspectGate.complete();
        await recompiled.future.timeout(const Duration(seconds: 2));
        expect(
          harness.frontend!.calls,
          containsAllInOrder(['compile', 'accept', 'recompile']),
        );
        harness.terminal.press(TerminalAction.quit);
        expect(await attachFuture.timeout(const Duration(seconds: 5)), 0);
      },
    );

    test('concurrent sessions allocate distinct DevFS mounts and delete only '
        'their own on dispose', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final sharedDevFs = <String, Uri>{};
      final deletedNames = <String>[];

      final c1 = _SharedDevFsFakeClient(
        sharedDevFs: sharedDevFs,
        deletedNames: deletedNames,
      );
      final c2 = _SharedDevFsFakeClient(
        sharedDevFs: sharedDevFs,
        deletedNames: deletedNames,
      );
      final c1Reloaded = c1.reloadCompleted = Completer<void>();
      final c2Reloaded = c2.reloadCompleted = Completer<void>();

      HotReloadSession makeSession(_Harness h, _FakeVmServiceClient c) =>
          HotReloadSession(
            out: h.out,
            err: h.err,
            isTty: true,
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
                }) async => _FakeFrontendSession(outputDill),
            connectVmService: (_) async {
              if (!h.vmConnected.isCompleted) h.vmConnected.complete();
              return c;
            },
            inspectKernel:
                (
                  NativeSdk _, {
                  required String kernelPath,
                  String? writeNativeSymbols,
                  Map<String, String>? environment,
                  ProcessStarter start = startProcess,
                }) async {},
            createWatcher: (_) => h.watcher,
            createTerminal: () => h.terminal,
          );

      final h1 = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final h2 = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final s1 = makeSession(h1, c1);
      final s2 = makeSession(h2, c2);
      final f1 = s1.attach(
        uri: uri,
        entry: project.entry,
        projectRoot: project.root,
        sdkPath: sdk.root.path,
      );
      final f2 = s2.attach(
        uri: uri,
        entry: project.entry,
        projectRoot: project.root,
        sdkPath: sdk.root.path,
      );
      await Future.wait([
        c1.devFsCreated.future,
        c2.devFsCreated.future,
      ]).timeout(const Duration(seconds: 2));
      expect(sharedDevFs.length, 2);
      final names = sharedDevFs.keys.toList();
      expect(names[0], isNot(names[1]));
      for (final name in names) {
        expect(RegExp(r'^dartbrew_[0-9a-f]{16}$').hasMatch(name), isTrue);
      }

      h1.terminal.press(TerminalAction.hotReload);
      h2.terminal.press(TerminalAction.hotReload);
      await Future.wait([
        c1Reloaded.future,
        c2Reloaded.future,
      ]).timeout(const Duration(seconds: 2));

      final fs1 = c1.calls
          .singleWhere((call) => call.startsWith('createDevFs:'))
          .substring('createDevFs:'.length);
      final fs2 = c2.calls
          .singleWhere((call) => call.startsWith('createDevFs:'))
          .substring('createDevFs:'.length);

      h1.terminal.press(TerminalAction.quit);
      expect(await f1.timeout(const Duration(seconds: 5)), 0);
      expect(deletedNames, [fs1]);
      expect(sharedDevFs.keys, [fs2]);

      h2.terminal.press(TerminalAction.quit);
      expect(await f2.timeout(const Duration(seconds: 5)), 0);
      expect(deletedNames, [fs1, fs2]);
      expect(sharedDevFs, isEmpty);
    });

    test('non-DDS close in attach does not trigger redundant reconnect on '
        'hot reload or quit', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final uri = VmServiceUri.parse('http://127.0.0.1:8181/$_testToken/');
      final c1 = harness.client;
      var connectCount = 0;
      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [Duration.zero],
        connectVmService: (_) async {
          connectCount++;
          if (!harness.vmConnected.isCompleted) harness.vmConnected.complete();
          return c1;
        },
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );
      final attachFuture = session.attach(uri: uri);
      await harness.vmConnected.future;
      await c1.logsSubscribed.future;
      c1.closeRemote();
      await c1.done.timeout(const Duration(seconds: 2));
      harness.terminal.press(TerminalAction.quit);
      expect(await attachFuture.timeout(const Duration(seconds: 5)), 0);
      expect(connectCount, 1);
    });

    test('waking one reconnect sleep on quit preserves subsequent backoff '
        'delays when that attempt fails', () async {
      final sdk = ctrBuildSdk();
      final project = _createProject();
      final harness = _Harness(
        sdk: sdk,
        project: project.root,
        entry: project.entry,
      );
      final vmPort = await freeTcpPort();
      final hostPort = await freeTcpPort();
      final console = await FakeConsole.start(
        script: (launcher) async {
          launcher.begin();
          launcher.vmService(vmPort, _testToken);
          launcher.record({'event': 'isolate_state', 'state': 'running'});
        },
      );
      addTearDown(console.close);
      final runner = DeviceRunner(
        environment: sdk.environment,
        start: startBuildStub,
        transport: () => _loopbackClient(port: console.port),
        listenAddress: InternetAddress.loopbackIPv4,
        deadlines: _deadlines,
        settle: const Duration(milliseconds: 50),
      );
      final settings = DeviceRunSettings(
        mode: BuildMode.jit,
        device: DeviceChoice.tryParse('127.0.0.1')!,
        wait: const Duration(seconds: 2),
        timeout: null,
        hostPort: hostPort,
        project: project.root,
        offline: true,
        sdkPath: sdk.root.path,
      );

      var attempts = 0;
      final firstRetryFailed = Completer<void>();
      var thirdAttemptFired = false;
      final session = HotReloadSession(
        out: harness.out,
        err: harness.err,
        isTty: true,
        reconnectBackoff: const [
          Duration(seconds: 10),
          Duration(milliseconds: 500),
        ],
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
            }) async => _FakeFrontendSession(outputDill),
        connectVmService: (_) async {
          final current = ++attempts;
          if (current == 1) {
            if (!harness.vmConnected.isCompleted) {
              harness.vmConnected.complete();
            }
            return harness.client;
          }
          if (current == 2) {
            if (!firstRetryFailed.isCompleted) firstRetryFailed.complete();
            throw const SocketException('transient failure');
          }
          thirdAttemptFired = true;
          throw const SocketException('still unavailable');
        },
        inspectKernel:
            (
              NativeSdk _, {
              required String kernelPath,
              String? writeNativeSymbols,
              Map<String, String>? environment,
              ProcessStarter start = startProcess,
            }) async {},
        createWatcher: (_) => harness.watcher,
        createTerminal: () => harness.terminal,
      );

      final runFuture = session.run(
        runner: runner,
        settings: settings,
        entry: project.entry,
        vmServicePort: vmPort,
      );
      await harness.vmConnected.future;
      await harness.client.logsSubscribed.future;
      harness.client.closeRemote();
      await harness.client.done.timeout(const Duration(seconds: 2));
      harness.terminal.press(TerminalAction.quit);
      await firstRetryFailed.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        thirdAttemptFired,
        isFalse,
        reason: 'subsequent 500 ms backoff delay must not collapse to 0 ms',
      );
      harness.terminal.press(TerminalAction.quit);
      expect(await runFuture.timeout(const Duration(seconds: 5)), 130);
    });
  });
}

final class _SharedDevFsFakeClient extends _FakeVmServiceClient {
  final Map<String, Uri> sharedDevFs;
  final List<String> deletedNames;
  final Completer<void> devFsCreated = Completer<void>();

  _SharedDevFsFakeClient({
    required this.sharedDevFs,
    required this.deletedNames,
  });

  @override
  Future<Uri> createDevFs(String name) async {
    calls.add('createDevFs:$name');
    if (sharedDevFs.containsKey(name)) {
      throw const DartbrewException(
        1,
        '_createDevFS: (1001) File system already exists',
      );
    }
    final uri = Uri.parse('file:///dartbrew/tmp/$name/');
    sharedDevFs[name] = uri;
    if (!devFsCreated.isCompleted) devFsCreated.complete();
    return uri;
  }

  @override
  Future<void> deleteDevFs(String name) async {
    calls.add('deleteDevFs:$name');
    deletedNames.add(name);
    sharedDevFs.remove(name);
  }
}

final class _TestReturningTransport implements ReturningTransport {
  final NetloaderClient _inner;
  final Future<void> Function() onWait;
  final void Function()? onUploadDone;

  _TestReturningTransport(
    this._inner, {
    required this.onWait,
    this.onUploadDone,
  });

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
  }) async {
    await _inner.upload(
      device,
      app,
      arguments: arguments,
      onProgress: onProgress,
    );
    onUploadDone?.call();
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) => onWait();
}

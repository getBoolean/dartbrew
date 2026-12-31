import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../device/device_runner.dart';
import '../device/run_identity.dart' show VmServiceLaunchOptions;
import '../device/verdict.dart' show IsolateLifecycleState;
import '../errors.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/build_options.dart';
import '../targets/ctr/frontend_session.dart';
import '../targets/ctr/pipeline.dart' show KernelCompileRequest;
import '../targets/ctr/project_pubspec.dart'
    show findOwningProject, readDartbrewPubspec;
import '../targets/ctr/symbol_table.dart' show ctrBaselineProcessSymbols;
import 'debug_log_formatter.dart';
import 'devtools_session.dart';
import 'project_file_watcher.dart';
import 'terminal_key_controller.dart';
import 'vm_service_client.dart';
import 'vm_service_uri.dart';

const _devFsPrefix = 'dartbrew_';
final _devFsRandom = Random.secure();

String _generateDevFsName() {
  final buffer = StringBuffer(_devFsPrefix);
  for (var i = 0; i < 8; i++) {
    buffer.write(_devFsRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

const _clearScreenSequence = '\x1B[2J\x1B[H';
const _keyLegend =
    'Hot reload keys: r reload | R restart | d devtools | q quit | c clear | h help';
const _nativeStaticStateNotice =
    'Note: native C static state in bundled .so modules persists across hot '
    'restart until full relaunch.';

/// Narrow handle over a persistent incremental frontend compiler session.
abstract interface class FrontendSessionHandle {
  Future<FrontendCompileResult> compile(String entry);
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  );
  Future<void> accept();
  Future<void> reject();
  Future<void> reset();
  Future<void> quit();
  Future<void> close();
}

/// Starts a [FrontendSessionHandle] for incremental kernel compilation.
typedef FrontendSessionStarter =
    Future<FrontendSessionHandle> Function({
      required NativeSdk sdk,
      required String outputDill,
      File? packageConfig,
      BuildOptions options,
      String? nativeAssets,
      String? workingDirectory,
      Map<String, String>? environment,
      ProcessStarter start,
    });

/// Narrow handle over a live VM Service client connection.
abstract interface class VmServiceClientHandle {
  Stream<DebugLogEntry> get logs;
  Stream<void> get onDone;
  Future<void> get done;
  bool get isClosed;
  bool get isViaDds;
  VmServiceUri? get ddsHandoffUri;
  Future<String?> findMainIsolateId();
  Future<Uri> createDevFs(String name);
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  );
  Future<void> deleteDevFs(String name);
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  });
  Future<void> hotRestart(String kernelPath);
  Future<void> requestExit();
  Future<void> dispose();
}

/// Connects a [VmServiceClientHandle] to [uri].
typedef VmServiceClientConnector =
    Future<VmServiceClientHandle> Function(VmServiceUri uri);

/// Extracts `@Native` symbols and validates retained runtime hooks for
/// [kernelPath].
typedef KernelInspector =
    Future<void> Function(
      NativeSdk sdk, {
      required String kernelPath,
      String? writeNativeSymbols,
      Map<String, String>? environment,
      ProcessStarter start,
    });

/// Narrow handle over a debounced project file watcher.
abstract interface class ProjectWatcherHandle {
  Future<void> get ready;
  Stream<FileChangeBatch> get changes;
  void refreshRebuildPrefixes();
  Future<void> dispose();
}

/// Creates and starts a [ProjectWatcherHandle] for [projectRoot].
typedef ProjectWatcherFactory =
    ProjectWatcherHandle Function(String projectRoot);

/// Narrow handle over interactive terminal keys and interrupt signals.
abstract interface class TerminalControllerHandle {
  Stream<TerminalAction> get actions;
  Future<void> dispose();
}

/// Creates and starts a [TerminalControllerHandle].
typedef TerminalControllerFactory = TerminalControllerHandle Function();

/// Result of a supervised hot-reload session cycle.
sealed class HotReloadSessionOutcome {
  const HotReloadSessionOutcome();
}

/// The session ended normally, failed, or was cancelled by the user.
final class SessionExited extends HotReloadSessionOutcome {
  final int exitCode;

  const SessionExited(this.exitCode);
}

/// A full rebuild and relaunch was requested after verified console return.
final class RebuildRequested extends HotReloadSessionOutcome {
  final List<String> files;

  const RebuildRequested(this.files);
}

/// Resolves [relativePath] against DevFS [baseUri] using POSIX URI path
/// semantics so Windows hosts always emit `/.../<file>.dill` paths matching the
/// target VM's DevFS mount.
String resolveDevFsKernelPath(Uri baseUri, String relativePath) {
  final normalizedBase = baseUri.path.endsWith('/')
      ? baseUri
      : baseUri.replace(path: '${baseUri.path}/');
  return normalizedBase.resolve(relativePath).path;
}

sealed class _QueuedOperation {
  const _QueuedOperation();
}

final class _ReloadOperation extends _QueuedOperation {
  final Set<Uri> invalidatedUris;

  const _ReloadOperation(this.invalidatedUris);
}

final class _RestartOperation extends _QueuedOperation {
  const _RestartOperation();
}

final class _RebuildOperation extends _QueuedOperation {
  final List<String> files;
  final bool announce;

  const _RebuildOperation(this.files, {this.announce = true});
}

final class _CtrFrontendSessionAdapter implements FrontendSessionHandle {
  final CtrFrontendSession _inner;

  const _CtrFrontendSessionAdapter(this._inner);

  @override
  Future<FrontendCompileResult> compile(String entry) => _inner.compile(entry);

  @override
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) => _inner.recompile(entry, invalidatedFiles);

  @override
  Future<void> accept() => _inner.accept();

  @override
  Future<void> reject() => _inner.reject();

  @override
  Future<void> reset() => _inner.reset();

  @override
  Future<void> quit() => _inner.quit();

  @override
  Future<void> close() => _inner.close();
}

final class _CtrVmServiceClientAdapter implements VmServiceClientHandle {
  final CtrVmServiceClient _inner;

  const _CtrVmServiceClientAdapter(this._inner);

  @override
  Stream<DebugLogEntry> get logs => _inner.logs;

  @override
  Stream<void> get onDone => _inner.onDone;

  @override
  Future<void> get done => _inner.done;

  @override
  bool get isClosed => _inner.isClosed;

  @override
  bool get isViaDds => _inner.isViaDds;

  @override
  VmServiceUri? get ddsHandoffUri => _inner.ddsHandoffUri;

  @override
  Future<String?> findMainIsolateId() => _inner.findMainIsolateId();

  @override
  Future<Uri> createDevFs(String name) => _inner.createDevFs(name);

  @override
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) => _inner.putDevFsFile(fsName, relativePath, bytes);

  @override
  Future<void> deleteDevFs(String name) => _inner.deleteDevFs(name);

  @override
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) => _inner.reloadKernel(isolateId, kernelPath, force: force);

  @override
  Future<void> hotRestart(String kernelPath) => _inner.hotRestart(kernelPath);

  @override
  Future<void> requestExit() => _inner.requestExit();

  @override
  Future<void> dispose() => _inner.dispose();
}

final class _ProjectWatcherAdapter implements ProjectWatcherHandle {
  final ProjectFileWatcher _inner;

  const _ProjectWatcherAdapter(this._inner);

  @override
  Future<void> get ready => _inner.ready;

  @override
  Stream<FileChangeBatch> get changes => _inner.changes;

  @override
  void refreshRebuildPrefixes() => _inner.refreshRebuildPrefixes();

  @override
  Future<void> dispose() => _inner.dispose();
}

final class _TerminalControllerAdapter implements TerminalControllerHandle {
  final TerminalKeyController _inner;

  const _TerminalControllerAdapter(this._inner);

  @override
  Stream<TerminalAction> get actions => _inner.actions;

  @override
  Future<void> dispose() => _inner.dispose();
}

Future<FrontendSessionHandle> _defaultStartFrontend({
  required NativeSdk sdk,
  required String outputDill,
  File? packageConfig,
  BuildOptions options = const BuildOptions(),
  String? nativeAssets,
  String? workingDirectory,
  Map<String, String>? environment,
  ProcessStarter start = startProcess,
}) async => _CtrFrontendSessionAdapter(
  await CtrFrontendSession.start(
    sdk,
    outputDill: outputDill,
    packageConfig: packageConfig,
    options: options,
    nativeAssets: nativeAssets,
    workingDirectory: workingDirectory,
    environment: environment,
    start: start,
  ),
);

Future<VmServiceClientHandle> _defaultConnectVmService(
  VmServiceUri uri,
) async => _CtrVmServiceClientAdapter(await CtrVmServiceClient.connect(uri));

/// Creates the default [ProjectWatcherHandle] watching [projectRoot].
ProjectWatcherHandle createDefaultProjectWatcher(String projectRoot) =>
    _ProjectWatcherAdapter(ProjectFileWatcher(projectRoot));

/// Creates the default [TerminalControllerHandle] bound to process stdin and
/// `SIGINT`.
TerminalControllerHandle createDefaultTerminalController() =>
    _TerminalControllerAdapter(TerminalKeyController());

/// Coordinates an interactive hot-reload and hot-restart session for either
/// `dartbrew run` or `dartbrew attach`.
///
/// Owns lifecycle cleanup for the frontend compiler session, VM Service client,
/// DevFS mount, project file watcher, terminal mode restoration, and temporary
/// compiler artifacts.
final class HotReloadSession {
  final StringSink _out;
  final StringSink _err;
  final bool _isOutputTty;
  final bool _isErrorTty;
  final DebugLogLevel _defaultLogLevel;
  final bool _defaultShowTimestamps;
  final bool _configuredHasSharedLibraries;
  final FrontendSessionStarter _startFrontend;
  final VmServiceClientConnector _connectVmService;
  final KernelInspector _inspectKernel;
  final ProjectWatcherFactory _createWatcher;
  final TerminalControllerFactory _createTerminal;
  final ProjectWatcherHandle? _suppliedWatcher;
  final bool _ownsWatcher;
  final TerminalControllerHandle? _suppliedTerminal;
  final bool _ownsTerminal;
  final DevToolsSession? _suppliedDevTools;
  final bool _ownsDevTools;
  final List<Duration> _reconnectBackoff;

  // Per-session mutable state reset at the start of each run/attach call.
  Directory? _tempDir;
  NativeSdk? _sdk;
  String? _sdkPath;
  Map<String, String>? _environment;
  ProcessStarter _startProcess = startProcess;
  BuildProcesses? _buildProcesses;
  String? _entry;
  String? _projectRoot;
  DebugLogFormatter _formatter = const DebugLogFormatter();
  DebugLogFormatter _errorFormatter = const DebugLogFormatter();
  FrontendSessionHandle? _frontend;
  VmServiceClientHandle? _client;
  VmServiceUri? _vmServiceUri;
  String _devFsName = _generateDevFsName();
  Uri? _devFsBaseUri;
  ProjectWatcherHandle? _watcher;
  TerminalControllerHandle? _terminal;
  DevToolsSession? _devTools;
  StreamSubscription<DebugLogEntry>? _logSubscription;
  StreamSubscription<void>? _clientDoneSubscription;
  StreamSubscription<TerminalAction>? _actionSubscription;
  StreamSubscription<FileChangeBatch>? _watcherSubscription;
  Future<void>? _vmConnectTask;
  Future<bool>? _reconnectTask;
  Future<void>? _activeOperation;
  Completer<void>? _quitSignal;
  Completer<void>? _forceQuitSignal;
  Completer<void>? _sessionDone;
  Completer<void>? _cancelReconnect;
  Completer<void>? _wakeReconnectDelay;
  String? _deferredVmSetupError;

  final Set<String> _initialExportedSymbols = {};
  final Set<String> _pendingRebuildFiles = {};
  final Map<Uri, int> _dirtyDartRevisions = {};
  final Set<Uri> _projectSourceUris = {};
  IsolateLifecycleState _isolateState = IsolateLifecycleState.running;
  bool _hasSharedLibraries = false;
  bool _watchEnabled = false;
  bool _autoRebuild = false;
  bool _isAttachMode = false;
  bool _devFsRequired = false;
  bool _baselineReady = false;
  bool _allowReconnectDuringQuit = false;
  void Function()? _onInitialCompileComplete;
  void Function(VmServiceUri uri)? _onVmServiceUri;
  bool _vmReady = false;
  bool _vmSetupFailed = false;
  bool _operationInFlight = false;
  _QueuedOperation? _pendingOperation;
  bool _quitRequested = false;
  bool _remoteExitSent = false;
  bool _rebuildExitSent = false;
  bool _cancelledByQuit = false;
  bool _forceQuitRequested = false;
  bool _disposed = false;
  int _reloadSequence = 0;
  int _dirtySequence = 0;

  HotReloadSession({
    required StringSink out,
    required StringSink err,
    required bool isTty,
    bool? isErrorTty,
    DebugLogLevel logLevel = DebugLogLevel.all,
    bool showTimestamps = false,
    bool hasSharedLibraries = false,
    FrontendSessionStarter? startFrontend,
    VmServiceClientConnector? connectVmService,
    KernelInspector? inspectKernel,
    ProjectWatcherFactory? createWatcher,
    TerminalControllerFactory? createTerminal,
    ProjectWatcherHandle? watcher,
    TerminalControllerHandle? terminal,
    DevToolsSession? devTools,
    List<Duration> reconnectBackoff = const [
      Duration.zero,
      Duration(milliseconds: 150),
      Duration(milliseconds: 300),
      Duration(milliseconds: 600),
      Duration(milliseconds: 1000),
      Duration(milliseconds: 1500),
    ],
  }) : _out = out,
       _err = err,
       _isOutputTty = isTty,
       _isErrorTty = isErrorTty ?? isTty,
       _defaultLogLevel = logLevel,
       _defaultShowTimestamps = showTimestamps,
       _configuredHasSharedLibraries = hasSharedLibraries,
       _startFrontend = startFrontend ?? _defaultStartFrontend,
       _connectVmService = connectVmService ?? _defaultConnectVmService,
       _inspectKernel = inspectKernel ?? _defaultInspectKernel,
       _createWatcher = createWatcher ?? createDefaultProjectWatcher,
       _createTerminal = createTerminal ?? createDefaultTerminalController,
       _suppliedWatcher = watcher,
       _ownsWatcher = watcher == null,
       _suppliedTerminal = terminal,
       _ownsTerminal = terminal == null,
       _suppliedDevTools = devTools,
       _ownsDevTools = devTools == null,
       _reconnectBackoff = List.unmodifiable(reconnectBackoff);

  static Future<void> _defaultInspectKernel(
    NativeSdk sdk, {
    required String kernelPath,
    String? writeNativeSymbols,
    Map<String, String>? environment,
    ProcessStarter start = startProcess,
  }) => inspectKernel(
    sdk,
    kernelPath: kernelPath,
    writeNativeSymbols: writeNativeSymbols,
    environment: environment,
    start: start,
  );

  /// Launches [entry] through [runner] with an interactive hot-reload session
  /// and returns the CLI exit code.
  Future<int> run({
    required DeviceRunner runner,
    required DeviceRunSettings settings,
    required String entry,
    String? fixture,
    List<String> appArguments = const [],
    int vmServicePort = 0,
    bool watch = false,
    DebugLogLevel? logLevel,
    bool? showTimestamps,
  }) async {
    final outcome = await runSupervised(
      runner: runner,
      settings: settings,
      entry: entry,
      fixture: fixture,
      appArguments: appArguments,
      vmServicePort: vmServicePort,
      watch: watch,
      autoRebuild: false,
      logLevel: logLevel,
      showTimestamps: showTimestamps,
    );
    return switch (outcome) {
      SessionExited(:final exitCode) => exitCode,
      RebuildRequested() => 0,
    };
  }

  /// Launches [entry] through [runner] and returns a typed
  /// [HotReloadSessionOutcome].
  ///
  /// When [autoRebuild] is `true`, rebuild-required file changes and newly
  /// introduced `@Native` symbols enqueue a serialized exit transition and wait
  /// for explicit [RunResult.returnConfirmed] before returning
  /// [RebuildRequested]. When return is unconfirmed, returns [SessionExited]
  /// loudly and never requests a relaunch.
  Future<HotReloadSessionOutcome> runSupervised({
    required DeviceRunner runner,
    required DeviceRunSettings settings,
    required String entry,
    String? fixture,
    List<String> appArguments = const [],
    int vmServicePort = 0,
    bool watch = false,
    bool autoRebuild = false,
    DebugLogLevel? logLevel,
    bool? showTimestamps,
    void Function()? onInitialCompileComplete,
    void Function(VmServiceUri uri)? onVmServiceUri,
  }) async {
    _resetState(
      entry: entry,
      projectRoot: settings.project,
      sdkPath: settings.sdkPath,
      environment: runner.environment,
      start: runner.start,
      logLevel: logLevel ?? _defaultLogLevel,
      showTimestamps: showTimestamps ?? _defaultShowTimestamps,
      hasSharedLibraries:
          _configuredHasSharedLibraries ||
          _pubspecDeclaresSharedLibraries(settings.project),
    );
    final forceQuit = _forceQuitSignal!;
    final buildProcesses = _buildProcesses = BuildProcesses(runner.start);
    try {
      final terminal = _terminal ??= _createTerminal();
      _actionSubscription = terminal.actions.listen(_onTerminalAction);
      _watchEnabled = watch;
      _autoRebuild = autoRebuild;
      _onInitialCompileComplete = onInitialCompileComplete;
      _onVmServiceUri = onVmServiceUri;
      if (_watchEnabled && _watcher != null) {
        _subscribeWatcher(_watcher!);
      }

      final runFuture = runner(
        settings,
        entry: entry,
        fixture: fixture,
        appArguments: appArguments,
        vmService: VmServiceLaunchOptions(
          port: vmServicePort,
          stayResident: watch,
        ),
        kernelCompiler: (request) => _compileInitialForRun(runner, request),
        onOutput: (text) => _out.writeln(_formatter.formatStdout(text)),
        onError: (text) => _err.writeln(_errorFormatter.formatStderr(text)),
        onVmService: (uri) => _beginVmServiceSetup(uri, createDevFs: true),
        onIsolateState: (state) {
          _isolateState = state;
        },
        err: _err,
        buildProcesses: buildProcesses,
        forwardInput: false,
      );

      final outcome = await Future.any<Object?>([
        runFuture.then<Object?>((value) => value),
        forceQuit.future.then<Object?>((_) => _forceQuitSentinel),
      ]);

      if (identical(outcome, _forceQuitSentinel) || _forceQuitRequested) {
        // Prevent an unhandled async error if runFuture fails after force quit.
        unawaited(runFuture.then<void>((_) {}, onError: (Object _) {}));
        await buildProcesses.cancelAndWait().timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        return const SessionExited(130);
      }

      if (!autoRebuild && (_cancelledByQuit || _remoteExitSent)) {
        return const SessionExited(0);
      }
      final deviceRun = outcome as DeviceRun;
      final result = deviceRun.result;
      if (autoRebuild && !result.returnConfirmed) {
        if (_deferredVmSetupError != null) {
          _err.writeln(_clean(_deferredVmSetupError!));
          _deferredVmSetupError = null;
        }
        if (result.exit.message case final message?) {
          _err.writeln(_clean(message));
        }
        if (result.cleanupError case final cleanupError?) {
          if (result.exit.message == null ||
              !result.exit.message!.contains(cleanupError)) {
            _err.writeln(_clean(cleanupError));
          }
        }
        return SessionExited(result.exit.code == 0 ? 1 : result.exit.code);
      }
      if (_cancelledByQuit || _quitRequested) {
        return const SessionExited(0);
      }
      if (autoRebuild &&
          _pendingRebuildFiles.isNotEmpty &&
          result.returnConfirmed) {
        return RebuildRequested(List.unmodifiable(_pendingRebuildFiles));
      }
      if (result.exit.code != 0 && _deferredVmSetupError != null) {
        _err.writeln(_clean(_deferredVmSetupError!));
        _deferredVmSetupError = null;
      }
      if (result.exit.message case final message?) {
        _err.writeln(_clean(message));
      }
      return SessionExited(result.exit.code);
    } on DartbrewException catch (error) {
      if (_forceQuitRequested) {
        await buildProcesses.cancelAndWait().timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        return const SessionExited(130);
      }
      if (_cancelledByQuit) {
        return const SessionExited(0);
      }
      _err.writeln(_clean(error.message));
      return SessionExited(error.exitCode);
    } on FrontendSessionException catch (error) {
      if (_forceQuitRequested) return const SessionExited(130);
      if (_cancelledByQuit) return const SessionExited(0);
      _err.writeln(_clean(_formatFrontendError(error)));
      final code = error.exitCode;
      return SessionExited(code != null && code > 0 ? code : 1);
    } finally {
      await _dispose();
    }
  }

  /// Attaches to an already-running VM Service at [uri], streaming `Logging`
  /// events and optionally performing baseline compilation for incremental
  /// hot reload/restart when [entry] is supplied.
  Future<int> attach({
    required VmServiceUri uri,
    String? entry,
    String? projectRoot,
    String? sdkPath,
    bool watch = false,
    DebugLogLevel? logLevel,
    bool? showTimestamps,
    Map<String, String>? environment,
    ProcessStarter start = startProcess,
  }) async {
    final resolvedRoot = entry == null
        ? projectRoot
        : (projectRoot ??
              Directory(
                findOwningProject(p.absolute(entry)),
              ).resolveSymbolicLinksSync());
    _resetState(
      entry: entry,
      projectRoot: resolvedRoot,
      sdkPath: sdkPath,
      environment: environment,
      start: start,
      logLevel: logLevel ?? _defaultLogLevel,
      showTimestamps: showTimestamps ?? _defaultShowTimestamps,
      hasSharedLibraries:
          _configuredHasSharedLibraries ||
          (resolvedRoot != null &&
              _pubspecDeclaresSharedLibraries(resolvedRoot)),
    );
    final quitSignal = _quitSignal!;
    final forceQuit = _forceQuitSignal!;
    final sessionDone = _sessionDone!;
    _isAttachMode = true;
    try {
      final terminal = _terminal ??= _createTerminal();
      _actionSubscription = terminal.actions.listen(_onTerminalAction);

      await _setupVmService(uri, createDevFs: entry != null);

      if (entry != null) {
        if (sdkPath == null) {
          throw const DartbrewException(
            1,
            'An SDK path is required when attaching with an entry file.',
          );
        }
        final sdk = _sdk = await NativeSdk.load(sdkPath);
        final tempDir = _ensureTempDir();
        final outputDill = p.join(tempDir.path, 'baseline.dill');
        final frontend = _frontend = await _startFrontend(
          sdk: sdk,
          outputDill: outputDill,
          packageConfig: _findPackageConfig(resolvedRoot),
          options: const BuildOptions(),
          workingDirectory: resolvedRoot,
          environment: _environment,
          start: _startProcess,
        );
        final entryUri = Uri.file(p.absolute(entry)).toString();
        final baseline = await frontend.compile(entryUri);
        if (!baseline.succeeded) {
          _printDiagnostics(baseline.diagnostics);
          throw const DartbrewException(
            1,
            'Baseline compilation failed; cannot attach for hot reload.',
          );
        }
        await frontend.accept();
        _updateProjectSources(baseline);
        final symbols = await _inspectSymbols(baseline.outputPath);
        _initialExportedSymbols
          ..clear()
          ..addAll(ctrBaselineProcessSymbols)
          ..addAll(symbols);
        _baselineReady = true;

        if (watch && resolvedRoot != null) {
          if (_watcher != null) {
            _subscribeWatcher(_watcher!);
          } else {
            _startWatcher(resolvedRoot);
          }
        }
      }

      if (!_quitRequested &&
          _client != null &&
          !_client!.isClosed &&
          _devFsBaseUri != null &&
          _frontend != null &&
          _baselineReady) {
        _vmReady = true;
        _drainQueue();
      } else if (_client != null && entry == null) {
        _vmReady = false;
      }

      if (_client case final active? when active.isClosed) {
        _onClientDone(active);
      }
      await Future.any<void>([
        sessionDone.future,
        quitSignal.future,
        forceQuit.future,
      ]);
      return _forceQuitRequested ? 130 : 0;
    } on DartbrewException catch (error) {
      if (_forceQuitRequested) return 130;
      _err.writeln(_clean(error.message));
      return error.exitCode;
    } on FrontendSessionException catch (error) {
      if (_forceQuitRequested) return 130;
      _err.writeln(_clean(_formatFrontendError(error)));
      final code = error.exitCode;
      return code != null && code > 0 ? code : 1;
    } finally {
      await _dispose();
    }
  }

  static final Object _forceQuitSentinel = Object();

  void _resetState({
    required String? entry,
    required String? projectRoot,
    required String? sdkPath,
    required Map<String, String>? environment,
    required ProcessStarter start,
    required DebugLogLevel logLevel,
    required bool showTimestamps,
    required bool hasSharedLibraries,
  }) {
    _tempDir = null;
    _sdk = null;
    _sdkPath = sdkPath;
    _environment = environment;
    _startProcess = start;
    _buildProcesses = null;
    _entry = entry;
    _projectRoot = projectRoot;
    _formatter = DebugLogFormatter(
      level: logLevel,
      showTimestamps: showTimestamps,
      sanitize: _isOutputTty,
    );
    _errorFormatter = DebugLogFormatter(
      level: logLevel,
      showTimestamps: showTimestamps,
      sanitize: _isErrorTty,
    );
    _frontend = null;
    _client = null;
    _vmServiceUri = null;
    _devFsName = _generateDevFsName();
    _devFsBaseUri = null;
    _watcher = _suppliedWatcher;
    _terminal = _suppliedTerminal;
    _devTools = _suppliedDevTools;
    _logSubscription = null;
    _clientDoneSubscription = null;
    _actionSubscription = null;
    _watcherSubscription = null;
    _vmConnectTask = null;
    _reconnectTask = null;
    _activeOperation = null;
    _quitSignal = Completer<void>();
    _forceQuitSignal = Completer<void>();
    _sessionDone = Completer<void>();
    _cancelReconnect = Completer<void>();
    _wakeReconnectDelay = Completer<void>();
    _deferredVmSetupError = null;
    _initialExportedSymbols.clear();
    _pendingRebuildFiles.clear();
    _dirtyDartRevisions.clear();
    _projectSourceUris.clear();
    _isolateState = IsolateLifecycleState.running;
    _hasSharedLibraries = hasSharedLibraries;
    _watchEnabled = false;
    _autoRebuild = false;
    _isAttachMode = false;
    _devFsRequired = false;
    _baselineReady = false;
    _allowReconnectDuringQuit = false;
    _onInitialCompileComplete = null;
    _onVmServiceUri = null;
    _vmReady = false;
    _vmSetupFailed = false;
    _operationInFlight = false;
    _pendingOperation = null;
    _quitRequested = false;
    _remoteExitSent = false;
    _rebuildExitSent = false;
    _cancelledByQuit = false;
    _forceQuitRequested = false;
    _disposed = false;
    _reloadSequence = 0;
    _dirtySequence = 0;
  }

  Future<void> _compileInitialForRun(
    DeviceRunner runner,
    KernelCompileRequest request,
  ) async {
    final sdk = _sdk = runner.sdk;
    if (sdk == null) {
      throw const DartbrewException(
        1,
        'Native SDK was not loaded before kernel compilation.',
      );
    }
    if (request.nativeAssets != null &&
        _nativeAssetsHasSharedLibrary(request.nativeAssets!)) {
      _hasSharedLibraries = true;
    }
    final tempDir = _ensureTempDir();
    final frontendDill = p.join(tempDir.path, 'app.dill');
    final frontend = _frontend = await _startFrontend(
      sdk: sdk,
      outputDill: frontendDill,
      packageConfig: request.packageConfig.existsSync()
          ? request.packageConfig
          : null,
      options: request.options,
      nativeAssets: request.nativeAssets,
      workingDirectory: _projectRoot,
      environment: _environment,
      start: _startProcess,
    );
    final result = await frontend.compile(
      Uri.file(p.absolute(request.entry)).toString(),
    );
    if (!result.succeeded) {
      _printDiagnostics(result.diagnostics);
      throw const DartbrewException(1, 'Initial kernel compilation failed.');
    }
    File(result.outputPath).copySync(request.output);
    await frontend.accept();
    _updateProjectSources(result);

    final symbolsPath =
        request.writeNativeSymbols ?? p.join(tempDir.path, 'symbols.json');
    await _inspectKernel(
      sdk,
      kernelPath: request.output,
      writeNativeSymbols: symbolsPath,
      environment: _environment,
      start: _startProcess,
    );
    final baselineSymbols = _readSymbolsFile(symbolsPath);
    _initialExportedSymbols
      ..clear()
      ..addAll(ctrBaselineProcessSymbols)
      ..addAll(baselineSymbols);
    _baselineReady = true;
    // Start watching after initial pub resolution and baseline compile so
    // startup pubspec.lock generation does not emit a false rebuild notice.
    if (_watchEnabled && _projectRoot != null && _watcher == null) {
      _startWatcher(_projectRoot!);
    }
    _onInitialCompileComplete?.call();
  }

  void _beginVmServiceSetup(VmServiceUri uri, {required bool createDevFs}) {
    if (_vmServiceUri != null || _disposed) return;
    _printBanner(uri);
    _onVmServiceUri?.call(uri);
    _vmConnectTask =
        _setupVmService(
          uri,
          createDevFs: createDevFs,
          bannerAlreadyPrinted: true,
        ).catchError((Object error) {
          _vmSetupFailed = true;
          if (_disposed || _cancelledByQuit) return;
          if (error.toString().contains('Service connection disposed')) {
            _deferredVmSetupError = 'VM Service setup failed: $error';
            return;
          }
          _err.writeln(_clean('VM Service setup failed: $error'));
        });
  }

  Future<void> _setupVmService(
    VmServiceUri uri, {
    required bool createDevFs,
    bool bannerAlreadyPrinted = false,
  }) async {
    _vmServiceUri = uri;
    _devFsRequired = createDevFs;
    if (!bannerAlreadyPrinted) {
      _printBanner(uri);
    }
    final client = await _connectVmService(uri);
    if (_disposed) {
      await client.dispose();
      return;
    }
    await _attachClient(client);
    if (_disposed) {
      await client.dispose();
      return;
    }

    if (createDevFs) {
      final devFsName = _devFsName;
      final Uri baseUri;
      try {
        baseUri = await client.createDevFs(devFsName);
      } on Object {
        final wasClosed = client.isClosed;
        await _detachIfCurrent(client);
        await client.dispose();
        if (!_disposed && wasClosed && _shouldReconnectOnClose(client)) {
          final recovered = await _reconnectClient(expectedClosed: client);
          if (recovered || _disposed) return;
        }
        rethrow;
      }
      if (_disposed) {
        await _bestEffortDeleteDevFs(client, devFsName);
        await client.dispose();
        return;
      }
      _devFsBaseUri = baseUri;
      if (!_quitRequested &&
          !client.isClosed &&
          _baselineReady &&
          _frontend != null) {
        _vmReady = true;
        _drainQueue();
      }
    }
  }

  bool _shouldReconnectOnClose(VmServiceClientHandle client) =>
      !_isAttachMode || client.ddsHandoffUri != null || client.isViaDds;

  bool get _reconnectCancelled =>
      _disposed ||
      _forceQuitRequested ||
      (!_allowReconnectDuringQuit && _quitRequested);

  Future<void> _cancelClientSubscriptions() async {
    final logSub = _logSubscription;
    final doneSub = _clientDoneSubscription;
    _logSubscription = null;
    _clientDoneSubscription = null;
    await logSub?.cancel();
    await doneSub?.cancel();
  }

  Future<void> _attachClient(VmServiceClientHandle client) async {
    await _cancelClientSubscriptions();
    if (_disposed) return;
    _client = client;
    _logSubscription = client.logs.listen((entry) {
      final line = _formatter.formatLog(entry);
      if (line != null) _out.writeln(line);
    });
    _clientDoneSubscription = client.onDone.listen((_) {
      _onClientDone(client);
    });
    if (client.isClosed) {
      _onClientDone(client);
    }
  }

  void _onClientDone(VmServiceClientHandle closedClient) {
    if (_disposed || _forceQuitRequested || !identical(_client, closedClient)) {
      return;
    }
    if (_quitRequested) {
      return;
    }
    if (!_shouldReconnectOnClose(closedClient)) {
      _completeSignal(_sessionDone);
      return;
    }
    _vmReady = false;
    unawaited(_reconnectClient(expectedClosed: closedClient));
  }

  Future<bool> _waitReconnectDelay(Duration delay) async {
    if (delay <= Duration.zero) return !(_cancelReconnect?.isCompleted ?? true);
    final cancel = _cancelReconnect;
    final wake = _wakeReconnectDelay;
    if (cancel == null || cancel.isCompleted) return false;
    final timer = Completer<void>();
    final handle = Timer(delay, () {
      if (!timer.isCompleted) timer.complete();
    });
    try {
      await Future.any<void>([
        timer.future,
        cancel.future,
        if (wake != null) wake.future,
      ]);
    } finally {
      handle.cancel();
      if (wake != null &&
          wake.isCompleted &&
          identical(_wakeReconnectDelay, wake)) {
        _wakeReconnectDelay = Completer<void>();
      }
    }
    return !cancel.isCompleted;
  }

  Future<void> _detachIfCurrent(VmServiceClientHandle client) async {
    if (!identical(_client, client)) return;
    await _cancelClientSubscriptions();
    if (identical(_client, client)) {
      _client = null;
    }
  }

  Future<bool> _reconnectClient({
    VmServiceClientHandle? expectedClosed,
    bool allowDuringQuit = false,
  }) {
    if (allowDuringQuit) {
      _allowReconnectDuringQuit = true;
      if (_reconnectTask != null) {
        _completeSignal(_wakeReconnectDelay);
      }
    }
    if (_reconnectTask case final inFlight?) return inFlight;
    final uri = _vmServiceUri;
    if (uri == null || _reconnectCancelled) {
      return Future<bool>.value(false);
    }
    if (_wakeReconnectDelay?.isCompleted ?? false) {
      _wakeReconnectDelay = Completer<void>();
    }
    late final Future<bool> task;
    task = () async {
      try {
        if (expectedClosed != null && identical(_client, expectedClosed)) {
          await _detachIfCurrent(expectedClosed);
          try {
            await expectedClosed.dispose();
          } on Object {
            // Best-effort cleanup of the closed client.
          }
        }
        for (final delay in _reconnectBackoff) {
          if (_reconnectCancelled) return false;
          if (!await _waitReconnectDelay(delay)) return false;
          if (_reconnectCancelled) return false;
          final VmServiceClientHandle next;
          try {
            next = await _connectVmService(uri);
          } on Object {
            continue;
          }
          if (_reconnectCancelled) {
            await next.dispose();
            return false;
          }
          await _attachClient(next);
          if (_disposed) {
            await next.dispose();
            return false;
          }
          if (next.isClosed) {
            if (!_shouldReconnectOnClose(next)) return false;
            await _detachIfCurrent(next);
            await next.dispose();
            continue;
          }
          if (_devFsRequired && _devFsBaseUri == null) {
            final devFsName = _devFsName;
            final Uri baseUri;
            try {
              baseUri = await next.createDevFs(devFsName);
            } on Object {
              await _detachIfCurrent(next);
              await next.dispose();
              continue;
            }
            if (_disposed) {
              await _bestEffortDeleteDevFs(next, devFsName);
              await next.dispose();
              return false;
            }
            _devFsBaseUri = baseUri;
            if (next.isClosed) {
              if (!_shouldReconnectOnClose(next)) return false;
              await _detachIfCurrent(next);
              await next.dispose();
              continue;
            }
          }
          if (_reconnectCancelled) {
            return false;
          }
          if (!_quitRequested &&
              _baselineReady &&
              _frontend != null &&
              _devFsBaseUri != null) {
            _vmReady = true;
            _drainQueue();
          }
          return true;
        }
        if (_isAttachMode && !_disposed && !_quitRequested) {
          _completeSignal(_sessionDone);
        }
        return false;
      } finally {
        if (identical(_reconnectTask, task)) {
          _reconnectTask = null;
        }
      }
    }();
    _reconnectTask = task;
    return task;
  }

  Future<VmServiceClientHandle?> _ensureConnectedClient({
    bool allowDuringQuit = false,
  }) async {
    if (allowDuringQuit) {
      _allowReconnectDuringQuit = true;
      if (_reconnectTask != null) {
        _completeSignal(_wakeReconnectDelay);
      }
    }
    if (_reconnectTask case final inFlight?) {
      await inFlight;
    }
    if (_reconnectCancelled) {
      return null;
    }
    final existing = _client;
    if (existing != null && !existing.isClosed) {
      return existing;
    }
    if ((existing != null &&
            existing.isClosed &&
            !_shouldReconnectOnClose(existing)) ||
        (_sessionDone?.isCompleted ?? false)) {
      return null;
    }
    final reconnected = await _reconnectClient(
      expectedClosed: existing,
      allowDuringQuit: allowDuringQuit,
    );
    if (!reconnected || _disposed) return null;
    return _client;
  }

  void _startWatcher(String projectRoot) {
    final watcher = _watcher = _createWatcher(projectRoot);
    _subscribeWatcher(watcher);
  }

  void _subscribeWatcher(ProjectWatcherHandle watcher) {
    _watcherSubscription = watcher.changes.listen(
      _onFileChanges,
      onError: (Object error) {
        if (!_disposed) {
          _err.writeln(_clean('File watcher error: $error'));
        }
      },
    );
  }

  void _onFileChanges(FileChangeBatch batch) {
    if (_disposed) return;
    if (batch.rebuildRequiredFiles.isNotEmpty) {
      if (batch.rebuildRequiredFiles.any(
        (file) => file.toLowerCase() == 'pubspec.yaml',
      )) {
        _watcher?.refreshRebuildPrefixes();
      }
      if (_autoRebuild) {
        _pendingRebuildFiles.addAll(batch.rebuildRequiredFiles);
        if (_vmSetupFailed) {
          _err.writeln(
            _clean(
              'Auto-rebuild is unavailable because VM Service setup failed. '
              'Stop and re-run dartbrew run to apply changes to: '
              '${batch.rebuildRequiredFiles.join(', ')}.',
            ),
          );
          return;
        }
        _schedule(_RebuildOperation(batch.rebuildRequiredFiles));
        return;
      }
      _err.writeln(
        _clean(
          'Rebuild required after changes to: '
          '${batch.rebuildRequiredFiles.join(', ')}. '
          'Stop and re-run dartbrew run to apply these changes.',
        ),
      );
    }
    if (batch.dartFiles.isEmpty) return;
    final root = _projectRoot;
    final uris = <Uri>{
      for (final relative in batch.dartFiles)
        Uri.file(
          root == null
              ? p.normalize(p.absolute(relative))
              : p.normalize(p.join(root, relative)),
        ),
    };
    final revision = ++_dirtySequence;
    for (final uri in uris) {
      _dirtyDartRevisions[uri] = revision;
    }
    if (_isolateState == IsolateLifecycleState.crashed ||
        _isolateState == IsolateLifecycleState.idle) {
      _schedule(const _RestartOperation());
    } else {
      _schedule(_ReloadOperation(uris));
    }
  }

  void _onTerminalAction(TerminalAction action) {
    if (_disposed) return;
    switch (action) {
      case TerminalAction.hotReload:
        if (_entry == null) {
          _err.writeln(
            _clean(
              'Hot reload is unavailable because no entry file was provided.',
            ),
          );
          return;
        }
        if (_vmSetupFailed) {
          _err.writeln(
            _clean('Hot reload is unavailable: VM Service setup failed.'),
          );
          return;
        }
        final invalidated = _dirtyDartRevisions.isNotEmpty
            ? Set<Uri>.of(_dirtyDartRevisions.keys)
            : _projectSourceUris.isNotEmpty
            ? Set<Uri>.of(_projectSourceUris)
            : <Uri>{Uri.file(p.absolute(_entry!))};
        _schedule(_ReloadOperation(invalidated));
      case TerminalAction.hotRestart:
        if (_entry == null) {
          _err.writeln(
            _clean(
              'Hot restart is unavailable because no entry file was provided.',
            ),
          );
          return;
        }
        if (_vmSetupFailed) {
          _err.writeln(
            _clean('Hot restart is unavailable: VM Service setup failed.'),
          );
          return;
        }
        _schedule(const _RestartOperation());
      case TerminalAction.openDevTools:
        unawaited(_handleOpenDevTools());
      case TerminalAction.quit:
        _handleQuit();
      case TerminalAction.forceQuit:
        _forceQuitRequested = true;
        _completeSignal(_cancelReconnect);
        _completeSignal(_forceQuitSignal);
      case TerminalAction.clearScreen:
        if (_isOutputTty) {
          _out.write(_clearScreenSequence);
        }
      case TerminalAction.showHelp:
        _out.writeln(_keyLegend);
        if (_vmServiceUri case final uri?) {
          _out.writeln('VM Service: ${uri.displayHttpUri}');
          if (uri.tlsFingerprint case final pin?) {
            _out.writeln('VM Service TLS SHA-256: $pin');
          }
        } else {
          _out.writeln('VM Service: connecting...');
        }
    }
  }

  Future<void> _handleOpenDevTools() async {
    if (_disposed) return;
    final uri = _vmServiceUri;
    if (uri == null) {
      _out.writeln('VM Service is still connecting; cannot open DevTools yet.');
      return;
    }
    var sdk = _sdk;
    if (sdk == null) {
      final sdkPath = _sdkPath;
      if (sdkPath == null) {
        _err.writeln(
          _clean('DevTools is unavailable: no SDK path is configured.'),
        );
        return;
      }
      try {
        sdk = _sdk = await NativeSdk.load(sdkPath, quick: true);
      } on Object catch (error) {
        if (_disposed) return;
        _err.writeln(
          _clean(
            'DevTools is unavailable: failed to load SDK: '
            '${uri.redact('$error')}',
          ),
        );
        return;
      }
      if (_disposed) return;
    }
    final devTools = _devTools ??=
        _suppliedDevTools ?? DevToolsSession(start: _startProcess);
    final borrowed = _suppliedDevTools != null;
    try {
      final started = await devTools.start(
        sdk: sdk,
        vmServiceUri: uri,
        onStdout: (line) {
          if (borrowed || !_disposed) {
            _out.writeln(_formatter.formatStdout(line));
          }
        },
        onStderr: (line) {
          if (borrowed || !_disposed) {
            _err.writeln(_errorFormatter.formatStderr(line));
          }
        },
      );
      if (_disposed) return;
      _out.writeln(
        started
            ? 'DevTools started for ${uri.displayHttpUri}'
            : 'DevTools is already running for ${uri.displayHttpUri}',
      );
    } on Object catch (error) {
      if (_disposed) return;
      _err.writeln(_clean('Failed to start DevTools: ${uri.redact('$error')}'));
    }
  }

  void _handleQuit() {
    if (_quitRequested) {
      _forceQuitRequested = true;
      _completeSignal(_cancelReconnect);
      _completeSignal(_forceQuitSignal);
      return;
    }
    _quitRequested = true;
    final client = _client;
    if (client != null && !client.isClosed) {
      _remoteExitSent = true;
      final exitFuture = client.requestExit().catchError((Object _) {});
      if (_autoRebuild) {
        // Wait for runFuture to finish so returnConfirmed is verified.
        unawaited(exitFuture);
      } else {
        unawaited(exitFuture.whenComplete(() => _completeSignal(_quitSignal)));
      }
      return;
    }
    if (_vmServiceUri != null) {
      unawaited(() async {
        final reconnected = await _ensureConnectedClient(allowDuringQuit: true);
        if (_disposed || _forceQuitRequested) return;
        if (reconnected != null) {
          _remoteExitSent = true;
          try {
            await reconnected.requestExit();
          } on Object {
            // Fall through to quitSignal completion.
          }
        }
        if (!_autoRebuild && !_disposed && !_forceQuitRequested) {
          _completeSignal(_quitSignal);
        }
      }());
      return;
    }
    final buildProcesses = _buildProcesses;
    if (buildProcesses != null) {
      _cancelledByQuit = true;
      unawaited(
        buildProcesses
            .cancelAndWait()
            .timeout(const Duration(seconds: 2), onTimeout: () {})
            .whenComplete(() => _completeSignal(_quitSignal)),
      );
      return;
    }
    _completeSignal(_quitSignal);
  }

  void _schedule(_QueuedOperation operation) {
    if (_disposed) return;
    switch ((_pendingOperation, operation)) {
      case (
        _RebuildOperation(
          files: final existing,
          announce: final existingAnnounce,
        ),
        _RebuildOperation(files: final next, announce: final nextAnnounce),
      ):
        final merged = {...existing, ...next}.toList();
        _pendingOperation = _RebuildOperation(
          merged,
          announce: existingAnnounce || nextAnnounce,
        );
      case (_RebuildOperation(), _):
        break;
      case (_, _RebuildOperation()):
        _pendingOperation = operation;
      case (_RestartOperation(), _):
        break;
      case (_, _RestartOperation()):
        _pendingOperation = operation;
      case (
        _ReloadOperation(invalidatedUris: final existing),
        _ReloadOperation(invalidatedUris: final next),
      ):
        _pendingOperation = _ReloadOperation({...existing, ...next});
      case (null, _ReloadOperation()):
        _pendingOperation = operation;
    }
    _drainQueue();
  }

  void _drainQueue() {
    if (_operationInFlight || !_vmReady || _disposed) return;
    final next = _pendingOperation;
    if (next == null) return;
    _pendingOperation = null;
    _operationInFlight = true;
    late final Future<void> active;
    active = _runQueued(next).whenComplete(() {
      if (identical(_activeOperation, active)) {
        _activeOperation = null;
      }
    });
    _activeOperation = active;
  }

  Future<void> _runQueued(_QueuedOperation operation) async {
    try {
      switch (operation) {
        case _ReloadOperation(:final invalidatedUris):
          await _executeReload(invalidatedUris);
        case _RestartOperation():
          await _executeRestart();
        case _RebuildOperation(:final files, :final announce):
          await _executeRebuild(files, announce: announce);
      }
    } on Object catch (error) {
      if (!_disposed) {
        _err.writeln(_clean('Hot reload error: $error'));
      }
    } finally {
      _operationInFlight = false;
      _drainQueue();
    }
  }

  Future<void> _executeReload(Set<Uri> invalidatedUris) async {
    var client = await _ensureConnectedClient();
    final devFsBase = _devFsBaseUri;
    final frontend = _frontend;
    final entry = _entry;
    if (client == null ||
        devFsBase == null ||
        frontend == null ||
        entry == null ||
        _disposed) {
      return;
    }

    String? isolateId;
    try {
      isolateId = await client.findMainIsolateId();
    } on Object {
      if (_disposed || !client.isClosed) rethrow;
      client = await _ensureConnectedClient();
      if (client == null || _disposed) return;
      isolateId = await client.findMainIsolateId();
    }
    if (_disposed) return;
    if (isolateId == null) {
      _err.writeln(
        _clean("No running isolate available. Press 'R' to hot restart."),
      );
      return;
    }

    final revisionSnapshot = Map<Uri, int>.of(_dirtyDartRevisions);
    final toInvalidate = <Uri>{...invalidatedUris, ...revisionSnapshot.keys};
    final result = await frontend.recompile(
      Uri.file(p.absolute(entry)).toString(),
      toInvalidate.toList(),
    );
    if (_disposed) return;
    if (!result.succeeded) {
      await frontend.reject();
      _printDiagnostics(result.diagnostics);
      return;
    }

    var deltaHandled = false;
    try {
      final missingSymbols = await _findMissingNativeSymbols(result.outputPath);
      if (_disposed) return;
      if (missingSymbols.isNotEmpty) {
        _printMissingSymbolsWarning(missingSymbols);
        await frontend.reject();
        deltaHandled = true;
        if (_autoRebuild) {
          _pendingRebuildFiles.addAll(missingSymbols);
          _schedule(_RebuildOperation(missingSymbols, announce: false));
        }
        return;
      }

      final bytes = await File(result.outputPath).readAsBytes();
      if (_disposed) return;
      final relativePath = 'reload_${++_reloadSequence}.dill';
      await client.putDevFsFile(_devFsName, relativePath, bytes);
      if (_disposed) return;
      final kernelPath = resolveDevFsKernelPath(devFsBase, relativePath);
      final outcome = await client.reloadKernel(isolateId, kernelPath);
      if (_disposed) return;

      switch (outcome) {
        case HotReloadSucceeded():
          await frontend.accept();
          deltaHandled = true;
          _clearSatisfiedRevisions(revisionSnapshot);
          _updateProjectSources(result);
          _out.writeln('Reloaded.');
        case HotReloadRejected(:final message):
          await frontend.reject();
          deltaHandled = true;
          _err.writeln(
            _clean("Hot reload rejected: $message\nPress 'R' to hot restart."),
          );
        case HotReloadFailed(:final message):
          await frontend.reject();
          deltaHandled = true;
          _err.writeln(_clean('Hot reload failed: $message'));
      }
    } finally {
      if (!deltaHandled && !_disposed) {
        try {
          await frontend.reject();
        } on Object {
          // Best-effort protocol resynchronization.
        }
      }
    }
  }

  Future<void> _executeRestart() async {
    final client = await _ensureConnectedClient();
    final devFsBase = _devFsBaseUri;
    final frontend = _frontend;
    final entry = _entry;
    if (client == null ||
        devFsBase == null ||
        frontend == null ||
        entry == null ||
        _disposed) {
      return;
    }

    if (_hasSharedLibraries) {
      _err.writeln(_nativeStaticStateNotice);
    }

    final entryUri = Uri.file(p.absolute(entry));
    final revisionSnapshot = Map<Uri, int>.of(_dirtyDartRevisions);
    final invalidated = <Uri>{
      ...revisionSnapshot.keys,
      ..._projectSourceUris,
      entryUri,
    };
    await frontend.reset();
    if (_disposed) return;
    final result = await frontend.recompile(
      entryUri.toString(),
      invalidated.toList(),
    );
    if (_disposed) return;
    if (!result.succeeded) {
      await frontend.reject();
      _printDiagnostics(result.diagnostics);
      return;
    }

    var deltaHandled = false;
    try {
      final missingSymbols = await _findMissingNativeSymbols(result.outputPath);
      if (_disposed) return;
      if (missingSymbols.isNotEmpty) {
        _printMissingSymbolsWarning(missingSymbols);
        await frontend.reject();
        deltaHandled = true;
        if (_autoRebuild) {
          _pendingRebuildFiles.addAll(missingSymbols);
          _schedule(_RebuildOperation(missingSymbols, announce: false));
        }
        return;
      }

      final bytes = await File(result.outputPath).readAsBytes();
      if (_disposed) return;
      final relativePath = 'restart_${++_reloadSequence}.dill';
      await client.putDevFsFile(_devFsName, relativePath, bytes);
      if (_disposed) return;
      final kernelPath = resolveDevFsKernelPath(devFsBase, relativePath);
      await client.hotRestart(kernelPath);
      if (_disposed) return;
      await frontend.accept();
      deltaHandled = true;
      _clearSatisfiedRevisions(revisionSnapshot);
      _updateProjectSources(result);
      _isolateState = IsolateLifecycleState.running;
      _out.writeln('Restarted.');
    } finally {
      if (!deltaHandled && !_disposed) {
        try {
          await frontend.reject();
        } on Object {
          // Best-effort protocol resynchronization.
        }
      }
    }
  }

  Future<void> _executeRebuild(
    List<String> files, {
    required bool announce,
  }) async {
    if (_quitRequested || _forceQuitRequested || _disposed) return;
    _pendingRebuildFiles.addAll(files);
    final client = await _ensureConnectedClient(allowDuringQuit: true);
    if (client == null || _rebuildExitSent || _disposed) return;
    _rebuildExitSent = true;
    if (announce) {
      _err.writeln(
        _clean(
          'Rebuild required after changes to: '
          '${_pendingRebuildFiles.join(', ')}. Exiting app to rebuild...',
        ),
      );
    }
    try {
      await client.requestExit();
    } on Object {
      // runFuture completion is the source of truth for return confirmation.
    }
  }

  void _clearSatisfiedRevisions(Map<Uri, int> snapshot) {
    for (final MapEntry(:key, :value) in snapshot.entries) {
      if (_dirtyDartRevisions[key] == value) {
        _dirtyDartRevisions.remove(key);
      }
    }
  }

  Future<List<String>> _findMissingNativeSymbols(String kernelPath) async {
    if (_initialExportedSymbols.isEmpty && _sdk == null) return const [];
    final symbols = await _inspectSymbols(kernelPath);
    final missing =
        symbols.where((s) => !_initialExportedSymbols.contains(s)).toList()
          ..sort();
    return missing;
  }

  Future<Set<String>> _inspectSymbols(String kernelPath) async {
    final sdk = _sdk;
    if (sdk == null) return const {};
    final tempDir = _ensureTempDir();
    final symbolsPath = p.join(tempDir.path, 'inspect_symbols.json');
    await _inspectKernel(
      sdk,
      kernelPath: kernelPath,
      writeNativeSymbols: symbolsPath,
      environment: _environment,
      start: _startProcess,
    );
    return _readSymbolsFile(symbolsPath);
  }

  void _printMissingSymbolsWarning(List<String> symbols) {
    _err.writeln(
      _clean(
        'A full rebuild is required: new @Native symbol(s) missing from the '
        'initial binary export table: ${symbols.join(', ')}.',
      ),
    );
  }

  void _printBanner(VmServiceUri uri) {
    _out.writeln('VM Service listening at ${uri.displayHttpUri}');
    if (uri.tlsFingerprint case final pin?) {
      _out.writeln('VM Service TLS SHA-256: $pin');
    }
    _out.writeln(_keyLegend);
  }

  void _printDiagnostics(List<String> diagnostics) {
    for (final line in diagnostics) {
      _err.writeln(_clean(line));
    }
  }

  void _updateProjectSources(FrontendCompileResult result) {
    final root = _projectRoot;
    for (final uri in result.addedSources) {
      if (uri.scheme != 'file') continue;
      if (root == null || p.isWithin(root, uri.toFilePath())) {
        _projectSourceUris.add(uri);
      }
    }
    for (final uri in result.removedSources) {
      _projectSourceUris.remove(uri);
    }
  }

  Directory _ensureTempDir() {
    if (_disposed) {
      throw StateError('HotReloadSession is disposed.');
    }
    return _tempDir ??= Directory.systemTemp.createTempSync(
      'dartbrew-hot-reload-',
    );
  }

  String _clean(String text) => _isErrorTty ? sanitizeTerminalText(text) : text;

  static String _formatFrontendError(FrontendSessionException error) {
    final detail = error.stderr.trim();
    return detail.isEmpty ? error.message : '${error.message}\n$detail';
  }

  static void _completeSignal(Completer<void>? completer) {
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  static Future<void> _bestEffortDeleteDevFs(
    VmServiceClientHandle client,
    String devFsName,
  ) async {
    try {
      await client.deleteDevFs(devFsName);
    } on Object {
      // Target VM may have already exited.
    }
  }

  Future<void> _dispose() async {
    if (_disposed) return;
    _disposed = true;
    _vmReady = false;
    _pendingOperation = null;
    _completeSignal(_cancelReconnect);

    await _actionSubscription?.cancel();
    _actionSubscription = null;
    await _watcherSubscription?.cancel();
    _watcherSubscription = null;
    await _logSubscription?.cancel();
    _logSubscription = null;
    await _clientDoneSubscription?.cancel();
    _clientDoneSubscription = null;

    final watcher = _watcher;
    _watcher = null;
    if (_ownsWatcher && watcher != null) {
      try {
        await watcher.dispose();
      } on Object {
        // Best-effort cleanup.
      }
    }

    final terminal = _terminal;
    _terminal = null;
    if (_ownsTerminal && terminal != null) {
      try {
        await terminal.dispose();
      } on Object {
        // Best-effort cleanup.
      }
    }

    final devTools = _devTools;
    _devTools = null;
    if (_ownsDevTools && devTools != null) {
      try {
        await devTools.dispose();
      } on Object {
        // Best-effort cleanup.
      }
    }

    final client = _client;
    _client = null;
    if (client != null) {
      if (_devFsBaseUri != null) {
        await _bestEffortDeleteDevFs(client, _devFsName);
      }
      try {
        await client.dispose();
      } on Object {
        // Best-effort cleanup.
      }
    }

    final frontend = _frontend;
    _frontend = null;
    if (frontend != null) {
      try {
        await frontend.quit();
      } on Object {
        // Ensure close() runs even if quit() fails.
      } finally {
        try {
          await frontend.close();
        } on Object {
          // Best-effort cleanup.
        }
      }
    }

    final activeOperation = _activeOperation;
    _activeOperation = null;
    if (activeOperation != null) {
      try {
        await activeOperation.timeout(const Duration(seconds: 2));
      } on Object {
        // Do not hang shutdown waiting on an unresponsive operation.
      }
    }

    final connectTask = _vmConnectTask;
    _vmConnectTask = null;
    if (connectTask != null) {
      try {
        await connectTask.timeout(const Duration(seconds: 2));
      } on Object {
        // Do not hang shutdown waiting on an unresponsive socket.
      }
    }

    final reconnectTask = _reconnectTask;
    _reconnectTask = null;
    if (reconnectTask != null) {
      try {
        await reconnectTask.timeout(const Duration(seconds: 2));
      } on Object {
        // Do not hang shutdown waiting on an unresponsive reconnect.
      }
    }

    final tempDir = _tempDir;
    _tempDir = null;
    if (tempDir != null && tempDir.existsSync()) {
      try {
        tempDir.deleteSync(recursive: true);
      } on FileSystemException {
        // Best-effort cleanup.
      }
    }
  }

  static Set<String> _readSymbolsFile(String path) {
    final file = File(path);
    if (!file.existsSync()) return const {};
    final Object? decoded;
    try {
      decoded = jsonDecode(file.readAsStringSync());
    } on FormatException {
      return const {};
    }
    if (decoded case {'symbols': final List<Object?> symbols}) {
      return {
        for (final symbol in symbols)
          if (symbol is String) symbol,
      };
    }
    return const {};
  }

  static File? _findPackageConfig(String? projectRoot) {
    if (projectRoot == null) return null;
    final file = File(p.join(projectRoot, '.dart_tool', 'package_config.json'));
    return file.existsSync() ? file : null;
  }

  static bool _pubspecDeclaresSharedLibraries(String projectRoot) {
    try {
      final (file: _, root: _, :dartbrew) = readDartbrewPubspec(projectRoot);
      final rawNative = dartbrew['native'];
      if (rawNative is YamlMap) {
        final shared = rawNative['shared_libraries'];
        return shared is YamlMap && shared.isNotEmpty;
      }
    } on FormatException {
      return false;
    } on FileSystemException {
      return false;
    }
    return false;
  }

  static bool _nativeAssetsHasSharedLibrary(String nativeAssetsPath) {
    final file = File(nativeAssetsPath);
    if (!file.existsSync()) return false;
    try {
      return file.readAsStringSync().contains('.so');
    } on FileSystemException {
      return false;
    }
  }
}

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../device/device_choice.dart';
import '../device/device_runner.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/console_device.dart';
import 'debug_log_formatter.dart';
import 'devtools_session.dart';
import 'hot_reload_session.dart';
import 'project_file_watcher.dart';
import 'terminal_key_controller.dart';
import 'vm_service_uri.dart';

typedef _LockSnapshot = ({String sha256, DateTime modified});

const _lockSelfWriteGrace = Duration(seconds: 1);

/// Supervises repeated build, upload, and hot-reload cycles for
/// `dartbrew run --link --watch`.
///
/// Owns one persistent terminal controller, one persistent project file
/// watcher, and one shared [DevToolsSession] across rebuild cycles. Always
/// verifies console return before launching a replacement build.
final class WatchSupervisor {
  final StringSink _out;
  final StringSink _err;
  final bool _isOutputTty;
  final bool _isErrorTty;
  final DebugLogLevel _defaultLogLevel;
  final bool _defaultShowTimestamps;
  final bool _hasSharedLibraries;
  final FrontendSessionStarter? _startFrontend;
  final VmServiceClientConnector? _connectVmService;
  final KernelInspector? _inspectKernel;
  final ProjectWatcherFactory _createWatcher;
  final TerminalControllerFactory _createTerminal;
  final DevToolsSession? _suppliedDevTools;
  final bool _ownsDevTools;

  final _cycleChanges = StreamController<FileChangeBatch>.broadcast();
  StreamSubscription<TerminalAction>? _terminalSubscription;
  StreamSubscription<FileChangeBatch>? _watcherSubscription;
  _BorrowedTerminal? _activeCycleTerminal;
  Completer<void>? _retrySignal;
  Future<void>? _devToolsRestartTask;

  String? _projectRoot;
  _LockSnapshot? _preBuildLockSnapshot;
  _LockSnapshot? _postBuildLockSnapshot;
  String? _suppressedLockSignature;
  DateTime? _buildCompletedAt;
  bool _isBuilding = false;
  bool _sessionActive = false;
  bool _editsSinceCycleStart = false;
  bool _quitRequested = false;
  bool _forceQuitRequested = false;
  bool _disposed = false;
  DebugLogLevel _logLevel = DebugLogLevel.all;
  bool _showTimestamps = false;

  WatchSupervisor({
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
    DevToolsSession? devTools,
  }) : _out = out,
       _err = err,
       _isOutputTty = isTty,
       _isErrorTty = isErrorTty ?? isTty,
       _defaultLogLevel = logLevel,
       _defaultShowTimestamps = showTimestamps,
       _hasSharedLibraries = hasSharedLibraries,
       _startFrontend = startFrontend,
       _connectVmService = connectVmService,
       _inspectKernel = inspectKernel,
       _createWatcher = createWatcher ?? createDefaultProjectWatcher,
       _createTerminal = createTerminal ?? createDefaultTerminalController,
       _suppliedDevTools = devTools,
       _ownsDevTools = devTools == null;

  /// Runs the supervised watch loop until the user quits, a non-recoverable
  /// console return/upload failure occurs, or discovery fails.
  Future<int> run({
    required DeviceRunner runner,
    required DeviceRunSettings settings,
    required String entry,
    String? fixture,
    List<String> appArguments = const [],
    int vmServicePort = 0,
    DebugLogLevel? logLevel,
    bool? showTimestamps,
  }) async {
    _resetState(
      projectRoot: settings.project,
      logLevel: logLevel ?? _defaultLogLevel,
      showTimestamps: showTimestamps ?? _defaultShowTimestamps,
    );

    final DeviceRunSettings pinnedSettings;
    try {
      pinnedSettings = await _resolvePinnedSettings(runner, settings);
    } on DartbrewException catch (error) {
      _err.writeln(_clean(error.message));
      return error.exitCode;
    }

    final terminal = _createTerminal();
    final watcher = _createWatcher(pinnedSettings.project);
    final devTools = _suppliedDevTools ?? DevToolsSession(start: runner.start);
    try {
      _terminalSubscription = terminal.actions.listen(_onTerminalAction);
      _watcherSubscription = watcher.changes.listen(
        (batch) => _onRawFileChanges(watcher, batch),
        onError: (Object error) {
          if (!_disposed) {
            _err.writeln(_clean('File watcher error: $error'));
          }
        },
      );
      await watcher.ready;

      var cycle = 0;
      while (!_quitRequested && !_forceQuitRequested) {
        cycle++;
        _editsSinceCycleStart = false;
        _isBuilding = true;
        _preBuildLockSnapshot = _readLockFileSnapshot(pinnedSettings.project);
        _postBuildLockSnapshot = null;
        _suppressedLockSignature = null;
        _buildCompletedAt = null;

        final tracker = _CycleTransportTracker(runner.linkTransport());
        final cycleRunner = _wrapRunner(runner, tracker);
        final cycleTerminal = _BorrowedTerminal();
        final cycleWatcher = _BorrowedWatcher(watcher, _cycleChanges.stream);
        final session = HotReloadSession(
          out: _out,
          err: _err,
          isTty: _isOutputTty,
          isErrorTty: _isErrorTty,
          logLevel: _logLevel,
          showTimestamps: _showTimestamps,
          hasSharedLibraries: _hasSharedLibraries,
          startFrontend: _startFrontend,
          connectVmService: _connectVmService,
          inspectKernel: _inspectKernel,
          watcher: cycleWatcher,
          terminal: cycleTerminal,
          devTools: devTools,
        );

        _activeCycleTerminal = cycleTerminal;
        _sessionActive = true;
        HotReloadSessionOutcome outcome;
        try {
          outcome = await session.runSupervised(
            runner: cycleRunner,
            settings: pinnedSettings,
            entry: entry,
            fixture: fixture,
            appArguments: appArguments,
            vmServicePort: vmServicePort,
            watch: true,
            autoRebuild: true,
            logLevel: _logLevel,
            showTimestamps: _showTimestamps,
            onInitialCompileComplete: () {
              _recordPostBuildLockSignature(pinnedSettings.project);
              _isBuilding = false;
            },
            onVmServiceUri: (uri) {
              _handleCycleVmService(
                uri: uri,
                sdk: cycleRunner.sdk,
                devTools: devTools,
                isFirstCycle: cycle == 1,
              );
            },
          );
        } on FormatException catch (error) {
          _err.writeln(_clean(error.message));
          outcome = const SessionExited(65);
        } on FileSystemException catch (error) {
          _err.writeln(_clean('$error'));
          outcome = const SessionExited(78);
        } on ProcessException catch (error) {
          _err.writeln(_clean(error.message));
          outcome = SessionExited(error.errorCode > 0 ? error.errorCode : 70);
        } finally {
          _sessionActive = false;
          _activeCycleTerminal = null;
          await cycleTerminal.close();
          if (_isBuilding) {
            _recordPostBuildLockSignature(pinnedSettings.project);
            _isBuilding = false;
          }
        }

        if (_forceQuitRequested) return 130;
        if (_quitRequested) {
          if (tracker.hasUnconfirmedLaunch ||
              (outcome is SessionExited && !tracker.canRelaunch)) {
            final exitCode = outcome is SessionExited ? outcome.exitCode : 1;
            _err.writeln(
              _clean(
                'Aborting watch mode: console return was not confirmed after '
                'upload. Check the console before running again.',
              ),
            );
            return exitCode == 0 ? 1 : exitCode;
          }
          return 0;
        }

        switch (outcome) {
          case RebuildRequested(:final files):
            if (!tracker.canRelaunch) {
              _err.writeln(
                _clean(
                  'Aborting auto-rebuild: console return was not confirmed. '
                  'Check the console before running again.',
                ),
              );
              return 1;
            }
            if (files.any((file) => file.toLowerCase() == 'pubspec.yaml')) {
              watcher.refreshRebuildPrefixes();
            }
            _out.writeln('Rebuilding and relaunching (${files.join(', ')})...');
            continue;

          case SessionExited(:final exitCode):
            if (tracker.hasUnconfirmedLaunch) {
              _err.writeln(
                _clean(
                  'Aborting watch mode: console return was not confirmed after '
                  'upload. Check the console before running again.',
                ),
              );
              return exitCode == 0 ? 1 : exitCode;
            }
            if (exitCode == 0 || exitCode == 130) {
              return exitCode;
            }
            if (_editsSinceCycleStart) {
              _out.writeln(
                'New changes detected during failed build; retrying...',
              );
              continue;
            }
            final failureKind = tracker.uploadSucceeded ? 'Run' : 'Build';
            _err.writeln(
              _clean(
                '$failureKind failed (exit code $exitCode). Waiting for file '
                'changes to rebuild (press q or Ctrl-C to quit)...',
              ),
            );
            final shouldRetry = await _waitForNextSaveOrQuit();
            if (_forceQuitRequested) return 130;
            if (_quitRequested || !shouldRetry) return 0;
            continue;
        }
      }
      return _forceQuitRequested ? 130 : 0;
    } finally {
      _disposed = true;
      await _terminalSubscription?.cancel();
      _terminalSubscription = null;
      await _watcherSubscription?.cancel();
      _watcherSubscription = null;
      final restartTask = _devToolsRestartTask;
      _devToolsRestartTask = null;
      if (restartTask != null) {
        try {
          await restartTask.timeout(const Duration(seconds: 2));
        } on Object {
          // Do not hang shutdown waiting on DevTools restart.
        }
      }
      try {
        await watcher.dispose();
      } on Object {
        // Best-effort cleanup.
      }
      try {
        await terminal.dispose();
      } on Object {
        // Best-effort cleanup.
      }
      if (_ownsDevTools) {
        try {
          await devTools.dispose();
        } on Object {
          // Best-effort cleanup.
        }
      }
      if (!_cycleChanges.isClosed) {
        await _cycleChanges.close();
      }
    }
  }

  void _resetState({
    required String projectRoot,
    required DebugLogLevel logLevel,
    required bool showTimestamps,
  }) {
    _projectRoot = projectRoot;
    _logLevel = logLevel;
    _showTimestamps = showTimestamps;
    _preBuildLockSnapshot = null;
    _postBuildLockSnapshot = null;
    _suppressedLockSignature = null;
    _buildCompletedAt = null;
    _isBuilding = false;
    _sessionActive = false;
    _editsSinceCycleStart = false;
    _quitRequested = false;
    _forceQuitRequested = false;
    _disposed = false;
    _activeCycleTerminal = null;
    _retrySignal = null;
    _devToolsRestartTask = null;
  }

  Future<DeviceRunSettings> _resolvePinnedSettings(
    DeviceRunner runner,
    DeviceRunSettings settings,
  ) async {
    if (settings.device is! DiscoverConsole) {
      return settings;
    }
    final address = await discoverConsole(
      runner.linkTransport(),
      wait: settings.wait,
      settle: runner.settle,
      prompt: _err,
    );
    return DeviceRunSettings(
      mode: settings.mode,
      device: ConsoleAt(address),
      paired: settings.paired,
      tls: settings.tls,
      wait: settings.wait,
      timeout: settings.timeout,
      hostPort: settings.hostPort,
      project: settings.project,
      offline: settings.offline,
      buildOnly: settings.buildOnly,
      buildOptions: settings.buildOptions,
      sdkPath: settings.sdkPath,
    );
  }

  DeviceRunner _wrapRunner(DeviceRunner base, _CycleTransportTracker tracker) =>
      DeviceRunner(
        start: base.start,
        environment: base.environment,
        transport: base.transport,
        linkTransport: () => tracker.transport,
        listenAddress: base.listenAddress,
        deadlines: base.deadlines,
        settle: base.settle,
        azaharHost: base.azaharHost,
        input: base.input,
      );

  void _onTerminalAction(TerminalAction action) {
    if (_disposed) return;
    if (_sessionActive) {
      if (action == TerminalAction.quit) {
        if (_quitRequested) {
          _forceQuitRequested = true;
        } else {
          _quitRequested = true;
        }
      } else if (action == TerminalAction.forceQuit) {
        _forceQuitRequested = true;
      }
      _activeCycleTerminal?.emit(action);
      return;
    }

    switch (action) {
      case TerminalAction.quit:
        if (_quitRequested) {
          _forceQuitRequested = true;
        } else {
          _quitRequested = true;
        }
        _wakeRetry();
      case TerminalAction.forceQuit:
        _forceQuitRequested = true;
        _wakeRetry();
      case TerminalAction.showHelp:
        _out.writeln(
          'Waiting for file changes to rebuild (press q or Ctrl-C to quit).',
        );
      case TerminalAction.hotReload:
      case TerminalAction.hotRestart:
      case TerminalAction.openDevTools:
        _out.writeln(
          'No running app. Save a file to retry the build, or press q to quit.',
        );
      case TerminalAction.clearScreen:
        if (_isOutputTty) {
          _out.write('\x1B[2J\x1B[H');
        }
    }
  }

  void _onRawFileChanges(ProjectWatcherHandle watcher, FileChangeBatch batch) {
    if (_disposed) return;
    final filtered = _filterLockSelfWrites(batch);
    if (filtered.isEmpty) return;

    if (filtered.rebuildRequiredFiles.any(
      (file) => file.toLowerCase() == 'pubspec.yaml',
    )) {
      watcher.refreshRebuildPrefixes();
    }

    _editsSinceCycleStart = true;
    if (_sessionActive) {
      _cycleChanges.add(filtered);
    } else {
      _wakeRetry();
    }
  }

  FileChangeBatch _filterLockSelfWrites(FileChangeBatch batch) {
    if (batch.rebuildRequiredFiles.isEmpty) return batch;
    final hasLock = batch.rebuildRequiredFiles.any(
      (file) => file.toLowerCase() == 'pubspec.lock',
    );
    if (!hasLock) return batch;

    var suppressLock = _isBuilding;
    if (!suppressLock) {
      final projectRoot = _projectRoot;
      if (projectRoot != null) {
        final current = _readLockFileSnapshot(projectRoot);
        final suppressed = _suppressedLockSignature;
        final post = _postBuildLockSnapshot;
        final completedAt = _buildCompletedAt;
        final withinGrace =
            completedAt != null &&
            DateTime.now().difference(completedAt) <= _lockSelfWriteGrace;
        if (current != null && suppressed != null) {
          _suppressedLockSignature = null;
          _postBuildLockSnapshot = null;
          if (current.sha256 == suppressed) {
            suppressLock = true;
          }
        } else if (current != null &&
            post != null &&
            withinGrace &&
            current.sha256 == post.sha256) {
          _postBuildLockSnapshot = null;
          suppressLock = true;
        }
      }
    }
    if (!suppressLock) return batch;

    return FileChangeBatch(
      dartFiles: batch.dartFiles,
      rebuildRequiredFiles: [
        for (final file in batch.rebuildRequiredFiles)
          if (file.toLowerCase() != 'pubspec.lock') file,
      ],
    );
  }

  void _recordPostBuildLockSignature(String projectRoot) {
    final post = _readLockFileSnapshot(projectRoot);
    _postBuildLockSnapshot = post;
    _buildCompletedAt = DateTime.now();
    if (post != null &&
        (post.sha256 != _preBuildLockSnapshot?.sha256 ||
            post.modified != _preBuildLockSnapshot?.modified)) {
      _suppressedLockSignature = post.sha256;
    }
  }

  static _LockSnapshot? _readLockFileSnapshot(String projectRoot) {
    final file = File(p.join(projectRoot, 'pubspec.lock'));
    if (!file.existsSync()) return null;
    try {
      final modified = file.lastModifiedSync();
      final digest = sha256.convert(file.readAsBytesSync()).toString();
      return (sha256: digest, modified: modified);
    } on FileSystemException {
      return null;
    }
  }

  Future<bool> _waitForNextSaveOrQuit() async {
    if (_quitRequested || _forceQuitRequested) return false;
    final waiter = _retrySignal = Completer<void>();
    await waiter.future;
    _retrySignal = null;
    return !_quitRequested && !_forceQuitRequested;
  }

  void _wakeRetry() {
    final waiter = _retrySignal;
    if (waiter != null && !waiter.isCompleted) {
      waiter.complete();
    }
  }

  void _handleCycleVmService({
    required VmServiceUri uri,
    required NativeSdk? sdk,
    required DevToolsSession devTools,
    required bool isFirstCycle,
  }) {
    if (isFirstCycle || !devTools.isRunning || sdk == null) return;
    if (devTools.activeUri?.displayHttpUri == uri.displayHttpUri &&
        devTools.activeUri?.tlsFingerprint == uri.tlsFingerprint) {
      return;
    }
    final outFormatter = DebugLogFormatter(
      level: _logLevel,
      showTimestamps: _showTimestamps,
      sanitize: _isOutputTty,
    );
    final errFormatter = DebugLogFormatter(
      level: _logLevel,
      showTimestamps: _showTimestamps,
      sanitize: _isErrorTty,
    );
    _devToolsRestartTask = devTools
        .start(
          sdk: sdk,
          vmServiceUri: uri,
          onStdout: (line) {
            if (!_disposed) _out.writeln(outFormatter.formatStdout(line));
          },
          onStderr: (line) {
            if (!_disposed) _err.writeln(errFormatter.formatStderr(line));
          },
        )
        .then(
          (started) {
            if (started && !_disposed) {
              _out.writeln('DevTools restarted for ${uri.displayHttpUri}');
            }
          },
          onError: (Object error) {
            if (!_disposed) {
              _err.writeln(
                _clean('Failed to restart DevTools: ${uri.redact('$error')}'),
              );
            }
          },
        );
  }

  String _clean(String text) => _isErrorTty ? sanitizeTerminalText(text) : text;
}

final class _BorrowedWatcher implements ProjectWatcherHandle {
  final ProjectWatcherHandle _owner;
  final Stream<FileChangeBatch> _stream;

  const _BorrowedWatcher(this._owner, this._stream);

  @override
  Future<void> get ready => _owner.ready;

  @override
  Stream<FileChangeBatch> get changes => _stream;

  @override
  void refreshRebuildPrefixes() => _owner.refreshRebuildPrefixes();

  @override
  Future<void> dispose() async {}
}

final class _BorrowedTerminal implements TerminalControllerHandle {
  final _controller = StreamController<TerminalAction>.broadcast();

  void emit(TerminalAction action) {
    if (!_controller.isClosed) {
      _controller.add(action);
    }
  }

  @override
  Stream<TerminalAction> get actions => _controller.stream;

  Future<void> close() async {
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }

  @override
  Future<void> dispose() async {}
}

final class _CycleTransportTracker {
  bool _uploadAttempted = false;
  bool _uploadSucceeded = false;
  bool _returnConfirmed = false;
  late final DeviceTransport transport;

  _CycleTransportTracker(DeviceTransport inner) {
    transport = switch (inner) {
      final SplitKernelTransport split => _TrackingSplitTransport(split, this),
      final ReturningTransport returning => _TrackingReturningTransport(
        returning,
        this,
      ),
      _ => _TrackingPlainTransport(inner, this),
    };
  }

  bool get uploadSucceeded => _uploadSucceeded;

  bool get canRelaunch => !_uploadAttempted || _returnConfirmed;

  bool get hasUnconfirmedLaunch =>
      _uploadAttempted && (!_uploadSucceeded || !_returnConfirmed);
}

final class _TrackingPlainTransport implements DeviceTransport {
  final DeviceTransport _inner;
  final _CycleTransportTracker _tracker;

  const _TrackingPlainTransport(this._inner, this._tracker);

  @override
  Stream<InternetAddress> discover(Duration wait) => _inner.discover(wait);

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    _tracker._uploadAttempted = true;
    await _inner.upload(
      device,
      app,
      arguments: arguments,
      onProgress: onProgress,
    );
    _tracker._uploadSucceeded = true;
  }
}

final class _TrackingReturningTransport implements ReturningTransport {
  final ReturningTransport _inner;
  final _CycleTransportTracker _tracker;

  const _TrackingReturningTransport(this._inner, this._tracker);

  @override
  Stream<InternetAddress> discover(Duration wait) => _inner.discover(wait);

  @override
  String discoveryPrompt(Duration wait) => _inner.discoveryPrompt(wait);

  @override
  String notFoundMessage(Duration wait) => _inner.notFoundMessage(wait);

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    _tracker._uploadAttempted = true;
    await _inner.upload(
      device,
      app,
      arguments: arguments,
      onProgress: onProgress,
    );
    _tracker._uploadSucceeded = true;
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    await _inner.waitForReturn(device, runId);
    _tracker._returnConfirmed = true;
  }
}

final class _TrackingSplitTransport implements SplitKernelTransport {
  final SplitKernelTransport _inner;
  final _CycleTransportTracker _tracker;

  const _TrackingSplitTransport(this._inner, this._tracker);

  @override
  Stream<InternetAddress> discover(Duration wait) => _inner.discover(wait);

  @override
  String discoveryPrompt(Duration wait) => _inner.discoveryPrompt(wait);

  @override
  String notFoundMessage(Duration wait) => _inner.notFoundMessage(wait);

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    _tracker._uploadAttempted = true;
    await _inner.upload(
      device,
      app,
      arguments: arguments,
      onProgress: onProgress,
    );
    _tracker._uploadSucceeded = true;
  }

  @override
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    _tracker._uploadAttempted = true;
    await _inner.uploadSplitJit(
      device,
      runner: runner,
      kernel: kernel,
      arguments: arguments,
      onProgress: onProgress,
    );
    _tracker._uploadSucceeded = true;
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    await _inner.waitForReturn(device, runId);
    _tracker._returnConfirmed = true;
  }
}

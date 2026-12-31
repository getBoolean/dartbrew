import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import '../device/device.dart';
import '../device/device_choice.dart';
import '../device/device_runner.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../hot_reload/debug_log_formatter.dart';
import '../hot_reload/hot_reload_session.dart';
import '../hot_reload/watch_supervisor.dart';
import '../process/process.dart';
import '../targets/ctr/azahar.dart';
import '../targets/ctr/netloader.dart';
import '../targets/ctr/paired_link.dart';
import '../targets/ctr/pipeline.dart' show BuildMode;
import 'run_target.dart';

export '../device/device_runner.dart'
    show
        DeviceRun,
        DeviceRunSettings,
        DeviceRunner,
        addDeviceRunOptions,
        defaultHostPort;

/// The `run` command, ready for `CommandRunner.addCommand`.
///
/// See [DeviceRunner] for [start], [transport], [listenAddress],
/// [deadlines], [settle], [azaharHost] and [input]. Program stdout and the
/// `--verdict` JSON go to [out]; program stderr, prompts and messages go to
/// [err].
Command<int> runCommand({
  Map<String, String>? environment,
  ProcessStarter start = startProcess,
  DeviceTransport Function() transport = NetloaderClient.new,
  DeviceTransport Function() linkTransport = PairedLink.new,
  InternetAddress? listenAddress,
  RunDeadlines deadlines = const RunDeadlines(),
  Duration settle = const Duration(seconds: 1),
  AzaharHost? azaharHost,
  Stream<List<int>> Function()? input,
  bool Function()? hasTerminal,
  bool Function()? isOutputTty,
  bool Function()? isErrorTty,
  HotReloadSession? hotReloadSession,
  WatchSupervisor? watchSupervisor,
  StringSink? out,
  StringSink? err,
}) => _RunCommand(
  DeviceRunner(
    start: start,
    environment: environment,
    transport: transport,
    linkTransport: linkTransport,
    listenAddress: listenAddress,
    deadlines: deadlines,
    settle: settle,
    azaharHost: azaharHost,
    input: input,
  ),
  hasTerminal ?? (() => stdin.hasTerminal),
  isOutputTty ?? (() => stdout.hasTerminal),
  isErrorTty ?? (() => stderr.hasTerminal),
  hotReloadSession,
  watchSupervisor,
  out ?? stdout,
  err ?? stderr,
);

class _RunCommand extends Command<int> {
  final DeviceRunner _runner;
  final bool Function() _hasTerminal;
  final bool Function() _isOutputTty;
  final bool Function() _isErrorTty;
  final HotReloadSession? _hotReloadSession;
  final WatchSupervisor? _watchSupervisor;
  final StringSink _out;
  final StringSink _err;

  @override
  final ArgParser argParser = ArgParser(allowTrailingOptions: false);

  _RunCommand(
    this._runner,
    this._hasTerminal,
    this._isOutputTty,
    this._isErrorTty,
    this._hotReloadSession,
    this._watchSupervisor,
    this._out,
    this._err,
  ) {
    addDeviceRunOptions(argParser);
    argParser
      ..addFlag(
        'verdict',
        negatable: false,
        help:
            'Print the run\'s verdict as JSON and write run.json and verdict.json next to the '
            'build.',
      )
      ..addFlag(
        'hot-reload',
        help:
            'Enable interactive hot reload and hot restart on JIT console runs. '
            'Defaults to on in a terminal.',
      )
      ..addFlag(
        'watch',
        negatable: false,
        help: 'Watch project files and trigger reload or restart on save.',
      )
      ..addOption(
        'vm-service-port',
        valueHelp: 'port',
        help: 'TCP port for the console VM Service (0 for automatic).',
      )
      ..addOption(
        'log-level',
        allowed: const ['all', 'info', 'warning', 'severe'],
        defaultsTo: 'all',
        help: 'Minimum severity level for streamed VM Service log records.',
      )
      ..addFlag(
        'timestamps',
        negatable: false,
        help: 'Prefix streamed output and logs with local timestamps.',
      );
  }

  @override
  String get name => 'run';

  @override
  String get description => 'Run a Dart program on a device.';

  @override
  String get invocation =>
      'dartbrew run [arguments] [<entry.dart> | <package>[:<executable>] [<program-args...>]]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final parsedSettings = DeviceRunSettings.parse(
      args,
      usage,
      globalResults: globalResults,
    );
    if (parsedSettings.buildOnly && args.flag('verdict')) {
      throw UsageException(
        '--build-only cannot be combined with --verdict.',
        usage,
      );
    }
    final explicitHotReload = args.wasParsed('hot-reload')
        ? args.flag('hot-reload')
        : null;
    final watch = args.flag('watch');
    final rawVmServicePort = args.option('vm-service-port');
    final vmServicePort = switch (rawVmServicePort) {
      null => 0,
      final raw => _parseVmServicePort(raw, usage),
    };
    final requestsHotReloadFeature =
        explicitHotReload == true || watch || rawVmServicePort != null;
    if (explicitHotReload == false && (watch || rawVmServicePort != null)) {
      throw UsageException(
        '--no-hot-reload cannot be combined with --watch or --vm-service-port.',
        usage,
      );
    }
    if (requestsHotReloadFeature) {
      if (parsedSettings.mode == BuildMode.aot) {
        throw UsageException(
          'Hot reload options cannot be combined with --mode aot.',
          usage,
        );
      }
      if (parsedSettings.device is Azahar) {
        throw UsageException(
          'Hot reload options cannot be combined with -d azahar.',
          usage,
        );
      }
      if (args.flag('verdict')) {
        throw UsageException(
          'Hot reload options cannot be combined with --verdict.',
          usage,
        );
      }
      if (parsedSettings.buildOnly) {
        throw UsageException(
          'Hot reload options cannot be combined with --build-only.',
          usage,
        );
      }
    }
    final isTty = _hasTerminal();
    final enableHotReload =
        explicitHotReload ??
        (parsedSettings.mode == BuildMode.jit &&
            parsedSettings.device is! Azahar &&
            !args.flag('verdict') &&
            !parsedSettings.buildOnly &&
            (isTty || watch || rawVmServicePort != null));
    final logLevel = DebugLogLevel.values.byName(args.option('log-level')!);
    final showTimestamps = args.flag('timestamps');
    final (:target, :appArguments) = parseRunTarget(args.rest, usage);
    final resolved = await resolveRunTarget(
      target: target,
      project: parsedSettings.project,
      explicitProjectDirectory: args.option('project-directory') != null,
      explicitPackagesPath: parsedSettings.buildOptions.packagesPath,
      offline: parsedSettings.offline,
      sdkPath: parsedSettings.sdkPath,
      start: _runner.start,
      usage: usage,
    );
    final settings = parsedSettings.withProject(resolved.project);

    if (settings.buildOnly) {
      try {
        await _runner.build(
          settings,
          entry: resolved.entry,
          fixture: resolved.fixture,
          appArguments: appArguments,
          err: _err,
        );
      } on DartbrewException catch (error) {
        _err.writeln(error.message);
        return error.exitCode;
      }
      return 0;
    }

    if (enableHotReload) {
      if (watch && settings.paired) {
        final supervisor =
            _watchSupervisor ??
            WatchSupervisor(
              out: _out,
              err: _err,
              isTty: _isOutputTty(),
              isErrorTty: _isErrorTty(),
              logLevel: logLevel,
              showTimestamps: showTimestamps,
            );
        return supervisor.run(
          runner: _runner,
          settings: settings,
          entry: resolved.entry,
          fixture: resolved.fixture,
          appArguments: appArguments,
          vmServicePort: vmServicePort,
          logLevel: logLevel,
          showTimestamps: showTimestamps,
        );
      }
      final session =
          _hotReloadSession ??
          HotReloadSession(
            out: _out,
            err: _err,
            isTty: _isOutputTty(),
            isErrorTty: _isErrorTty(),
            logLevel: logLevel,
            showTimestamps: showTimestamps,
          );
      return session.run(
        runner: _runner,
        settings: settings,
        entry: resolved.entry,
        fixture: resolved.fixture,
        appArguments: appArguments,
        vmServicePort: vmServicePort,
        watch: watch,
        logLevel: logLevel,
        showTimestamps: showTimestamps,
      );
    }

    final DeviceRun run;
    try {
      run = await _runner(
        settings,
        entry: resolved.entry,
        fixture: resolved.fixture,
        appArguments: appArguments,
        onOutput: _out.writeln,
        onError: _err.writeln,
        err: _err,
      );
    } on DartbrewException catch (error) {
      _err.writeln(error.message);
      return error.exitCode;
    }
    final result = run.result;
    if (result.exit.message case final message?) _err.writeln(message);
    if (args.flag('verdict')) {
      _out.writeln(run.writeVerdict());
    }
    return result.exit.code;
  }

  int _parseVmServicePort(String raw, String usage) {
    final parsed = int.tryParse(raw);
    if (parsed == null || parsed < 0 || parsed > 65535) {
      throw UsageException(
        '--vm-service-port must be an integer from 0 to 65535.',
        usage,
      );
    }
    return parsed;
  }
}

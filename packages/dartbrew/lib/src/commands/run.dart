import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import '../device/device.dart';
import '../device/device_runner.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../process/process.dart';
import '../targets/ctr/azahar.dart';
import '../targets/ctr/netloader.dart';
import '../targets/ctr/paired_link.dart';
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
  out ?? stdout,
  err ?? stderr,
);

class _RunCommand extends Command<int> {
  final DeviceRunner _runner;
  final StringSink _out;
  final StringSink _err;

  @override
  final ArgParser argParser = ArgParser(allowTrailingOptions: false);

  _RunCommand(this._runner, this._out, this._err) {
    addDeviceRunOptions(argParser);
    argParser.addFlag(
      'verdict',
      negatable: false,
      help:
          'Print the run\'s verdict as JSON and write run.json and verdict.json next to the '
          'build.',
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
}

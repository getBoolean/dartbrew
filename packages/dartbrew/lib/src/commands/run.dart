import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../device/device.dart';
import '../device/device_runner.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../process/process.dart';
import '../targets/ctr/azahar.dart';
import '../targets/ctr/netloader.dart';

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
/// [deadlines], [settle], [azaharHost] and [input]. Program output and the
/// `--verdict` JSON go to [out]; prompts and messages go to [err].
Command<int> runCommand({
  Map<String, String>? environment,
  ProcessStarter start = startProcess,
  DeviceTransport Function() transport = NetloaderClient.new,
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
          'Print the run\'s verdict as JSON and write run.json next to the '
          'build.',
    );
  }

  @override
  String get name => 'run';

  @override
  String get description => 'Run a Dart program on a device.';

  @override
  String get invocation =>
      'dartbrew run [arguments] [<entry.dart> [<program-args...>]]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final settings = DeviceRunSettings.parse(args, usage);
    final path = args.rest.isEmpty
        ? p.join(settings.project, 'bin', 'main.dart')
        : args.rest.first;
    final appArguments = args.rest.length > 1
        ? args.rest.sublist(1)
        : const <String>[];
    if (!File(path).existsSync()) {
      throw UsageException('No entrypoint at $path.', usage);
    }
    final entry = File(path).resolveSymbolicLinksSync();
    if (!p.isWithin(settings.project, entry)) {
      throw UsageException(
        'The entrypoint must be inside the project directory.',
        usage,
      );
    }

    final DeviceRun run;
    try {
      run = await _runner(
        settings,
        entry: entry,
        appArguments: appArguments,
        onOutput: _out.writeln,
        err: _err,
      );
    } on DartbrewException catch (error) {
      _err.writeln(error.message);
      return error.exitCode;
    }
    final result = run.result;
    if (result.exit.message case final message?) _err.writeln(message);
    if (args.flag('verdict')) {
      run.identity.writeRunRecord(run.output.path);
      _out.writeln(
        jsonEncode({
          'outcome': result.verdict.outcome.name,
          'reason': result.verdict.reason,
          'run_id': run.identity.runId,
          'artifact_sha256': run.identity.artifactSha256,
          'exit_code': ?result.verdict.exitCode,
        }),
      );
    }
    return result.exit.code;
  }
}

import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import 'commands/analyze.dart';
import 'commands/attach.dart';
import 'commands/compile.dart';
import 'commands/create.dart';
import 'commands/devices.dart';
import 'commands/devtools.dart';
import 'commands/doctor.dart';
import 'commands/ffigen.dart';
import 'commands/logs.dart';
import 'commands/passthrough.dart';
import 'commands/run.dart';
import 'commands/test.dart';
import 'errors.dart';
import 'hot_reload/debug_log_formatter.dart' show sanitizeTerminalText;
import 'sdk/sdk.dart';
import 'targets/ctr/frontend_session.dart' show FrontendSessionException;

/// The version injected at compile time with `-DDARTBREW_VERSION=<version>`.
const version = String.fromEnvironment(
  'DARTBREW_VERSION',
  defaultValue: 'development',
);

final class _DartbrewCommandRunner extends CommandRunner<int> {
  final StringSink _out;

  _DartbrewCommandRunner({StringSink? out})
    : _out = out ?? stdout,
      super(
        'dartbrew',
        'A command-line utility for building, running and testing Dart '
            'programs on homebrew targets.',
      ) {
    argParser.addFlag(
      'version',
      negatable: false,
      help: 'Print the dartbrew version.',
    );
    addSdkOption(argParser);
  }

  @override
  Future<int?> runCommand(ArgResults topLevelResults) async {
    if (topLevelResults.flag('version') && topLevelResults.command == null) {
      _out.writeln(version);
      return 0;
    }
    return super.runCommand(topLevelResults);
  }
}

CommandRunner<int> createRunner({StringSink? out}) {
  final runner = _DartbrewCommandRunner(out: out)
    ..addCommand(createCommand())
    ..addCommand(compileCommand())
    // The terminal's stdin becomes the app's stdin (R3). It is opened
    // only when an app connects.
    ..addCommand(runCommand(input: () => stdin))
    ..addCommand(
      testCommand(
        input: () => stdin,
        // Ctrl-C still ends the report with its done event.
        interrupts: ProcessSignal.sigint.watch,
      ),
    )
    ..addCommand(devicesCommand())
    ..addCommand(devtoolsCommand())
    ..addCommand(logsCommand())
    ..addCommand(attachCommand())
    ..addCommand(ffigenCommand())
    ..addCommand(analyzeCommand())
    ..addCommand(DoctorCommand());
  passthroughCommands().forEach(runner.addCommand);
  return runner;
}

/// Runs dartbrew and returns its exit code.
///
/// Usage errors exit 64, malformed input 65, file-system errors 78, a
/// [DartbrewException] with its own code, and a failed child process with
/// its own code (70 when it has none).
Future<int> runCli(List<String> arguments) async {
  try {
    final rewritten = rewriteDirectFileInvocation(
      forwardHelpArguments(arguments),
    );
    return await createRunner().run(rewritten) ?? 0;
  } on UsageException catch (error) {
    stderr.writeln('${error.message}\n${error.usage}');
    return 64;
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    return 65;
  } on FileSystemException catch (error) {
    stderr.writeln(error);
    return 78;
  } on DartbrewException catch (error) {
    stderr.writeln(
      stderr.hasTerminal ? sanitizeTerminalText(error.message) : error.message,
    );
    return error.exitCode;
  } on FrontendSessionException catch (error) {
    final detail = error.stderr.trim();
    final raw = detail.isEmpty ? error.message : '${error.message}\n$detail';
    stderr.writeln(stderr.hasTerminal ? sanitizeTerminalText(raw) : raw);
    final code = error.exitCode;
    return code != null && code > 0 ? code : 1;
  } on ProcessException catch (error) {
    stderr.writeln(error.message);
    return error.errorCode > 0 ? error.errorCode : 70;
  }
}

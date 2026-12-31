import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../process/process.dart';
import '../sdk/sdk.dart';

/// `dart` commands that run unchanged through the bundled host Dart.
const passthroughNames = ['pub', 'format', 'fix', 'doc', 'info'];

/// `dart` commands that dartbrew does not support for the CTR target.
const unsupportedNames = [
  'build',
  'install',
  'installed',
  'uninstall',
  'migrate',
];

/// The passthrough and known-unsupported commands, ready for
/// `CommandRunner.addCommand`.
///
/// [start] launches the host Dart. [sdkDir] chooses the SDK directory and
/// defaults to the directory containing dartbrew.
List<Command<int>> passthroughCommands({
  ProcessStarter start = startProcess,
  String Function()? sdkDir,
}) => [
  for (final name in passthroughNames)
    _PassthroughCommand(name, start, sdkDir ?? _defaultSdkDirectory),
  for (final name in unsupportedNames) _UnsupportedCommand(name),
];

String _defaultSdkDirectory() => p.dirname(Platform.resolvedExecutable);

int _skipLeadingGlobalOptions(List<String> arguments) {
  var i = 0;
  while (i < arguments.length) {
    final arg = arguments[i];
    if (arg == '--sdk' && i + 1 < arguments.length) {
      i += 2;
      continue;
    }
    if (arg.startsWith('--sdk=')) {
      i += 1;
      continue;
    }
    break;
  }
  return i;
}

/// Rewrites `help <passthrough command> [<subcommand...>]` (optionally after
/// leading root options like `--sdk`) to `<command> [<subcommand...>] --help`,
/// and `help compile exe` to `help compile`, so help matches official `dart`.
/// Returns [arguments] otherwise.
List<String> forwardHelpArguments(List<String> arguments) {
  final start = _skipLeadingGlobalOptions(arguments);
  if (start + 1 < arguments.length && arguments[start] == 'help') {
    final target = arguments[start + 1];
    if (passthroughNames.contains(target)) {
      return [
        ...arguments.sublist(0, start),
        ...arguments.sublist(start + 1),
        '--help',
      ];
    }
    if (target == 'compile' &&
        start + 2 == arguments.length - 1 &&
        arguments[start + 2] == 'exe') {
      return [...arguments.sublist(0, start), 'help', 'compile'];
    }
  }
  return arguments;
}

/// Rewrites direct `.dart` file invocations (optionally after leading root
/// `--sdk` options) to `run <entry>.dart ...rest` so `dartbrew <file.dart>`
/// behaves like `dartbrew run <file.dart>`. Returns [arguments] otherwise.
List<String> rewriteDirectFileInvocation(List<String> arguments) {
  final start = _skipLeadingGlobalOptions(arguments);
  if (start >= arguments.length || arguments[start].startsWith('-')) {
    return arguments;
  }
  if (!arguments[start].endsWith('.dart')) return arguments;
  return [...arguments.sublist(0, start), 'run', ...arguments.sublist(start)];
}

class _PassthroughCommand extends Command<int> {
  @override
  final String name;
  final ProcessStarter _start;
  final String Function() _sdkDir;

  _PassthroughCommand(this.name, this._start, this._sdkDir);

  @override
  final ArgParser argParser = ArgParser.allowAnything();

  @override
  String get description => 'Run "dart $name" with the bundled Dart SDK.';

  @override
  Future<int> run() async {
    final sdk = await NativeSdk.load(
      globalSdkOption(globalResults) ?? _sdkDir(),
      quick: true,
    );
    final process = await _start(sdk.tool('dart'), [
      name,
      ...argResults!.arguments,
    ], mode: ProcessStartMode.inheritStdio);
    return process.exitCode;
  }
}

class _UnsupportedCommand extends Command<int> {
  @override
  final String name;

  _UnsupportedCommand(this.name);

  @override
  final ArgParser argParser = ArgParser.allowAnything();

  @override
  bool get hidden => true;

  @override
  String get description => '"dart $name" is not supported for the CTR target.';

  @override
  int run() => throw UsageException(
    '"$name" is not supported for the CTR target.',
    usage,
  );
}

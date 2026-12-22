import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../cache/native_directory.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/package.dart';
import '../targets/ctr/pipeline.dart';
import '../targets/ctr/project_pubspec.dart';
import 'define_option.dart';
import 'target_option.dart';

/// The `compile` command, for registration in the runner.
Command<int> compileCommand({ProcessStarter start = startProcess}) =>
    CompileCommand(start: start);

/// Compiles a Dart program for a build target and stages it for a manual
/// SD-card run.
class CompileCommand extends Command<int> {
  @override
  String get name => 'compile';

  @override
  String get description => 'Compile a Dart program for a build target.';

  @override
  String get invocation => 'dartbrew compile [arguments] <entry.dart>';

  final ProcessStarter _start;
  final Map<String, String>? environment;
  final IOSink? _out;

  /// [out] receives the success message; it defaults to standard output.
  CompileCommand({
    ProcessStarter start = startProcess,
    IOSink? out,
    this.environment,
  }) : _start = start,
       _out = out {
    addTargetOption(argParser);
    argParser
      ..addOption(
        'mode',
        help: 'How the program is compiled.',
        allowed: [for (final mode in BuildMode.values) mode.name],
        allowedHelp: {
          'aot': 'Ahead-of-time snapshot linked into the application.',
          'jit': 'Kernel file run by the JIT VM; skips the snapshot stage.',
        },
        defaultsTo: BuildMode.aot.name,
      )
      ..addOption(
        'output',
        abbr: 'o',
        help: 'New directory to write the application into.',
        valueHelp: 'dir',
      )
      ..addOption(
        'project-directory',
        help: "The project's root; defaults to the entrypoint's directory.",
        valueHelp: 'dir',
      )
      ..addFlag(
        'offline',
        negatable: false,
        help: 'Resolve packages using only the local pub cache.',
      )
      ..addOption('fixture', hide: true);
    addDefineOption(argParser);
    addSdkOption(argParser);
  }

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.length != 1 || args.option('output') == null) {
      throw UsageException(
        'compile requires one entrypoint and --output.',
        usage,
      );
    }
    final defines = parseDefineOption(args, usage);
    final sdk = await NativeSdk.load(sdkDirectory(args));
    final entry = File(args.rest.single).resolveSymbolicLinksSync();
    final project = Directory(
      args.option('project-directory') ?? findOwningProject(entry),
    ).resolveSymbolicLinksSync();
    if (!p.isWithin(project, entry)) {
      throw UsageException(
        'The entrypoint must be inside the project directory.',
        usage,
      );
    }
    final output = Directory(p.normalize(p.absolute(args.option('output')!)));
    if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException(
        'Output already exists; choose a new directory',
        output.path,
      );
    }
    final resolvedOutput = _resolveOutputPath(output.path);
    if (p.equals(sdk.root, resolvedOutput) ||
        p.isWithin(sdk.root, resolvedOutput)) {
      throw const FormatException('Compile output must be outside the SDK.');
    }
    final fixture = args.option('fixture') ?? fixtureFor(project, entry);
    if (!fixturePattern.hasMatch(fixture)) {
      throw const FormatException(
        'Fixture must contain 1-64 letters, digits, underscores or hyphens.',
      );
    }
    output.parent.createSync(recursive: true);
    createDirectoryExclusively(output.path);
    final work = Directory(p.join(output.path, 'work'))..createSync();
    final CtrBuild build;
    try {
      build = await buildCtrApplication(
        CtrBuildRequest(
          sdk: sdk,
          project: project,
          entry: entry,
          mode: BuildMode.values.byName(args.option('mode')!),
          fixture: fixture,
          work: work,
          application: File(p.join(output.path, 'application.3dsx')),
          offline: args.flag('offline'),
          defines: defines,
          start: _start,
          environment: environment,
        ),
      );
    } catch (_) {
      // Retain work logs when a build stage ran, but remove an empty output
      // directory created before pre-stage validation failed.
      if (!File(p.join(work.path, 'commands.json')).existsSync() &&
          output.existsSync()) {
        output.deleteSync(recursive: true);
      }
      rethrow;
    }
    packageCtrApplication(sdk, build, output);
    final out = _out ?? stdout;
    out.writeln('Built ${build.application.path}');
    out.writeln(
      'Copy the contents of ${p.join(output.path, 'SDROOT')} to the root of '
      'the SD card, then launch the app from Homebrew Launcher.',
    );
    return 0;
  }
}

/// Resolves symbolic links on the nearest existing ancestor of [path] and
/// rejoins any not-yet-created trailing segments so symlinked ancestors cannot
/// bypass containment checks.
String _resolveOutputPath(String path) {
  final trailing = <String>[];
  var current = p.normalize(p.absolute(path));
  while (FileSystemEntity.typeSync(current) == FileSystemEntityType.notFound) {
    final parent = p.dirname(current);
    if (parent == current) return current;
    trailing.add(p.basename(current));
    current = parent;
  }
  final resolvedAncestor = FileSystemEntity.isDirectorySync(current)
      ? Directory(current).resolveSymbolicLinksSync()
      : File(current).resolveSymbolicLinksSync();
  return p.normalize(p.joinAll([resolvedAncestor, ...trailing.reversed]));
}

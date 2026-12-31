import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../cache/native_directory.dart';
import '../process/process.dart';
import '../process/stage_runner.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/package.dart';
import '../targets/ctr/pipeline.dart';
import '../targets/ctr/project_pubspec.dart';
import 'build_options.dart';
import 'target_option.dart';

const _compileOutputChildren = {
  'artifact.json',
  'run.json',
  'application.3dsx',
  'lib',
  'SDROOT',
  'work',
};
const _maxArtifactJsonBytes = 64 * 1024;

/// The `compile` command, for registration in the runner.
Command<int> compileCommand({ProcessStarter start = startProcess}) =>
    CompileCommand(start: start);

/// Compiles a Dart program for a build target and stages it for a manual
/// SD-card run.
///
/// `compile` and `compile exe` build an app. `compile kernel` builds a Dart
/// kernel file for use with Isolate.spawnUri in a JIT app.
class CompileCommand extends Command<int> {
  @override
  String get name => 'compile';

  @override
  String get description =>
      'Compile a CTR application or a kernel file for a JIT isolate.';

  @override
  String get invocation =>
      'dartbrew compile [exe|kernel] [arguments] <entry.dart>';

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
        help: 'Application output directory or, for kernel, a .dill file.',
        valueHelp: 'path',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Replace a previously compiled application or kernel.',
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
    addBuildOptions(argParser);
    addSdkOption(argParser);
  }

  @override
  Future<int> run() async {
    final args = argResults!;
    final kind =
        args.rest.isNotEmpty &&
            const {'exe', 'kernel'}.contains(args.rest.first) &&
            (args.rest.length > 1 || !File(args.rest.first).existsSync())
        ? args.rest.first
        : null;
    final rest = kind == null ? args.rest : args.rest.sublist(1);
    final outputArg = args.option('output');
    if (rest.length != 1 || outputArg == null) {
      throw UsageException(
        'compile requires one entrypoint and --output.',
        usage,
      );
    }
    final buildOptions = parseBuildOptions(args, usage);
    if (kind == 'kernel' && buildOptions.bundlePackageConfig != null) {
      throw UsageException(
        'compile kernel cannot bundle package_config.json. Set '
        '--bundle-package-config on the parent application.',
        usage,
      );
    }
    if (kind == 'kernel' &&
        ((args.wasParsed('mode') && args.option('mode') != 'jit') ||
            args.wasParsed('fixture') ||
            buildOptions.vmOptions.isNotEmpty)) {
      throw UsageException(
        'compile kernel is JIT only. Set VM and fixture options on the parent application.',
        usage,
      );
    }
    final sdk = await NativeSdk.load(sdkDirectory(args, globalResults));
    final entry = File(rest.single).resolveSymbolicLinksSync();
    final project = Directory(
      args.option('project-directory') ?? findOwningProject(entry),
    ).resolveSymbolicLinksSync();
    if (!p.isWithin(project, entry)) {
      throw UsageException(
        'The entrypoint must be inside the project directory.',
        usage,
      );
    }
    final output = Directory(p.normalize(p.absolute(outputArg)));
    final existingType = FileSystemEntity.typeSync(
      output.path,
      followLinks: false,
    );
    final resolvedOutput = _resolveOutputPath(output.path);
    if (p.equals(sdk.root, resolvedOutput) ||
        p.isWithin(sdk.root, resolvedOutput)) {
      throw const FormatException('Compile output must be outside the SDK.');
    }
    if (kind == 'kernel') {
      if (p.extension(output.path) != '.dill' ||
          p.equals(resolvedOutput, entry) ||
          (buildOptions.packagesPath != null &&
              p.equals(resolvedOutput, buildOptions.packagesPath!))) {
        throw UsageException('Choose a separate .dill output file.', usage);
      }
      final file = File(output.path);
      if (existingType != FileSystemEntityType.notFound &&
          (!args.flag('force') ||
              existingType != FileSystemEntityType.file ||
              !_isKernel(file))) {
        throw FileSystemException(
          'Choose a new path or use --force to replace a kernel file',
          file.path,
        );
      }
      file.parent.createSync(recursive: true);
      final work = file.parent.createTempSync('.dartbrew-kernel-');
      final kernel = File(p.join(work.path, 'child.dill'));
      var keepLogs = false;
      try {
        await buildCtrKernel(
          sdk: sdk,
          project: project,
          entry: entry,
          output: kernel.path,
          work: work,
          options: buildOptions,
          offline: args.flag('offline'),
          start: _start,
        );
        if (existingType == FileSystemEntityType.notFound &&
            FileSystemEntity.typeSync(file.path, followLinks: false) !=
                FileSystemEntityType.notFound) {
          throw FileSystemException(
            'Output path appeared while compiling kernel',
            file.path,
          );
        }
        kernel.renameSync(file.path);
      } on StageFailure {
        keepLogs = true;
        rethrow;
      } finally {
        if (!keepLogs) work.deleteSync(recursive: true);
      }
      (_out ?? stdout).writeln('Built ${file.path}');
      return 0;
    }
    final fixture = args.option('fixture') ?? fixtureFor(project, entry);
    if (!fixturePattern.hasMatch(fixture)) {
      throw const FormatException(
        'Fixture must contain 1-64 letters, digits, underscores or hyphens.',
      );
    }
    if (existingType != FileSystemEntityType.notFound) {
      if (!args.flag('force')) {
        throw FileSystemException(
          'Output already exists; choose a new directory',
          output.path,
        );
      }
      _prepareForcedOutputOverwrite(
        output: output,
        existingType: existingType,
        resolvedOutput: resolvedOutput,
        project: project,
        sdkRoot: sdk.root,
        entry: entry,
        packagesPath: buildOptions.packagesPath,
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
          buildOptions: buildOptions,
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

bool _isKernel(File file) {
  final reader = file.openSync();
  try {
    // Kernel binary format magic, big-endian.
    return switch (reader.readSync(4)) {
      [0x90, 0xab, 0xcd, 0xef] => true,
      _ => false,
    };
  } finally {
    reader.closeSync();
  }
}

void _prepareForcedOutputOverwrite({
  required Directory output,
  required FileSystemEntityType existingType,
  required String resolvedOutput,
  required String project,
  required String sdkRoot,
  required String entry,
  required String? packagesPath,
}) {
  if (existingType == FileSystemEntityType.link) {
    throw FileSystemException(
      'Refusing to overwrite symbolic link output path',
      output.path,
    );
  }
  if (existingType != FileSystemEntityType.directory) {
    throw FileSystemException(
      'Refusing to overwrite non-directory output path',
      output.path,
    );
  }
  final protected = [project, sdkRoot, entry, ?packagesPath];
  if (p.dirname(resolvedOutput) == resolvedOutput ||
      protected.any(
        (path) =>
            p.equals(resolvedOutput, path) || p.isWithin(resolvedOutput, path),
      )) {
    throw FileSystemException(
      'Refusing to overwrite a protected directory (project, SDK, entrypoint, '
      'packages, or filesystem root)',
      output.path,
    );
  }
  final entries = output.listSync(followLinks: false);
  if (entries.isNotEmpty) {
    for (final child in entries) {
      if (!_compileOutputChildren.contains(p.basename(child.path))) {
        throw FileSystemException(
          'Refusing to overwrite directory containing unexpected entry '
          '"${p.basename(child.path)}"',
          output.path,
        );
      }
    }
    final hasValidArtifact = _isDartbrewArtifactJson(
      p.join(output.path, 'artifact.json'),
    );
    final hasValidWork = _isDartbrewWorkDir(p.join(output.path, 'work'));
    if (!hasValidArtifact && !hasValidWork) {
      throw FileSystemException(
        'Refusing to overwrite non-empty directory that does not contain a '
        'dartbrew compile artifact.json or work/commands.json',
        output.path,
      );
    }
  }
  output.deleteSync(recursive: true);
}

bool _isDartbrewArtifactJson(String path) {
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.file) {
    return false;
  }
  final file = File(path);
  if (file.lengthSync() > _maxArtifactJsonBytes) return false;
  try {
    final decoded = jsonDecode(file.readAsStringSync());
    return decoded is Map && decoded['scope'] == 'compile-link-package-only';
  } on Object {
    return false;
  }
}

bool _isDartbrewWorkDir(String workDir) {
  if (FileSystemEntity.typeSync(workDir, followLinks: false) !=
      FileSystemEntityType.directory) {
    return false;
  }
  final commands = p.join(workDir, 'commands.json');
  return FileSystemEntity.typeSync(commands, followLinks: false) ==
      FileSystemEntityType.file;
}

/// Resolves symbolic links on the nearest existing ancestor of [path] and
/// rejoins any not-yet-created trailing segments so symlinked ancestors cannot
/// bypass containment checks.
String _resolveOutputPath(String path) {
  final trailing = <String>[];
  var current = p.normalize(p.absolute(path));
  while (FileSystemEntity.typeSync(current, followLinks: false) ==
      FileSystemEntityType.notFound) {
    final parent = p.dirname(current);
    if (parent == current) return current;
    trailing.add(p.basename(current));
    current = parent;
  }
  final currentType = FileSystemEntity.typeSync(current, followLinks: false);
  final followedType = FileSystemEntity.typeSync(current);
  if (currentType == FileSystemEntityType.link &&
      followedType == FileSystemEntityType.notFound) {
    // Preserve a dangling symlink segment while resolving its ancestors so
    // symlinked parents cannot bypass containment checks.
    final parent = p.dirname(current);
    if (parent == current) {
      return p.normalize(p.joinAll([current, ...trailing.reversed]));
    }
    final resolvedParent = Directory(parent).resolveSymbolicLinksSync();
    return p.normalize(
      p.joinAll([resolvedParent, p.basename(current), ...trailing.reversed]),
    );
  }
  final resolvedAncestor = followedType == FileSystemEntityType.directory
      ? Directory(current).resolveSymbolicLinksSync()
      : File(current).resolveSymbolicLinksSync();
  return p.normalize(p.joinAll([resolvedAncestor, ...trailing.reversed]));
}

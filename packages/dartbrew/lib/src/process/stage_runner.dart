import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../sdk/sdk.dart';
import 'process.dart';

/// A build stage that exited non-zero: [stage] names it, [message] names its
/// log and [errorCode] is the tool's exit code.
final class StageFailure extends ProcessException {
  final String stage;

  const StageFailure(
    super.executable,
    super.arguments,
    this.stage,
    super.message,
    super.errorCode,
  );
}

/// Runs tools as named build stages in [work].
///
/// Every stage is appended to `work/commands.json` before it starts, and its
/// output is written to `work/<stage>.log`. Standard error is also echoed to
/// [progress]. A stage that exits non-zero throws a [StageFailure] that
/// names the stage and its log.
final class StageRunner {
  static final _stagePattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

  final Directory work;
  final ProcessStarter start;
  final IOSink progress;
  final _commands = <Map<String, Object>>[];

  StageRunner(this.work, {this.start = startProcess, IOSink? progress})
    : progress = progress ?? stderr;

  Future<void> call(
    String executable,
    List<String> arguments,
    String stage, {
    String? workingDirectory,
    Map<String, String>? environment,
    String? failureAdvice,
  }) async {
    if (!_stagePattern.hasMatch(stage) || stage.contains('..')) {
      throw ArgumentError.value(
        stage,
        'stage',
        'Stage name must be a single safe filename component.',
      );
    }
    final logPath = p.normalize(p.join(work.path, '$stage.log'));
    final workRoot = p.normalize(work.path);
    if (!p.isWithin(workRoot, logPath)) {
      throw ArgumentError.value(
        stage,
        'stage',
        'Stage log path escapes work directory.',
      );
    }
    if (FileSystemEntity.typeSync(workRoot, followLinks: false) ==
        FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to write stage files into a symbolic link work directory',
        workRoot,
      );
    }
    final commandsPath = p.join(workRoot, 'commands.json');
    _verifySafeOutputFile(commandsPath);
    _verifySafeOutputFile(logPath);
    progress.writeln(stage);
    _commands.add({
      'stage': stage,
      'executable': executable,
      'arguments': arguments,
    });
    File(commandsPath).writeAsStringSync(jsonEncode(_commands));
    final process = await start(
      executable,
      arguments,
      workingDirectory: workingDirectory ?? workRoot,
      environment: environment,
    );
    final log = File(logPath).openWrite();
    try {
      await Future.wait([
        process.stdout.forEach(log.add),
        process.stderr.forEach((bytes) {
          log.add(bytes);
          progress.add(bytes);
        }),
      ]);
    } finally {
      await log.close();
    }
    final code = await process.exitCode;
    if (code != 0) {
      throw StageFailure(
        executable,
        arguments,
        stage,
        '$stage failed ($code); see $logPath'
        "${failureAdvice == null ? '' : '\n$failureAdvice'}",
        code,
      );
    }
  }

  static void _verifySafeOutputFile(String path) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Refusing to overwrite non-regular file or symbolic link',
        path,
      );
    }
  }
}

/// Runs sealed [NativeSdk] tools as named build stages using [StageRunner],
/// scoping `PATH` to the tool and SDK `bin/` directories.
final class SdkStageRunner {
  final NativeSdk sdk;
  final StageRunner _runner;

  SdkStageRunner(
    this.sdk,
    Directory work, {
    ProcessStarter start = startProcess,
    IOSink? progress,
  }) : _runner = StageRunner(work, start: start, progress: progress);

  Future<void> call(
    String tool,
    List<String> args,
    String stage, {
    String? cwd,
    String? executable,
    String? failureAdvice,
  }) {
    final resolved = executable ?? sdk.tool(tool);
    return _runner(
      resolved,
      args,
      stage,
      workingDirectory: cwd,
      environment: {
        'PATH':
            p.dirname(resolved) +
            (Platform.isWindows ? ';' : ':') +
            p.join(sdk.root, 'bin'),
      },
      failureAdvice: failureAdvice,
    );
  }
}

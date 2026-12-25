import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../process/process.dart';
import '../sdk/package_config.dart' show PackageConfig, packageNamePattern;
import '../sdk/sdk.dart';
import '../targets/ctr/pipeline.dart' show fixtureMaxLength;
import '../targets/ctr/project_pubspec.dart';

final _executableNamePattern = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_-]*$');
final _windowsDrivePath = RegExp(r'^[A-Za-z]:[/\\]');

/// The parsed positional target of `dartbrew run`.
sealed class RunTarget {
  const RunTarget();
}

/// No positional target: runs `bin/<pubspec_name>.dart`, falling back to
/// `bin/main.dart`.
final class DefaultProjectRunTarget extends RunTarget {
  const DefaultProjectRunTarget();
}

/// An explicit Dart source file path.
final class FileRunTarget extends RunTarget {
  final String path;
  const FileRunTarget(this.path);
}

/// A `<package>`, `<package>:<executable>`, or `:<executable>` target.
final class PackageExecutableTarget extends RunTarget {
  /// The package name, or null for `:<executable>` (the current project).
  final String? packageName;
  final String executableName;

  /// True when the argument used an explicit `:` separator (`pkg:exec` or
  /// `:exec`), false for a bare identifier (`pkg`) that may also name a file.
  final bool explicitColon;

  const PackageExecutableTarget(
    this.packageName,
    this.executableName, {
    required this.explicitColon,
  });
}

/// Purely splits `dartbrew run`'s positional [rest] arguments into a
/// [RunTarget] and the program arguments forwarded to `main(List<String>)`.
/// Performs no filesystem I/O.
({RunTarget target, List<String> appArguments}) parseRunTarget(
  List<String> rest,
  String usage,
) {
  if (rest.isEmpty) {
    return (target: const DefaultProjectRunTarget(), appArguments: const []);
  }
  final spec = rest.first;
  // The first standalone delimiter separates CLI and program arguments.
  // A second one belongs to the program, as does every --name token.
  final start = rest.length > 1 && rest[1] == '--' ? 2 : 1;
  final appArguments = rest.sublist(start);
  if (spec.isEmpty || spec.contains('\x00')) {
    throw UsageException('Invalid run target "$spec".', usage);
  }
  if (_looksLikeFilePath(spec)) {
    return (target: FileRunTarget(spec), appArguments: appArguments);
  }
  final colon = spec.indexOf(':');
  if (colon != -1) {
    final packagePart = spec.substring(0, colon);
    final execPart = spec.substring(colon + 1);
    if (execPart.isEmpty || execPart.contains(':')) {
      throw UsageException(
        'Invalid executable target "$spec": expected <package>:<executable> '
        'or :<executable>.',
        usage,
      );
    }
    if (!_executableNamePattern.hasMatch(execPart)) {
      throw UsageException(
        'Invalid executable name "$execPart" in "$spec".',
        usage,
      );
    }
    if (packagePart.isNotEmpty && !packageNamePattern.hasMatch(packagePart)) {
      throw UsageException(
        'Invalid package name "$packagePart" in "$spec".',
        usage,
      );
    }
    return (
      target: PackageExecutableTarget(
        packagePart.isEmpty ? null : packagePart,
        execPart,
        explicitColon: true,
      ),
      appArguments: appArguments,
    );
  }
  if (packageNamePattern.hasMatch(spec)) {
    return (
      target: PackageExecutableTarget(spec, spec, explicitColon: false),
      appArguments: appArguments,
    );
  }
  return (target: FileRunTarget(spec), appArguments: appArguments);
}

bool _looksLikeFilePath(String spec) {
  if (_windowsDrivePath.hasMatch(spec)) return true;
  if (spec.contains('/') || spec.contains(r'\')) return true;
  if (spec.endsWith('.dart')) return true;
  if (spec.startsWith('.')) return true;
  return false;
}

/// The resolved project root, entry file, and optional fixture name for a run.
final class ResolvedRunTarget {
  final String project;
  final String entry;
  final String? fixture;

  const ResolvedRunTarget({
    required this.project,
    required this.entry,
    this.fixture,
  });
}

String _clampedFixture(String executableName) {
  var token = executableName.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  if (token.length > fixtureMaxLength) {
    token = token.substring(0, fixtureMaxLength);
  }
  return token.isEmpty ? 'app' : token;
}

ResolvedRunTarget _resolveFileTarget(
  String path, {
  required String project,
  required bool explicitProjectDirectory,
  required String usage,
}) {
  String? candidate;
  if (explicitProjectDirectory && !p.isAbsolute(path)) {
    final inProject = p.join(project, path);
    if (File(inProject).existsSync()) {
      candidate = inProject;
    }
  }
  if (candidate == null && File(path).existsSync()) {
    candidate = path;
  }
  if (candidate == null) {
    throw UsageException('No entrypoint at $path.', usage);
  }
  final entry = File(candidate).resolveSymbolicLinksSync();
  final resolvedProject = explicitProjectDirectory
      ? project
      : Directory(findOwningProject(entry)).resolveSymbolicLinksSync();
  if (!p.isWithin(resolvedProject, entry)) {
    throw UsageException(
      'The entrypoint must be inside the project directory.',
      usage,
    );
  }
  return ResolvedRunTarget(project: resolvedProject, entry: entry);
}

/// Resolves [target] into a validated project directory and entry `.dart` file.
Future<ResolvedRunTarget> resolveRunTarget({
  required RunTarget target,
  required String project,
  required bool explicitProjectDirectory,
  required String? explicitPackagesPath,
  required bool offline,
  required String sdkPath,
  required ProcessStarter start,
  required String usage,
}) async {
  switch (target) {
    case DefaultProjectRunTarget():
      final packageName = readPubspecName(project);
      final candidates = <String>[
        if (packageName != null && _executableNamePattern.hasMatch(packageName))
          p.join(project, 'bin', '$packageName.dart'),
        p.join(project, 'bin', 'main.dart'),
      ];
      for (final candidate in candidates) {
        if (File(candidate).existsSync()) {
          final entry = File(candidate).resolveSymbolicLinksSync();
          if (!p.isWithin(project, entry)) {
            throw UsageException(
              'The entrypoint must be inside the project directory.',
              usage,
            );
          }
          return ResolvedRunTarget(project: project, entry: entry);
        }
      }
      throw UsageException('No entrypoint at ${candidates.last}.', usage);

    case FileRunTarget(:final path):
      return _resolveFileTarget(
        path,
        project: project,
        explicitProjectDirectory: explicitProjectDirectory,
        usage: usage,
      );

    case PackageExecutableTarget(
      :final packageName,
      :final executableName,
      :final explicitColon,
    ):
      // A bare identifier without `:` may name an existing file in the target
      // project or working directory.
      if (!explicitColon) {
        final localCandidate = explicitProjectDirectory
            ? p.join(project, executableName)
            : executableName;
        if (FileSystemEntity.typeSync(localCandidate, followLinks: false) ==
            FileSystemEntityType.file) {
          return _resolveFileTarget(
            executableName,
            project: project,
            explicitProjectDirectory: explicitProjectDirectory,
            usage: usage,
          );
        }
      }
      if (packageName == null) {
        final candidate = p.join(project, 'bin', '$executableName.dart');
        final binDir = p.join(project, 'bin');
        if (FileSystemEntity.typeSync(binDir, followLinks: false) ==
                FileSystemEntityType.link ||
            FileSystemEntity.typeSync(candidate, followLinks: false) ==
                FileSystemEntityType.link) {
          throw UsageException(
            'The executable path must not be a symbolic link: $candidate',
            usage,
          );
        }
        if (FileSystemEntity.typeSync(candidate, followLinks: false) !=
            FileSystemEntityType.file) {
          throw UsageException(
            'Could not find executable ":$executableName" at $candidate.',
            usage,
          );
        }
        final entry = File(candidate).resolveSymbolicLinksSync();
        if (!p.isWithin(project, entry)) {
          throw UsageException(
            'The entrypoint must be inside the project directory.',
            usage,
          );
        }
        return ResolvedRunTarget(
          project: project,
          entry: entry,
          fixture: _clampedFixture(executableName),
        );
      }

      final configFile = await _resolvePackageConfig(
        project: project,
        explicitPackagesPath: explicitPackagesPath,
        offline: offline,
        sdkPath: sdkPath,
        start: start,
        usage: usage,
      );
      final packageRoot = _findPackageRoot(
        configFile: configFile,
        packageName: packageName,
        usage: usage,
      );
      final entryPath = _resolvePackageExecutable(
        packageRoot: packageRoot,
        packageName: packageName,
        executableName: executableName,
        usage: usage,
      );
      return ResolvedRunTarget(
        project: project,
        entry: File(entryPath).resolveSymbolicLinksSync(),
        fixture: _clampedFixture(executableName),
      );
  }
}

String _resolvePackageExecutable({
  required String packageRoot,
  required String packageName,
  required String executableName,
  required String usage,
}) {
  final binPath = p.join(packageRoot, 'bin');
  final binType = FileSystemEntity.typeSync(binPath, followLinks: false);
  if (binType == FileSystemEntityType.link) {
    throw FormatException(
      'Package "$packageName" bin directory must not be a symbolic link: '
      '$binPath',
    );
  }
  if (binType != FileSystemEntityType.directory) {
    throw UsageException(
      'Could not find executable "$packageName:$executableName" '
      '(missing $binPath).',
      usage,
    );
  }
  final filePath = p.join(binPath, '$executableName.dart');
  final fileType = FileSystemEntity.typeSync(filePath, followLinks: false);
  if (fileType == FileSystemEntityType.link) {
    throw FormatException(
      'Executable "$packageName:$executableName" must not be a symbolic link: '
      '$filePath',
    );
  }
  if (fileType != FileSystemEntityType.file) {
    throw UsageException(
      'Could not find executable "$packageName:$executableName" at $filePath.',
      usage,
    );
  }
  if (!p.isWithin(packageRoot, filePath)) {
    throw FormatException(
      'Executable "$packageName:$executableName" escapes package root.',
    );
  }
  return filePath;
}

Future<File> _resolvePackageConfig({
  required String project,
  required String? explicitPackagesPath,
  required bool offline,
  required String sdkPath,
  required ProcessStarter start,
  required String usage,
}) async {
  if (explicitPackagesPath != null) {
    return File(explicitPackagesPath);
  }
  final configPath = ensureSafeProjectPath(project, const [
    '.dart_tool',
    'package_config.json',
  ], expectFile: true);
  final configFile = File(configPath);
  if (!configFile.existsSync()) {
    final pubspecType = FileSystemEntity.typeSync(
      p.join(project, 'pubspec.yaml'),
      followLinks: false,
    );
    if (pubspecType == FileSystemEntityType.file) {
      validateSafePubProject(project);
      final sdk = await NativeSdk.load(sdkPath, quick: true);
      final process = await start(
        sdk.tool('dart'),
        ['pub', 'get', if (offline) '--offline'],
        workingDirectory: project,
        mode: ProcessStartMode.inheritStdio,
      );
      final code = await process.exitCode;
      if (code != 0) {
        throw ProcessException(
          sdk.tool('dart'),
          ['pub', 'get', if (offline) '--offline'],
          'dart pub get failed with exit code $code',
          code,
        );
      }
    }
  }
  final type = FileSystemEntity.typeSync(configFile.path, followLinks: false);
  if (type == FileSystemEntityType.link) {
    throw UsageException(
      'Package config must be a regular file, not a symbolic link: '
      '${configFile.path}',
      usage,
    );
  }
  if (type != FileSystemEntityType.file) {
    throw UsageException(
      'Could not find .dart_tool/package_config.json in $project. '
      'Run "dartbrew pub get" or pass --packages.',
      usage,
    );
  }
  return configFile;
}

String _findPackageRoot({
  required File configFile,
  required String packageName,
  required String usage,
}) {
  final config = PackageConfig.read(configFile);
  final entry = config.find(packageName);
  if (entry == null) {
    throw UsageException(
      'Could not find package "$packageName" in ${configFile.path}.',
      usage,
    );
  }
  final rootDir = Directory(entry.rootPath);
  if (!rootDir.existsSync()) {
    throw UsageException(
      'Package "$packageName" root does not exist: ${entry.rootPath}',
      usage,
    );
  }
  return rootDir.resolveSymbolicLinksSync();
}

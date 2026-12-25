import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../process/process.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/channel_template.dart';
import '../targets/ctr/project_pubspec.dart';
import '../targets/ctr/templates.dart';
import 'target_option.dart';

/// Dart reserved words, which a package name cannot be.
const _reservedWords = {
  'abstract',
  'as',
  'assert',
  'async',
  'await',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'covariant',
  'default',
  'deferred',
  'do',
  'dynamic',
  'else',
  'enum',
  'export',
  'extends',
  'extension',
  'external',
  'factory',
  'false',
  'final',
  'finally',
  'for',
  'get',
  'hide',
  'if',
  'implements',
  'import',
  'in',
  'interface',
  'is',
  'late',
  'library',
  'mixin',
  'new',
  'null',
  'of',
  'on',
  'operator',
  'part',
  'required',
  'rethrow',
  'return',
  'sealed',
  'set',
  'show',
  'static',
  'super',
  'switch',
  'sync',
  'this',
  'throw',
  'true',
  'try',
  'typedef',
  'var',
  'void',
  'when',
  'while',
  'with',
  'yield',
};

final _packageName = RegExp(r'^[a-z_][a-z0-9_]*$');

/// Whether [name] is a valid Dart package name.
bool isValidPackageName(String name) =>
    _packageName.hasMatch(name) && !_reservedWords.contains(name);

/// The `create` command, for registration in the runner.
///
/// [sdkDir] chooses the SDK directory and defaults to the directory
/// containing dartbrew.
Command<int> createCommand({
  ProcessStarter start = startProcess,
  String Function()? sdkDir,
}) => CreateCommand(start: start, sdkDir: sdkDir);

/// Creates a new console-app project.
class CreateCommand extends Command<int> {
  @override
  String get name => 'create';

  @override
  String get description => 'Create a new console-app project.';

  @override
  String get invocation => 'dartbrew create [arguments] <directory>';

  final ProcessStarter _start;
  final String Function()? _sdkDir;

  CreateCommand({
    ProcessStarter start = startProcess,
    String Function()? sdkDir,
  }) : _start = start,
       _sdkDir = sdkDir {
    addTargetOption(argParser);
    argParser
      ..addOption(
        'template',
        abbr: 't',
        help: 'The project template to use.',
        allowed: ['console', 'channel'],
        allowedHelp: {
          'console': 'A command-line application.',
          'channel': 'A Dart app with a native C echo handler.',
        },
        defaultsTo: 'console',
      )
      ..addFlag(
        'pub',
        defaultsTo: true,
        help: 'Run "pub get" after creating the project.',
      )
      ..addFlag(
        'offline',
        negatable: false,
        help: 'Resolve packages using only the local pub cache.',
      )
      ..addFlag(
        'force',
        negatable: false,
        help: 'Write into a directory that is not empty.',
      );
    addSdkOption(argParser);
  }

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.length != 1) {
      throw UsageException('create requires one directory.', usage);
    }
    final directory = Directory(p.normalize(p.absolute(args.rest.single)));
    final name = p.basename(directory.path);
    if (!isValidPackageName(name)) {
      throw UsageException(
        '"$name" is not a valid package name. Use lowercase letters, digits '
        'and underscores, not starting with a digit or a reserved word.',
        usage,
      );
    }
    final existingType = FileSystemEntity.typeSync(
      directory.path,
      followLinks: false,
    );
    if (existingType == FileSystemEntityType.link) {
      throw FileSystemException(
        'Refusing to write into a symbolic link directory',
        directory.path,
      );
    }
    if (existingType != FileSystemEntityType.notFound &&
        existingType != FileSystemEntityType.directory) {
      throw FileSystemException(
        'Target path exists and is not a directory',
        directory.path,
      );
    }
    if (existingType == FileSystemEntityType.directory &&
        directory.listSync(followLinks: false).isNotEmpty &&
        !args.flag('force')) {
      throw FileSystemException(
        'Directory is not empty; use --force to write into it',
        directory.path,
      );
    }
    final channel = args.option('template') == 'channel';
    if (channel && (name == 'dartbrew_channels' || name == 'test')) {
      throw UsageException(
        'The package name "$name" conflicts with a dependency.',
        usage,
      );
    }
    String sdkPath() => _sdkDir?.call() ?? sdkDirectory(args, globalResults);
    final channelSdk = channel ? await NativeSdk.load(sdkPath()) : null;
    final files = channelSdk == null
        ? ctrTemplate(name)
        : channelTemplate(name, channelSdk);
    final validatedFiles = <(String, String)>[
      for (final MapEntry(key: path, value: contents) in files.entries)
        (
          ensureSafeProjectPath(
            directory.path,
            path.split('/'),
            expectFile: true,
          ),
          contents,
        ),
    ];
    for (final (targetPath, contents) in validatedFiles) {
      final file = File(targetPath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(contents);
    }
    stdout.writeln('Created $name in ${directory.path}');
    if (!args.flag('pub')) return 0;
    validateSafePubProject(directory.path);
    final sdk = channelSdk ?? await NativeSdk.load(sdkPath(), quick: true);
    final process = await _start(
      sdk.tool('dart'),
      ['pub', 'get', if (args.flag('offline')) '--offline'],
      workingDirectory: directory.path,
      mode: ProcessStartMode.inheritStdio,
    );
    return process.exitCode;
  }
}

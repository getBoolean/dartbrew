import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../errors.dart';
import '../process/process.dart';
import '../sdk/devkitpro.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/project_pubspec.dart';
import '../targets/ctr/safe_yaml.dart';
import '../targets/ctr/toolchain_config.dart';

/// The `ffigen` command, for registration in the runner.
Command<int> ffigenCommand({
  ProcessStarter start = startProcess,
  Map<String, String>? environment,
}) => FfigenCommand(start: start, environment: environment);

/// Generates Dart FFI bindings for CTR using the project's `package:ffigen`
/// with the locally installed LLVM/libclang and CTR target compiler options.
///
/// FFIgen resolves headers, glob patterns and outputs relative to its config.
/// Give it a temporary sibling so the user's original paths keep their meaning.
class FfigenCommand extends Command<int> {
  @override
  String get name => 'ffigen';

  @override
  String get description =>
      'Run package:ffigen with CTR target compiler options and local LLVM.';

  final ProcessStarter _start;
  final Map<String, String>? _environment;

  FfigenCommand({
    ProcessStarter start = startProcess,
    Map<String, String>? environment,
  }) : _start = start,
       _environment = environment {
    addSdkOption(argParser);
    argParser
      ..addOption(
        'config',
        help: 'Path to an ffigen YAML config file (defaults to pubspec.yaml).',
        valueHelp: 'file',
      )
      ..addOption(
        'llvm-path',
        help: 'Path to the local LLVM installation containing libclang.',
        valueHelp: 'dir',
      )
      ..addOption(
        'project-directory',
        help: 'Project directory (defaults to the current working directory).',
        valueHelp: 'dir',
      );
  }

  @override
  Future<int> run() async {
    final args = argResults!;
    final project = p.normalize(
      p.absolute(args.option('project-directory') ?? Directory.current.path),
    );
    final sdk = await NativeSdk.load(sdkDirectory(args, globalResults));
    final devkitPro = await DevkitPro.discover(
      environment: _environment,
      start: _start,
    );
    final toolchain = CtrToolchainConfig.resolve(
      devkitPro: devkitPro,
      sdk: sdk,
    );
    final llvmPath = discoverLlvmPath(
      explicit: args.option('llvm-path'),
      environment: _environment ?? Platform.environment,
    );

    final configOption = args.option('config');
    final Map<String, Object?> baseConfig;
    final Directory configDirectory;
    if (configOption != null) {
      final configFile = File(
        p.isAbsolute(configOption)
            ? p.normalize(configOption)
            : p.normalize(p.join(project, configOption)),
      );
      baseConfig = _readFfigenConfigFile(configFile);
      configDirectory = configFile.parent;
    } else {
      final (:file, :root, dartbrew: _) = readDartbrewPubspec(project);
      final raw = root['ffigen'];
      if (raw is! YamlMap) {
        throw UsageException(
          'No `ffigen:` section found in ${file.path}. Add `ffigen:` to '
          'pubspec.yaml or pass --config <file>.',
          usage,
        );
      }
      baseConfig = yamlMapToPlain(raw);
      configDirectory = file.parent;
    }

    final merged = mergeFfigenConfig(
      baseConfig: baseConfig,
      ctrCompilerOpts: toolchain.ffigenCompilerOpts(),
      llvmPath: llvmPath,
    );

    final uniqueName =
        '.dartbrew_ffigen_${pid}_${DateTime.now().microsecondsSinceEpoch}.yaml';
    final tempConfigFile = File(p.join(configDirectory.path, uniqueName))
      ..createSync(exclusive: true);
    try {
      tempConfigFile.writeAsStringSync('${jsonEncode(merged)}\n');
      final process = await _start(
        sdk.tool('dart'),
        ['run', 'ffigen', '--config', tempConfigFile.path, ...args.rest],
        workingDirectory: project,
        mode: ProcessStartMode.inheritStdio,
      );
      return await process.exitCode;
    } finally {
      if (tempConfigFile.existsSync()) {
        tempConfigFile.deleteSync();
      }
    }
  }
}

/// Discovers a local LLVM installation directory containing libclang.
String? discoverLlvmPath({String? explicit, Map<String, String>? environment}) {
  if (explicit != null && explicit.isNotEmpty) {
    final normalized = p.normalize(p.absolute(explicit));
    if (!Directory(normalized).existsSync()) {
      throw DartbrewException(78, 'LLVM directory does not exist: $normalized');
    }
    return normalized;
  }
  final env = environment ?? Platform.environment;
  for (final key in const ['LLVM_PATH', 'LIBCLANG_PATH']) {
    final value = env[key];
    if (value != null && value.isNotEmpty && Directory(value).existsSync()) {
      return p.normalize(p.absolute(value));
    }
  }
  final candidates = Platform.isWindows
      ? <String>[r'C:\Program Files\LLVM', r'C:\Program Files (x86)\LLVM']
      : Platform.isMacOS
      ? <String>[
          '/opt/homebrew/opt/llvm',
          '/usr/local/opt/llvm',
          '/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr',
        ]
      : <String>[
          '/usr/lib/llvm-20',
          '/usr/lib/llvm-19',
          '/usr/lib/llvm-18',
          '/usr/lib/llvm-17',
          '/usr/lib/llvm-16',
        ];
  for (final candidate in candidates) {
    if (_hasLibclang(candidate)) return candidate;
  }
  return null;
}

bool _hasLibclang(String root) {
  if (!Directory(root).existsSync()) return false;
  if (Platform.isWindows) {
    return File(p.join(root, 'bin', 'libclang.dll')).existsSync();
  }
  if (Platform.isMacOS) {
    return File(p.join(root, 'lib', 'libclang.dylib')).existsSync();
  }
  final libDir = Directory(p.join(root, 'lib'));
  if (!libDir.existsSync()) return false;
  return libDir
      .listSync(followLinks: false)
      .any((e) => p.basename(e.path).startsWith('libclang.so'));
}

/// Merges [ctrCompilerOpts] and optional [llvmPath] into a copy of
/// [baseConfig] without mutating the original map.
///
/// CTR compiler options are prepended before user `compiler-opts` so headers
/// parse under the CTR ARMv6K hard-float ABI while preserving user includes
/// and defines. `llvm-path` is added only when not already set in [baseConfig].
Map<String, Object?> mergeFfigenConfig({
  required Map<String, Object?> baseConfig,
  required List<String> ctrCompilerOpts,
  String? llvmPath,
}) {
  final merged = Map<String, Object?>.of(baseConfig);
  final existingOpts = switch (merged['compiler-opts']) {
    null => const <String>[],
    final String single => [single],
    final List<Object?> list => [
      for (final item in list)
        if (item != null) item.toString(),
    ],
    _ => throw const FormatException(
      '`compiler-opts` in ffigen config must be a string or list of strings.',
    ),
  };
  // FFIgen tokenizes even individual list entries as command lines.
  // Each generated flag is one argument. Keep user-supplied groups intact.
  merged['compiler-opts'] = <String>[
    for (final option in ctrCompilerOpts) _quoteCompilerOption(option),
    ...existingOpts,
  ];
  if (!merged.containsKey('llvm-path') && llvmPath != null) {
    merged['llvm-path'] = <String>[llvmPath];
  }
  return merged;
}

String _quoteCompilerOption(String option) {
  final needsQuotes = option.isEmpty || RegExp(r'[\s"]').hasMatch(option);
  if (!needsQuotes) return option;
  final escaped = option.replaceAllMapped(RegExp(r'(\\*)"|(\\+)$'), (match) {
    if (match[1] != null) return '${match[1]! * 2}\\"';
    return match[2]! * 2;
  });
  return '"$escaped"';
}

Map<String, Object?> _readFfigenConfigFile(File file) {
  final type = FileSystemEntity.typeSync(file.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw FileSystemException('ffigen config file was not found', file.path);
  }
  if (type != FileSystemEntityType.file) {
    throw FormatException(
      'ffigen config must be a regular file, not a symlink: ${file.path}',
    );
  }
  if (file.lengthSync() > maxPubspecBytes) {
    throw FormatException(
      'ffigen config exceeds maximum size ($maxPubspecBytes bytes): '
      '${file.path}',
    );
  }
  final source = file.readAsStringSync();
  validateSafeYamlSource(source, file.path);
  final parsed = loadYaml(source, sourceUrl: file.uri);
  if (parsed is! YamlMap) {
    throw FormatException('ffigen config ${file.path} must be a YAML map.');
  }
  return yamlMapToPlain(parsed);
}

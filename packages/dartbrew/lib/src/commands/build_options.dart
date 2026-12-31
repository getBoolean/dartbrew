import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../targets/ctr/build_options.dart';

export '../targets/ctr/build_options.dart'
    show BuildOptions, allowedVerbosityLevels;

/// Adds the shared build options (`-D`/`--define`, `--[no-]enable-asserts`,
/// `-p`/`--packages`, and `--verbosity`) matching the official `dart` CLI.
void addBuildOptions(ArgParser parser, {bool defaultEnableAsserts = false}) {
  parser
    ..addMultiOption(
      'define',
      abbr: 'D',
      valueHelp: 'key=value',
      help: 'Define an environment declaration.',
      splitCommas: false,
    )
    ..addFlag(
      'enable-asserts',
      defaultsTo: defaultEnableAsserts,
      help: 'Enable assert statements.',
    )
    ..addMultiOption(
      'enable-experiment',
      valueHelp: 'name',
      help: 'Enable language experiments in the target kernel compiler.',
    )
    ..addMultiOption(
      'vm-option',
      valueHelp: 'flag',
      help: 'Set a supported CTR VM optimization or allocation flag.',
      splitCommas: false,
    )
    ..addOption(
      'packages',
      abbr: 'p',
      valueHelp: 'path',
      help: 'The path to the package resolution configuration file.',
    )
    ..addOption(
      'verbosity',
      help: 'Sets the verbosity level of the compilation.',
      allowed: allowedVerbosityLevels,
      allowedHelp: {
        'all': 'Show all messages.',
        'error': 'Show only error messages.',
        'info': 'Show error, warning, and info messages.',
        'warning': 'Show only error and warning messages.',
      },
    )
    ..addFlag(
      'bundle-package-config',
      defaultsTo: null,
      help:
          'Bundle a rewritten project-local package_config.json into RomFS '
          'for Isolate package URI resolution (opt-in).',
    );
}

/// Parses and validates [BuildOptions] from [args].
BuildOptions parseBuildOptions(ArgResults args, String usage) {
  final defines = parseDefineOption(args, usage);
  final enableAsserts = args.flag('enable-asserts');
  final experiments = args.multiOption('enable-experiment');
  for (final name in experiments) {
    if (!RegExp(r'^[a-z][a-z0-9-]*$').hasMatch(name)) {
      throw UsageException('Invalid language experiment "$name".', usage);
    }
  }
  final vmOptions = args.multiOption('vm-option');
  for (final option in vmOptions) {
    if (!supportsCtrVmOption(option)) {
      throw UsageException('Unsupported CTR VM option "$option".', usage);
    }
  }
  final verbosity = args.option('verbosity');
  final bundlePackageConfig = args.wasParsed('bundle-package-config')
      ? args.flag('bundle-package-config')
      : null;
  final rawPackages = args.option('packages');
  String? packagesPath;
  if (rawPackages != null) {
    if (rawPackages.isEmpty || rawPackages.contains('\x00')) {
      throw UsageException('Invalid --packages path "$rawPackages".', usage);
    }
    final resolved = p.normalize(p.absolute(rawPackages));
    final type = FileSystemEntity.typeSync(resolved, followLinks: false);
    if (type == FileSystemEntityType.link) {
      throw UsageException(
        '--packages must be a regular file, not a symbolic link: $rawPackages',
        usage,
      );
    }
    if (type == FileSystemEntityType.notFound) {
      throw UsageException('No package config file at $rawPackages.', usage);
    }
    if (type != FileSystemEntityType.file) {
      throw UsageException(
        '--packages must be a regular file: $rawPackages',
        usage,
      );
    }
    packagesPath = File(resolved).resolveSymbolicLinksSync();
  }
  return BuildOptions(
    defines: defines,
    enableAsserts: enableAsserts,
    experiments: List.unmodifiable(experiments),
    vmOptions: List.unmodifiable(vmOptions),
    packagesPath: packagesPath,
    verbosity: verbosity,
    bundlePackageConfig: bundlePackageConfig,
  );
}

/// Parses `-D` / `--define` declarations from [args].
///
/// Preserves empty values (`key=`) and embedded `=` characters (`key=a=b`),
/// lets the last occurrence win for duplicate keys, rejects empty or missing
/// keys, and refuses overrides of compiler-supplied `dart.*` capability flags.
Map<String, String> parseDefineOption(ArgResults args, String usage) {
  final defines = <String, String>{};
  for (final raw in args.multiOption('define')) {
    final equals = raw.indexOf('=');
    if (equals <= 0) {
      throw UsageException(
        'Invalid --define "$raw": expected key=value with a non-empty key.',
        usage,
      );
    }
    final key = raw.substring(0, equals);
    if (_isReservedDefine(key)) {
      throw UsageException(
        'Cannot override compiler-supplied declaration "$key".',
        usage,
      );
    }
    defines[key] = raw.substring(equals + 1);
  }
  return Map<String, String>.unmodifiable(defines);
}

bool _isReservedDefine(String key) =>
    key == 'dart.isVM' ||
    key.startsWith('dart.library.') ||
    key.startsWith('dart.vm.') ||
    key.startsWith('dart.tool.');

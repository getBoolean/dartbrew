import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../targets/ctr/project_pubspec.dart';
import '../targets/ctr/safe_yaml.dart';
import '../targets/ctr/test_entrypoint.dart';
import '../test_runner/selection.dart';

const _supportedDartTestYamlKeys = {
  'timeout',
  'include_tags',
  'exclude_tags',
  'names',
  'plain_names',
  'paths',
  'reporter',
  'fail_fast',
  'run_skipped',
  'chain_stack_traces',
};

/// Parsed subset of a project's flat `dart_test.yaml` configuration.
final class DartTestConfig {
  final String? timeout;
  final String? includeTags;
  final String? excludeTags;
  final List<String> names;
  final List<String> plainNames;
  final List<String> paths;
  final String? reporter;
  final bool? failFast;
  final bool? runSkipped;
  final bool? chainStackTraces;
  final List<String> warnings;

  const DartTestConfig({
    this.timeout,
    this.includeTags,
    this.excludeTags,
    this.names = const [],
    this.plainNames = const [],
    this.paths = const [],
    this.reporter,
    this.failFast,
    this.runSkipped,
    this.chainStackTraces,
    this.warnings = const [],
  });
}

/// One selected test file and its per-suite query filters.
final class SelectedTestSuite {
  final String file;
  final TestSuiteFilter filter;

  const SelectedTestSuite(this.file, this.filter);
}

/// The merged configuration for one `dartbrew test` invocation.
final class ResolvedTestPlan {
  final TestEntrypointConfig entrypointConfig;
  final String reporter;
  final bool color;
  final List<String> requestedPaths;
  final List<String> notices;

  const ResolvedTestPlan({
    required this.entrypointConfig,
    required this.reporter,
    required this.color,
    required this.requestedPaths,
    required this.notices,
  });
}

const _maxSelectedTestSuites = 4096;
const _maxSerializedSelectionBytes = maxPubspecBytes;

/// Loads the supported flat configuration keys from `<project>/dart_test.yaml`,
/// returning an empty config when absent.
///
/// Rejects symbolic links, oversized files, and YAML anchors/aliases. Emits
/// explicit warnings for any unsupported top-level keys (such as `tags` maps,
/// `presets`, or `on_platform`). Invalid values throw a [FormatException]
/// naming `dart_test.yaml`.
DartTestConfig loadDartTestConfig(String project) {
  final configPath = p.join(project, 'dart_test.yaml');
  final type = FileSystemEntity.typeSync(configPath, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    return const DartTestConfig();
  }
  if (type != FileSystemEntityType.file) {
    throw FormatException(
      'dart_test.yaml must be a regular file, not a symbolic link or special '
      'file: $configPath',
    );
  }
  final file = File(configPath);
  if (file.lengthSync() > maxPubspecBytes) {
    throw FormatException(
      'dart_test.yaml exceeds maximum size ($maxPubspecBytes bytes): '
      '$configPath',
    );
  }
  final source = file.readAsStringSync();
  validateSafeYamlSource(source, configPath);
  final parsed = loadYaml(source, sourceUrl: file.uri);
  if (parsed == null) return const DartTestConfig();
  if (parsed is! YamlMap) {
    throw FormatException('$configPath must contain a YAML map.');
  }

  final warnings = <String>[];
  for (final key in parsed.keys) {
    if (key is! String) {
      throw FormatException('Top-level keys in $configPath must be strings.');
    }
    if (!_supportedDartTestYamlKeys.contains(key)) {
      warnings.add(
        'Warning: unsupported dart_test.yaml option "$key" was ignored.',
      );
    }
  }

  var remainingDecodedBytes = maxPubspecBytes;
  void chargeDecoded(String value) {
    remainingDecodedBytes -= value.length + 1;
    if (remainingDecodedBytes < 0) {
      throw FormatException(
        'Decoded values in $configPath exceed maximum size '
        '($maxPubspecBytes bytes).',
      );
    }
  }

  String? readString(String key) {
    if (!parsed.containsKey(key) || parsed[key] == null) return null;
    final value = parsed[key];
    if (value is! String) {
      throw FormatException('"$key" in $configPath must be a string.');
    }
    chargeDecoded(value);
    return value;
  }

  bool? readBool(String key) {
    if (!parsed.containsKey(key) || parsed[key] == null) return null;
    final value = parsed[key];
    if (value is! bool) {
      throw FormatException('"$key" in $configPath must be a boolean.');
    }
    return value;
  }

  List<String> readStringList(String key) {
    if (!parsed.containsKey(key) || parsed[key] == null) return const [];
    final value = parsed[key];
    if (value is String) {
      chargeDecoded(value);
      return [value];
    }
    if (value is YamlList) {
      final result = <String>[];
      for (final item in value) {
        if (item is! String) {
          throw FormatException(
            'Entries of "$key" in $configPath must be strings.',
          );
        }
        chargeDecoded(item);
        result.add(item);
      }
      return result;
    }
    throw FormatException(
      '"$key" in $configPath must be a string or list of strings.',
    );
  }

  final rawTimeout = readString('timeout');
  final timeout = rawTimeout == null
      ? null
      : validateTestTimeout(rawTimeout, label: '"timeout" in $configPath');

  final includeTags = readString('include_tags');
  if (includeTags != null) {
    validateTagSelector(includeTags, '"include_tags" in $configPath');
  }

  final excludeTags = readString('exclude_tags');
  if (excludeTags != null) {
    validateTagSelector(excludeTags, '"exclude_tags" in $configPath');
  }

  final names = readStringList('names');
  for (final pattern in names) {
    try {
      RegExp(pattern);
    } on FormatException catch (error) {
      throw FormatException(
        'Invalid regex "$pattern" in dart_test.yaml "names": ${error.message}',
      );
    }
  }

  final reporter = readString('reporter');
  if (reporter != null && !allowedTestReporters.contains(reporter)) {
    throw FormatException(
      'Unsupported reporter "$reporter" in $configPath. '
      'Expected one of: ${allowedTestReporters.join(', ')}.',
    );
  }

  return DartTestConfig(
    timeout: timeout,
    includeTags: includeTags,
    excludeTags: excludeTags,
    names: names,
    plainNames: readStringList('plain_names'),
    paths: readStringList('paths'),
    reporter: reporter,
    failFast: readBool('fail_fast'),
    runSkipped: readBool('run_skipped'),
    chainStackTraces: readBool('chain_stack_traces'),
    warnings: warnings,
  );
}

/// Validates CLI flags from [args] and merges them with [yamlConfig],
/// translating CLI flag [FormatException]s into [UsageException]s.
ResolvedTestPlan mergeTestConfiguration(
  ArgResults args,
  DartTestConfig yamlConfig,
  String usage, {
  required bool defaultColor,
}) {
  final notices = <String>[...yamlConfig.warnings];

  final cliNames = args.multiOption('name');
  for (final name in cliNames) {
    try {
      RegExp(name);
    } on FormatException catch (error) {
      throw UsageException(
        'Invalid --name pattern "$name": ${error.message}',
        usage,
      );
    }
  }
  final cliTags = args.multiOption('tags');
  final cliExcludeTags = args.multiOption('exclude-tags');
  final String? timeout;
  final int? randomizeSeed;
  try {
    for (final tag in cliTags) {
      validateTagSelector(tag, '--tags');
    }
    for (final tag in cliExcludeTags) {
      validateTagSelector(tag, '--exclude-tags');
    }
    final rawTimeout = args.option('timeout');
    timeout = rawTimeout != null
        ? validateTestTimeout(rawTimeout)
        : yamlConfig.timeout;
    randomizeSeed = parseRandomizeOrderingSeed(
      args.option('test-randomize-ordering-seed'),
    );
  } on FormatException catch (error) {
    throw UsageException(error.message, usage);
  }
  if (randomizeSeed != null &&
      args.option('test-randomize-ordering-seed') == 'random') {
    notices.add(
      'Shuffling test order with '
      '--test-randomize-ordering-seed=$randomizeSeed',
    );
  }

  final cliPlainNames = args.multiOption('plain-name');
  return ResolvedTestPlan(
    entrypointConfig: TestEntrypointConfig(
      names: cliNames.isNotEmpty ? cliNames : yamlConfig.names,
      plainNames: cliPlainNames.isNotEmpty
          ? cliPlainNames
          : yamlConfig.plainNames,
      tags: [
        if (yamlConfig.includeTags != null) yamlConfig.includeTags!,
        ...cliTags,
      ],
      excludeTags: [
        if (yamlConfig.excludeTags != null) yamlConfig.excludeTags!,
        ...cliExcludeTags,
      ],
      timeout: timeout,
      failFast: args.wasParsed('fail-fast')
          ? args.flag('fail-fast')
          : (yamlConfig.failFast ?? false),
      runSkipped: args.wasParsed('run-skipped')
          ? args.flag('run-skipped')
          : (yamlConfig.runSkipped ?? false),
      chainStackTraces: args.wasParsed('chain-stack-traces')
          ? args.flag('chain-stack-traces')
          : (yamlConfig.chainStackTraces ?? true),
      randomizeOrderingSeed: randomizeSeed,
    ),
    reporter: args.wasParsed('reporter')
        ? args.option('reporter')!
        : (yamlConfig.reporter ?? 'compact'),
    color: args.wasParsed('color') ? args.flag('color') : defaultColor,
    requestedPaths: args.rest.isNotEmpty ? args.rest : yamlConfig.paths,
    notices: notices,
  );
}

/// Discovers test suites under [project] for [paths] (including per-suite
/// `?name=`, `?plain-name=`, and `?full-name=` query filters). Rejects paths
/// outside [project] and any symbolic links or junctions.
List<SelectedTestSuite> selectTestSuites(
  String project,
  List<String> paths,
  String usage,
) {
  final selected = <SelectedTestSuite>[];
  final seenSuites = <String>{};
  final seenRawPaths = <String>{};
  final seenDirSelections = <String>{};
  final scannedDirs = <String, List<String>>{};
  var serializedBytes = 0;

  String suiteKey(String file, TestSuiteFilter filter) => filter.isEmpty
      ? file
      : jsonEncode([file, filter.fullName, filter.names, filter.plainNames]);

  int filterBytes(String file, TestSuiteFilter filter) {
    var total = file.length + (filter.fullName?.length ?? 0);
    for (final name in filter.names) {
      total += name.length + 1;
    }
    for (final plain in filter.plainNames) {
      total += plain.length + 1;
    }
    return total;
  }

  void addSuite(String file, TestSuiteFilter filter) {
    if (!seenSuites.add(suiteKey(file, filter))) return;
    if (selected.length >= _maxSelectedTestSuites) {
      throw FormatException(
        'Too many test suites selected (maximum $_maxSelectedTestSuites).',
      );
    }
    serializedBytes += filterBytes(file, filter);
    if (serializedBytes > _maxSerializedSelectionBytes) {
      throw FormatException(
        'Selected test suite filters exceed maximum size '
        '($_maxSerializedSelectionBytes bytes).',
      );
    }
    selected.add(SelectedTestSuite(file, filter));
  }

  void addDirectory(Directory directory, TestSuiteFilter filter) {
    final key = p.normalize(directory.path);
    if (!seenDirSelections.add(suiteKey(key, filter))) return;
    final found = scannedDirs.putIfAbsent(key, () {
      final list = <String>[];
      _scanTestDirectory(directory, list, usage);
      list.sort();
      return list;
    });
    for (final file in found) {
      addSuite(file, filter);
    }
  }

  if (paths.isEmpty) {
    final testRoot = p.join(project, 'test');
    final rootType = FileSystemEntity.typeSync(testRoot, followLinks: false);
    if (rootType == FileSystemEntityType.link) {
      throw UsageException(
        'Test paths must not contain symbolic links: $testRoot',
        usage,
      );
    }
    if (rootType == FileSystemEntityType.directory) {
      addDirectory(Directory(testRoot), const TestSuiteFilter());
    }
    return selected;
  }

  for (final rawPath in paths) {
    if (!seenRawPaths.add(rawPath)) continue;
    final ParsedTestPath parsed;
    try {
      parsed = parseTestPathArgument(rawPath);
    } on FormatException catch (error) {
      throw UsageException(error.message, usage);
    }
    final full = p.normalize(p.absolute(project, parsed.filePath));
    if (!p.isWithin(project, full) && !p.equals(project, full)) {
      throw UsageException(
        'Test paths must be inside the project directory: ${parsed.filePath}',
        usage,
      );
    }
    _verifyNoSymlinkPrefix(project, full, usage);
    final type = FileSystemEntity.typeSync(full, followLinks: false);
    if (type == FileSystemEntityType.directory) {
      addDirectory(Directory(full), parsed.filter);
    } else if (type == FileSystemEntityType.file) {
      addSuite(full, parsed.filter);
    } else {
      throw UsageException(
        'No file or directory at ${parsed.filePath}.',
        usage,
      );
    }
  }
  if (selected.every((suite) => suite.filter.isEmpty)) {
    selected.sort((a, b) => a.file.compareTo(b.file));
  }
  return selected;
}

void _verifyNoSymlinkPrefix(String project, String full, String usage) {
  if (p.equals(project, full)) return;
  final segments = p.split(p.relative(full, from: project));
  var current = project;
  for (final segment in segments) {
    current = p.join(current, segment);
    if (FileSystemEntity.typeSync(current, followLinks: false) ==
        FileSystemEntityType.link) {
      throw UsageException(
        'Test paths must not contain symbolic links: $current',
        usage,
      );
    }
  }
}

void _scanTestDirectory(Directory directory, List<String> found, String usage) {
  for (final entity in directory.listSync(followLinks: false)) {
    final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
    if (entity is Link || type == FileSystemEntityType.link) {
      throw UsageException(
        'Test paths must not contain symbolic links: ${entity.path}',
        usage,
      );
    }
    if (type == FileSystemEntityType.directory) {
      _scanTestDirectory(Directory(entity.path), found, usage);
    } else if (type == FileSystemEntityType.file &&
        entity.path.endsWith('_test.dart')) {
      found.add(p.normalize(entity.absolute.path));
    }
  }
}

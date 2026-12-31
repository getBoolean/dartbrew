import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:boolean_selector/boolean_selector.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../targets/ctr/project_pubspec.dart';
import '../targets/ctr/safe_yaml.dart';
import '../targets/ctr/test_entrypoint.dart';
import '../test_runner/selection.dart';

/// Platform selector variables matched by `on_platform` in `dart_test.yaml`.
const ctrPlatformVariables = {'ctr', 'vm', 'arm'};

/// Matches `package:test_api`'s `anchoredHyphenatedIdentifier`.
final _hyphenatedIdentifier = RegExp(r'^[a-zA-Z_-][a-zA-Z0-9_-]*$');

/// Matches `package:test_core`'s Dart package name pattern for
/// `fold_stack_frames`.
final _packageNamePattern = RegExp(r'^[a-zA-Z_]\w*(?:\.[a-zA-Z_]\w*)*$');

const _maxYamlNestingDepth = 8;

const _metadataKeys = {
  'timeout',
  'skip',
  'retry',
  'add_tags',
  'verbose_trace',
  'chain_stack_traces',
  'fold_stack_frames',
};

const _runnerKeys = {
  'include_tags',
  'exclude_tags',
  'names',
  'plain_names',
  'paths',
  'reporter',
  'fail_fast',
  'run_skipped',
  'add_presets',
};

/// Parsed representation of a project's `dart_test.yaml` configuration.
///
/// The same type models both the top-level document and individual `presets:`
/// entries (which disallow nested `presets:`).
final class DartTestConfig {
  final String? timeout;
  final bool? skip;
  final String? skipReason;
  final int? retry;
  final List<String> addTags;
  final bool? verboseTrace;
  final bool? chainStackTraces;
  final FoldStackFrames? foldStackFrames;
  final List<String> includeTags;
  final List<String> excludeTags;
  final List<String> names;
  final List<String> plainNames;
  final List<String> paths;
  final String? reporter;
  final bool? failFast;
  final bool? runSkipped;
  final List<String> addPresets;
  final List<TestTagRule> tagRules;
  final Map<String, DartTestConfig> onPlatform;
  final Map<String, DartTestConfig> presets;
  final List<String> warnings;

  const DartTestConfig({
    this.timeout,
    this.skip,
    this.skipReason,
    this.retry,
    this.addTags = const [],
    this.verboseTrace,
    this.chainStackTraces,
    this.foldStackFrames,
    this.includeTags = const [],
    this.excludeTags = const [],
    this.names = const [],
    this.plainNames = const [],
    this.paths = const [],
    this.reporter,
    this.failFast,
    this.runSkipped,
    this.addPresets = const [],
    this.tagRules = const [],
    this.onPlatform = const {},
    this.presets = const {},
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

void _validateYamlDepth(Object? node, int depth, String configPath) {
  if (node is YamlMap) {
    if (depth > _maxYamlNestingDepth) {
      throw FormatException(
        '$configPath exceeds maximum nesting depth ($_maxYamlNestingDepth).',
      );
    }
    for (final entry in node.entries) {
      _validateYamlDepth(entry.key, depth + 1, configPath);
      _validateYamlDepth(entry.value, depth + 1, configPath);
    }
  } else if (node is YamlList) {
    if (depth > _maxYamlNestingDepth) {
      throw FormatException(
        '$configPath exceeds maximum nesting depth ($_maxYamlNestingDepth).',
      );
    }
    for (final item in node) {
      _validateYamlDepth(item, depth + 1, configPath);
    }
  }
}

void _validateTagName(String name, String label) {
  if (!_hyphenatedIdentifier.hasMatch(name)) {
    throw FormatException(
      'Invalid tag name "$name" in $label: tags must match '
      '${_hyphenatedIdentifier.pattern}.',
    );
  }
}

void _validatePresetName(String name, String label) {
  if (!_hyphenatedIdentifier.hasMatch(name)) {
    throw FormatException(
      'Invalid preset name "$name" in $label: presets must match '
      '${_hyphenatedIdentifier.pattern}.',
    );
  }
}

/// Loads configuration from `<project>/dart_test.yaml`, returning an empty
/// config when absent.
///
/// Rejects symbolic links, oversized files, YAML anchors/aliases, excessive
/// nesting depth (`> 8`), invalid tag/preset identifiers, conflicting
/// `fold_stack_frames` keys, and cyclic or dangling `add_presets` references.
/// Emits explicit warnings for unsupported desktop-only keys. Invalid values
/// throw a [FormatException] naming `dart_test.yaml`.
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
  _validateYamlDepth(parsed, 1, configPath);

  final warnings = <String>[];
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

  DartTestConfig parseBlock(
    YamlMap map, {
    required String context,
    required bool allowRunnerKeys,
    required bool allowPresets,
    required bool allowTags,
    required bool allowOnPlatform,
  }) {
    final allowed = <String>{
      ..._metadataKeys,
      if (allowRunnerKeys) ..._runnerKeys,
      if (allowTags) 'tags',
      if (allowOnPlatform) 'on_platform',
      if (allowPresets) 'presets',
    };

    for (final key in map.keys) {
      if (key is! String) {
        throw FormatException('Keys in $context must be strings.');
      }
      chargeDecoded(key);
      if (key == 'presets' && !allowPresets) {
        throw FormatException(
          'Nested "presets" is not supported in $context; use "add_presets" '
          'to inherit presets.',
        );
      }
      if (!allowed.contains(key)) {
        final suffix = allowPresets ? '' : ' in $context';
        warnings.add(
          'Warning: unsupported dart_test.yaml option "$key"$suffix was '
          'ignored.',
        );
      }
    }

    String? readString(String key) {
      if (!map.containsKey(key) || map[key] == null) return null;
      final value = map[key];
      if (value is! String) {
        throw FormatException('"$key" in $context must be a string.');
      }
      chargeDecoded(value);
      return value;
    }

    bool? readBool(String key) {
      if (!map.containsKey(key) || map[key] == null) return null;
      final value = map[key];
      if (value is! bool) {
        throw FormatException('"$key" in $context must be a boolean.');
      }
      return value;
    }

    int? readNonNegativeInt(String key) {
      if (!map.containsKey(key) || map[key] == null) return null;
      final value = map[key];
      if (value is! int || value < 0) {
        throw FormatException(
          '"$key" in $context must be a non-negative integer.',
        );
      }
      return value;
    }

    ({bool? skip, String? skipReason}) readSkip() {
      if (!map.containsKey('skip') || map['skip'] == null) {
        return (skip: null, skipReason: null);
      }
      final value = map['skip'];
      if (value is bool) return (skip: value, skipReason: null);
      if (value is String) {
        chargeDecoded(value);
        return (skip: true, skipReason: value);
      }
      throw FormatException('"skip" in $context must be a boolean or string.');
    }

    List<String> readStringList(String key) {
      if (!map.containsKey(key) || map[key] == null) return const [];
      final value = map[key];
      if (value is String) {
        chargeDecoded(value);
        return [value];
      }
      if (value is YamlList) {
        final result = <String>[];
        for (final item in value) {
          if (item is! String) {
            throw FormatException(
              'Entries of "$key" in $context must be strings.',
            );
          }
          chargeDecoded(item);
          result.add(item);
        }
        return result;
      }
      throw FormatException(
        '"$key" in $context must be a string or list of strings.',
      );
    }

    FoldStackFrames? readFoldStackFrames() {
      if (!map.containsKey('fold_stack_frames') ||
          map['fold_stack_frames'] == null) {
        return null;
      }
      final raw = map['fold_stack_frames'];
      if (raw is! YamlMap) {
        throw FormatException(
          '"fold_stack_frames" in $context must be a YAML map.',
        );
      }
      bool hasExcept = false;
      bool hasOnly = false;
      List<String> packages = const [];
      for (final entry in raw.entries) {
        final key = entry.key;
        if (key is! String || (key != 'except' && key != 'only')) {
          throw FormatException(
            'Keys of "fold_stack_frames" in $context must be "except" or '
            '"only".',
          );
        }
        chargeDecoded(key);
        if (key == 'except') hasExcept = true;
        if (key == 'only') hasOnly = true;
        if (hasExcept && hasOnly) {
          throw FormatException(
            '"fold_stack_frames" in $context cannot specify both "except" and '
            '"only".',
          );
        }
        final value = entry.value;
        if (value is! YamlList) {
          throw FormatException(
            '"fold_stack_frames.$key" in $context must be a list of strings.',
          );
        }
        final parsedPackages = <String>[];
        for (final item in value) {
          if (item is! String || !_packageNamePattern.hasMatch(item)) {
            throw FormatException(
              'Invalid package name "$item" in "fold_stack_frames.$key" of '
              '$context.',
            );
          }
          chargeDecoded(item);
          parsedPackages.add(item);
        }
        packages = parsedPackages;
      }
      if (!hasExcept && !hasOnly) return null;
      return hasOnly
          ? FoldStackFrames.only(packages)
          : FoldStackFrames.except(packages);
    }

    final rawTimeout = readString('timeout');
    final timeout = rawTimeout == null
        ? null
        : validateTestTimeout(rawTimeout, label: '"timeout" in $context');
    final skip = readSkip();
    final retry = readNonNegativeInt('retry');
    final addTags = readStringList('add_tags');
    for (final tag in addTags) {
      _validateTagName(tag, '"add_tags" in $context');
    }
    final verboseTrace = readBool('verbose_trace');
    final chainStackTraces = readBool('chain_stack_traces');
    final foldStackFrames = readFoldStackFrames();

    final includeTags = <String>[];
    final excludeTags = <String>[];
    List<String> names = const [];
    List<String> plainNames = const [];
    List<String> paths = const [];
    String? reporter;
    bool? failFast;
    bool? runSkipped;
    List<String> addPresets = const [];

    if (allowRunnerKeys) {
      final rawIncludeTags = readString('include_tags');
      if (rawIncludeTags != null) {
        validateTagSelector(rawIncludeTags, '"include_tags" in $context');
        includeTags.add(rawIncludeTags);
      }
      final rawExcludeTags = readString('exclude_tags');
      if (rawExcludeTags != null) {
        validateTagSelector(rawExcludeTags, '"exclude_tags" in $context');
        excludeTags.add(rawExcludeTags);
      }
      names = readStringList('names');
      for (final pattern in names) {
        try {
          RegExp(pattern);
        } on FormatException catch (error) {
          throw FormatException(
            'Invalid regex "$pattern" in $context "names": ${error.message}',
          );
        }
      }
      plainNames = readStringList('plain_names');
      paths = readStringList('paths');
      reporter = readString('reporter');
      if (reporter != null && !allowedTestReporters.contains(reporter)) {
        throw FormatException(
          'Unsupported reporter "$reporter" in $context. '
          'Expected one of: ${allowedTestReporters.join(', ')}.',
        );
      }
      failFast = readBool('fail_fast');
      runSkipped = readBool('run_skipped');
      addPresets = readStringList('add_presets');
      for (final preset in addPresets) {
        _validatePresetName(preset, '"add_presets" in $context');
      }
    }

    final tagRules = <TestTagRule>[];
    if (allowTags && map.containsKey('tags') && map['tags'] != null) {
      final rawTags = map['tags'];
      if (rawTags is! YamlMap) {
        throw FormatException('"tags" in $context must be a YAML map.');
      }
      for (final entry in rawTags.entries) {
        final selectorText = entry.key;
        if (selectorText is! String) {
          throw FormatException('Keys of "tags" in $context must be strings.');
        }
        chargeDecoded(selectorText);
        validateTagSelector(selectorText, '"tags" key in $context');
        final selector = BooleanSelector.parse(selectorText);
        for (final variable in selector.variables) {
          _validateTagName(variable, '"tags" key "$selectorText" in $context');
        }
        final value = entry.value;
        if (value == null) continue;
        if (value is! YamlMap) {
          throw FormatException(
            '"tags.$selectorText" in $context must be a YAML map.',
          );
        }
        final parsedTag = parseBlock(
          value,
          context: '$context "tags.$selectorText"',
          allowRunnerKeys: false,
          allowPresets: false,
          allowTags: false,
          allowOnPlatform: false,
        );
        tagRules.add(
          TestTagRule(
            selectorText,
            TestMetadataOverrides(
              timeout: parsedTag.timeout,
              skip: parsedTag.skip,
              skipReason: parsedTag.skipReason,
              retry: parsedTag.retry,
              addTags: parsedTag.addTags,
              verboseTrace: parsedTag.verboseTrace,
              chainStackTraces: parsedTag.chainStackTraces,
              foldStackFrames: parsedTag.foldStackFrames,
            ),
          ),
        );
      }
    }

    final onPlatform = <String, DartTestConfig>{};
    if (allowOnPlatform &&
        map.containsKey('on_platform') &&
        map['on_platform'] != null) {
      final rawOnPlatform = map['on_platform'];
      if (rawOnPlatform is! YamlMap) {
        throw FormatException('"on_platform" in $context must be a YAML map.');
      }
      for (final entry in rawOnPlatform.entries) {
        final selectorText = entry.key;
        if (selectorText is! String) {
          throw FormatException(
            'Keys of "on_platform" in $context must be strings.',
          );
        }
        chargeDecoded(selectorText);
        validateTagSelector(selectorText, '"on_platform" key in $context');
        final value = entry.value;
        if (value == null) continue;
        if (value is! YamlMap) {
          throw FormatException(
            '"on_platform.$selectorText" in $context must be a YAML map.',
          );
        }
        onPlatform[selectorText] = parseBlock(
          value,
          context: '$context "on_platform.$selectorText"',
          allowRunnerKeys: false,
          allowPresets: false,
          allowTags: true,
          allowOnPlatform: false,
        );
      }
    }

    final presets = <String, DartTestConfig>{};
    if (allowPresets && map.containsKey('presets') && map['presets'] != null) {
      final rawPresets = map['presets'];
      if (rawPresets is! YamlMap) {
        throw FormatException('"presets" in $context must be a YAML map.');
      }
      for (final entry in rawPresets.entries) {
        final presetName = entry.key;
        if (presetName is! String) {
          throw FormatException(
            'Keys of "presets" in $context must be strings.',
          );
        }
        chargeDecoded(presetName);
        _validatePresetName(presetName, '"presets" in $context');
        final value = entry.value;
        if (value == null) {
          presets[presetName] = const DartTestConfig();
          continue;
        }
        if (value is! YamlMap) {
          throw FormatException(
            '"presets.$presetName" in $context must be a YAML map.',
          );
        }
        presets[presetName] = parseBlock(
          value,
          context: '$context "presets.$presetName"',
          allowRunnerKeys: true,
          allowPresets: false,
          allowTags: true,
          allowOnPlatform: true,
        );
      }
    }

    return DartTestConfig(
      timeout: timeout,
      skip: skip.skip,
      skipReason: skip.skipReason,
      retry: retry,
      addTags: addTags,
      verboseTrace: verboseTrace,
      chainStackTraces: chainStackTraces,
      foldStackFrames: foldStackFrames,
      includeTags: includeTags,
      excludeTags: excludeTags,
      names: names,
      plainNames: plainNames,
      paths: paths,
      reporter: reporter,
      failFast: failFast,
      runSkipped: runSkipped,
      addPresets: addPresets,
      tagRules: tagRules,
      onPlatform: onPlatform,
      presets: presets,
    );
  }

  final root = parseBlock(
    parsed,
    context: configPath,
    allowRunnerKeys: true,
    allowPresets: true,
    allowTags: true,
    allowOnPlatform: true,
  );

  // Validate all preset references and reject inheritance cycles up front.
  final visited = <String>{};
  final visiting = <String>[];
  void validatePresetGraph(String name, String sourceLabel) {
    final preset = root.presets[name];
    if (preset == null) {
      throw FormatException(
        'Unknown preset "$name" referenced in $sourceLabel of $configPath.',
      );
    }
    if (visiting.contains(name)) {
      throw FormatException(
        'Cyclic preset inheritance involving "$name" in $configPath '
        '(${[...visiting, name].join(' -> ')}).',
      );
    }
    if (visited.contains(name)) return;
    visiting.add(name);
    for (final parent in preset.addPresets) {
      validatePresetGraph(parent, 'preset "$name" "add_presets"');
    }
    visiting.removeLast();
    visited.add(name);
  }

  for (final presetName in root.addPresets) {
    validatePresetGraph(presetName, 'top-level "add_presets"');
  }
  for (final presetName in root.presets.keys) {
    validatePresetGraph(presetName, 'preset "$presetName"');
  }

  return DartTestConfig(
    timeout: root.timeout,
    skip: root.skip,
    skipReason: root.skipReason,
    retry: root.retry,
    addTags: root.addTags,
    verboseTrace: root.verboseTrace,
    chainStackTraces: root.chainStackTraces,
    foldStackFrames: root.foldStackFrames,
    includeTags: root.includeTags,
    excludeTags: root.excludeTags,
    names: root.names,
    plainNames: root.plainNames,
    paths: root.paths,
    reporter: root.reporter,
    failFast: root.failFast,
    runSkipped: root.runSkipped,
    addPresets: root.addPresets,
    tagRules: root.tagRules,
    onPlatform: root.onPlatform,
    presets: root.presets,
    warnings: warnings,
  );
}

final class _MutableConfig {
  String? timeout;
  bool? skip;
  String? skipReason;
  int? retry;
  final List<String> addTags = [];
  bool? verboseTrace;
  bool? chainStackTraces;
  FoldStackFrames? foldStackFrames;
  final List<String> includeTags = [];
  final List<String> excludeTags = [];
  final List<String> names = [];
  final List<String> plainNames = [];
  List<String> paths = const [];
  String? reporter;
  bool? failFast;
  bool? runSkipped;
  final List<TestTagRule> tagRules = [];

  void apply(DartTestConfig layer) {
    if (layer.timeout != null) timeout = layer.timeout;
    if (layer.skip != null) {
      skip = layer.skip;
      skipReason = layer.skipReason;
    }
    if (layer.retry != null) retry = layer.retry;
    for (final tag in layer.addTags) {
      if (!addTags.contains(tag)) addTags.add(tag);
    }
    if (layer.verboseTrace != null) verboseTrace = layer.verboseTrace;
    if (layer.chainStackTraces != null) {
      chainStackTraces = layer.chainStackTraces;
    }
    if (layer.foldStackFrames != null) {
      foldStackFrames = layer.foldStackFrames;
    }
    includeTags.addAll(layer.includeTags);
    excludeTags.addAll(layer.excludeTags);
    names.addAll(layer.names);
    plainNames.addAll(layer.plainNames);
    if (layer.paths.isNotEmpty) paths = layer.paths;
    if (layer.reporter != null) reporter = layer.reporter;
    if (layer.failFast != null) failFast = layer.failFast;
    if (layer.runSkipped != null) runSkipped = layer.runSkipped;
    tagRules.addAll(layer.tagRules);
  }

  void applyMatchingPlatforms(Map<String, DartTestConfig> onPlatform) {
    for (final entry in onPlatform.entries) {
      final selector = BooleanSelector.parse(entry.key);
      if (selector.evaluate(ctrPlatformVariables.contains)) {
        apply(entry.value);
      }
    }
  }
}

/// Validates CLI flags from [args] and merges them with [yamlConfig] in
/// deterministic order:
/// `yamlBase -> matching on_platform blocks -> active presets (depth-first
/// add_presets, diamond-deduplicated) -> explicit CLI flags`.
///
/// Throws [UsageException] (exit 64) for invalid flags or unknown `--preset`
/// names, and [FormatException] (exit 65) for cyclic preset inheritance.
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
  final cliPresets = args.multiOption('preset');
  final String? cliTimeout;
  final int? randomizeSeed;
  try {
    for (final tag in cliTags) {
      validateTagSelector(tag, '--tags');
    }
    for (final tag in cliExcludeTags) {
      validateTagSelector(tag, '--exclude-tags');
    }
    final rawTimeout = args.option('timeout');
    cliTimeout = rawTimeout != null ? validateTestTimeout(rawTimeout) : null;
    randomizeSeed = parseRandomizeOrderingSeed(
      args.option('test-randomize-ordering-seed'),
    );
  } on FormatException catch (error) {
    throw UsageException(error.message, usage);
  }
  for (final preset in cliPresets) {
    if (!yamlConfig.presets.containsKey(preset)) {
      throw UsageException(
        'Unknown preset "$preset". Available presets: '
        '${yamlConfig.presets.isEmpty ? 'none' : yamlConfig.presets.keys.join(', ')}.',
        usage,
      );
    }
  }
  if (randomizeSeed != null &&
      args.option('test-randomize-ordering-seed') == 'random') {
    notices.add(
      'Shuffling test order with '
      '--test-randomize-ordering-seed=$randomizeSeed',
    );
  }

  // Merge order: yamlBase -> matching on_platform -> active presets -> CLI.
  final merged = _MutableConfig()
    ..apply(yamlConfig)
    ..applyMatchingPlatforms(yamlConfig.onPlatform);

  final visitedPresets = <String>{};
  final visitingPresets = <String>[];
  void expandPreset(String name) {
    final preset = yamlConfig.presets[name];
    if (preset == null) {
      throw FormatException(
        'Unknown preset "$name" referenced in dart_test.yaml "add_presets".',
      );
    }
    if (visitingPresets.contains(name)) {
      throw FormatException(
        'Cyclic preset inheritance involving "$name" in dart_test.yaml '
        '(${[...visitingPresets, name].join(' -> ')}).',
      );
    }
    if (visitedPresets.contains(name)) return;
    visitingPresets.add(name);
    for (final parent in preset.addPresets) {
      expandPreset(parent);
    }
    visitingPresets.removeLast();
    visitedPresets.add(name);
    merged
      ..apply(preset)
      ..applyMatchingPlatforms(preset.onPlatform);
  }

  for (final preset in yamlConfig.addPresets) {
    expandPreset(preset);
  }
  for (final preset in cliPresets) {
    expandPreset(preset);
  }

  final cliPlainNames = args.multiOption('plain-name');
  final hasCliTimeout = cliTimeout != null;
  final hasCliChainStackTraces = args.wasParsed('chain-stack-traces');
  final resolvedTagRules = (hasCliTimeout || hasCliChainStackTraces)
      ? [
          for (final rule in merged.tagRules)
            TestTagRule(
              rule.selector,
              TestMetadataOverrides(
                timeout: hasCliTimeout ? null : rule.overrides.timeout,
                skip: rule.overrides.skip,
                skipReason: rule.overrides.skipReason,
                retry: rule.overrides.retry,
                addTags: rule.overrides.addTags,
                verboseTrace: rule.overrides.verboseTrace,
                chainStackTraces: hasCliChainStackTraces
                    ? null
                    : rule.overrides.chainStackTraces,
                foldStackFrames: rule.overrides.foldStackFrames,
              ),
            ),
        ]
      : merged.tagRules;
  return ResolvedTestPlan(
    entrypointConfig: TestEntrypointConfig(
      names: cliNames.isNotEmpty ? cliNames : merged.names,
      plainNames: cliPlainNames.isNotEmpty ? cliPlainNames : merged.plainNames,
      tags: [...merged.includeTags, ...cliTags],
      excludeTags: [...merged.excludeTags, ...cliExcludeTags],
      timeout: cliTimeout ?? merged.timeout,
      skip: merged.skip,
      skipReason: merged.skipReason,
      retry: merged.retry,
      addTags: merged.addTags,
      verboseTrace: merged.verboseTrace,
      failFast: args.wasParsed('fail-fast')
          ? args.flag('fail-fast')
          : (merged.failFast ?? false),
      runSkipped: args.wasParsed('run-skipped')
          ? args.flag('run-skipped')
          : (merged.runSkipped ?? false),
      chainStackTraces: args.wasParsed('chain-stack-traces')
          ? args.flag('chain-stack-traces')
          : (merged.chainStackTraces ?? true),
      foldStackFrames: merged.foldStackFrames,
      tagRules: resolvedTagRules,
      randomizeOrderingSeed: randomizeSeed,
    ),
    reporter: args.wasParsed('reporter')
        ? args.option('reporter')!
        : (merged.reporter ?? 'compact'),
    color: args.wasParsed('color') ? args.flag('color') : defaultColor,
    requestedPaths: args.rest.isNotEmpty ? args.rest : merged.paths,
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

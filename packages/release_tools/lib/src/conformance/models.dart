/// Modes supported by the CTR upstream conformance runner.
enum ConformanceMode {
  aot,
  jit;

  static ConformanceMode parse(String value) => switch (value) {
    'aot' => ConformanceMode.aot,
    'jit' => ConformanceMode.jit,
    _ => throw FormatException('Unknown mode "$value" (expected aot or jit).'),
  };
}

/// Execution environment targeted by a conformance run.
enum ConformanceEnvironment {
  azahar,
  hardware,
  host;

  static ConformanceEnvironment parse(String value) => switch (value) {
    'azahar' => ConformanceEnvironment.azahar,
    'hardware' => ConformanceEnvironment.hardware,
    'host' => ConformanceEnvironment.host,
    _ => throw FormatException(
      'Unknown environment "$value" (expected azahar, hardware, or host).',
    ),
  };
}

/// R19 justification categories required on non-Pass entries in `ctr.status`.
enum R19Category {
  unsupportedByDesign('unsupported-by-design'),
  outOfScope('out-of-scope'),
  azaharLimitation('azahar-limitation'),
  resourceLimit('resource-limit');

  const R19Category(this.wireName);

  final String wireName;

  static R19Category? tryParse(String value) {
    for (final category in values) {
      if (category.wireName == value) return category;
    }
    return null;
  }
}

/// Discovery-time disposition of an upstream Dart SDK test file.
enum TestDisposition {
  runnable('runnable'),
  staticErrorTest('static-error-test'),
  multitest('multitest'),
  unsupportedDirective('unsupported-directive'),
  statusSkipped('status-skipped');

  const TestDisposition(this.wireName);

  final String wireName;
}

/// Expected outcome declared in `ctr.status`.
enum ExpectedOutcome {
  pass('Pass'),
  fail('Fail'),
  compileTimeError('CompileTimeError'),
  runtimeError('RuntimeError'),
  crash('Crash'),
  timeout('Timeout'),
  skip('Skip');

  const ExpectedOutcome(this.wireName);

  final String wireName;

  static ExpectedOutcome? tryParse(String value) {
    for (final outcome in values) {
      if (outcome.wireName == value) return outcome;
    }
    return null;
  }
}

/// Actual execution result for one discovered test.
enum ActualOutcome {
  pass('pass'),
  fail('fail'),
  compileError('compile-error'),
  crash('crash'),
  timeout('timeout'),
  skipped('skipped');

  const ActualOutcome(this.wireName);

  final String wireName;

  /// Whether this actual outcome satisfies [expected].
  bool matches(ExpectedOutcome expected) => switch (expected) {
    ExpectedOutcome.pass => this == ActualOutcome.pass,
    ExpectedOutcome.fail =>
      this == ActualOutcome.fail || this == ActualOutcome.compileError,
    ExpectedOutcome.compileTimeError => this == ActualOutcome.compileError,
    ExpectedOutcome.runtimeError => this == ActualOutcome.fail,
    ExpectedOutcome.crash => this == ActualOutcome.crash,
    ExpectedOutcome.timeout => this == ActualOutcome.timeout,
    ExpectedOutcome.skip => this == ActualOutcome.skipped,
  };
}

/// Validates and normalizes a suite path relative to `<dart-sdk>/tests/`.
String normalizeSuiteName(String suite) {
  for (final unit in suite.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) {
      throw FormatException('Control character in suite path "$suite".');
    }
  }
  if (suite.contains(':')) {
    throw FormatException(
      'Suite must not contain ":" or drive prefixes: $suite',
    );
  }
  final normalized = suite.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
  if (normalized.isEmpty || normalized.startsWith('/')) {
    throw FormatException('Suite must be a relative path under tests/: $suite');
  }
  for (final segment in normalized.split('/')) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw FormatException('Invalid suite path segment in "$suite".');
    }
  }
  return normalized;
}

/// One discovered upstream Dart SDK test file and its parsed directives.
final class TestCase {
  const TestCase({
    required this.id,
    required this.suite,
    required this.relativePath,
    required this.absolutePath,
    required this.disposition,
    this.dispositionReason,
    this.vmOptions = const <String>[],
    this.sharedOptions = const <String>[],
    this.environments = const <String>[],
    this.requirements = const <String>[],
    this.otherResources = const <String>[],
    this.isMultitest = false,
    this.isStaticErrorTest = false,
  });

  /// Canonical test identifier, e.g. `lib/math/min_max_test`.
  final String id;

  /// Suite under `tests/`, e.g. `corelib` or `lib/math`.
  final String suite;

  /// POSIX path relative to `<dart-sdk>/tests/`, e.g. `lib/math/min_max_test.dart`.
  final String relativePath;

  /// Resolved filesystem path to the `.dart` test file.
  final String absolutePath;

  /// Discovery-time disposition (never silently dropped).
  final TestDisposition disposition;

  /// Human-readable reason when [disposition] is not [TestDisposition.runnable].
  final String? dispositionReason;

  final List<String> vmOptions;
  final List<String> sharedOptions;
  final List<String> environments;
  final List<String> requirements;
  final List<String> otherResources;
  final bool isMultitest;
  final bool isStaticErrorTest;
}

/// One rule parsed from `test/conformance/ctr.status`.
final class StatusRule {
  const StatusRule({
    required this.pattern,
    required this.lineNumber,
    required this.expectedOutcomes,
    this.sectionHeader,
    this.r19Category,
    this.comment,
  });

  /// Exact path or glob pattern (e.g. `lib/isolate/spawn_uri*`).
  final String pattern;

  /// 1-based source line number in the status file.
  final int lineNumber;

  /// Allowed expected outcomes for matching tests.
  final List<ExpectedOutcome> expectedOutcomes;

  /// Enclosing `[ ... ]` section expression, or `null` for top-level rules.
  final String? sectionHeader;

  /// Required R19 category for non-`Pass` rules.
  final R19Category? r19Category;

  /// Trailing comment explaining the rule.
  final String? comment;

  bool get expectsSkip =>
      expectedOutcomes.length == 1 &&
      expectedOutcomes.single == ExpectedOutcome.skip;

  Map<String, Object?> toJson() => {
    'pattern': pattern,
    'line': lineNumber,
    if (sectionHeader != null) 'section': sectionHeader,
    'expected': [for (final outcome in expectedOutcomes) outcome.wireName],
    if (r19Category != null) 'category': r19Category!.wireName,
    if (comment != null) 'comment': comment,
  };
}

/// Recorded result for one discovered test in the final conformance report.
final class TestOutcome {
  const TestOutcome({
    required this.id,
    required this.suite,
    required this.disposition,
    required this.actual,
    required this.expected,
    required this.matched,
    this.r19Category,
    this.rulePattern,
    this.reason,
    this.durationMs,
    this.error,
  });

  final String id;
  final String suite;
  final TestDisposition disposition;
  final ActualOutcome actual;
  final List<ExpectedOutcome> expected;
  final bool matched;
  final R19Category? r19Category;
  final String? rulePattern;
  final String? reason;
  final int? durationMs;
  final String? error;

  Map<String, Object?> toJson() => {
    'id': id,
    'suite': suite,
    'disposition': disposition.wireName,
    'actual': actual.wireName,
    'expected': [for (final outcome in expected) outcome.wireName],
    'matched': matched,
    if (r19Category != null) 'category': r19Category!.wireName,
    if (rulePattern != null) 'rule': rulePattern,
    if (reason != null) 'reason': reason,
    if (durationMs != null) 'duration_ms': durationMs,
    if (error != null) 'error': error,
  };
}

/// Complete deterministic JSON report emitted by a conformance run.
final class ConformanceReport {
  const ConformanceReport({
    required this.mode,
    required this.environment,
    required this.shardIndex,
    required this.shardCount,
    required this.suites,
    required this.discoveredCount,
    required this.runnableCount,
    required this.executedCount,
    required this.passedCount,
    required this.expectedFailureCount,
    required this.unexpectedFailureCount,
    required this.skippedCount,
    required this.staleRules,
    required this.outcomes,
  });

  static const int schemaVersion = 1;

  final ConformanceMode mode;
  final ConformanceEnvironment environment;
  final int shardIndex;
  final int shardCount;
  final List<String> suites;
  final int discoveredCount;
  final int runnableCount;
  final int executedCount;
  final int passedCount;
  final int expectedFailureCount;
  final int unexpectedFailureCount;
  final int skippedCount;
  final List<StatusRule> staleRules;
  final List<TestOutcome> outcomes;

  bool get succeeded => unexpectedFailureCount == 0;

  Map<String, Object?> toJson() => {
    'schema': schemaVersion,
    'mode': mode.name,
    'environment': environment.name,
    'shard': {'index': shardIndex, 'count': shardCount},
    'suites': suites,
    'summary': {
      'discovered': discoveredCount,
      'runnable': runnableCount,
      'executed': executedCount,
      'passed': passedCount,
      'expected_failures': expectedFailureCount,
      'unexpected_failures': unexpectedFailureCount,
      'skipped': skippedCount,
      'stale_rules': staleRules.length,
    },
    'stale_rules': [for (final rule in staleRules) rule.toJson()],
    'outcomes': [for (final outcome in outcomes) outcome.toJson()],
  };
}

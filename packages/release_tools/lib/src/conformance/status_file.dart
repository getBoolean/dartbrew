import 'models.dart';

/// Parsed representation of `test/conformance/ctr.status`.
///
/// Syntax (compatible with Dart SDK status files, with required R19 tags):
/// ```
/// [ $mode == aot && $environment == azahar ]
/// lib/isolate/spawn_uri*: Skip # [unsupported-by-design] CTR has no spawnUri.
/// ```
final class StatusFile {
  const StatusFile(this.rules);

  final List<StatusRule> rules;

  /// Parses [source] into a validated [StatusFile].
  ///
  /// Throws [FormatException] on syntax errors, unsafe path patterns, unknown
  /// condition variables, unknown or conflicting outcome tokens (such as
  /// combining `Skip` with other outcomes), or non-`Pass` rules missing an R19
  /// `[<category>]` justification tag and reason.
  factory StatusFile.parse(String source) {
    final rules = <StatusRule>[];
    String? activeSection;
    final lines = source.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final lineNumber = i + 1;
      final raw = lines[i].replaceFirst('\r', '');
      final trimmed = raw.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;

      if (trimmed.startsWith('[')) {
        final commentIndex = trimmed.indexOf('#');
        final headerPart =
            (commentIndex >= 0 ? trimmed.substring(0, commentIndex) : trimmed)
                .trim();
        if (!headerPart.endsWith(']')) {
          throw FormatException(
            'Unterminated section header on line $lineNumber: $trimmed',
          );
        }
        final expression = headerPart
            .substring(1, headerPart.length - 1)
            .trim();
        if (expression.isEmpty) {
          throw FormatException('Empty section header on line $lineNumber.');
        }
        _validateCondition(expression, lineNumber);
        activeSection = expression;
        continue;
      }

      String rulePart;
      String? rawComment;
      final commentIndex = trimmed.indexOf('#');
      if (commentIndex >= 0) {
        rulePart = trimmed.substring(0, commentIndex).trim();
        rawComment = trimmed.substring(commentIndex + 1).trim();
      } else {
        rulePart = trimmed;
      }

      final colonIndex = rulePart.indexOf(':');
      if (colonIndex <= 0) {
        throw FormatException(
          'Expected "<pattern>: <outcomes>" on line $lineNumber: $trimmed',
        );
      }
      final pattern = rulePart.substring(0, colonIndex).trim();
      _validatePattern(pattern, lineNumber);

      final outcomeSpec = rulePart.substring(colonIndex + 1).trim();
      if (outcomeSpec.isEmpty) {
        throw FormatException('Missing outcomes on line $lineNumber: $trimmed');
      }
      final outcomes = <ExpectedOutcome>[];
      for (final rawToken in outcomeSpec.split(',')) {
        final token = rawToken.trim();
        if (token.isEmpty) {
          throw FormatException(
            'Empty outcome token on line $lineNumber: $trimmed',
          );
        }
        final parsed = ExpectedOutcome.tryParse(token);
        if (parsed == null) {
          throw FormatException(
            'Unknown outcome "$token" on line $lineNumber.',
          );
        }
        if (!outcomes.contains(parsed)) {
          outcomes.add(parsed);
        }
      }

      if (outcomes.contains(ExpectedOutcome.skip) && outcomes.length > 1) {
        throw FormatException(
          'Skip cannot be combined with other outcomes on line $lineNumber: '
          '$trimmed',
        );
      }

      final requiresCategory = outcomes.any(
        (outcome) => outcome != ExpectedOutcome.pass,
      );
      R19Category? category;
      String? commentText = rawComment;
      if (rawComment != null && rawComment.startsWith('[')) {
        final close = rawComment.indexOf(']');
        if (close > 1) {
          final tag = rawComment.substring(1, close).trim();
          category = R19Category.tryParse(tag);
          if (category == null) {
            throw FormatException(
              'Unknown R19 category "[$tag]" on line $lineNumber.',
            );
          }
          commentText = rawComment.substring(close + 1).trim();
        }
      }
      if (requiresCategory && category == null) {
        throw FormatException(
          'Non-Pass rule on line $lineNumber must include an R19 category tag '
          'such as "# [unsupported-by-design] reason".',
        );
      }
      if (requiresCategory && (commentText == null || commentText.isEmpty)) {
        throw FormatException(
          'Non-Pass rule on line $lineNumber must include a reason after its '
          'R19 category tag.',
        );
      }

      rules.add(
        StatusRule(
          pattern: pattern,
          lineNumber: lineNumber,
          expectedOutcomes: List<ExpectedOutcome>.unmodifiable(outcomes),
          sectionHeader: activeSection,
          r19Category: category,
          comment: (commentText == null || commentText.isEmpty)
              ? null
              : commentText,
        ),
      );
    }
    return StatusFile(List<StatusRule>.unmodifiable(rules));
  }

  /// Evaluates rules active for [mode] and [environment] against [testId].
  ///
  /// Returns the last matching active [StatusRule], or `null` if no active
  /// rule matches (in which case the implicit expectation is `[Pass]`).
  StatusRule? match(
    String testId, {
    required ConformanceMode mode,
    required ConformanceEnvironment environment,
    Iterable<String> fixtures = const [],
  }) {
    // Most of the pinned cases have no exception. Avoid parsing conditions
    // or allocating path segments for unrelated rules on every lookup.
    final dependencies = fixtures.toSet();
    for (final rule in rules.reversed) {
      final matches = rule.pattern.startsWith('@')
          ? dependencies.contains(rule.pattern)
          : globMatches(rule.pattern, testId);
      if (matches && _sectionMatches(rule.sectionHeader, mode, environment)) {
        return rule;
      }
    }
    return null;
  }

  /// Returns active rules for [mode] and [environment] that did not match any
  /// test ID in [discoveredTestIds].
  ///
  /// When [suites] is non-empty, only rules whose pattern can match a path
  /// within one of the requested [suites] are checked so partial suite runs do
  /// not flag unrelated suites' rules as stale.
  List<StatusRule> findStaleRules({
    required Iterable<String> discoveredTestIds,
    required ConformanceMode mode,
    required ConformanceEnvironment environment,
    List<String> suites = const <String>[],
  }) {
    final ids = discoveredTestIds.toSet();
    final normalizedSuites = [
      for (final suite in suites) normalizeSuiteName(suite),
    ];
    final stale = <StatusRule>[];
    for (final rule in rules) {
      if (!_sectionMatches(rule.sectionHeader, mode, environment)) continue;
      if (normalizedSuites.isNotEmpty &&
          !_patternCanMatchSuites(rule.pattern, normalizedSuites)) {
        continue;
      }
      final anyMatch =
          rule.pattern.contains('*') && !rule.pattern.startsWith('@')
          ? ids.any((id) => globMatches(rule.pattern, id))
          : ids.contains(rule.pattern);
      if (!anyMatch) {
        stale.add(rule);
      }
    }
    return List<StatusRule>.unmodifiable(stale);
  }
}

/// Returns true if [pattern] can potentially match at least one test ID inside
/// any suite in [suites], including wildcard patterns such as `lib/*`,
/// `lib/math*`, or `**/missing_test`.
bool _patternCanMatchSuites(String pattern, List<String> suites) {
  final patternSegments = pattern.split('/');
  for (final suite in suites) {
    final suiteSegments = suite.split('/');
    if (_prefixMatchesSuite(patternSegments, suiteSegments)) {
      return true;
    }
  }
  return false;
}

bool _prefixMatchesSuite(
  List<String> patternSegments,
  List<String> suiteSegments,
) {
  final overlap = patternSegments.length < suiteSegments.length
      ? patternSegments.length
      : suiteSegments.length;
  for (var i = 0; i < overlap; i++) {
    if (patternSegments[i] == '**') return true;
    if (!_matchSegment(patternSegments[i], suiteSegments[i])) return false;
  }
  return true;
}

void _validatePattern(String pattern, int lineNumber) {
  if (pattern.isEmpty) {
    throw FormatException('Empty rule pattern on line $lineNumber.');
  }
  if (pattern.startsWith('/') || pattern.contains('\\')) {
    throw FormatException(
      'Rule pattern must be a relative POSIX path on line $lineNumber: $pattern',
    );
  }
  for (final unit in pattern.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) {
      throw FormatException(
        'Control character in rule pattern on line $lineNumber.',
      );
    }
  }
  final segments = pattern.split('/');
  for (final segment in segments) {
    if (segment.isEmpty || segment == '.' || segment == '..') {
      throw FormatException(
        'Invalid path segment in rule pattern on line $lineNumber: $pattern',
      );
    }
  }
}

void _validateCondition(String expression, int lineNumber) {
  _evaluateCondition(
    expression,
    mode: ConformanceMode.aot,
    environment: ConformanceEnvironment.azahar,
    lineNumber: lineNumber,
  );
}

bool _sectionMatches(
  String? header,
  ConformanceMode mode,
  ConformanceEnvironment environment,
) {
  if (header == null) return true;
  return _evaluateCondition(
    header,
    mode: mode,
    environment: environment,
    lineNumber: 0,
  );
}

bool _evaluateCondition(
  String expression, {
  required ConformanceMode mode,
  required ConformanceEnvironment environment,
  required int lineNumber,
}) {
  // OR clauses separated by `||`, each composed of AND terms separated by `&&`.
  // Evaluate every clause so syntax errors in later branches are always caught.
  final orParts = expression.split('||');
  var matched = false;
  for (final orPart in orParts) {
    final trimmedOr = orPart.trim();
    if (trimmedOr.isEmpty) {
      throw FormatException(
        'Malformed "||" condition on line $lineNumber: $expression',
      );
    }
    var andResult = true;
    for (final andPart in trimmedOr.split('&&')) {
      final term = andPart.trim();
      if (term.isEmpty) {
        throw FormatException(
          'Malformed "&&" condition on line $lineNumber: $expression',
        );
      }
      if (!_evaluateTerm(term, mode, environment, lineNumber)) {
        andResult = false;
      }
    }
    if (andResult) matched = true;
  }
  return matched;
}

final RegExp _termPattern = RegExp(
  r'^\$(mode|environment)\s*(==|!=)\s*([a-z0-9_-]+)$',
);

bool _evaluateTerm(
  String term,
  ConformanceMode mode,
  ConformanceEnvironment environment,
  int lineNumber,
) {
  final match = _termPattern.firstMatch(term);
  if (match == null) {
    throw FormatException(
      'Invalid condition term "$term" on line $lineNumber '
      '(expected \$mode or \$environment with == or !=).',
    );
  }
  final variable = match.group(1)!;
  final comparisonOperator = match.group(2)!;
  final rightValue = match.group(3)!;

  final String leftValue;
  if (variable == 'mode') {
    ConformanceMode.parse(rightValue);
    leftValue = mode.name;
  } else {
    ConformanceEnvironment.parse(rightValue);
    leftValue = environment.name;
  }
  return comparisonOperator == '=='
      ? leftValue == rightValue
      : leftValue != rightValue;
}

/// Non-backtracking iterative glob matcher for conformance test IDs.
///
/// - `*` matches any sequence of characters except `/`.
/// - `**` matches any sequence of characters including `/`.
bool globMatches(String pattern, String value) {
  final star = pattern.indexOf('*');
  if (star < 0) return pattern == value;
  // A final ** may consume zero segments (e.g. foo/** also matches foo).
  final slash = pattern.lastIndexOf('/', star);
  if (slash > 0 && !value.startsWith(pattern.substring(0, slash))) return false;
  final patternSegments = pattern.split('/');
  final valueSegments = value.split('/');
  return _matchSegments(patternSegments, valueSegments);
}

bool _matchSegments(List<String> patternSegments, List<String> valueSegments) {
  var patternIndex = 0;
  var valueIndex = 0;
  var starPatternIndex = -1;
  var starValueIndex = -1;
  while (valueIndex < valueSegments.length) {
    if (patternIndex < patternSegments.length &&
        patternSegments[patternIndex] == '**') {
      starPatternIndex = patternIndex;
      starValueIndex = valueIndex;
      patternIndex++;
    } else if (patternIndex < patternSegments.length &&
        _matchSegment(
          patternSegments[patternIndex],
          valueSegments[valueIndex],
        )) {
      patternIndex++;
      valueIndex++;
    } else if (starPatternIndex != -1) {
      patternIndex = starPatternIndex + 1;
      starValueIndex++;
      valueIndex = starValueIndex;
    } else {
      return false;
    }
  }
  while (patternIndex < patternSegments.length &&
      patternSegments[patternIndex] == '**') {
    patternIndex++;
  }
  return patternIndex == patternSegments.length;
}

bool _matchSegment(String patternSegment, String valueSegment) {
  var patternIndex = 0;
  var valueIndex = 0;
  var starPatternIndex = -1;
  var starValueIndex = -1;
  while (valueIndex < valueSegment.length) {
    if (patternIndex < patternSegment.length &&
        patternSegment[patternIndex] == '*') {
      starPatternIndex = patternIndex;
      starValueIndex = valueIndex;
      patternIndex++;
    } else if (patternIndex < patternSegment.length &&
        patternSegment[patternIndex] == valueSegment[valueIndex]) {
      patternIndex++;
      valueIndex++;
    } else if (starPatternIndex != -1) {
      patternIndex = starPatternIndex + 1;
      starValueIndex++;
      valueIndex = starValueIndex;
    } else {
      return false;
    }
  }
  while (patternIndex < patternSegment.length &&
      patternSegment[patternIndex] == '*') {
    patternIndex++;
  }
  return patternIndex == patternSegment.length;
}

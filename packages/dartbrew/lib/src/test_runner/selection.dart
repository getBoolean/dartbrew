import 'dart:math' as math;

import 'package:boolean_selector/boolean_selector.dart';

/// Allowed values of `dartbrew test --reporter`.
const allowedTestReporters = [
  'compact',
  'expanded',
  'failures-only',
  'silent',
  'json',
];

final _timeoutNumber = RegExp(r'^(?:\d+(?:\.\d+)?|\.\d+)$');
// Case-sensitive on duration units to match `package:test_api` `Timeout.parse`,
// while allowing optional whitespace between segments (e.g., `1m30s`, `1m 30s`).
final _timeoutPart = RegExp(r'((?:\d+(?:\.\d+)?|\.\d+))(ms|us|[dhms])\s*');

/// Per-suite query filters parsed from `path/to/foo_test.dart?name=...`.
final class TestSuiteFilter {
  final List<String> names;
  final List<String> plainNames;
  final String? fullName;

  const TestSuiteFilter({
    this.names = const [],
    this.plainNames = const [],
    this.fullName,
  });

  bool get isEmpty => names.isEmpty && plainNames.isEmpty && fullName == null;
}

/// One parsed positional path argument to `dartbrew test`.
final class ParsedTestPath {
  final String filePath;
  final TestSuiteFilter filter;

  const ParsedTestPath(this.filePath, this.filter);
}

const _maxTagSelectorLength = 1024;
const _maxTagSelectorOperators = 64;
final _tagSelectorOperators = RegExp(r'\(|\!|\?|\|\||&&|/\*');

/// Validates a `package:test` boolean tag selector using
/// `package:boolean_selector`. Throws a [FormatException] when invalid or
/// overly complex (protecting `BooleanSelector.parse`'s recursive-descent
/// parser on both host and CTR device stacks).
void validateTagSelector(String expression, String label) {
  if (expression.length > _maxTagSelectorLength) {
    throw FormatException(
      'Invalid $label selector: exceeds maximum length '
      '($_maxTagSelectorLength characters).',
    );
  }
  var count = 0;
  for (final _ in _tagSelectorOperators.allMatches(expression)) {
    count++;
    if (count > _maxTagSelectorOperators) {
      throw FormatException(
        'Invalid $label selector: exceeds maximum operator/nesting depth '
        '($_maxTagSelectorOperators).',
      );
    }
  }
  try {
    BooleanSelector.parse(expression);
  } on FormatException catch (error) {
    throw FormatException(
      'Invalid $label selector "$expression": ${error.message}',
    );
  }
}

/// Validates a `package:test` timeout value (`none`, `<factor>x`, or
/// lowercase duration segments such as `30s`, `1m30s`, `1m 30s`, `500ms`) and
/// returns the trimmed string. Throws a [FormatException] when invalid.
String validateTestTimeout(String raw, {String label = '--timeout'}) {
  final value = raw.trim();
  if (value.isEmpty) {
    throw FormatException('Invalid $label "$raw".');
  }
  if (value == 'none') return 'none';
  if (value.endsWith('x') || value.endsWith('X')) {
    final numberText = value.substring(0, value.length - 1);
    final factor = double.tryParse(numberText);
    if (!_timeoutNumber.hasMatch(numberText) ||
        factor == null ||
        !factor.isFinite ||
        factor <= 0) {
      throw FormatException(
        'Invalid $label "$raw": expected a positive factor like "2x", '
        'a duration like "30s", or "none".',
      );
    }
    return value;
  }
  var offset = 0;
  var matched = false;
  while (offset < value.length) {
    final match = _timeoutPart.matchAsPrefix(value, offset);
    if (match == null) {
      throw FormatException(
        'Invalid $label "$raw": expected a duration like "30s" or "1m30s" '
        '(lowercase units d/h/m/s/ms/us), a factor like "2x", or "none".',
      );
    }
    final amount = double.tryParse(match.group(1)!);
    if (amount == null || !amount.isFinite || amount < 0) {
      throw FormatException('Invalid $label "$raw".');
    }
    matched = true;
    offset = match.end;
  }
  if (!matched) {
    throw FormatException('Invalid $label "$raw".');
  }
  return value;
}

/// Parses `--test-randomize-ordering-seed`: null when unset, a generated seed
/// for `"random"`, or a non-negative 32-bit unsigned integer.
/// Throws a [FormatException] when invalid.
int? parseRandomizeOrderingSeed(String? raw, {int Function()? generateSeed}) {
  if (raw == null || raw.isEmpty) return null;
  if (raw == 'random') {
    return (generateSeed ?? () => math.Random.secure().nextInt(1 << 31))();
  }
  final parsed = int.tryParse(raw);
  if (parsed == null || parsed < 0 || parsed > 0xFFFFFFFF) {
    throw FormatException(
      'Invalid --test-randomize-ordering-seed "$raw": expected "random" or '
      'a non-negative 32-bit integer.',
    );
  }
  return parsed;
}

/// Parses a positional test path argument, including optional query filters
/// (`?name=`, `?plain-name=`, `?full-name=`). Throws a [FormatException] when
/// malformed or when unsupported query parameters (`?line=`, `?col=`) appear.
ParsedTestPath parseTestPathArgument(String raw) {
  final queryIndex = raw.indexOf('?');
  if (queryIndex == -1) {
    return ParsedTestPath(raw, const TestSuiteFilter());
  }
  final filePath = raw.substring(0, queryIndex);
  final query = raw.substring(queryIndex + 1);
  if (filePath.isEmpty) {
    throw FormatException('Invalid test path "$raw": missing file path.');
  }
  final Map<String, List<String>> params;
  try {
    params = Uri(query: query).queryParametersAll;
  } on FormatException catch (error) {
    throw FormatException(
      'Invalid query parameters in test path "$raw": ${error.message}',
    );
  }
  final names = <String>[];
  final plainNames = <String>[];
  String? fullName;
  for (final MapEntry(:key, :value) in params.entries) {
    switch (key) {
      case 'name':
        for (final pattern in value) {
          try {
            RegExp(pattern);
          } on FormatException catch (error) {
            throw FormatException(
              'Invalid ?name pattern "$pattern" in "$raw": ${error.message}',
            );
          }
          names.add(pattern);
        }
      case 'plain-name':
        plainNames.addAll(value);
      case 'full-name':
        if (value.length > 1) {
          throw FormatException(
            'Multiple ?full-name filters in "$raw" are not supported.',
          );
        }
        fullName = value.single;
      case 'line':
      case 'col':
        throw FormatException(
          'Line/column test filters (?$key=) are not supported on CTR; use '
          '?name=, ?plain-name=, or ?full-name= instead.',
        );
      default:
        throw FormatException(
          'Unsupported query parameter "?$key=" in test path "$raw".',
        );
    }
  }
  return ParsedTestPath(
    filePath,
    TestSuiteFilter(names: names, plainNames: plainNames, fullName: fullName),
  );
}

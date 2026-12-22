import 'package:yaml/yaml.dart';

const _maxYamlFlowOpeners = 128;
const _maxYamlIndentColumns = 128;
const _maxYamlLineBlockIndicators = 32;

/// Fail-closed pre-parse guard run before calling `package:yaml`'s `loadYaml`.
///
/// 1. Always bounds collection nesting without relying on quote/comment
///    skipping: caps total `[`/`{` openers in the document (`<= 128`), leading
///    whitespace (spaces and tabs, `<= 128`), and total inline `-`/`?`/`:`
///    block indicators per line (`<= 32`), preventing unhandled
///    `StackOverflowError` in `package:yaml`'s recursive loader.
/// 2. Whenever `&` or `*` appears in [source], strictly rejects YAML anchors
///    (`&`) and aliases (`*`) as well as lexer-desync constructs (`%`
///    directives, `!` tags, `|`/`>` block scalars, multiline flow collections,
///    multiline/unterminated quotes, and quotes/flow openers on indented
///    plain-scalar continuation lines), matching `package:yaml`'s own
///    `_isPlainSafeAt` / JSON-key `:` delimiter rules so no plain scalar can
///    desync quotes or comments.
void validateSafeYamlSource(String source, String path) {
  final len = source.length;
  bool isSpaceOrTab(int code) => code == 0x20 || code == 0x09;
  bool isLineBreak(int code) => code == 0x0A || code == 0x0D;
  bool isFlowDelimiter(int code) =>
      code == 0x5B || // [
      code == 0x5D || // ]
      code == 0x7B || // {
      code == 0x7D || // }
      code == 0x2C; // ,

  // Pass 1 (always): bound nesting without ever decrementing flow openers or
  // stopping block-indicator counting mid-line, and count both spaces and tabs
  // in leading indentation (matching package:yaml's scanner column advance).
  var totalFlowOpeners = 0;
  var pos = 0;
  while (pos < len) {
    if (source.codeUnitAt(pos) == 0xFEFF) pos++;
    var indent = 0;
    while (pos < len && isSpaceOrTab(source.codeUnitAt(pos))) {
      indent++;
      if (indent > _maxYamlIndentColumns) {
        throw FormatException(
          '$path exceeds maximum indentation depth '
          '($_maxYamlIndentColumns columns).',
        );
      }
      pos++;
    }
    var lineBlockIndicators = 0;
    while (pos < len && !isLineBreak(source.codeUnitAt(pos))) {
      final c = source.codeUnitAt(pos);
      if (c == 0x5B || c == 0x7B) {
        totalFlowOpeners++;
        if (totalFlowOpeners > _maxYamlFlowOpeners) {
          throw FormatException(
            '$path exceeds maximum flow collection count '
            '($_maxYamlFlowOpeners).',
          );
        }
      } else if (c == 0x2D || c == 0x3F || c == 0x3A) {
        final next = pos + 1 < len ? source.codeUnitAt(pos + 1) : -1;
        if (next == -1 || next <= 0x20 || next >= 0x7F) {
          lineBlockIndicators++;
          if (lineBlockIndicators > _maxYamlLineBlockIndicators) {
            throw FormatException(
              '$path exceeds maximum inline block indicators per line '
              '($_maxYamlLineBlockIndicators).',
            );
          }
        }
      }
      pos++;
    }
    if (pos < len) {
      if (source.codeUnitAt(pos) == 0x0D &&
          pos + 1 < len &&
          source.codeUnitAt(pos + 1) == 0x0A) {
        pos += 2;
      } else {
        pos++;
      }
    }
  }

  // Pass 2: fast-path exit when neither `&` nor `*` appears anywhere.
  if (!source.contains('&') && !source.contains('*')) return;

  var i = 0;
  var atLineStart = true;
  var atNodeStart = true;
  var canStartComment = true;
  var afterFlowJsonValue = false;
  var flowDepth = 0;
  var lineIndent = 0;
  var lineHasTokens = false;
  var lineHasBlockIndicator = false;
  var lineEnteredPlainScalar = false;
  var prevLineEnteredPlainScalar = false;
  var plainContainerIndent = -1;

  // Matches package:yaml Scanner._isPlainSafeAt(1) == false.
  bool isIndicatorBoundary(int next) =>
      next == -1 ||
      next <= 0x20 ||
      next == 0xFEFF ||
      next >= 0x7F ||
      (flowDepth > 0 && isFlowDelimiter(next));

  void skipToEndOfLine() {
    while (i < len && !isLineBreak(source.codeUnitAt(i))) {
      i++;
    }
  }

  while (i < len) {
    if (atLineStart) {
      var indent = 0;
      if (source.codeUnitAt(i) == 0xFEFF) {
        if (i > 0) {
          throw FormatException(
            'Mid-file BOM is not supported alongside "&" or "*" in $path.',
          );
        }
        // Matches EagerSpanScanner advancing column from 0 to 1 on a leading
        // BOM, so column-0 `---`/`...` document markers are not matched.
        indent = 1;
        i++;
      }
      if (indent == 0 && i < len && source.codeUnitAt(i) == 0x25) {
        throw FormatException('YAML directives are not supported in $path.');
      }
      while (i < len && isSpaceOrTab(source.codeUnitAt(i))) {
        indent++;
        i++;
      }
      lineIndent = indent;
      lineHasTokens = false;
      lineHasBlockIndicator = false;
      lineEnteredPlainScalar = false;
      afterFlowJsonValue = false;
      if (indent == 0 && i + 2 < len) {
        final c0 = source.codeUnitAt(i);
        if ((c0 == 0x2D || c0 == 0x2E) &&
            source.codeUnitAt(i + 1) == c0 &&
            source.codeUnitAt(i + 2) == c0) {
          final after = i + 3 < len ? source.codeUnitAt(i + 3) : -1;
          if (after == -1 || isSpaceOrTab(after) || isLineBreak(after)) {
            i += 3;
            atLineStart = false;
            atNodeStart = true;
            canStartComment = false;
            prevLineEnteredPlainScalar = false;
            plainContainerIndent = -1;
            continue;
          }
        }
      }
      atLineStart = false;
      atNodeStart = true;
      canStartComment = true;
      continue;
    }

    final code = source.codeUnitAt(i);
    if (isLineBreak(code)) {
      if (flowDepth > 0) {
        throw FormatException(
          'Multiline flow collections are not supported alongside "&" or "*" '
          'in $path.',
        );
      }
      if (code == 0x0D && i + 1 < len && source.codeUnitAt(i + 1) == 0x0A) {
        i += 2;
      } else {
        i++;
      }
      if (lineHasTokens) {
        if (lineHasBlockIndicator) {
          plainContainerIndent = lineIndent;
        }
        prevLineEnteredPlainScalar = lineEnteredPlainScalar;
      }
      atLineStart = true;
      atNodeStart = true;
      canStartComment = true;
      afterFlowJsonValue = false;
      continue;
    }
    if (isSpaceOrTab(code)) {
      i++;
      canStartComment = true;
      continue;
    }
    if (code == 0x23 && canStartComment) {
      skipToEndOfLine();
      continue;
    }

    if (!lineHasTokens) {
      lineHasTokens = true;
      if (prevLineEnteredPlainScalar && lineIndent <= plainContainerIndent) {
        prevLineEnteredPlainScalar = false;
      }
    }
    final inPlainContinuation =
        flowDepth == 0 &&
        prevLineEnteredPlainScalar &&
        lineIndent > plainContainerIndent;

    if (atNodeStart) {
      if (code == 0x26 || code == 0x2A) {
        throw FormatException(
          'YAML anchors and aliases are not supported in $path.',
        );
      }
      if (code == 0x21) {
        throw FormatException('YAML tags are not supported in $path.');
      }
      if (code == 0x7C || code == 0x3E) {
        throw FormatException(
          'YAML block scalars are not supported alongside "&" or "*" in $path.',
        );
      }
      if (code == 0x27 || code == 0x22) {
        if (inPlainContinuation) {
          throw FormatException(
            'Ambiguous quoted scalar on plain-scalar continuation line in '
            '$path.',
          );
        }
        if (code == 0x27) {
          i++;
          var closed = false;
          while (i < len) {
            final c = source.codeUnitAt(i);
            if (isLineBreak(c)) break;
            if (c == 0x27) {
              i++;
              if (i < len && source.codeUnitAt(i) == 0x27) {
                i++;
                continue;
              }
              closed = true;
              break;
            }
            i++;
          }
          if (!closed) {
            throw FormatException(
              'Multiline or unterminated single-quoted scalar is not '
              'supported alongside "&" or "*" in $path.',
            );
          }
        } else {
          i++;
          var closed = false;
          while (i < len) {
            final c = source.codeUnitAt(i);
            if (isLineBreak(c)) break;
            if (c == 0x5C) {
              if (i + 1 >= len || isLineBreak(source.codeUnitAt(i + 1))) {
                break;
              }
              i += 2;
              continue;
            }
            i++;
            if (c == 0x22) {
              closed = true;
              break;
            }
          }
          if (!closed) {
            throw FormatException(
              'Multiline or unterminated double-quoted scalar is not '
              'supported alongside "&" or "*" in $path.',
            );
          }
        }
        atNodeStart = false;
        canStartComment = true;
        afterFlowJsonValue = flowDepth > 0;
        continue;
      }
      if (code == 0x5B || code == 0x7B) {
        if (inPlainContinuation) {
          throw FormatException(
            'Ambiguous flow collection on plain-scalar continuation line in '
            '$path.',
          );
        }
        flowDepth++;
        atNodeStart = true;
        canStartComment = true;
        afterFlowJsonValue = false;
        i++;
        continue;
      }
      if (code == 0x5D || code == 0x7D || code == 0x2C) {
        if (flowDepth == 0) {
          throw FormatException('Unexpected YAML flow delimiter in $path.');
        }
        final isClosing = code == 0x5D || code == 0x7D;
        if (isClosing) flowDepth--;
        atNodeStart = !isClosing;
        canStartComment = true;
        afterFlowJsonValue = isClosing && flowDepth > 0;
        i++;
        continue;
      }
      if (code == 0x2D || code == 0x3F || code == 0x3A) {
        if (inPlainContinuation && (code == 0x2D || code == 0x3F)) {
          throw FormatException(
            'Ambiguous block indicator on plain-scalar continuation line in '
            '$path.',
          );
        }
        final next = i + 1 < len ? source.codeUnitAt(i + 1) : -1;
        i++;
        if (isIndicatorBoundary(next)) {
          if (flowDepth == 0) {
            lineHasBlockIndicator = true;
            if (code == 0x3A) prevLineEnteredPlainScalar = false;
          }
          atNodeStart = true;
          canStartComment = true;
          afterFlowJsonValue = false;
          if (code == 0x3A) lineEnteredPlainScalar = false;
        } else {
          atNodeStart = false;
          canStartComment = false;
          afterFlowJsonValue = false;
          lineEnteredPlainScalar = true;
        }
        continue;
      }
      atNodeStart = false;
      canStartComment = false;
      afterFlowJsonValue = false;
      lineEnteredPlainScalar = true;
      i++;
      continue;
    }

    if (flowDepth > 0 && isFlowDelimiter(code)) {
      final isClosing = code == 0x5D || code == 0x7D;
      if (code == 0x5B || code == 0x7B) {
        flowDepth++;
      } else if (isClosing) {
        flowDepth--;
      }
      atNodeStart = code == 0x5B || code == 0x7B || code == 0x2C;
      canStartComment = true;
      afterFlowJsonValue = isClosing && flowDepth > 0;
      i++;
      continue;
    }
    if (code == 0x3A) {
      final next = i + 1 < len ? source.codeUnitAt(i + 1) : -1;
      i++;
      if ((flowDepth > 0 && afterFlowJsonValue) || isIndicatorBoundary(next)) {
        if (flowDepth == 0) {
          lineHasBlockIndicator = true;
          prevLineEnteredPlainScalar = false;
        }
        atNodeStart = true;
        canStartComment = true;
        afterFlowJsonValue = false;
        lineEnteredPlainScalar = false;
      } else {
        canStartComment = false;
        afterFlowJsonValue = false;
        lineEnteredPlainScalar = true;
      }
      continue;
    }
    canStartComment = false;
    afterFlowJsonValue = false;
    i++;
  }
}

/// Converts a parsed [YamlMap] recursively into plain Dart `Map`/`List`/scalar
/// objects suitable for JSON encoding.
Map<String, Object?> yamlMapToPlain(YamlMap map) => {
  for (final entry in map.entries)
    if (entry.key is String)
      entry.key as String: _yamlValueToPlain(entry.value),
};

Object? _yamlValueToPlain(Object? value) => switch (value) {
  final YamlMap m => yamlMapToPlain(m),
  final YamlList l => [for (final item in l) _yamlValueToPlain(item)],
  _ => value,
};

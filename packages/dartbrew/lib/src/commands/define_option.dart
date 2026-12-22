import 'package:args/args.dart';
import 'package:args/command_runner.dart';

/// Adds the repeatable `-D` / `--define=<key=value>` option, matching the
/// official `dart compile` and `dart run` CLIs.
void addDefineOption(ArgParser parser) {
  parser.addMultiOption(
    'define',
    abbr: 'D',
    valueHelp: 'key=value',
    help: 'Define an environment declaration.',
    splitCommas: false,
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

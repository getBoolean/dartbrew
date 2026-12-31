/// Severity thresholds matching `dart:developer.log` and `package:logging`.
enum DebugLogLevel {
  all(0),
  info(800),
  warning(900),
  severe(1000);

  /// Numeric severity level compared against [DebugLogEntry.level].
  final int value;

  const DebugLogLevel(this.value);
}

/// A structured log record emitted via the VM Service `Logging` stream.
final class DebugLogEntry {
  final String loggerName;
  final String message;
  final int level;
  final DateTime? timestamp;
  final String? error;
  final String? stackTrace;

  const DebugLogEntry({
    required this.loggerName,
    required this.message,
    this.level = 0,
    this.timestamp,
    this.error,
    this.stackTrace,
  });
}

// Match OSC before CSI and single/two-char ESC sequences so payload bytes
// inside OSC strings are removed cleanly before C0/C1 stripping runs.
final _ansiOscPattern = RegExp(r'\x1B\][^\x07\x1B\x9C]*(?:\x07|\x1B\\|\x9C)');
final _ansiCsiPattern = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');
final _ansiEscPattern = RegExp(r'\x1B[ -/]*[@-~]');
final _c1OscPattern = RegExp(r'\x9D[^\x07\x9C\r\n]*(?:\x07|\x9C)?');
final _c1CsiPattern = RegExp(r'\x9B[0-?]*[ -/]*[@-~]');
final _unsafeControlPattern = RegExp(r'[\x00-\x08\x0B-\x1F\x7F-\x9F]');

/// Removes ANSI escape sequences and unsafe C0/C1 control characters from
/// [text] while preserving `\n`, `\t`, and printable Unicode characters.
String sanitizeTerminalText(String text) => text
    .replaceAll(_ansiOscPattern, '')
    .replaceAll(_ansiCsiPattern, '')
    .replaceAll(_ansiEscPattern, '')
    .replaceAll(_c1OscPattern, '')
    .replaceAll(_c1CsiPattern, '')
    .replaceAll(_unsafeControlPattern, '');

/// Formats stdout, stderr, and structured VM Service log records for terminal
/// display.
final class DebugLogFormatter {
  final DebugLogLevel level;
  final bool showTimestamps;
  final bool sanitize;

  const DebugLogFormatter({
    this.level = DebugLogLevel.all,
    this.showTimestamps = false,
    this.sanitize = true,
  });

  /// Formats a stdout chunk without stream prefixing.
  String formatStdout(String text, {DateTime? timestamp}) =>
      _withPrefix(_clean(text), timestamp);

  /// Formats a stderr chunk without stream prefixing.
  String formatStderr(String text, {DateTime? timestamp}) =>
      _withPrefix(_clean(text), timestamp);

  /// Formats [entry], returning `null` if [entry.level] is below [level].
  String? formatLog(DebugLogEntry entry) {
    if (entry.level < level.value) return null;
    final logger = _clean(entry.loggerName);
    final message = _clean(entry.message);
    final header = logger.isEmpty ? message : '[$logger] $message';
    final buffer = StringBuffer(_withPrefix(header, entry.timestamp));
    final error = entry.error;
    if (error != null && error.isNotEmpty) {
      for (final line in _clean(error).split('\n')) {
        buffer.write('\n  $line');
      }
    }
    final stackTrace = entry.stackTrace;
    if (stackTrace != null && stackTrace.isNotEmpty) {
      for (final line in _clean(stackTrace).split('\n')) {
        buffer.write('\n  $line');
      }
    }
    return buffer.toString();
  }

  String _clean(String text) => sanitize ? sanitizeTerminalText(text) : text;

  String _withPrefix(String text, DateTime? timestamp) {
    if (!showTimestamps) return text;
    final time = (timestamp ?? DateTime.now()).toLocal();
    final hour = time.hour.toString().padLeft(2, '0');
    final minute = time.minute.toString().padLeft(2, '0');
    final second = time.second.toString().padLeft(2, '0');
    final millisecond = time.millisecond.toString().padLeft(3, '0');
    return '[$hour:$minute:$second.$millisecond] $text';
  }
}

import 'package:dartbrew/src/hot_reload/debug_log_formatter.dart';
import 'package:test/test.dart';

void main() {
  group('sanitizeTerminalText', () {
    test('strips ANSI CSI, OSC, and single-ESC sequences', () {
      const raw =
          '\x1B[31mred\x1B[0m '
          '\x1B]0;window title\x07'
          '\x1B]8;;https://example.com\x1B\\link\x1B]8;;\x1B\\ '
          '\x1Bcreset';
      expect(sanitizeTerminalText(raw), 'red link reset');
    });

    test('strips C0 and C1 control chars while keeping tabs, newlines, and '
        'printable Unicode', () {
      const raw = 'a\x00b\x08c\td\ne\rf\x1B\x01g\x7Fh\x80i\x9F café 😀';
      expect(sanitizeTerminalText(raw), 'abc\td\nefghi café 😀');
    });

    test(
      'terminates stray C1 OSC at CRLF and strips ESC-OSC ending with ST',
      () {
        const raw =
            'before \x9D0;unterminated\r\nafter '
            '\x1B]0;title\x9Cclean';
        expect(sanitizeTerminalText(raw), 'before \nafter clean');
      },
    );
  });

  group('DebugLogFormatter', () {
    test('formats stdout and stderr unprefixed by default', () {
      const formatter = DebugLogFormatter();
      expect(formatter.formatStdout('hello\x1B[32m!\x1B[0m\n'), 'hello!\n');
      expect(formatter.formatStderr('err\tline\n'), 'err\tline\n');
    });

    test('adds timestamp prefix when showTimestamps is enabled', () {
      const formatter = DebugLogFormatter(showTimestamps: true);
      final timestamp = DateTime(2026, 12, 28, 9, 5, 7, 42);
      expect(
        formatter.formatStdout('hello', timestamp: timestamp),
        '[09:05:07.042] hello',
      );
      expect(
        formatter.formatStderr('oops', timestamp: timestamp),
        '[09:05:07.042] oops',
      );
      expect(
        formatter.formatLog(
          DebugLogEntry(
            loggerName: 'app',
            message: 'ready',
            level: DebugLogLevel.info.value,
            timestamp: timestamp,
          ),
        ),
        '[09:05:07.042] [app] ready',
      );
    });

    test('filters logs strictly below configured DebugLogLevel', () {
      const formatter = DebugLogFormatter(level: DebugLogLevel.warning);
      expect(
        formatter.formatLog(
          DebugLogEntry(
            loggerName: 'net',
            message: 'debug',
            level: DebugLogLevel.info.value,
          ),
        ),
        isNull,
      );
      expect(
        formatter.formatLog(
          DebugLogEntry(
            loggerName: 'net',
            message: 'retry',
            level: DebugLogLevel.warning.value,
          ),
        ),
        '[net] retry',
      );
      expect(
        formatter.formatLog(
          DebugLogEntry(
            loggerName: 'net',
            message: 'failed',
            level: DebugLogLevel.severe.value,
          ),
        ),
        '[net] failed',
      );
    });

    test('omits empty logger brackets and indents error and stack trace', () {
      const formatter = DebugLogFormatter();
      final formatted = formatter.formatLog(
        const DebugLogEntry(
          loggerName: '',
          message: 'boom',
          error: 'BadState: nope\nmore',
          stackTrace: '#0 main (file:///a.dart:1:1)\n#1 run',
        ),
      );
      expect(
        formatted,
        'boom\n'
        '  BadState: nope\n'
        '  more\n'
        '  #0 main (file:///a.dart:1:1)\n'
        '  #1 run',
      );
    });

    test('leaves control characters untouched when sanitize is false', () {
      const formatter = DebugLogFormatter(sanitize: false);
      expect(
        formatter.formatStdout('\x1B[31mred\x1B[0m'),
        '\x1B[31mred\x1B[0m',
      );
    });
  });
}

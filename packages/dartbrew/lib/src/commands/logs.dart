import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import '../device/device_choice.dart';
import '../device/stream.dart';
import '../device/transport.dart';
import '../errors.dart';
import '../hot_reload/debug_log_formatter.dart';
import '../hot_reload/vm_service_uri.dart';
import '../targets/ctr/console_device.dart';
import '../targets/ctr/paired_link.dart';

/// The `logs` command, ready for `CommandRunner.addCommand`.
Command<int> logsCommand({
  DeviceTransport Function() linkTransport = PairedLink.new,
  Future<Uint8List> Function(InternetAddress host)? readLog,
  Duration settle = const Duration(seconds: 1),
  bool Function()? isTty,
  StringSink? out,
  StringSink? err,
}) => _LogsCommand(
  linkTransport: linkTransport,
  readLog: readLog,
  settle: settle,
  isTty: isTty ?? (() => stdout.hasTerminal),
  out: out ?? stdout,
  err: err ?? stderr,
);

class _LogsCommand extends Command<int> {
  final DeviceTransport Function() _linkTransport;
  final Future<Uint8List> Function(InternetAddress host)? _readLog;
  final Duration _settle;
  final bool Function() _isTty;
  final StringSink _out;
  final StringSink _err;

  @override
  final ArgParser argParser = ArgParser();

  _LogsCommand({
    required DeviceTransport Function() linkTransport,
    required Future<Uint8List> Function(InternetAddress host)? readLog,
    required Duration settle,
    required bool Function() isTty,
    required StringSink out,
    required StringSink err,
  }) : _linkTransport = linkTransport,
       _readLog = readLog,
       _settle = settle,
       _isTty = isTty,
       _out = out,
       _err = err {
    argParser
      ..addFlag(
        'link',
        negatable: false,
        help: 'Read /ctr-runtime.log from a paired dartbrew-link console.',
      )
      ..addOption(
        'device',
        abbr: 'd',
        defaultsTo: 'console',
        valueHelp: 'device',
        help:
            'The paired console to read logs from: an IPv4 address or '
            '"console" to discover one.',
      )
      ..addFlag(
        'last',
        negatable: false,
        help: 'Show only records from the most recent run_id.',
      )
      ..addFlag(
        'raw',
        negatable: false,
        help: 'Print raw log lines without runtime record formatting.',
      )
      ..addFlag(
        'timestamps',
        negatable: false,
        help: 'Prefix formatted records with local timestamps.',
      )
      ..addOption(
        'wait',
        defaultsTo: '30',
        help: 'Seconds to wait for a paired console to answer.',
      );
  }

  @override
  String get name => 'logs';

  @override
  String get description =>
      'Read persisted runtime logs from a paired console.';

  @override
  String get invocation =>
      'dartbrew logs --link [-d <ip>] [--last] [--raw] [--timestamps] '
      '[--wait <s>]';

  @override
  Future<int> run() async {
    final args = argResults!;
    if (args.rest.isNotEmpty) {
      throw UsageException('logs takes no arguments.', usage);
    }
    if (!args.flag('link')) {
      throw UsageException(
        '--link is required to read /ctr-runtime.log from a paired console.',
        usage,
      );
    }
    if (args.flag('raw') && (args.flag('last') || args.flag('timestamps'))) {
      throw UsageException(
        '--raw cannot be combined with --last or --timestamps.',
        usage,
      );
    }
    final wait = _parseWaitSeconds(args.option('wait')!, usage);
    final device =
        DeviceChoice.tryParse(args.option('device')!) ??
        (throw UsageException(
          '-d must be "console" or a paired console\'s IPv4 address.',
          usage,
        ));
    if (device is Azahar) {
      throw UsageException('--link needs a console.', usage);
    }

    final Uint8List bytes;
    try {
      final InternetAddress host;
      DeviceTransport? activeTransport;
      switch (device) {
        case ConsoleAt(:final address):
          host = address;
        case DiscoverConsole():
          activeTransport = _linkTransport();
          host = await discoverConsole(
            activeTransport,
            wait: wait,
            settle: _settle,
            prompt: _err,
          );
        case Azahar():
          throw StateError('Azahar was already rejected.');
      }

      if (_readLog case final reader?) {
        bytes = await reader(host);
      } else {
        final transport = activeTransport ?? _linkTransport();
        if (transport is! PairedLink) {
          throw const DartbrewException(
            1,
            'Reading runtime logs requires a PairedLink transport.',
          );
        }
        bytes = await transport.readRuntimeLog(host);
      }
    } on DartbrewException catch (error) {
      _err.writeln(error.message);
      return error.exitCode;
    }

    final tty = _isTty();
    if (args.flag('raw')) {
      final text = utf8.decode(bytes, allowMalformed: true);
      final output = tty ? sanitizeTerminalText(text) : text;
      _out.write(output);
      if (output.isNotEmpty && !output.endsWith('\n')) {
        _out.writeln();
      }
      return 0;
    }

    final parser = RuntimeLineParser();
    final lines = [...parser.feed(bytes), ...parser.close()];
    final records = <Map<String, Object?>>[
      for (final line in lines)
        if (line is RuntimeRecord) line.fields,
    ];
    final filtered = args.flag('last') ? _filterLastRun(records) : records;
    final formatter = DebugLogFormatter(
      showTimestamps: args.flag('timestamps'),
      sanitize: tty,
    );
    for (final record in filtered) {
      final formatted = _formatRecord(record, formatter, sanitize: tty);
      if (formatted != null) {
        _out.writeln(formatted);
      }
    }
    return 0;
  }

  static Duration _parseWaitSeconds(String raw, String usage) {
    final value = num.tryParse(raw);
    if (value == null ||
        !value.isFinite ||
        value < 0 ||
        value > 86400 * 365 ||
        !(value * 1000).isFinite) {
      throw UsageException('--wait must be a number of seconds.', usage);
    }
    return Duration(milliseconds: (value * 1000).round());
  }

  static List<Map<String, Object?>> _filterLastRun(
    List<Map<String, Object?>> records,
  ) {
    String? latestRunId;
    for (final record in records) {
      final runId = record['run_id'];
      if (runId is String && runId.isNotEmpty) {
        latestRunId = runId;
      }
    }
    if (latestRunId == null) return const [];
    return [
      for (final record in records)
        if (record['run_id'] == latestRunId) record,
    ];
  }

  static String? _formatRecord(
    Map<String, Object?> record,
    DebugLogFormatter formatter, {
    required bool sanitize,
  }) {
    String clean(String text) => sanitize ? sanitizeTerminalText(text) : text;
    final event = record['event'];
    switch (event) {
      case 'begin':
        final runId = record['run_id'] ?? 'unknown';
        final mode = record['mode'] ?? 'unknown';
        final environment = record['environment'] ?? 'unknown';
        final fixture = record['fixture'] ?? 'unknown';
        return clean(
          '--- run $runId ($mode, $environment, fixture=$fixture) ---',
        );
      case 'output':
        final text = record['text'];
        if (text is! String) return null;
        return record['stream'] == 'stderr'
            ? formatter.formatStderr(text)
            : formatter.formatStdout(text);
      case 'assert':
        final name = record['name'] ?? 'unknown';
        final status = record['status'] ?? 'unknown';
        return clean('[assert] $name: $status');
      case 'terminal':
        final outcome = record['outcome'] ?? 'unknown';
        final exitCode = record['exit_code'];
        final suffix = exitCode == null ? '' : ' exit_code=$exitCode';
        return clean('--- terminal outcome=$outcome$suffix ---');
      case 'vm_service':
        final rawUri = record['uri'];
        final redacted = rawUri is String
            ? (VmServiceUri.tryParse(rawUri)?.redacted ?? '<redacted>')
            : '<redacted>';
        return clean('[vm_service] $redacted');
      case 'isolate_state':
        final state = record['state'] ?? 'unknown';
        return clean('[isolate_state] $state');
      default:
        return null;
    }
  }
}

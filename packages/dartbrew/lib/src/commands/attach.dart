import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import '../device/tls_session.dart';
import '../errors.dart';
import '../hot_reload/debug_log_formatter.dart';
import '../hot_reload/hot_reload_session.dart';
import '../hot_reload/vm_service_uri.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';
import '../targets/ctr/frontend_session.dart' show FrontendSessionException;
import 'run_target.dart';

/// The `attach` command, ready for `CommandRunner.addCommand`.
Command<int> attachCommand({
  HotReloadSession? hotReloadSession,
  bool Function()? isTty,
  bool Function()? isErrorTty,
  StringSink? out,
  StringSink? err,
}) => _AttachCommand(
  hotReloadSession: hotReloadSession,
  isTty: isTty ?? (() => stdout.hasTerminal),
  isErrorTty: isErrorTty ?? (() => stderr.hasTerminal),
  out: out ?? stdout,
  err: err ?? stderr,
);

class _AttachCommand extends Command<int> {
  final HotReloadSession? _hotReloadSession;
  final bool Function() _isTty;
  final bool Function() _isErrorTty;
  final StringSink _out;
  final StringSink _err;

  @override
  final ArgParser argParser = ArgParser();

  _AttachCommand({
    required HotReloadSession? hotReloadSession,
    required bool Function() isTty,
    required bool Function() isErrorTty,
    required StringSink out,
    required StringSink err,
  }) : _hotReloadSession = hotReloadSession,
       _isTty = isTty,
       _isErrorTty = isErrorTty,
       _out = out,
       _err = err {
    argParser
      ..addOption(
        'uri',
        valueHelp: 'uri',
        help:
            'Authenticated VM Service URI (http://<host>:<port>/<token>/, '
            'ws://<host>:<port>/<token>/ws, https://<host>:<port>/<token>/, '
            'or wss://<host>:<port>/<token>/ws).',
      )
      ..addOption(
        'tls-fingerprint',
        valueHelp: 'sha256',
        help:
            'Expected lowercase 64-hex SHA-256 certificate fingerprint for '
            'https:// or wss:// VM Service URIs.',
      )
      ..addFlag(
        'watch',
        negatable: false,
        help: 'Watch project files and trigger reload or restart on save.',
      )
      ..addOption(
        'log-level',
        allowed: const ['all', 'info', 'warning', 'severe'],
        defaultsTo: 'all',
        help: 'Minimum severity level for streamed VM Service log records.',
      )
      ..addFlag(
        'timestamps',
        negatable: false,
        help: 'Prefix streamed logs with local timestamps.',
      );
    addSdkOption(argParser);
  }

  @override
  String get name => 'attach';

  @override
  String get description =>
      'Attach to a running CTR VM Service for logs and hot reload.';

  @override
  String get invocation =>
      'dartbrew attach --uri <uri> [--tls-fingerprint <sha256>] [--watch] '
      '[--log-level=<all|info|warning|severe>] [--timestamps] [entry.dart]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final rawUri = args.option('uri');
    if (rawUri == null || rawUri.isEmpty) {
      throw UsageException('--uri is required.', usage);
    }
    final tlsFingerprint = args.option('tls-fingerprint');
    if (tlsFingerprint != null && !isValidTlsFingerprint(tlsFingerprint)) {
      throw UsageException(
        '--tls-fingerprint must be 64 lowercase hexadecimal characters.',
        usage,
      );
    }
    final VmServiceUri uri;
    try {
      uri = VmServiceUri.parse(rawUri, tlsFingerprint: tlsFingerprint);
    } on FormatException catch (error) {
      throw UsageException(error.message, usage);
    }

    if (args.rest.length > 1) {
      throw UsageException('Expected at most one entry .dart file.', usage);
    }
    final watch = args.flag('watch');
    if (watch && args.rest.isEmpty) {
      throw UsageException('--watch requires an entry .dart file.', usage);
    }

    final logLevel = DebugLogLevel.values.byName(args.option('log-level')!);
    final showTimestamps = args.flag('timestamps');
    final sdkPath = sdkDirectory(args, globalResults);
    String? entry;
    String? projectRoot;
    if (args.rest.isNotEmpty) {
      final (:target, appArguments: _) = parseRunTarget(args.rest, usage);
      final resolved = await resolveRunTarget(
        target: target,
        project: Directory.current.resolveSymbolicLinksSync(),
        explicitProjectDirectory: false,
        explicitPackagesPath: null,
        offline: true,
        sdkPath: sdkPath,
        start: startProcess,
        usage: usage,
      );
      entry = resolved.entry;
      projectRoot = resolved.project;
    }

    final errorTty = _isErrorTty();
    final session =
        _hotReloadSession ??
        HotReloadSession(
          out: _out,
          err: _err,
          isTty: _isTty(),
          isErrorTty: errorTty,
          logLevel: logLevel,
          showTimestamps: showTimestamps,
        );
    try {
      return await session.attach(
        uri: uri,
        entry: entry,
        projectRoot: projectRoot,
        sdkPath: sdkPath,
        watch: watch,
        logLevel: logLevel,
        showTimestamps: showTimestamps,
      );
    } on DartbrewException catch (error) {
      _err.writeln(
        errorTty ? sanitizeTerminalText(error.message) : error.message,
      );
      return error.exitCode;
    } on FrontendSessionException catch (error) {
      final detail = error.stderr.trim();
      final raw = detail.isEmpty ? error.message : '${error.message}\n$detail';
      _err.writeln(errorTty ? sanitizeTerminalText(raw) : raw);
      final code = error.exitCode;
      return code != null && code > 0 ? code : 1;
    }
  }
}

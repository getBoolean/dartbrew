import 'dart:async';
import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';

import '../device/tls_session.dart';
import '../hot_reload/devtools_session.dart';
import '../hot_reload/vm_service_uri.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';

final _digitsPattern = RegExp(r'^[0-9]+$');
final _controlOrWhitespacePattern = RegExp(r'[\s\x00-\x1f\x7f]');

void _validateDtdUri(String raw, String usage) {
  const message =
      'Invalid --dtd-uri: expected ws://<host>:<port>/<path> or '
      'wss://<host>:<port>/<path>.';
  if (raw.isEmpty || _controlOrWhitespacePattern.hasMatch(raw)) {
    throw UsageException(message, usage);
  }
  final schemeEnd = raw.indexOf('://');
  if (schemeEnd == -1) {
    throw UsageException(message, usage);
  }
  final scheme = raw.substring(0, schemeEnd);
  if (scheme != 'ws' && scheme != 'wss') {
    throw UsageException(message, usage);
  }
  final authorityStart = schemeEnd + 3;
  var authorityEnd = raw.length;
  for (final delimiter in const ['/', '?', '#']) {
    final index = raw.indexOf(delimiter, authorityStart);
    if (index != -1 && index < authorityEnd) {
      authorityEnd = index;
    }
  }
  final rawAuthority = raw.substring(authorityStart, authorityEnd);
  if (rawAuthority.isEmpty || rawAuthority.contains('@')) {
    throw UsageException(message, usage);
  }
  final String portRaw;
  if (rawAuthority.startsWith('[')) {
    final close = rawAuthority.indexOf(']');
    if (close == -1 ||
        close + 1 >= rawAuthority.length ||
        rawAuthority[close + 1] != ':') {
      throw UsageException(message, usage);
    }
    portRaw = rawAuthority.substring(close + 2);
  } else {
    final colon = rawAuthority.lastIndexOf(':');
    if (colon <= 0 || rawAuthority.indexOf(':') != colon) {
      throw UsageException(message, usage);
    }
    portRaw = rawAuthority.substring(colon + 1);
  }
  if (!_digitsPattern.hasMatch(portRaw)) {
    throw UsageException(message, usage);
  }
  final port = int.tryParse(portRaw);
  if (port == null || port < 1 || port > 65535) {
    throw UsageException(message, usage);
  }
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      !uri.hasAuthority ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw UsageException(message, usage);
  }
}

/// The `devtools` command, ready for `CommandRunner.addCommand`.
Command<int> devtoolsCommand({
  ProcessStarter start = startProcess,
  StringSink? out,
  StringSink? err,
  Stream<ProcessSignal> Function()? interrupts,
  Stream<ProcessSignal> Function()? terminations,
}) => _DevToolsCommand(
  start: start,
  out: out ?? stdout,
  err: err ?? stderr,
  interrupts: interrupts,
  terminations: terminations,
);

class _DevToolsCommand extends Command<int> {
  final ProcessStarter _start;
  final StringSink _out;
  final StringSink _err;
  final Stream<ProcessSignal> Function()? _interrupts;
  final Stream<ProcessSignal> Function()? _terminations;

  @override
  final ArgParser argParser = ArgParser();

  _DevToolsCommand({
    required ProcessStarter start,
    required StringSink out,
    required StringSink err,
    required Stream<ProcessSignal> Function()? interrupts,
    required Stream<ProcessSignal> Function()? terminations,
  }) : _start = start,
       _out = out,
       _err = err,
       _interrupts = interrupts,
       _terminations = terminations {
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
      ..addOption(
        'host',
        valueHelp: 'host',
        help: 'Hostname to serve DevTools on.',
      )
      ..addOption(
        'port',
        valueHelp: 'port',
        help: 'Port to serve DevTools on (0..65535).',
      )
      ..addFlag(
        'launch-browser',
        defaultsTo: true,
        help: 'Launch DevTools in a browser window.',
      )
      ..addFlag(
        'machine',
        negatable: false,
        help: 'Sets output format to JSON for consumption in tools.',
      )
      ..addOption(
        'dtd-uri',
        valueHelp: 'uri',
        help: 'URI to the Dart Tooling Daemon to connect DevTools to.',
      );
    addSdkOption(argParser);
  }

  @override
  String get name => 'devtools';

  @override
  String get description => 'Open Dart DevTools for a running CTR VM Service.';

  @override
  String get invocation =>
      'dartbrew devtools [--uri <uri> | <uri>] [--tls-fingerprint <sha256>] '
      '[--host <host>] [--port <port>] '
      '[--[no-]launch-browser] [--machine] [--dtd-uri <uri>]';

  @override
  Future<int> run() async {
    final args = argResults!;
    final optionUri = args.option('uri');
    if (args.rest.length > 1) {
      throw UsageException(
        'Expected at most one positional VM Service URI.',
        usage,
      );
    }
    if (optionUri != null && args.rest.isNotEmpty) {
      throw UsageException(
        'Specify the VM Service URI either with --uri or positionally, '
        'not both.',
        usage,
      );
    }

    final rawUri = optionUri ?? (args.rest.isEmpty ? null : args.rest.single);
    final tlsFingerprint = args.option('tls-fingerprint');
    if (tlsFingerprint != null && !isValidTlsFingerprint(tlsFingerprint)) {
      throw UsageException(
        '--tls-fingerprint must be 64 lowercase hexadecimal characters.',
        usage,
      );
    }
    if (tlsFingerprint != null && rawUri == null) {
      throw UsageException(
        '--tls-fingerprint requires a VM Service URI.',
        usage,
      );
    }
    VmServiceUri? vmServiceUri;
    if (rawUri != null) {
      try {
        vmServiceUri = VmServiceUri.parse(
          rawUri,
          tlsFingerprint: tlsFingerprint,
        );
      } on FormatException catch (error) {
        throw UsageException(error.message, usage);
      }
    }

    int? port;
    final rawPort = args.option('port');
    if (rawPort != null) {
      final parsed = _digitsPattern.hasMatch(rawPort)
          ? int.tryParse(rawPort)
          : null;
      if (parsed == null || parsed < 0 || parsed > 65535) {
        throw UsageException(
          '--port must be an integer between 0 and 65535.',
          usage,
        );
      }
      port = parsed;
    }

    final dtdUri = args.option('dtd-uri');
    if (dtdUri != null) {
      _validateDtdUri(dtdUri, usage);
    }

    final launchBrowser = args.wasParsed('launch-browser')
        ? args.flag('launch-browser')
        : null;
    final sdk = await NativeSdk.load(
      sdkDirectory(args, globalResults),
      quick: true,
    );
    final session = DevToolsSession(start: _start);

    StreamSubscription<ProcessSignal>? interruptSub;
    StreamSubscription<ProcessSignal>? terminateSub;
    int? signalExitCode;
    void onSignal(ProcessSignal signal) {
      signalExitCode ??= signal == ProcessSignal.sigterm ? 143 : 130;
      unawaited(session.dispose());
    }

    StreamSubscription<ProcessSignal>? watchSignal(
      Stream<ProcessSignal> Function() watch,
    ) {
      try {
        return watch().listen(onSignal, onError: (Object _) {});
      } on SignalException {
        return null;
      } on UnsupportedError {
        return null;
      }
    }

    try {
      interruptSub = watchSignal(_interrupts ?? ProcessSignal.sigint.watch);
      final watchTerm =
          _terminations ??
          (Platform.isWindows ? null : ProcessSignal.sigterm.watch);
      terminateSub = watchTerm == null ? null : watchSignal(watchTerm);

      if (signalExitCode != null) return signalExitCode!;
      final started = await session.start(
        sdk: sdk,
        vmServiceUri: vmServiceUri,
        host: args.option('host'),
        port: port,
        launchBrowser: launchBrowser,
        machine: args.flag('machine'),
        dtdUri: dtdUri,
        onStdout: _out.writeln,
        onStderr: _err.writeln,
      );
      if (!started) return signalExitCode ?? 0;
      final exitCode = await session.waitForExit();
      return signalExitCode ?? exitCode;
    } on StateError {
      if (signalExitCode != null) return signalExitCode!;
      rethrow;
    } finally {
      await interruptSub?.cancel();
      await terminateSub?.cancel();
      await session.dispose();
    }
  }
}

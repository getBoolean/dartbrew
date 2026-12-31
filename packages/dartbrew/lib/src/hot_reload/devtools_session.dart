import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../errors.dart';
import '../process/managed_process.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';
import 'devtools_proxy.dart';
import 'vm_service_uri.dart';

const _streamDrainTimeout = Duration(seconds: 2);

/// Launches and owns a single bundled `dart devtools` child process.
///
/// The VM Service URI is passed positionally (matching `dart devtools`), never
/// as `--uri`. Calling [start] with a different URI stops the prior instance
/// before spawning a replacement; calling it with the same live URI is a
/// no-op returning `false`.
final class DevToolsSession {
  final ProcessStarter _start;
  final Duration _gracePeriod;

  ManagedProcess? _process;
  DevToolsTlsProxy? _proxy;
  VmServiceUri? _activeUri;
  var _hasActiveProcess = false;
  StreamSubscription<String>? _stdoutSubscription;
  StreamSubscription<String>? _stderrSubscription;
  Completer<void>? _stdoutDone;
  Completer<void>? _stderrDone;
  Completer<int>? _exitCompleter;
  Future<void>? _startStopQueue;
  var _disposed = false;

  DevToolsSession({
    ProcessStarter start = startProcess,
    Duration gracePeriod = ManagedProcess.defaultGracePeriod,
  }) : _start = start,
       _gracePeriod = gracePeriod;

  /// Whether a DevTools child process is currently running.
  bool get isRunning => _hasActiveProcess && (_process?.isRunning ?? false);

  /// The VM Service URI the active DevTools instance was started with, if any.
  VmServiceUri? get activeUri => isRunning ? _activeUri : null;

  /// Starts bundled `dart devtools` with optional forwarded flags and optional
  /// positional [vmServiceUri].
  ///
  /// Returns `true` if a new child process was started, or `false` if an
  /// instance for the same [vmServiceUri] is already running.
  ///
  /// Error messages never expose raw [vmServiceUri] auth tokens.
  Future<bool> start({
    required NativeSdk sdk,
    VmServiceUri? vmServiceUri,
    String? host,
    int? port,
    bool? launchBrowser,
    bool machine = false,
    String? dtdUri,
    List<String> extraArguments = const [],
    ProcessStartMode mode = ProcessStartMode.normal,
    void Function(String line)? onStdout,
    void Function(String line)? onStderr,
  }) => _serialize(() async {
    if (_disposed) {
      throw StateError('DevToolsSession is disposed.');
    }
    if (isRunning &&
        _activeUri?.displayHttpUri == vmServiceUri?.displayHttpUri &&
        _activeUri?.tlsFingerprint == vmServiceUri?.tlsFingerprint) {
      return false;
    }
    if (_process != null || _proxy != null) {
      await _stopCurrent();
    }

    DevToolsTlsProxy? proxy;
    String? positionalUri = vmServiceUri?.displayHttpUri;
    if (vmServiceUri != null && vmServiceUri.isSecure) {
      proxy = await DevToolsTlsProxy.start(upstream: vmServiceUri);
      positionalUri = proxy.localDisplayHttpUri;
    }

    final args = <String>[
      'devtools',
      if (host != null) ...['--host', host],
      if (port != null) ...['--port', '$port'],
      if (launchBrowser != null)
        launchBrowser ? '--launch-browser' : '--no-launch-browser',
      if (machine) '--machine',
      if (dtdUri != null) ...['--dtd-uri', dtdUri],
      ...extraArguments,
      ?positionalUri,
    ];

    final ManagedProcess managed;
    try {
      managed = await ManagedProcess.start(
        sdk.tool('dart'),
        args,
        mode: mode,
        start: _start,
      );
    } on ProcessException catch (error) {
      await proxy?.dispose();
      final proxyUri = proxy?.localUri;
      throw ProcessException(
        error.executable,
        [
          for (final arg in error.arguments)
            _redact(arg, vmServiceUri, dtdUri, proxyUri),
        ],
        _redact(error.message, vmServiceUri, dtdUri, proxyUri),
        error.errorCode,
      );
    } on Object {
      await proxy?.dispose();
      rethrow;
    }

    _process = managed;
    _proxy = proxy;
    final proxyUri = proxy?.localUri;
    _activeUri = vmServiceUri;
    _hasActiveProcess = true;
    final stdoutDone = _stdoutDone = Completer<void>();
    final stderrDone = _stderrDone = Completer<void>();
    final exitCompleter = _exitCompleter = Completer<int>();

    void completeStreamDone(Completer<void> completer) {
      if (!completer.isCompleted) completer.complete();
    }

    if (mode != ProcessStartMode.inheritStdio) {
      _stdoutSubscription = managed.process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(
            onStdout ?? (_) {},
            onError: (Object _) {},
            onDone: () => completeStreamDone(stdoutDone),
          );
      _stderrSubscription = managed.process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(
            (line) {
              onStderr?.call(_redact(line, vmServiceUri, dtdUri, proxyUri));
            },
            onError: (Object _) {},
            onDone: () => completeStreamDone(stderrDone),
          );
    } else {
      completeStreamDone(stdoutDone);
      completeStreamDone(stderrDone);
    }

    unawaited(
      managed.exitCode.then(
        (code) async {
          DevToolsTlsProxy? activeProxy;
          if (identical(_process, managed)) {
            _hasActiveProcess = false;
            _activeUri = null;
            activeProxy = _proxy;
            _proxy = null;
          }
          if (activeProxy != null) {
            await activeProxy.dispose().catchError((Object _) {});
          }
          await Future.wait([
            stdoutDone.future,
            stderrDone.future,
          ]).timeout(_streamDrainTimeout, onTimeout: () => const <void>[]);
          if (!exitCompleter.isCompleted) exitCompleter.complete(code);
        },
        onError: (Object error, StackTrace stackTrace) async {
          DevToolsTlsProxy? activeProxy;
          if (identical(_process, managed)) {
            _hasActiveProcess = false;
            _activeUri = null;
            activeProxy = _proxy;
            _proxy = null;
          }
          if (activeProxy != null) {
            await activeProxy.dispose().catchError((Object _) {});
          }
          await Future.wait([
            stdoutDone.future,
            stderrDone.future,
          ]).timeout(_streamDrainTimeout, onTimeout: () => const <void>[]);
          if (!exitCompleter.isCompleted) {
            final safeError = switch (error) {
              FormatException() => FormatException(
                _redact(error.message, vmServiceUri, dtdUri, proxyUri),
              ),
              ProcessException() => ProcessException(
                error.executable,
                [
                  for (final arg in error.arguments)
                    _redact(arg, vmServiceUri, dtdUri, proxyUri),
                ],
                _redact(error.message, vmServiceUri, dtdUri, proxyUri),
                error.errorCode,
              ),
              DartbrewException() => DartbrewException(
                error.exitCode,
                _redact(error.message, vmServiceUri, dtdUri, proxyUri),
              ),
              _ => Exception(
                _redact(error.toString(), vmServiceUri, dtdUri, proxyUri),
              ),
            };
            exitCompleter.completeError(safeError, stackTrace);
          }
        },
      ),
    );
    return true;
  });

  /// Waits for the currently active DevTools child process to exit, or returns
  /// `0` if none is running.
  Future<int> waitForExit() async {
    final completer = _exitCompleter;
    if (completer == null) return 0;
    return completer.future;
  }

  /// Stops the active DevTools child process cleanly. Safe to call repeatedly.
  Future<void> stop() => _serialize(_stopCurrent);

  /// Permanently disposes this session and stops any active child process.
  Future<void> dispose() => _serialize(() async {
    _disposed = true;
    await _stopCurrent();
  });

  Future<T> _serialize<T>(Future<T> Function() action) {
    final previous = _startStopQueue;
    final completer = Completer<T>();
    final next = () async {
      if (previous != null) {
        try {
          await previous;
        } on Object {
          // Prior operation's error was already surfaced to its caller.
        }
      }
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    }();
    _startStopQueue = next.then((_) {});
    return completer.future;
  }

  Future<void> _stopCurrent() async {
    final managed = _process;
    _process = null;
    final proxy = _proxy;
    _proxy = null;
    _activeUri = null;
    _hasActiveProcess = false;
    final stdoutSub = _stdoutSubscription;
    _stdoutSubscription = null;
    final stderrSub = _stderrSubscription;
    _stderrSubscription = null;
    final stdoutDone = _stdoutDone;
    _stdoutDone = null;
    final stderrDone = _stderrDone;
    _stderrDone = null;
    if (proxy != null) {
      await proxy.dispose();
    }
    if (managed != null) {
      await managed.stop(gracePeriod: _gracePeriod);
    }
    if (stdoutDone != null && !stdoutDone.isCompleted) {
      stdoutDone.complete();
    }
    if (stderrDone != null && !stderrDone.isCompleted) {
      stderrDone.complete();
    }
    await stdoutSub?.cancel();
    await stderrSub?.cancel();
    final exitCompleter = _exitCompleter;
    if (exitCompleter != null && !exitCompleter.isCompleted) {
      exitCompleter.complete(0);
    }
    _exitCompleter = null;
  }

  static String _redact(
    String text,
    VmServiceUri? vmServiceUri,
    String? dtdUri,
    VmServiceUri? proxyUri,
  ) {
    var result = vmServiceUri?.redact(text) ?? text;
    if (proxyUri != null) {
      result = proxyUri.redact(result);
    }
    if (dtdUri == null || dtdUri.isEmpty) return result;
    final parsedVm = VmServiceUri.tryParse(dtdUri);
    if (parsedVm != null) {
      result = parsedVm.redact(result);
    }
    final parsed = Uri.tryParse(dtdUri);
    final baseSegments = <String>[];
    if (parsed != null) {
      baseSegments.addAll(parsed.pathSegments);
      while (baseSegments.isNotEmpty && baseSegments.last.isEmpty) {
        baseSegments.removeLast();
      }
      if (baseSegments.isNotEmpty && baseSegments.last == 'ws') {
        baseSegments.removeLast();
      }
      while (baseSegments.isNotEmpty && baseSegments.last.isEmpty) {
        baseSegments.removeLast();
      }
    }
    final rawPath = _extractRawPath(dtdUri);
    final rawBaseSegments = <String>[];
    if (rawPath.startsWith('/')) {
      rawBaseSegments.addAll(rawPath.substring(1).split('/'));
      while (rawBaseSegments.isNotEmpty && rawBaseSegments.last.isEmpty) {
        rawBaseSegments.removeLast();
      }
      if (rawBaseSegments.isNotEmpty && rawBaseSegments.last == 'ws') {
        rawBaseSegments.removeLast();
      }
      while (rawBaseSegments.isNotEmpty && rawBaseSegments.last.isEmpty) {
        rawBaseSegments.removeLast();
      }
    }
    final candidates = <String>{
      dtdUri,
      if (parsed != null) ...[
        parsed.toString(),
        if (parsed.userInfo.isNotEmpty) parsed.userInfo,
        if (parsed.hasQuery && parsed.query.isNotEmpty) ...[
          parsed.query,
          for (final value in parsed.queryParameters.values)
            if (value.isNotEmpty) ...[value, Uri.encodeComponent(value)],
        ],
        if (parsed.hasFragment && parsed.fragment.isNotEmpty) parsed.fragment,
        if (baseSegments.isNotEmpty || rawBaseSegments.isNotEmpty) ...[
          if (rawPath.isNotEmpty && rawPath != '/' && rawPath != '/ws') rawPath,
          if (parsed.path.isNotEmpty &&
              parsed.path != '/' &&
              parsed.path != '/ws')
            parsed.path,
          if (baseSegments.isNotEmpty) ...[
            '/${baseSegments.join('/')}',
            '/${baseSegments.map(Uri.encodeComponent).join('/')}',
          ],
          if (rawBaseSegments.isNotEmpty) '/${rawBaseSegments.join('/')}',
          for (final rawSeg in rawBaseSegments)
            if (rawSeg.isNotEmpty) rawSeg,
          for (final segment in baseSegments)
            if (segment.isNotEmpty) ...[
              segment,
              Uri(pathSegments: [segment]).path.replaceFirst(RegExp(r'^/'), ''),
              Uri.encodeComponent(segment),
            ],
        ],
      ],
    }.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final candidate in candidates) {
      if (candidate.isEmpty) continue;
      result = _replaceCandidate(result, candidate, '<redacted>');
    }
    return result;
  }

  static String _extractRawPath(String rawUri) {
    final schemeEnd = rawUri.indexOf('://');
    if (schemeEnd == -1) return '';
    final pathStart = rawUri.indexOf('/', schemeEnd + 3);
    if (pathStart == -1) return '';
    final queryStart = rawUri.indexOf('?', pathStart);
    final fragmentStart = rawUri.indexOf('#', pathStart);
    var pathEnd = rawUri.length;
    if (queryStart != -1 && queryStart < pathEnd) pathEnd = queryStart;
    if (fragmentStart != -1 && fragmentStart < pathEnd) {
      pathEnd = fragmentStart;
    }
    return rawUri.substring(pathStart, pathEnd);
  }

  static String _replaceCandidate(
    String text,
    String candidate,
    String replacement,
  ) => candidate.contains('%')
      ? text.replaceAll(
          RegExp(RegExp.escape(candidate), caseSensitive: false),
          replacement,
        )
      : text.replaceAll(candidate, replacement);
}

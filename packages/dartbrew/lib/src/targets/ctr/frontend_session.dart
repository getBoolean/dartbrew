import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../../process/process.dart';
import '../../sdk/sdk.dart';
import 'build_options.dart';

final _uuidBoundaryPattern = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);

/// Result of one `compile` or `recompile` request to [CtrFrontendSession].
final class FrontendCompileResult {
  final String outputPath;
  final int errorCount;
  final List<String> diagnostics;
  final List<Uri> addedSources;
  final List<Uri> removedSources;

  const FrontendCompileResult({
    required this.outputPath,
    required this.errorCount,
    required this.diagnostics,
    required this.addedSources,
    required this.removedSources,
  });

  /// Whether compilation produced an output dill with zero errors.
  bool get succeeded => errorCount == 0 && outputPath.isNotEmpty;
}

/// Failure raised by [CtrFrontendSession] or [inspectKernel] when the child
/// process exits unexpectedly, produces invalid framing, or exceeds output
/// buffer bounds.
final class FrontendSessionException implements Exception {
  final String message;
  final int? exitCode;
  final String stderr;

  const FrontendSessionException(
    this.message, {
    this.exitCode,
    this.stderr = '',
  });

  @override
  String toString() => exitCode == null
      ? 'FrontendSessionException: $message'
      : 'FrontendSessionException (exit $exitCode): $message';
}

/// Persistent incremental `ctr-kernel --frontend-server` session.
///
/// Requests are strictly serialized; overlapping calls throw [StateError].
/// Calling [close] is idempotent and guarantees the child process and all
/// stream subscriptions are terminated.
final class CtrFrontendSession {
  static const defaultMaxLineBytes = 64 * 1024;
  static const defaultMaxQueuedLines = 32768;
  static const defaultMaxDiagnosticLines = 2000;
  static const defaultMaxSourceLines = 16384;
  static const defaultMaxStderrBytes = 256 * 1024;
  static const _defaultQuitTimeout = Duration(seconds: 5);

  final Process _process;
  final _BoundedStdoutReader _stdout;
  final _BoundedStderrBuffer _stderr;
  final int _maxDiagnosticLines;
  final int _maxSourceLines;

  bool _inFlight = false;
  bool _closed = false;
  int? _exitCode;
  Completer<void>? _closeDone;

  CtrFrontendSession._({
    required Process process,
    required _BoundedStdoutReader stdout,
    required _BoundedStderrBuffer stderr,
    required int maxDiagnosticLines,
    required int maxSourceLines,
  }) : _process = process,
       _stdout = stdout,
       _stderr = stderr,
       _maxDiagnosticLines = maxDiagnosticLines,
       _maxSourceLines = maxSourceLines {
    _process.stdin.done.ignore();
    unawaited(
      _process.exitCode.then((code) {
        _exitCode = code;
      }),
    );
  }

  /// Spawns `ctr-kernel --frontend-server` configured for the CTR target and
  /// `--no-link-platform` incremental compilation to [outputDill].
  static Future<CtrFrontendSession> start(
    NativeSdk sdk, {
    required String outputDill,
    File? packageConfig,
    BuildOptions options = const BuildOptions(),
    String? nativeAssets,
    String? workingDirectory,
    Map<String, String>? environment,
    ProcessStarter start = startProcess,
    int maxLineBytes = defaultMaxLineBytes,
    int maxQueuedLines = defaultMaxQueuedLines,
    int maxDiagnosticLines = defaultMaxDiagnosticLines,
    int maxSourceLines = defaultMaxSourceLines,
    int maxStderrBytes = defaultMaxStderrBytes,
  }) async {
    if (maxLineBytes <= 0) {
      throw ArgumentError.value(
        maxLineBytes,
        'maxLineBytes',
        'Must be positive',
      );
    }
    if (maxQueuedLines <= 0) {
      throw ArgumentError.value(
        maxQueuedLines,
        'maxQueuedLines',
        'Must be positive',
      );
    }
    if (maxDiagnosticLines <= 0) {
      throw ArgumentError.value(
        maxDiagnosticLines,
        'maxDiagnosticLines',
        'Must be positive',
      );
    }
    if (maxSourceLines <= 0) {
      throw ArgumentError.value(
        maxSourceLines,
        'maxSourceLines',
        'Must be positive',
      );
    }
    if (maxStderrBytes <= 0) {
      throw ArgumentError.value(
        maxStderrBytes,
        'maxStderrBytes',
        'Must be positive',
      );
    }

    final platformPath = sdk.asset(sdk.manifest.runtime.platform);
    final executable = sdk.tool('kernel');
    final arguments = <String>[
      '--frontend-server',
      '--incremental',
      '--target=ctr',
      '--sdk-root=${p.dirname(platformPath)}',
      '--platform=${p.basename(platformPath)}',
      '--no-link-platform',
      '--output-dill=$outputDill',
      if (packageConfig != null && packageConfig.existsSync())
        '--packages=${packageConfig.path}',
      if (options.enableAsserts) '--enable-asserts',
      if (options.experiments.isNotEmpty)
        '--enable-experiment=${options.experiments.join(',')}',
      if (options.verbosity != null) '--verbosity=${options.verbosity}',
      if (nativeAssets != null) '--native-assets=$nativeAssets',
      for (final MapEntry(:key, :value) in options.defines.entries)
        '-D$key=$value',
    ];
    final process = await start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
    );
    final stdout = _BoundedStdoutReader(
      process.stdout,
      maxLineBytes: maxLineBytes,
      maxQueuedLines: maxQueuedLines,
    );
    final stderr = _BoundedStderrBuffer(
      process.stderr,
      maxBytes: maxStderrBytes,
    );
    return CtrFrontendSession._(
      process: process,
      stdout: stdout,
      stderr: stderr,
      maxDiagnosticLines: maxDiagnosticLines,
      maxSourceLines: maxSourceLines,
    );
  }

  /// Performs an initial incremental compile of [entry].
  Future<FrontendCompileResult> compile(String entry) =>
      _runSerialized(() async {
        _validateToken(entry, 'entry');
        await _writeLines(['compile $entry']);
        return _readCompileResult();
      });

  /// Recompiles [entry] after invalidating [invalidatedFiles].
  Future<FrontendCompileResult> recompile(
    String entry,
    List<Uri> invalidatedFiles,
  ) => _runSerialized(() async {
    _validateToken(entry, 'entry');
    final key = _newUuidV4();
    final lines = <String>['recompile $entry $key'];
    for (final uri in invalidatedFiles) {
      final text = uri.toString();
      _validateToken(text, 'invalidatedFiles');
      if (text == key) {
        throw const FormatException('Invalidated URI matches boundary key.');
      }
      lines.add(text);
    }
    lines.add(key);
    await _writeLines(lines);
    return _readCompileResult();
  });

  /// Accepts the most recent successful compile or recompile delta.
  Future<void> accept() => _runSerialized(() async {
    await _writeLines(['accept']);
  });

  /// Rejects the most recent compile or recompile delta and waits for the
  /// server's rejection acknowledgement frame.
  Future<void> reject() => _runSerialized(() async {
    await _writeLines(['reject']);
    await _readRejectResult();
  });

  /// Resets the server's incremental compilation state.
  Future<void> reset() => _runSerialized(() async {
    await _writeLines(['reset']);
  });

  /// Sends `quit`, waits briefly for clean exit, then closes and guarantees the
  /// child process is terminated.
  Future<void> quit({Duration timeout = _defaultQuitTimeout}) async {
    if (_closed) return;
    if (_inFlight) {
      throw StateError('A frontend server request is already in flight.');
    }
    _inFlight = true;
    try {
      await _writeLines(['quit']);
      try {
        await _process.exitCode.timeout(timeout);
      } on TimeoutException {
        // close() will terminate the unresponsive process.
      }
    } on FrontendSessionException {
      // Child already exited; close() cleans up subscriptions.
    } finally {
      _inFlight = false;
      await close();
    }
  }

  /// Stops the child process (if still alive) and cancels all stream
  /// subscriptions. Safe to call multiple times.
  Future<void> close() {
    final existing = _closeDone;
    if (existing != null) return existing.future;
    _closed = true;
    final done = Completer<void>();
    _closeDone = done;
    unawaited(_performClose().whenComplete(done.complete));
    return done.future;
  }

  Future<void> _performClose() async {
    try {
      await _stdout.cancel();
    } on Object {
      // Best-effort cleanup during close.
    }
    try {
      await _stderr.cancel();
    } on Object {
      // Best-effort cleanup during close.
    }
    try {
      await _process.stdin.close().timeout(const Duration(seconds: 1));
    } on Object {
      // Child may have already closed stdin or stopped reading.
    }
    if (_exitCode == null) {
      _process.kill(ProcessSignal.sigterm);
      try {
        await _process.exitCode.timeout(const Duration(seconds: 1));
      } on TimeoutException {
        _process.kill(ProcessSignal.sigkill);
        try {
          await _process.exitCode.timeout(const Duration(seconds: 1));
        } on TimeoutException {
          // Process could not be reaped within the shutdown budget.
        }
      }
    }
  }

  Future<T> _runSerialized<T>(Future<T> Function() action) async {
    if (_closed) {
      throw StateError('Frontend session is closed.');
    }
    if (_inFlight) {
      throw StateError('A frontend server request is already in flight.');
    }
    _inFlight = true;
    try {
      return await action();
    } on _StdoutLimitException catch (error) {
      await close();
      throw FrontendSessionException(
        error.message,
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    } on FrontendSessionException {
      await close();
      rethrow;
    } finally {
      _inFlight = false;
    }
  }

  Future<void> _writeLines(List<String> lines) async {
    if (_exitCode != null) {
      throw FrontendSessionException(
        'Frontend server exited before request could be sent.',
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    }
    try {
      for (final line in lines) {
        _process.stdin.writeln(line);
      }
      await _process.stdin.flush();
    } on IOException catch (error) {
      throw FrontendSessionException(
        'Failed to write to frontend server stdin: $error',
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    }
  }

  Future<String> _nextRequiredLine(String context) async {
    final line = await _stdout.nextLine();
    if (line != null) return line;
    final code = await _awaitExitCodeIfPending();
    throw FrontendSessionException(
      'Frontend server closed stdout while waiting for $context.',
      exitCode: code,
      stderr: _stderr.text,
    );
  }

  Future<int?> _awaitExitCodeIfPending() async {
    if (_exitCode != null) return _exitCode;
    try {
      return await _process.exitCode.timeout(const Duration(seconds: 1));
    } on TimeoutException {
      return _exitCode;
    }
  }

  Future<String> _readBoundaryHeader() async {
    final header = await _nextRequiredLine('result header');
    if (!header.startsWith('result ')) {
      throw FrontendSessionException(
        'Unexpected frontend server header line: $header',
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    }
    final boundary = header.substring('result '.length);
    if (!_uuidBoundaryPattern.hasMatch(boundary)) {
      throw FrontendSessionException(
        'Invalid frontend server boundary token: $boundary',
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    }
    return boundary;
  }

  Future<void> _readRejectResult() async {
    final boundary = await _readBoundaryHeader();
    var linesSeen = 0;
    while (true) {
      final line = await _nextRequiredLine('reject boundary');
      if (line == boundary) return;
      linesSeen++;
      if (linesSeen > _maxDiagnosticLines) {
        await close();
        throw FrontendSessionException(
          'Frontend server reject response exceeded maximum diagnostic lines '
          '($_maxDiagnosticLines).',
          exitCode: _exitCode,
          stderr: _stderr.text,
        );
      }
    }
  }

  Future<FrontendCompileResult> _readCompileResult() async {
    final boundary = await _readBoundaryHeader();
    final diagnostics = <String>[];
    while (true) {
      final line = await _nextRequiredLine('diagnostics boundary');
      if (line == boundary) break;
      if (diagnostics.length >= _maxDiagnosticLines) {
        await close();
        throw FrontendSessionException(
          'Frontend server diagnostics exceeded maximum line count '
          '($_maxDiagnosticLines).',
          exitCode: _exitCode,
          stderr: _stderr.text,
        );
      }
      diagnostics.add(line);
    }

    final addedSources = <Uri>[];
    final removedSources = <Uri>[];
    final resultPrefix = '$boundary ';
    while (true) {
      final line = await _nextRequiredLine('compile result');
      if (line.startsWith(resultPrefix)) {
        final rest = line.substring(resultPrefix.length);
        final lastSpace = rest.lastIndexOf(' ');
        final String outputPath;
        final int? errorCount;
        if (lastSpace < 0) {
          outputPath = '';
          errorCount = int.tryParse(rest);
        } else {
          outputPath = rest.substring(0, lastSpace);
          errorCount = int.tryParse(rest.substring(lastSpace + 1));
        }
        if (errorCount == null || errorCount < 0) {
          throw FrontendSessionException(
            'Malformed frontend server result footer: $line',
            exitCode: _exitCode,
            stderr: _stderr.text,
          );
        }
        return FrontendCompileResult(
          outputPath: outputPath,
          errorCount: errorCount,
          diagnostics: List.unmodifiable(diagnostics),
          addedSources: List.unmodifiable(addedSources),
          removedSources: List.unmodifiable(removedSources),
        );
      }
      if (line.startsWith('+') || line.startsWith('-')) {
        if (addedSources.length + removedSources.length >= _maxSourceLines) {
          await close();
          throw FrontendSessionException(
            'Frontend server source listing exceeded maximum line count '
            '($_maxSourceLines).',
            exitCode: _exitCode,
            stderr: _stderr.text,
          );
        }
        final uri = Uri.tryParse(line.substring(1));
        if (uri == null) {
          throw FrontendSessionException(
            'Malformed frontend server source line: $line',
            exitCode: _exitCode,
            stderr: _stderr.text,
          );
        }
        if (line.startsWith('+')) {
          addedSources.add(uri);
        } else {
          removedSources.add(uri);
        }
        continue;
      }
      throw FrontendSessionException(
        'Unexpected frontend server line after boundary: $line',
        exitCode: _exitCode,
        stderr: _stderr.text,
      );
    }
  }

  static void _validateToken(String value, String name) {
    if (value.isEmpty ||
        value.contains('\n') ||
        value.contains('\r') ||
        value.contains('\x00')) {
      throw FormatException(
        '$name must be non-empty without control newlines.',
      );
    }
  }

  static String _newUuidV4() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-'
        '${hex(10, 16)}';
  }
}

/// Runs `ctr-kernel --inspect-kernel=<kernelPath> --platform=<platform.dill>`
/// to verify retained runtime hooks and optionally write extracted `@Native`
/// symbols to [writeNativeSymbols].
Future<void> inspectKernel(
  NativeSdk sdk, {
  required String kernelPath,
  String? writeNativeSymbols,
  Map<String, String>? environment,
  ProcessStarter start = startProcess,
}) async {
  final executable = sdk.tool('kernel');
  final platformPath = sdk.asset(sdk.manifest.runtime.platform);
  final arguments = <String>[
    '--inspect-kernel=$kernelPath',
    '--platform=$platformPath',
    if (writeNativeSymbols != null)
      '--write-native-symbols=$writeNativeSymbols',
  ];
  final process = await start(executable, arguments, environment: environment);
  final stdoutBuffer = _BoundedStderrBuffer(
    process.stdout,
    maxBytes: CtrFrontendSession.defaultMaxStderrBytes,
  );
  final stderrBuffer = _BoundedStderrBuffer(
    process.stderr,
    maxBytes: CtrFrontendSession.defaultMaxStderrBytes,
  );
  try {
    final code = await process.exitCode;
    await stdoutBuffer.done;
    await stderrBuffer.done;
    if (code != 0) {
      final stderrText = stderrBuffer.text;
      final detail = stderrText.isEmpty ? stdoutBuffer.text : stderrText;
      throw FrontendSessionException(
        detail.isEmpty
            ? 'Kernel inspection failed with exit code $code.'
            : 'Kernel inspection failed: ${detail.trim()}',
        exitCode: code,
        stderr: stderrText,
      );
    }
  } finally {
    await stdoutBuffer.cancel();
    await stderrBuffer.cancel();
  }
}

final class _StdoutLimitException implements Exception {
  final String message;

  const _StdoutLimitException(this.message);
}

final class _BoundedStdoutReader {
  final int maxLineBytes;
  final int maxQueuedLines;
  final List<int> _buffer = [];
  final ListQueue<String> _ready = ListQueue<String>();
  late final StreamSubscription<List<int>> _subscription;
  Completer<bool>? _waiting;
  Object? _error;
  bool _done = false;
  bool _sawCarriageReturn = false;

  _BoundedStdoutReader(
    Stream<List<int>> stream, {
    required this.maxLineBytes,
    required this.maxQueuedLines,
  }) {
    _subscription = stream.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: true,
    );
  }

  void _wake(bool value) {
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      _waiting = null;
      waiting.complete(value);
    }
  }

  void _fail(Object error) {
    _error = error;
    _done = true;
    _ready.clear();
    _buffer.clear();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      _waiting = null;
      waiting.completeError(error);
    }
  }

  void _enqueueCurrentLine() {
    if (_ready.length >= maxQueuedLines) {
      _fail(
        _StdoutLimitException(
          'Frontend server stdout exceeded maximum queued lines '
          '($maxQueuedLines).',
        ),
      );
      unawaited(_subscription.cancel());
      return;
    }
    _ready.addLast(const Utf8Decoder(allowMalformed: true).convert(_buffer));
    _buffer.clear();
  }

  void _onData(List<int> chunk) {
    if (_done) return;
    for (final byte in chunk) {
      if (byte == 0x0a) {
        if (_sawCarriageReturn && _buffer.isNotEmpty) {
          _buffer.removeLast();
        }
        _sawCarriageReturn = false;
        _enqueueCurrentLine();
        if (_done) return;
      } else {
        if (_buffer.length >= maxLineBytes) {
          _fail(
            _StdoutLimitException(
              'Frontend server stdout line exceeded maximum length '
              '($maxLineBytes bytes).',
            ),
          );
          unawaited(_subscription.cancel());
          return;
        }
        _sawCarriageReturn = byte == 0x0d;
        _buffer.add(byte);
      }
    }
    if (!_done && _ready.isNotEmpty) {
      if (!_subscription.isPaused) _subscription.pause();
      _wake(true);
    }
  }

  void _onError(Object error) => _fail(error);

  void _onDone() {
    if (!_done && _buffer.isNotEmpty) {
      if (_sawCarriageReturn) {
        _buffer.removeLast();
      }
      _enqueueCurrentLine();
    }
    _done = true;
    _wake(_ready.isNotEmpty);
  }

  Future<String?> nextLine() async {
    if (_error != null) throw _error!;
    if (_ready.isNotEmpty) {
      final line = _ready.removeFirst();
      if (_ready.isEmpty && !_done && _subscription.isPaused) {
        _subscription.resume();
      }
      return line;
    }
    if (_done) return null;
    if (_subscription.isPaused) _subscription.resume();
    final completer = Completer<bool>();
    _waiting = completer;
    final hasLine = await completer.future;
    if (_error != null) throw _error!;
    if (!hasLine || _ready.isEmpty) return null;
    final line = _ready.removeFirst();
    if (_ready.isEmpty && !_done && _subscription.isPaused) {
      _subscription.resume();
    }
    return line;
  }

  Future<void> cancel() {
    _done = true;
    _buffer.clear();
    _ready.clear();
    _wake(false);
    return _subscription.cancel();
  }
}

final class _BoundedStderrBuffer {
  final int maxBytes;
  final List<int> _bytes = [];
  bool _truncated = false;
  late final StreamSubscription<List<int>> _subscription;
  final Completer<void> _done = Completer<void>();

  _BoundedStderrBuffer(Stream<List<int>> stream, {required this.maxBytes}) {
    _subscription = stream.listen(
      _onData,
      onError: (_) {
        if (!_done.isCompleted) _done.complete();
      },
      onDone: () {
        if (!_done.isCompleted) _done.complete();
      },
      cancelOnError: true,
    );
  }

  Future<void> get done => _done.future;

  String get text {
    final decoded = const Utf8Decoder(allowMalformed: true).convert(_bytes);
    return _truncated ? '$decoded\n[stderr truncated]' : decoded;
  }

  void _onData(List<int> chunk) {
    final remaining = maxBytes - _bytes.length;
    if (remaining <= 0) {
      _truncated = true;
      return;
    }
    if (chunk.length <= remaining) {
      _bytes.addAll(chunk);
    } else {
      _bytes.addAll(chunk.take(remaining));
      _truncated = true;
    }
  }

  Future<void> cancel() {
    if (!_done.isCompleted) _done.complete();
    return _subscription.cancel();
  }
}

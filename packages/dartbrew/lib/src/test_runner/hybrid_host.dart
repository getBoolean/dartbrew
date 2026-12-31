import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../device/device.dart';
import '../process/managed_process.dart';
import '../process/process.dart';
import '../sdk/package_config.dart';
import '../targets/ctr/project_pubspec.dart' show ensureSafeProjectPath;

/// First-line prefix required on multiplexed hybrid test sockets.
const hybridAuthPrefix = 'CTR_HYBRID_AUTH ';

/// Maximum bytes allowed on the first auth line (excluding trailing `\n`).
const hybridMaxAuthLineBytes = 256;

/// Maximum time allowed to complete the first-line hybrid auth handshake.
const hybridAuthTimeout = Duration(seconds: 5);

/// Maximum size in bytes of one newline-delimited JSON frame from a device.
const hybridMaxFrameBytes = 4 * 1024 * 1024;

/// Maximum number of concurrent host worker processes allowed per run.
const hybridMaxWorkers = 16;

/// Maximum number of concurrent authenticated hybrid sockets allowed per run.
const hybridMaxSessions = 16;

/// Maximum decoded byte size allowed for `data:application/dart` URIs.
const hybridMaxDataUriBytes = 1024 * 1024;

/// Maximum number of outbound messages buffered while a worker is spawning.
const _maxPendingOutboundMessages = 256;

/// Prefix of control frames emitted on worker stdout.
const _workerFramePrefix = 'DARTBREW_HYBRID ';

/// Maximum stderr bytes captured from a failing worker process.
const _maxWorkerStderrBytes = 16 * 1024;

/// Maximum raw URI length examined for a `data:` URI before rejecting.
const _maxDataUriRawLength = hybridMaxFrameBytes;

final _tokenPattern = RegExp(r'^[0-9a-f]{64}$');

/// Generates a random 256-bit (64 lowercase hex digit) hybrid auth token.
String generateHybridToken([Random? random]) {
  final source = random ?? Random.secure();
  return List.generate(
    32,
    (_) => source.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

bool _equalConstantTime(String left, String right) {
  final maxLength = left.length > right.length ? left.length : right.length;
  var diff = left.length ^ right.length;
  for (var i = 0; i < maxLength; i++) {
    final a = i < left.length ? left.codeUnitAt(i) : 0;
    final b = i < right.length ? right.codeUnitAt(i) : 0;
    diff |= a ^ b;
  }
  return diff == 0;
}

/// A validated local Dart file target for a hybrid worker.
final class ResolvedHybridUri {
  /// Canonical resolved path on disk.
  final String path;

  /// Whether [path] is a temporary file created for a `data:` URI.
  final bool isTemporary;

  const ResolvedHybridUri({required this.path, this.isTemporary = false});
}

/// Resolves and validates [rawUrl] from a `spawn-hybrid-uri` request.
///
/// Relative URIs resolve against [suitePath] inside [projectRoot];
/// root-relative URIs (`/foo.dart`) resolve against [projectRoot];
/// `package:` URIs resolve through [packageConfigPath];
/// `data:application/dart` URIs are decoded into [tempDirectory] (capped at
/// [maxDataUriBytes]); and `file:` URIs must resolve (after following symlinks)
/// inside [projectRoot] or one of the package roots in [packageConfigPath].
ResolvedHybridUri resolveHybridUri({
  required String rawUrl,
  required String projectRoot,
  required Directory tempDirectory,
  String? suitePath,
  String? packageConfigPath,
  int maxDataUriBytes = hybridMaxDataUriBytes,
}) {
  if (rawUrl.isEmpty || rawUrl.contains('\x00')) {
    throw FormatException('Invalid hybrid URI: "$rawUrl".');
  }
  final uri = Uri.tryParse(rawUrl);
  if (uri == null) {
    throw FormatException('Could not parse hybrid URI: "$rawUrl".');
  }
  final canonicalProject = Directory(projectRoot).resolveSymbolicLinksSync();
  final resolvedConfigPath =
      packageConfigPath ??
      ensureSafeProjectPath(canonicalProject, const [
        '.dart_tool',
        'package_config.json',
      ], expectFile: true);

  PackageConfig? loadPackageConfig() {
    final file = File(resolvedConfigPath);
    if (FileSystemEntity.typeSync(file.path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return null;
    }
    return PackageConfig.read(file);
  }

  List<String> allowedPackageRoots() {
    final config = loadPackageConfig();
    if (config == null) return const [];
    final roots = <String>[];
    for (final entry in config.packages) {
      try {
        roots.add(Directory(entry.rootPath).resolveSymbolicLinksSync());
      } on FileSystemException {
        // Ignore stale or missing package root entries.
      }
    }
    return roots;
  }

  if (uri.scheme == 'data') {
    if (rawUrl.length > _maxDataUriRawLength) {
      throw FormatException(
        'Hybrid data URI exceeds maximum encoded size '
        '($_maxDataUriRawLength bytes).',
      );
    }
    final data = uri.data;
    if (data == null || data.mimeType.toLowerCase() != 'application/dart') {
      throw const FormatException(
        'Hybrid data URI must use mime type application/dart.',
      );
    }
    final bytes = data.contentAsBytes();
    if (bytes.length > maxDataUriBytes) {
      throw FormatException(
        'Hybrid data URI exceeds maximum size of $maxDataUriBytes bytes '
        '(${bytes.length} bytes).',
      );
    }
    final target = File(p.join(tempDirectory.path, 'hybrid_code.dart'));
    target.writeAsBytesSync(bytes, flush: true);
    return ResolvedHybridUri(
      path: target.resolveSymbolicLinksSync(),
      isTemporary: true,
    );
  }

  if (uri.scheme == 'package') {
    if (uri.hasAuthority || uri.hasQuery || uri.hasFragment) {
      throw FormatException('Unsupported package hybrid URI: "$rawUrl".');
    }
    final slash = uri.path.indexOf('/');
    if (slash <= 0 || slash == uri.path.length - 1) {
      throw FormatException('Invalid package hybrid URI: "$rawUrl".');
    }
    final packageName = uri.path.substring(0, slash);
    final relativePath = uri.path.substring(slash + 1);
    final segments = p.posix.split(relativePath);
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..')) {
      throw FormatException(
        'Hybrid package URI must not contain traversal segments: "$rawUrl".',
      );
    }
    final config = loadPackageConfig();
    if (config == null) {
      throw FormatException(
        'Cannot resolve "$rawUrl": package config not found at '
        '$resolvedConfigPath.',
      );
    }
    final entry = config.find(packageName);
    if (entry == null) {
      throw FormatException(
        'Cannot resolve "$rawUrl": package "$packageName" is not in '
        'package_config.json.',
      );
    }
    final packageRoot = Directory(entry.rootPath).resolveSymbolicLinksSync();
    final libPath = p.normalize(p.join(packageRoot, entry.packageUri ?? 'lib'));
    final libReal = Directory(libPath).resolveSymbolicLinksSync();
    if (libReal != packageRoot && !p.isWithin(packageRoot, libReal)) {
      throw FormatException(
        'Package "$packageName" lib directory escapes its package root.',
      );
    }
    final candidate = p.normalize(p.joinAll([libReal, ...segments]));
    final realPath = _resolveExistingFile(candidate, rawUrl);
    if (!p.isWithin(libReal, realPath)) {
      throw FormatException(
        'Hybrid URI "$rawUrl" escapes package "$packageName" root.',
      );
    }
    return ResolvedHybridUri(path: realPath);
  }

  if (uri.scheme == 'file') {
    if ((uri.hasAuthority && uri.host.isNotEmpty) ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw FormatException('Unsupported hybrid file URI: "$rawUrl".');
    }
    final String filePath;
    try {
      filePath = uri.toFilePath();
    } on UnsupportedError catch (error) {
      throw FormatException(
        'Unsupported hybrid file URI "$rawUrl": ${error.message}',
      );
    }
    if (filePath.contains('\x00') ||
        filePath.startsWith(r'\\') ||
        filePath.startsWith('//')) {
      throw FormatException('Unsafe hybrid file URI: "$rawUrl".');
    }
    final realPath = _resolveExistingFile(filePath, rawUrl);
    if (p.isWithin(canonicalProject, realPath)) {
      return ResolvedHybridUri(path: realPath);
    }
    for (final root in allowedPackageRoots()) {
      if (p.isWithin(root, realPath)) {
        return ResolvedHybridUri(path: realPath);
      }
    }
    throw FormatException(
      'Hybrid URI "$rawUrl" escapes the project and package roots.',
    );
  }

  if (uri.hasScheme) {
    throw FormatException(
      'Unsupported hybrid URI scheme "${uri.scheme}" in "$rawUrl".',
    );
  }

  if (uri.hasAuthority || uri.hasQuery || uri.hasFragment) {
    throw FormatException('Unsupported hybrid URI: "$rawUrl".');
  }

  final String candidate;
  if (uri.path.startsWith('/')) {
    final trimmed = uri.path.substring(1);
    final segments = p.posix.split(trimmed);
    if (segments.isEmpty || segments.any((s) => s.isEmpty || s == '..')) {
      throw FormatException('Invalid root-relative hybrid URI: "$rawUrl".');
    }
    candidate = p.normalize(p.joinAll([canonicalProject, ...segments]));
  } else {
    if (suitePath == null || suitePath.isEmpty) {
      throw FormatException(
        'Cannot resolve relative hybrid URI "$rawUrl" without suitePath.',
      );
    }
    if (suitePath.startsWith('/') ||
        suitePath.startsWith(r'\') ||
        RegExp(r'^[A-Za-z]:').hasMatch(suitePath) ||
        p.isAbsolute(suitePath) ||
        p.posix.isAbsolute(suitePath) ||
        p.windows.isAbsolute(suitePath)) {
      throw FormatException(
        'Hybrid suitePath must be project-relative: "$suitePath".',
      );
    }
    final suiteSegments = p.posix.split(suitePath.replaceAll(r'\', '/'));
    if (suiteSegments.any((s) => s == '..')) {
      throw FormatException('Invalid suitePath for hybrid URI: "$suitePath".');
    }
    final suiteAbs = p.normalize(
      p.joinAll([canonicalProject, ...suiteSegments]),
    );
    final suiteDir = p.dirname(suiteAbs);
    final suiteDirReal = Directory(suiteDir).resolveSymbolicLinksSync();
    if (suiteDirReal != canonicalProject &&
        !p.isWithin(canonicalProject, suiteDirReal)) {
      throw FormatException(
        'Hybrid suitePath "$suitePath" escapes the project root.',
      );
    }
    final resolvedUri = Uri.directory(suiteDirReal).resolveUri(uri);
    if (resolvedUri.scheme != 'file') {
      throw FormatException('Invalid relative hybrid URI: "$rawUrl".');
    }
    candidate = p.normalize(resolvedUri.toFilePath());
  }

  final realPath = _resolveExistingFile(candidate, rawUrl);
  if (!p.isWithin(canonicalProject, realPath)) {
    throw FormatException('Hybrid URI "$rawUrl" escapes the project root.');
  }
  return ResolvedHybridUri(path: realPath);
}

String _resolveExistingFile(String path, String rawUrl) {
  if (!File(path).existsSync()) {
    throw FormatException('Hybrid URI file not found for "$rawUrl": $path');
  }
  final resolved = File(path).resolveSymbolicLinksSync();
  if (FileSystemEntity.typeSync(resolved, followLinks: false) !=
      FileSystemEntityType.file) {
    throw FormatException('Hybrid URI target is not a file: "$rawUrl".');
  }
  return resolved;
}

Map<String, Object?> _serializeError({
  required String? message,
  required String type,
  required String toStringValue,
  required String stackChain,
  String? supertype,
}) => <String, Object?>{
  'message': message,
  'type': type,
  'supertype': supertype,
  'toString': toStringValue,
  'stackChain': stackChain,
};

String _workerWrapperSource(String resolvedFilePath) {
  final importUri = jsonEncode(
    Uri.file(resolvedFilePath).toString(),
  ).replaceAll(r'$', r'\$');
  return '''
// Generated by dartbrew hybrid test host. Do not edit.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:stream_channel/stream_channel.dart';

import $importUri as lib;

const String _prefix = '$_workerFramePrefix';

void _send(Map<String, Object?> message) {
  stdout.writeln(_prefix + jsonEncode(message));
}

Map<String, Object?> _serializeError(Object error, StackTrace stackTrace) {
  String? message;
  if (error is String) {
    message = error;
  } else {
    try {
      final dynamic value = error;
      final dynamic extracted = value.message;
      if (extracted != null) message = extracted.toString();
    } catch (_) {}
  }
  return <String, Object?>{
    'message': message,
    'type': error.runtimeType.toString(),
    'supertype': error.runtimeType.toString() == 'TestFailure' ? 'TestFailure' : null,
    'toString': error.toString(),
    'stackChain': stackTrace.toString(),
  };
}

Future<void> main() async {
  final controller = StreamChannelController<Object?>(sync: false);
  final completer = Completer<void>();
  var initialized = false;
  var closed = false;

  void finish() {
    if (closed) return;
    closed = true;
    controller.local.sink.close();
    if (!completer.isCompleted) completer.complete();
  }

  final outSub = controller.local.stream.listen(
    (Object? data) {
      if (closed) return;
      _send(<String, Object?>{'type': 'data', 'data': data});
    },
    onError: (Object error, StackTrace stackTrace) {
      if (closed) return;
      _send(<String, Object?>{
        'type': 'error',
        'error': _serializeError(error, stackTrace),
      });
    },
    onDone: () {
      if (!closed) {
        _send(<String, Object?>{'type': 'done'});
      }
      finish();
    },
  );

  void startUser(Object? message) {
    runZonedGuarded(
      () {
        final dynamic fn = lib.hybridMain;
        if (fn is void Function(StreamChannel<dynamic>, Never)) {
          final dynamic call = fn;
          call(controller.foreign, message);
        } else if (fn is void Function(StreamChannel<dynamic>)) {
          fn(controller.foreign);
        } else {
          throw StateError(
            'Top-level hybridMain() must take (StreamChannel) or '
            '(StreamChannel, Object?).',
          );
        }
      },
      (Object error, StackTrace stackTrace) {
        if (!closed) {
          _send(<String, Object?>{
            'type': 'error',
            'error': _serializeError(error, stackTrace),
          });
        }
      },
      zoneSpecification: ZoneSpecification(
        print: (Zone self, ZoneDelegate parent, Zone zone, String line) {
          if (!closed) {
            _send(<String, Object?>{'type': 'print', 'line': line});
          }
        },
      ),
    );
  }

  final inSub = stdin
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen(
        (String line) {
          if (closed) return;
          final Object? decoded;
          try {
            decoded = jsonDecode(line);
          } catch (error, stackTrace) {
            _send(<String, Object?>{
              'type': 'error',
              'error': _serializeError(error, stackTrace),
            });
            finish();
            return;
          }
          if (decoded is! Map<String, Object?>) return;
          if (!initialized) {
            initialized = true;
            startUser(decoded['message']);
            return;
          }
          switch (decoded['type']) {
            case 'data':
              controller.local.sink.add(decoded['data']);
              break;
            case 'close':
              finish();
              break;
          }
        },
        onDone: finish,
        onError: (Object _) => finish(),
      );

  await completer.future;
  await inSub.cancel();
  await outSub.cancel();
  await stdout.flush();
}
''';
}

/// Hosts `package:test` hybrid workers for a single device run over
/// authenticated secondary sockets multiplexed onto the run's host listener.
final class HybridTestHost implements SecondarySocketAcceptor {
  /// Resolved canonical project root.
  final String projectRoot;

  /// Host Dart executable used to run hybrid workers (`sdk.tool('dart')`).
  final String dartExecutable;

  /// Optional override for `.dart_tool/package_config.json`.
  final String? packageConfigPath;

  /// 64-character lowercase hex authentication token for this run.
  final String token;

  /// Process starter used for worker processes.
  final ProcessStarter start;

  /// Maximum concurrent workers allowed for this run.
  final int maxWorkers;

  /// Maximum concurrent authenticated client sockets allowed for this run.
  final int maxSessions;

  /// Maximum newline-delimited JSON frame size allowed from a device.
  final int maxFrameBytes;

  /// Maximum decoded byte size allowed for `data:` URIs.
  final int maxDataUriBytes;

  /// Parent directory for temporary worker directories (system temp when null).
  final Directory? tempRoot;

  /// Optional callback for diagnostic messages (never includes [token]).
  final void Function(String message)? onDiagnostic;

  @override
  final Duration authTimeout;

  @override
  int get maxAuthLineBytes => hybridMaxAuthLineBytes;

  final _sessions = <_HybridClientSession>{};
  final _workers = <_HybridWorker>{};
  bool _disposed = false;

  HybridTestHost({
    required String projectRoot,
    required this.dartExecutable,
    this.packageConfigPath,
    String? token,
    this.start = startProcess,
    this.maxWorkers = hybridMaxWorkers,
    this.maxSessions = hybridMaxSessions,
    this.maxFrameBytes = hybridMaxFrameBytes,
    this.maxDataUriBytes = hybridMaxDataUriBytes,
    this.authTimeout = hybridAuthTimeout,
    this.tempRoot,
    this.onDiagnostic,
  }) : projectRoot = Directory(projectRoot).resolveSymbolicLinksSync(),
       token = token ?? generateHybridToken() {
    if (!_tokenPattern.hasMatch(this.token)) {
      throw ArgumentError.value(
        token,
        'token',
        'Expected 64 lowercase hexadecimal characters.',
      );
    }
  }

  /// Active worker count across all connected suite sockets.
  int get activeWorkerCount => _workers.length;

  /// Whether [line] authenticates a secondary socket using constant-time
  /// comparison against [token].
  @override
  bool authenticate(String line) {
    if (!line.startsWith(hybridAuthPrefix)) return false;
    final candidate = line.substring(hybridAuthPrefix.length);
    return _equalConstantTime(candidate, token);
  }

  @override
  void accept(
    PeerConnection connection,
    List<int> remainder,
    Stream<Uint8List> data,
  ) {
    if (_disposed || _sessions.length >= maxSessions) {
      if (!_disposed) {
        onDiagnostic?.call(
          'Too many concurrent hybrid sessions (maximum $maxSessions); '
          'dropping socket.',
        );
      }
      connection.destroy();
      data.listen((_) {}, onError: (Object _) {}).cancel().ignore();
      return;
    }
    _HybridClientSession(this, connection, remainder, data);
  }

  /// Closes all client sockets and terminates every active worker process tree.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final sessions = _sessions.toList();
    _sessions.clear();
    final workers = _workers.toList();
    _workers.clear();
    await Future.wait([
      for (final session in sessions) session.close(),
      for (final worker in workers) worker.close(),
    ]);
  }
}

final class _HybridClientSession {
  final HybridTestHost _host;
  final PeerConnection _connection;
  final _channelWorkers = <int, _HybridWorker>{};
  final _lineBuffer = BytesBuilder(copy: false);
  StreamSubscription<Uint8List>? _subscription;
  bool _closed = false;

  _HybridClientSession(
    this._host,
    this._connection,
    List<int> remainder,
    Stream<Uint8List> data,
  ) {
    _host._sessions.add(this);
    _subscription = data.listen(
      _onChunk,
      onDone: () => unawaited(close()),
      onError: (Object _) => unawaited(close()),
      cancelOnError: true,
    );
    if (remainder.isNotEmpty) {
      _onChunk(remainder);
    }
  }

  void _sendEnvelope(List<Object?> envelope) {
    if (_closed) return;
    try {
      _connection.write('${jsonEncode(envelope)}\n');
    } on Object {
      unawaited(close());
    }
  }

  void _sendErrorAndCloseChannel(
    int replyId,
    String? message,
    String type,
    String stackChain,
  ) {
    _sendEnvelope([
      replyId,
      {
        'type': 'error',
        'error': _serializeError(
          message: message,
          type: type,
          toStringValue: message == null ? type : '$type: $message',
          stackChain: stackChain,
        ),
      },
    ]);
    _sendEnvelope([replyId]);
  }

  void _onChunk(List<int> chunk) {
    if (_closed) return;
    var start = 0;
    while (start < chunk.length) {
      final newline = chunk.indexOf(0x0a, start);
      if (newline < 0) {
        final sliceLen = chunk.length - start;
        if (_lineBuffer.length + sliceLen > _host.maxFrameBytes) {
          _host.onDiagnostic?.call(
            'Hybrid frame exceeded ${_host.maxFrameBytes} bytes; dropping socket.',
          );
          unawaited(close());
          return;
        }
        _lineBuffer.add(
          start == 0
              ? chunk
              : (chunk is Uint8List
                    ? Uint8List.sublistView(chunk, start)
                    : chunk.sublist(start)),
        );
        return;
      }
      final partLen = newline - start;
      if (_lineBuffer.length + partLen > _host.maxFrameBytes) {
        _host.onDiagnostic?.call(
          'Hybrid frame exceeded ${_host.maxFrameBytes} bytes; dropping socket.',
        );
        unawaited(close());
        return;
      }
      if (partLen > 0) {
        _lineBuffer.add(
          start == 0 && newline == chunk.length
              ? chunk
              : (chunk is Uint8List
                    ? Uint8List.sublistView(chunk, start, newline)
                    : chunk.sublist(start, newline)),
        );
      }
      final rawBytes = _lineBuffer.takeBytes();
      final lineBytes = rawBytes.isNotEmpty && rawBytes.last == 0x0d
          ? Uint8List.sublistView(rawBytes, 0, rawBytes.length - 1)
          : rawBytes;
      _handleLine(lineBytes);
      if (_closed) return;
      start = newline + 1;
    }
  }

  void _handleLine(List<int> bytes) {
    if (bytes.isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      unawaited(close());
      return;
    }
    if (decoded is! List || decoded.isEmpty || decoded.length > 2) {
      unawaited(close());
      return;
    }
    final rawId = decoded[0];
    if (rawId is! int || rawId < 0) {
      unawaited(close());
      return;
    }
    if (decoded.length == 1) {
      if (rawId == 0) {
        unawaited(close());
        return;
      }
      final worker = _channelWorkers.remove(rawId);
      if (worker != null) {
        unawaited(worker.close());
      }
      return;
    }
    final payload = decoded[1];
    if (rawId == 0) {
      if (payload is Map<String, Object?> &&
          payload['type'] == 'spawn-hybrid-uri') {
        _handleSpawn(payload);
      }
      return;
    }
    final worker = _channelWorkers[rawId];
    if (worker != null) {
      worker.sendData(payload);
    }
  }

  void _handleSpawn(Map<String, Object?> request) {
    final url = request['url'];
    final channelId = request['channel'];
    final suitePath = request['suitePath'];
    final message = request['message'];
    if (url is! String ||
        channelId is! int ||
        channelId <= 0 ||
        channelId.isEven) {
      if (channelId is int && channelId > 0) {
        _sendErrorAndCloseChannel(
          channelId + 1,
          'Invalid spawn-hybrid-uri request.',
          'ArgumentError',
          '',
        );
      }
      return;
    }
    final replyId = channelId + 1;
    if (_channelWorkers.containsKey(channelId)) {
      _sendErrorAndCloseChannel(
        replyId,
        'Hybrid channel $channelId is already active.',
        'StateError',
        '',
      );
      return;
    }
    if (_host._workers.length >= _host.maxWorkers) {
      _sendErrorAndCloseChannel(
        replyId,
        'Too many concurrent hybrid workers (maximum ${_host.maxWorkers}).',
        'StateError',
        '',
      );
      return;
    }

    Directory? tempDir;
    try {
      tempDir = (_host.tempRoot ?? Directory.systemTemp).createTempSync(
        'dartbrew_hybrid_',
      );
      final resolved = resolveHybridUri(
        rawUrl: url,
        projectRoot: _host.projectRoot,
        tempDirectory: tempDir,
        suitePath: suitePath is String ? suitePath : null,
        packageConfigPath: _host.packageConfigPath,
        maxDataUriBytes: _host.maxDataUriBytes,
      );
      final wrapperFile = File(p.join(tempDir.path, 'worker.dart'))
        ..writeAsStringSync(_workerWrapperSource(resolved.path), flush: true);
      final worker = _HybridWorker(
        host: _host,
        session: this,
        channelId: channelId,
        replyId: replyId,
        tempDir: tempDir,
        wrapperFile: wrapperFile,
        initialMessage: message,
      );
      _channelWorkers[channelId] = worker;
      _host._workers.add(worker);
      unawaited(worker.start());
    } on Object catch (error, stackTrace) {
      if (tempDir != null) {
        try {
          tempDir.deleteSync(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup after spawn rejection.
        }
      }
      _sendErrorAndCloseChannel(
        replyId,
        error.toString(),
        error.runtimeType.toString(),
        stackTrace.toString(),
      );
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _host._sessions.remove(this);
    _subscription?.cancel().ignore();
    _subscription = null;
    _connection.destroy();
    final workers = _channelWorkers.values.toList();
    _channelWorkers.clear();
    await Future.wait([for (final worker in workers) worker.close()]);
  }
}

final class _HybridWorker {
  final HybridTestHost host;
  final _HybridClientSession session;
  final int channelId;
  final int replyId;
  final Directory tempDir;
  final File wrapperFile;
  final Object? initialMessage;

  ManagedProcess? _process;
  StreamSubscription<List<int>>? _stdoutSub;
  StreamSubscription<List<int>>? _stderrSub;
  final _stdoutBuffer = BytesBuilder(copy: false);
  final _stderrBytes = <int>[];
  final _pendingOutbound = ListQueue<String>();
  int _pendingOutboundBytes = 0;
  Future<void>? _startFuture;
  bool _closed = false;
  bool _sentDone = false;
  bool _sentError = false;
  Future<void>? _closeFuture;

  _HybridWorker({
    required this.host,
    required this.session,
    required this.channelId,
    required this.replyId,
    required this.tempDir,
    required this.wrapperFile,
    required this.initialMessage,
  });

  Future<void> start() => _startFuture ??= _doStart();

  Future<void> _doStart() async {
    if (_closed) return;
    final ManagedProcess managed;
    try {
      final pkgConfig =
          host.packageConfigPath ??
          ensureSafeProjectPath(host.projectRoot, const [
            '.dart_tool',
            'package_config.json',
          ], expectFile: true);
      final args = <String>[
        if (FileSystemEntity.typeSync(pkgConfig, followLinks: false) ==
            FileSystemEntityType.file)
          '--packages=$pkgConfig',
        wrapperFile.path,
      ];
      managed = await ManagedProcess.start(
        host.dartExecutable,
        args,
        workingDirectory: host.projectRoot,
        start: host.start,
      );
    } on Object catch (error, stackTrace) {
      await _cleanupTempDir();
      _failStart(
        'Failed to start hybrid worker: $error',
        error.runtimeType.toString(),
        stackTrace.toString(),
      );
      return;
    }

    if (_closed) {
      await managed.stop();
      return;
    }

    try {
      _process = managed;
      managed.process.stdin.done.ignore();
      _writeStdin({'message': initialMessage});
      while (!_closed && _pendingOutbound.isNotEmpty) {
        final encoded = _pendingOutbound.removeFirst();
        _pendingOutboundBytes -= utf8.encode(encoded).length;
        _writeRawStdin(encoded);
      }

      _stderrSub = managed.process.stderr.listen(
        (chunk) {
          final remaining = _maxWorkerStderrBytes - _stderrBytes.length;
          if (remaining > 0) {
            _stderrBytes.addAll(
              chunk.length <= remaining ? chunk : chunk.sublist(0, remaining),
            );
          }
        },
        onError: (Object _) {},
        cancelOnError: true,
      );

      _stdoutSub = managed.process.stdout.listen(
        _onStdoutChunk,
        onDone: () => unawaited(_onProcessEnded(managed)),
        onError: (Object _) => unawaited(_onProcessEnded(managed)),
      );
    } on Object catch (error, stackTrace) {
      _process = null;
      await _stdoutSub?.cancel();
      _stdoutSub = null;
      await _stderrSub?.cancel();
      _stderrSub = null;
      await managed.stop();
      await _cleanupTempDir();
      _failStart(
        'Failed to start hybrid worker: $error',
        error.runtimeType.toString(),
        stackTrace.toString(),
      );
    }
  }

  void _failStart(String message, String type, String stackChain) {
    if (!_closed && !_sentError) {
      _sentError = true;
      _sentDone = true;
      session._sendErrorAndCloseChannel(replyId, message, type, stackChain);
    }
    _closed = true;
    host._workers.remove(this);
    session._channelWorkers.remove(channelId);
    _pendingOutbound.clear();
    _pendingOutboundBytes = 0;
  }

  void _writeStdin(Map<String, Object?> payload) {
    _writeRawStdin(jsonEncode(payload));
  }

  void _writeRawStdin(String encoded) {
    final process = _process?.process;
    if (_closed || process == null) return;
    try {
      process.stdin.writeln(encoded);
    } on Object {
      // Worker stdin may already be closed.
    }
  }

  void sendData(Object? data) {
    if (_closed) return;
    final String encoded;
    try {
      encoded = jsonEncode({'type': 'data', 'data': data});
    } on Object catch (error, stackTrace) {
      if (!_sentError) {
        _sentError = true;
        _sentDone = true;
        session._sendErrorAndCloseChannel(
          replyId,
          error.toString(),
          error.runtimeType.toString(),
          stackTrace.toString(),
        );
      }
      unawaited(close());
      return;
    }
    if (_process == null) {
      final byteLength = utf8.encode(encoded).length;
      if (_pendingOutbound.length >= _maxPendingOutboundMessages ||
          _pendingOutboundBytes + byteLength > host.maxFrameBytes) {
        host.onDiagnostic?.call(
          'Hybrid worker outbound queue exceeded limit while spawning; '
          'stopping worker.',
        );
        if (!_sentError) {
          _sentError = true;
          _sentDone = true;
          session._sendErrorAndCloseChannel(
            replyId,
            'Too many messages sent to hybrid worker before startup completed.',
            'StateError',
            '',
          );
        }
        unawaited(close());
        return;
      }
      _pendingOutbound.addLast(encoded);
      _pendingOutboundBytes += byteLength;
      return;
    }
    _writeRawStdin(encoded);
  }

  void _onStdoutChunk(List<int> chunk) {
    if (_closed) return;
    var start = 0;
    while (start < chunk.length) {
      final newline = chunk.indexOf(0x0a, start);
      if (newline < 0) {
        final sliceLen = chunk.length - start;
        if (_stdoutBuffer.length + sliceLen > host.maxFrameBytes) {
          _failOversizedStdout();
          return;
        }
        _stdoutBuffer.add(
          start == 0
              ? chunk
              : (chunk is Uint8List
                    ? Uint8List.sublistView(chunk, start)
                    : chunk.sublist(start)),
        );
        return;
      }
      final partLen = newline - start;
      if (_stdoutBuffer.length + partLen > host.maxFrameBytes) {
        _failOversizedStdout();
        return;
      }
      if (partLen > 0) {
        _stdoutBuffer.add(
          start == 0 && newline == chunk.length
              ? chunk
              : (chunk is Uint8List
                    ? Uint8List.sublistView(chunk, start, newline)
                    : chunk.sublist(start, newline)),
        );
      }
      final rawBytes = _stdoutBuffer.takeBytes();
      final lineBytes = rawBytes.isNotEmpty && rawBytes.last == 0x0d
          ? Uint8List.sublistView(rawBytes, 0, rawBytes.length - 1)
          : rawBytes;
      _onStdoutLine(utf8.decode(lineBytes, allowMalformed: true));
      if (_closed) return;
      start = newline + 1;
    }
  }

  void _failOversizedStdout() {
    if (_closed) return;
    _stdoutBuffer.clear();
    host.onDiagnostic?.call(
      'Hybrid worker stdout exceeded ${host.maxFrameBytes} bytes; '
      'stopping worker.',
    );
    if (!_sentError) {
      _sentError = true;
      _sentDone = true;
      session._sendErrorAndCloseChannel(
        replyId,
        'Hybrid worker output exceeded ${host.maxFrameBytes} bytes.',
        'StateError',
        '',
      );
    }
    unawaited(close());
  }

  void _onStdoutLine(String line) {
    if (_closed) return;
    if (!line.startsWith(_workerFramePrefix)) {
      session._sendEnvelope([
        replyId,
        {'type': 'print', 'line': line},
      ]);
      return;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(line.substring(_workerFramePrefix.length));
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, Object?>) return;
    switch (decoded['type']) {
      case 'data':
        session._sendEnvelope([
          replyId,
          {'type': 'data', 'data': decoded['data']},
        ]);
        break;
      case 'print':
        session._sendEnvelope([
          replyId,
          {'type': 'print', 'line': decoded['line']},
        ]);
        break;
      case 'error':
        _sentError = true;
        session._sendEnvelope([
          replyId,
          {'type': 'error', 'error': decoded['error']},
        ]);
        break;
      case 'done':
        _sentDone = true;
        session._sendEnvelope([replyId]);
        break;
    }
  }

  Future<void> _onProcessEnded(ManagedProcess managed) async {
    if (!_closed && _stdoutBuffer.isNotEmpty) {
      final rawBytes = _stdoutBuffer.takeBytes();
      final lineBytes = rawBytes.isNotEmpty && rawBytes.last == 0x0d
          ? Uint8List.sublistView(rawBytes, 0, rawBytes.length - 1)
          : rawBytes;
      _onStdoutLine(utf8.decode(lineBytes, allowMalformed: true));
    }
    final exitCode = await managed.exitCode.catchError((_) => -1);
    if (!_closed && !_sentDone) {
      if (exitCode != 0 && !_sentError) {
        final stderrText = utf8
            .decode(_stderrBytes, allowMalformed: true)
            .trim();
        final message = stderrText.isNotEmpty
            ? stderrText
            : 'Hybrid worker exited with code $exitCode.';
        session._sendErrorAndCloseChannel(replyId, message, 'StateError', '');
      } else {
        session._sendEnvelope([replyId]);
      }
      _sentDone = true;
    }
    await close();
  }

  Future<void> close() => _closeFuture ??= _shutdown();

  Future<void> _shutdown() async {
    final wasClosed = _closed;
    _closed = true;
    host._workers.remove(this);
    session._channelWorkers.remove(channelId);
    _pendingOutbound.clear();
    _pendingOutboundBytes = 0;
    _stdoutBuffer.clear();
    final startFuture = _startFuture;
    if (startFuture != null) {
      await startFuture;
    }
    final managed = _process;
    _process = null;
    if (managed != null && !wasClosed) {
      await managed.stop(
        requestGracefulStop: () async {
          try {
            managed.process.stdin.writeln(jsonEncode({'type': 'close'}));
            await managed.process.stdin.close();
          } on Object {
            // Worker may already have closed stdin.
          }
        },
      );
    } else if (managed != null) {
      await managed.stop();
    }
    await _stdoutSub?.cancel();
    await _stderrSub?.cancel();
    await _cleanupTempDir();
  }

  Future<void> _cleanupTempDir() async {
    try {
      if (tempDir.existsSync()) {
        await tempDir.delete(recursive: true);
      }
    } on FileSystemException {
      // Best-effort cleanup of temp worker files.
    }
  }
}

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../device/transport.dart';
import '../../errors.dart';

/// Shared constants for the paired `dartbrew-link` protocol and Rosalina argv.
const dartbrewLinkDefaultPort = 17501;
const dartbrewLinkPassivePortCount = 16;
const dartbrewLinkMaxLineBytes = 4096;
const dartbrewLinkMaxQueuedLines = 8;
const dartbrewLinkCommandTimeout = Duration(seconds: 90);
const dartbrewLinkReturnTimeout = Duration(seconds: 30);
const dartbrewLinkHostPeerArg = '--dartbrew-link=peer';
const dartbrewLinkRosalinaArgBytes = 1024;
const _maxIpv4Arg = '--dartbrew-link=255.255.255.255';
final _maxInboxPath = 'sdmc:/3ds/dartbrew-link/files/${'0' * 64}.3dsx';

final _noncePattern = RegExp(r'^[0-9a-f]{32}$');
final _tagPattern = RegExp(r'^[0-9a-f]{64}$');
final _passivePortPattern = RegExp(r',(\d{1,3}),(\d{1,3})\)$');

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

String _randomNonce() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

/// Validates that [launcherArguments] (plus the inbox path and expanded
/// `--dartbrew-link=<ipv4>` marker) fit in Rosalina's 1024-byte argv block and
/// contain no embedded NUL bytes.
void validateRosalinaArguments(List<String> launcherArguments) {
  var used = 4 + utf8.encode(_maxInboxPath).length + 1;
  for (final arg in [...launcherArguments, _maxIpv4Arg]) {
    if (arg.contains('\x00')) {
      throw const DartbrewException(
        1,
        'Launch arguments must not contain NUL bytes.',
      );
    }
    used += utf8.encode(arg).length + 1;
  }
  if (used > dartbrewLinkRosalinaArgBytes) {
    throw DartbrewException(
      1,
      'Paired launch arguments take $used bytes in the Rosalina loader block; '
      'the maximum is $dartbrewLinkRosalinaArgBytes bytes.',
    );
  }
}

Directory _defaultKeysDirectory() {
  final variable = Platform.isWindows ? 'USERPROFILE' : 'HOME';
  final home =
      Platform.environment[variable] ??
      (Platform.isWindows ? Platform.environment['HOME'] : null);
  if (home == null ||
      home.isEmpty ||
      !p.isAbsolute(home) ||
      p.isRootRelative(home)) {
    throw DartbrewException(
      1,
      'Could not resolve the pairing key directory: $variable must be set to '
      'an absolute path.',
    );
  }
  return Directory(p.join(home, '.dartbrew-link'));
}

void _checkNoLinkAncestors(String path, {required String kind}) {
  final parts = p.split(path);
  if (parts.isEmpty) return;
  if (parts.contains('..')) {
    throw DartbrewException(
      1,
      '$kind must not traverse symbolic links or parent segments (".."): '
      '$path.',
    );
  }
  final absolute = p.isAbsolute(path);
  var current = absolute ? parts.first : '';
  for (var i = absolute ? 1 : 0; i < parts.length; i++) {
    current = current.isEmpty ? parts[i] : p.join(current, parts[i]);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.directory) {
      throw DartbrewException(
        1,
        '$kind must not traverse symbolic links or non-directories: $current.',
      );
    }
  }
}

String _sanitizeReply(String text) {
  final buffer = StringBuffer();
  for (final unit in text.codeUnits) {
    buffer.write(
      unit >= 0x20 && unit <= 0x7e ? String.fromCharCode(unit) : '?',
    );
  }
  return buffer.toString();
}

void _checkOwnerOnly(FileStat stat, String path, {required String kind}) {
  if (!Platform.isWindows && (stat.mode & 0x3f) != 0) {
    throw DartbrewException(1, '$kind permissions are too open: $path.');
  }
}

Future<List<int>> _readKeyFile(Directory keys, InternetAddress host) async {
  _checkNoLinkAncestors(keys.path, kind: 'Pairing key directory');
  final dirType = FileSystemEntity.typeSync(keys.path, followLinks: false);
  if (dirType != FileSystemEntityType.directory) {
    throw DartbrewException(
      1,
      dirType == FileSystemEntityType.notFound
          ? 'No pairing key for ${host.address}. Pair dartbrew-link first.'
          : 'Pairing key directory must be a regular directory: ${keys.path}.',
    );
  }
  _checkOwnerOnly(keys.statSync(), keys.path, kind: 'Pairing key directory');
  if (FileSystemEntity.typeSync(keys.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    throw DartbrewException(
      1,
      'Pairing key directory must be a regular directory: ${keys.path}.',
    );
  }

  final keyFile = File(p.join(keys.path, '${host.address}.key'));
  final fileType = FileSystemEntity.typeSync(keyFile.path, followLinks: false);
  if (fileType == FileSystemEntityType.notFound) {
    throw DartbrewException(
      1,
      'No pairing key for ${host.address}. Pair dartbrew-link first.',
    );
  }
  if (fileType != FileSystemEntityType.file) {
    throw DartbrewException(
      1,
      'Pairing key must be a regular file: ${keyFile.path}.',
    );
  }
  _checkOwnerOnly(keyFile.statSync(), keyFile.path, kind: 'Pairing key');
  if (FileSystemEntity.typeSync(keyFile.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw DartbrewException(
      1,
      'Pairing key must be a regular file: ${keyFile.path}.',
    );
  }

  final bytes = <int>[];
  await for (final chunk in keyFile.openRead(0, 33)) {
    bytes.addAll(chunk);
    if (bytes.length > 32) break;
  }
  if (bytes.length != 32) {
    throw const DartbrewException(1, 'Expected a 32-byte dartbrew-link key.');
  }
  return bytes;
}

/// Paired dartbrew-link consoles. Only hosts with a local key are contacted.
final class PairedLink implements SplitKernelTransport {
  static const _maxDiscoverConcurrency = 8;

  final Directory? _keys;
  final int port;
  final Duration returnTimeout;

  PairedLink({
    Directory? keys,
    this.port = dartbrewLinkDefaultPort,
    this.returnTimeout = dartbrewLinkReturnTimeout,
  }) : _keys = keys;

  Directory get keys => _keys ?? _defaultKeysDirectory();

  @override
  String discoveryPrompt(Duration wait) =>
      'Looking for paired dartbrew-link consoles.';

  @override
  String notFoundMessage(Duration wait) =>
      'No paired console answered. Start dartbrew-link.';

  Future<T> _session<T>(
    InternetAddress host,
    Future<T> Function(_Ftp, Duration Function() remaining) action, {
    Duration timeout = const Duration(seconds: 5),
    Set<Socket>? activeSockets,
    bool Function()? isCancelled,
  }) async {
    final key = await _readKeyFile(keys, host);
    if (isCancelled?.call() == true) {
      throw const SocketException('Discovery cancelled');
    }
    final deadline = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - deadline.elapsed;
      return left > Duration.zero ? left : const Duration(milliseconds: 1);
    }

    final socket = await Socket.connect(host, port, timeout: remaining());
    socket.done.ignore();
    if (isCancelled?.call() == true) {
      socket.destroy();
      throw const SocketException('Discovery cancelled');
    }
    activeSockets?.add(socket);
    final ftp = _Ftp(socket, key, serverPort: port);
    try {
      await ftp.login(remaining: remaining);
      return await action(ftp, remaining);
    } finally {
      activeSockets?.remove(socket);
      socket.destroy();
      await ftp.dispose();
    }
  }

  @override
  Stream<InternetAddress> discover(Duration wait) async* {
    final keyDir = keys;
    _checkNoLinkAncestors(keyDir.path, kind: 'Pairing key directory');
    if (FileSystemEntity.typeSync(keyDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    _checkOwnerOnly(
      keyDir.statSync(),
      keyDir.path,
      kind: 'Pairing key directory',
    );
    if (FileSystemEntity.typeSync(keyDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    final hosts = <InternetAddress>[];
    await for (final entity in keyDir.list(followLinks: false)) {
      if (entity is! File || p.extension(entity.path) != '.key') continue;
      final host = InternetAddress.tryParse(
        p.basenameWithoutExtension(entity.path),
      );
      if (host != null && host.type == InternetAddressType.IPv4) {
        hosts.add(host);
      }
    }
    if (hosts.isEmpty) return;

    final elapsed = Stopwatch()..start();
    final controller = StreamController<InternetAddress>();
    final activeSockets = <Socket>{};
    var cancelled = false;
    var nextIndex = 0;

    controller.onCancel = () {
      cancelled = true;
      for (final socket in activeSockets.toList()) {
        socket.destroy();
      }
      activeSockets.clear();
    };

    Future<void> worker() async {
      while (!cancelled) {
        final index = nextIndex++;
        if (index >= hosts.length) return;
        final remaining = wait - elapsed.elapsed;
        if (remaining <= Duration.zero) return;
        final host = hosts[index];
        try {
          await _session(
            host,
            (_, _) async {},
            timeout: remaining,
            activeSockets: activeSockets,
            isCancelled: () => cancelled,
          );
          if (!cancelled && !controller.isClosed) controller.add(host);
        } on IOException {
          continue;
        } on TimeoutException {
          continue;
        } on DartbrewException {
          continue;
        }
      }
    }

    final workers = hosts.length < _maxDiscoverConcurrency
        ? hosts.length
        : _maxDiscoverConcurrency;
    unawaited(
      Future.wait([for (var i = 0; i < workers; i++) worker()]).whenComplete(
        () {
          if (!controller.isClosed) unawaited(controller.close());
        },
      ),
    );
    yield* controller.stream;
  }

  static void _validateNoNul(List<String> arguments) {
    for (final arg in arguments) {
      if (arg.contains('\x00')) {
        throw const DartbrewException(
          1,
          'Launch arguments must not contain NUL bytes.',
        );
      }
    }
  }

  static Future<({int size, String digest})> _hashFile(
    RandomAccessFile handle,
  ) async {
    final size = await handle.length();
    final sink = _DigestCollector();
    final hasher = sha256.startChunkedConversion(sink);
    await handle.setPosition(0);
    while (true) {
      final chunk = await handle.read(_Ftp._uploadChunkBytes);
      if (chunk.isEmpty) break;
      hasher.add(chunk);
    }
    hasher.close();
    return (size: size, digest: sink.digest.toString());
  }

  Future<void> _uploadAndLaunch(
    InternetAddress device,
    String launchDigest,
    List<String> arguments,
    Future<void> Function(_Ftp ftp) uploadPayloads,
  ) async {
    for (var attempt = 0; ; attempt++) {
      var uploaded = false;
      validateRosalinaArguments(arguments);
      try {
        await _session(device, (ftp, _) async {
          await uploadPayloads(ftp);
          uploaded = true;
          // A disconnect after RUN is ambiguous. Never replay that request.
          try {
            await ftp.launch(launchDigest, arguments);
          } on IOException catch (e) {
            throw DartbrewException(
              1,
              'Launch unconfirmed. Check the console before retrying ($e).',
            );
          } on TimeoutException {
            throw const DartbrewException(
              1,
              'Launch unconfirmed. Check the console before retrying.',
            );
          }
        });
        break;
      } on Exception catch (error) {
        if (uploaded ||
            attempt >= 2 ||
            (error is! SocketException && error is! TimeoutException)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
  }

  @override
  Future<void> upload(
    InternetAddress device,
    File app, {
    List<String> arguments = const [],
    void Function(int, int)? onProgress,
  }) async {
    _validateNoNul(arguments);
    validateRosalinaArguments(arguments);
    final RandomAccessFile handle;
    try {
      handle = await app.open(mode: FileMode.read);
    } on IOException catch (e) {
      throw DartbrewException(1, 'dartbrew-link transfer failed: $e');
    }
    try {
      final (:size, :digest) = await _hashFile(handle);
      await _uploadAndLaunch(
        device,
        digest,
        arguments,
        (ftp) => ftp.upload(handle, digest, size, onProgress),
      );
    } on IOException catch (e) {
      throw DartbrewException(1, 'dartbrew-link transfer failed: $e');
    } on TimeoutException {
      throw const DartbrewException(
        1,
        'dartbrew-link timed out. Check the console before retrying.',
      );
    } finally {
      await handle.close();
    }
  }

  @override
  Future<void> uploadSplitJit(
    InternetAddress device, {
    required File runner,
    required File kernel,
    List<String> arguments = const [],
    void Function(int sent, int total)? onProgress,
  }) async {
    _validateNoNul(arguments);
    validateRosalinaArguments(arguments);
    final RandomAccessFile runnerHandle;
    try {
      runnerHandle = await runner.open(mode: FileMode.read);
    } on IOException catch (e) {
      throw DartbrewException(1, 'dartbrew-link transfer failed: $e');
    }
    RandomAccessFile? kernelHandle;
    try {
      kernelHandle = await kernel.open(mode: FileMode.read);
      final runnerInfo = await _hashFile(runnerHandle);
      final kernelInfo = await _hashFile(kernelHandle);
      final totalBytes = runnerInfo.size + kernelInfo.size;
      await _uploadAndLaunch(device, runnerInfo.digest, arguments, (ftp) async {
        final runnerTransferred = await ftp.upload(
          runnerHandle,
          runnerInfo.digest,
          runnerInfo.size,
          onProgress == null ? null : (sent, _) => onProgress(sent, totalBytes),
        );
        final kernelTransferred = await ftp.upload(
          kernelHandle!,
          kernelInfo.digest,
          kernelInfo.size,
          onProgress == null
              ? null
              : runnerTransferred
              ? (sent, _) => onProgress(runnerInfo.size + sent, totalBytes)
              : onProgress,
          kind: 'dill',
        );
        if (runnerTransferred && !kernelTransferred) {
          onProgress?.call(totalBytes, totalBytes);
        }
      });
    } on IOException catch (e) {
      throw DartbrewException(1, 'dartbrew-link transfer failed: $e');
    } on TimeoutException {
      throw const DartbrewException(
        1,
        'dartbrew-link timed out. Check the console before retrying.',
      );
    } finally {
      await kernelHandle?.close();
      await runnerHandle.close();
    }
  }

  /// Streams `/ctr-runtime.log` from the paired console over a passive FTP
  /// `RETR` transfer and returns its bytes, bounded by [maxBytes].
  ///
  /// When [onChunk] is provided, each chunk is forwarded as it arrives while
  /// still enforcing [maxBytes]. Throws a [DartbrewException] when the file is
  /// missing (550), exceeds [maxBytes], or the link fails.
  Future<Uint8List> readRuntimeLog(
    InternetAddress host, {
    int maxBytes = 4 * 1024 * 1024,
    void Function(List<int> chunk)? onChunk,
  }) async {
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'Must be positive.');
    }
    try {
      return await _session(
        host,
        (ftp, _) => ftp.readRuntimeLog(maxBytes: maxBytes, onChunk: onChunk),
      );
    } on IOException catch (error) {
      throw DartbrewException(1, 'dartbrew-link transfer failed: $error');
    } on TimeoutException {
      throw const DartbrewException(
        1,
        'dartbrew-link timed out. Check the console before retrying.',
      );
    }
  }

  @override
  Future<void> waitForReturn(InternetAddress device, String runId) async {
    final elapsed = Stopwatch()..start();
    while (elapsed.elapsed < returnTimeout) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final left = returnTimeout - elapsed.elapsed;
      if (left <= Duration.zero) break;
      final attemptBudget = left < const Duration(seconds: 3)
          ? left
          : const Duration(seconds: 3);
      try {
        final last = await _session(
          device,
          (ftp, remaining) => ftp.lastReceipt(timeout: remaining()),
          timeout: attemptBudget,
        );
        if (last == runId) return;
        if (last == 'interrupted:$runId') {
          throw const DartbrewException(
            1,
            'The application exited before cleanup. dartbrew-link is ready.',
          );
        }
      } on SocketException {
        continue;
      } on TimeoutException {
        continue;
      } on IOException catch (error) {
        throw DartbrewException(
          1,
          'Could not confirm the return to dartbrew-link: $error',
        );
      }
    }
    throw const DartbrewException(
      1,
      'Could not confirm the return to dartbrew-link.',
    );
  }
}

final class _BytesSink implements Sink<List<int>> {
  final BytesBuilder _target;

  _BytesSink(this._target);

  @override
  void add(List<int> data) => _target.add(data);

  @override
  void close() {}
}

final class _DigestCollector implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;

  @override
  void add(Digest data) {
    _digest = data;
  }

  @override
  void close() {}
}

final class _BoundedLineReader {
  final StreamSubscription<Uint8List> _subscription;
  final List<int> _buffer = [];
  final ListQueue<String> _ready = ListQueue<String>();
  Completer<bool>? _waiting;
  Object? _error;
  bool _done = false;
  bool _sawCarriageReturn = false;

  _BoundedLineReader(Socket socket)
    : _subscription = socket.listen(
        (_) {},
        onError: (_) {},
        onDone: () {},
        cancelOnError: true,
      ) {
    _subscription
      ..onData(_onData)
      ..onError(_onError)
      ..onDone(_onDone);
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

  void _onData(Uint8List chunk) {
    if (_done) return;
    for (final byte in chunk) {
      if (byte == 0x0a) {
        if (_sawCarriageReturn && _buffer.isNotEmpty) {
          _buffer.removeLast();
        }
        _sawCarriageReturn = false;
        if (_ready.length >= dartbrewLinkMaxQueuedLines) {
          _fail(
            const DartbrewException(
              1,
              'Too many queued response lines from dartbrew-link.',
            ),
          );
          unawaited(_subscription.cancel());
          return;
        }
        try {
          _ready.addLast(utf8.decode(_buffer));
        } on FormatException {
          _fail(
            const DartbrewException(1, 'Invalid UTF-8 from dartbrew-link.'),
          );
          unawaited(_subscription.cancel());
          return;
        }
        _buffer.clear();
      } else if (byte == 0) {
        _fail(
          const DartbrewException(1, 'Invalid NUL byte from dartbrew-link.'),
        );
        unawaited(_subscription.cancel());
        return;
      } else {
        if (_buffer.length >= dartbrewLinkMaxLineBytes) {
          _fail(
            const DartbrewException(
              1,
              'Response line from dartbrew-link exceeded maximum length.',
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

  void _onError(Object error) {
    _fail(error);
  }

  void _onDone() {
    _done = true;
    _wake(false);
  }

  Future<String?> nextLine(Duration timeout) async {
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
    final hasLine = await completer.future.timeout(timeout);
    if (_error != null) throw _error!;
    if (!hasLine) return null;
    final line = _ready.removeFirst();
    if (_ready.isEmpty && !_done && _subscription.isPaused) {
      _subscription.resume();
    }
    return line;
  }

  Future<void> cancel() => _subscription.cancel();
}

final class _FtpReply {
  final int code;
  final String body;
  final String raw;

  const _FtpReply(this.code, this.body, this.raw);
}

final class _Ftp {
  static const _uploadChunkBytes = 65536;

  final Socket socket;
  final Hmac hmac;
  final int serverPort;
  late final _BoundedLineReader lines = _BoundedLineReader(socket);
  late final String nonce;

  _Ftp(this.socket, List<int> key, {required this.serverPort})
    : hmac = Hmac(sha256, key);

  Future<void> dispose() => lines.cancel();

  String sign(String message, {String? withNonce}) =>
      hmac.convert(utf8.encode('${withNonce ?? nonce} $message')).toString();

  Future<_FtpReply> _send(
    String? request, {
    Duration timeout = dartbrewLinkCommandTimeout,
  }) async {
    if (request != null) {
      socket.write('$request\r\n');
      await socket.flush().timeout(timeout);
    }
    final line = await lines.nextLine(timeout);
    if (line == null) {
      throw const SocketException('dartbrew-link disconnected');
    }
    if (line.length < 4 || line.codeUnitAt(3) != 0x20) {
      throw DartbrewException(1, 'dartbrew-link: ${_sanitizeReply(line)}');
    }
    final code = int.tryParse(line.substring(0, 3));
    if (code == null) {
      throw DartbrewException(1, 'dartbrew-link: ${_sanitizeReply(line)}');
    }
    return _FtpReply(code, line.substring(4), line);
  }

  Future<String> command(
    String? request,
    int expected, {
    Duration timeout = dartbrewLinkCommandTimeout,
  }) async {
    final reply = await _send(request, timeout: timeout);
    if (reply.code != expected) {
      if (reply.code == 426) {
        throw const SocketException('Transfer interrupted');
      }
      throw DartbrewException(1, 'dartbrew-link: ${_sanitizeReply(reply.raw)}');
    }
    return reply.body;
  }

  Future<void> login({required Duration Function() remaining}) async {
    await command(null, 220, timeout: remaining());
    final clientNonce = _randomNonce();
    final reply = await command(
      'USER auto $clientNonce',
      331,
      timeout: remaining(),
    );
    final parts = reply.split(' ');
    if (parts.length != 2 ||
        !_noncePattern.hasMatch(parts[0]) ||
        !_tagPattern.hasMatch(parts[1])) {
      throw const DartbrewException(1, 'Pairing unavailable on dartbrew-link.');
    }
    final serverNonce = parts[0];
    final serverTag = parts[1];
    final expected = sign('$serverNonce SERVER', withNonce: clientNonce);
    if (!_equalConstantTime(serverTag, expected)) {
      throw const DartbrewException(
        1,
        'Server authentication failed on dartbrew-link.',
      );
    }
    nonce = serverNonce;
    await command('PASS ${sign("LOGIN")}', 230, timeout: remaining());
  }

  Future<String> lastReceipt({
    Duration timeout = dartbrewLinkCommandTimeout,
  }) async {
    final reply = await command('SITE LAST', 200, timeout: timeout);
    final parts = reply.split(' ');
    final String tag;
    final String receipt;
    if (parts.length == 1) {
      tag = parts[0];
      receipt = '';
    } else if (parts.length == 2) {
      tag = parts[0];
      receipt = parts[1];
    } else {
      throw const DartbrewException(1, 'Invalid SITE LAST response.');
    }
    if (!_tagPattern.hasMatch(tag) ||
        !_equalConstantTime(tag, sign('LAST $receipt'))) {
      throw const DartbrewException(
        1,
        'Unauthenticated SITE LAST response from dartbrew-link.',
      );
    }
    return receipt;
  }

  Future<Socket> _openPassiveDataSocket() async {
    final response = await command('PASV', 227);
    final match = _passivePortPattern.firstMatch(response);
    if (match == null) {
      throw const DartbrewException(1, 'Invalid passive address.');
    }
    final p1 = int.parse(match[1]!);
    final p2 = int.parse(match[2]!);
    if (p1 > 255 || p2 > 255) {
      throw const DartbrewException(1, 'Invalid passive port octets.');
    }
    final dataPort = p1 * 256 + p2;
    if (dataPort < serverPort + 1 ||
        dataPort > serverPort + dartbrewLinkPassivePortCount) {
      throw const DartbrewException(1, 'Unexpected passive port.');
    }
    final data = await Socket.connect(
      socket.remoteAddress,
      dataPort,
      timeout: const Duration(seconds: 5),
    );
    data.done.ignore();
    return data;
  }

  Future<Uint8List> readRuntimeLog({
    required int maxBytes,
    void Function(List<int> chunk)? onChunk,
  }) async {
    final data = await _openPassiveDataSocket();
    final builder = BytesBuilder(copy: false);
    try {
      final reply = await _send('RETR /ctr-runtime.log');
      if (reply.code == 550) {
        throw const DartbrewException(
          1,
          'Runtime log not found on dartbrew-link (/ctr-runtime.log).',
        );
      }
      if (reply.code != 150) {
        throw DartbrewException(
          1,
          'dartbrew-link: ${_sanitizeReply(reply.raw)}',
        );
      }
      var received = 0;
      await for (final chunk in data.timeout(dartbrewLinkCommandTimeout)) {
        received += chunk.length;
        if (received > maxBytes) {
          throw DartbrewException(
            1,
            'Runtime log exceeded maximum size of $maxBytes bytes.',
          );
        }
        onChunk?.call(chunk);
        builder.add(chunk);
      }
      await data.close().timeout(dartbrewLinkCommandTimeout);
      await command(null, 226);
      return builder.takeBytes();
    } finally {
      data.destroy();
    }
  }

  Future<bool> upload(
    RandomAccessFile handle,
    String digest,
    int size,
    void Function(int, int)? progress, {
    String kind = '3dsx',
  }) async {
    if (kind != '3dsx' && kind != 'dill') {
      throw ArgumentError.value(kind, 'kind', 'Expected 3dsx or dill');
    }
    final suffix = kind == '3dsx' ? '' : ' $kind';
    final partName = kind == '3dsx' ? '$digest.part' : '$digest.$kind.part';
    var compressed = true;
    var reply = await _send('SITE PUTZ $digest $size$suffix');
    if (reply.code == 502) {
      compressed = false;
      reply = await _send('SITE PUT $digest $size$suffix');
    }
    if (kind == 'dill' &&
        !compressed &&
        (reply.code == 501 || reply.code == 502)) {
      throw const DartbrewException(
        1,
        'The console is running an older dartbrew-link that does not support '
        'split JIT (.dill) staging. Update '
        '/3ds/dartbrew-link/dartbrew-link.3dsx on the SD card and retry.',
      );
    }
    if (reply.code != 200) {
      throw DartbrewException(1, 'dartbrew-link: ${_sanitizeReply(reply.raw)}');
    }
    final state = reply.body;
    if (state == 'ready') {
      return false;
    }
    final start = int.tryParse(state);
    if (start == null || start < 0 || start > size) {
      throw const DartbrewException(1, 'Invalid resume offset.');
    }
    if (compressed && start != 0) {
      throw const DartbrewException(1, 'Invalid compressed resume offset.');
    }
    if (start < size) {
      final data = await _openPassiveDataSocket();
      try {
        if (!compressed) {
          await command('REST $start', 350);
        }
        await command('STOR $partName', 150);
        await handle.setPosition(start);
        var sent = start;
        if (compressed) {
          final pending = BytesBuilder(copy: false);
          final converter = ZLibCodec(
            level: 1,
          ).encoder.startChunkedConversion(_BytesSink(pending));
          Future<void> flushPending({bool force = false}) async {
            if (pending.isEmpty ||
                (!force && pending.length < _uploadChunkBytes)) {
              return;
            }
            data.add(pending.takeBytes());
            await data.flush().timeout(dartbrewLinkCommandTimeout);
            progress?.call(force ? size : sent, size);
          }

          while (true) {
            final chunk = await handle.read(_uploadChunkBytes);
            if (chunk.isEmpty) break;
            converter.add(chunk);
            sent += chunk.length;
            await flushPending();
          }
          converter.close();
          await flushPending(force: true);
        } else {
          while (true) {
            final chunk = await handle.read(_uploadChunkBytes);
            if (chunk.isEmpty) break;
            data.add(chunk);
            await data.flush().timeout(dartbrewLinkCommandTimeout);
            sent += chunk.length;
            progress?.call(sent, size);
          }
        }
        await data.close().timeout(dartbrewLinkCommandTimeout);
        await command(null, 226);
      } finally {
        data.destroy();
      }
    }
    await command('SITE COMMIT', 200);
    return true;
  }

  Future<void> launch(String digest, List<String> args) async {
    for (final arg in args) {
      if (arg.contains('\x00')) {
        throw const DartbrewException(
          1,
          'Launch arguments must not contain NUL bytes.',
        );
      }
    }
    final bytes = utf8.encode(
      [...args, dartbrewLinkHostPeerArg, ''].join('\x00'),
    );
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    final payload = '$digest $hex';
    await command('SITE RUN ${sign("RUN $payload")} $payload', 200);
  }
}

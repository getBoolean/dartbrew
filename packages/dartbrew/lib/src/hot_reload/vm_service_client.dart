import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:vm_service/vm_service.dart';

import '../device/tls_session.dart';
import '../errors.dart';
import 'debug_log_formatter.dart';
import 'vm_service_uri.dart';

/// Connects a WebSocket to the VM Service endpoint at [uri].
typedef WebSocketConnector = Future<WebSocket> Function(Uri uri);

/// Result of calling `_reloadKernel` on the target isolate.
sealed class HotReloadOutcome {
  const HotReloadOutcome();
}

/// The isolate accepted the reloaded kernel.
final class HotReloadSucceeded extends HotReloadOutcome {
  const HotReloadSucceeded();
}

/// The VM rejected the kernel reload (for example, an incompatible change).
final class HotReloadRejected extends HotReloadOutcome {
  final String message;

  const HotReloadRejected(this.message);
}

/// The reload could not complete due to an RPC, timeout, or transport error.
final class HotReloadFailed extends HotReloadOutcome {
  final String message;

  const HotReloadFailed(this.message);
}

/// Parses a loopback-only plaintext DDS endpoint URI (`http`/`ws` on
/// `127.0.0.1`, `::1`, or `localhost` with an explicit port and auth token).
VmServiceUri? tryParseLoopbackDdsUri(String raw) {
  final parsed = VmServiceUri.tryParse(raw);
  if (parsed == null || parsed.isSecure) return null;
  final rawHost = parsed.httpUri.host;
  final host = rawHost.startsWith('[') && rawHost.endsWith(']')
      ? rawHost.substring(1, rawHost.length - 1)
      : rawHost;
  if (host == 'localhost') return parsed;
  final address = InternetAddress.tryParse(host);
  if (address == null) return null;
  if (address == InternetAddress.loopbackIPv4 ||
      address == InternetAddress.loopbackIPv6) {
    return parsed;
  }
  return null;
}

final class _LoopbackDdsRedirect implements Exception {
  final VmServiceUri ddsUri;

  const _LoopbackDdsRedirect(this.ddsUri);
}

/// VM Service client tailored for dartbrew hot reload, hot restart, DevFS
/// uploads, and structured log streaming.
///
/// Subscribes only to `Logging`, `Isolate`, and `Extension` streams so program
/// stdout/stderr continue flowing exclusively through the launcher transport.
/// Every error message emitted or thrown redacts the endpoint auth token.
final class CtrVmServiceClient {
  static const defaultTimeout = Duration(seconds: 15);
  static const maxDevFsResponseBytes = 64 * 1024;

  static const _devFsNameHeader = 'dev_fs_name';
  static const _devFsPathBase64Header = 'dev_fs_path_b64';
  static const _maxMessageLength = 4096;
  static const _pingInterval = Duration(seconds: 15);
  static const _reassembleExtensions = [
    'ext.dartbrew.reassemble',
    'ext.flutter.reassemble',
  ];

  final VmServiceUri _uri;
  final VmServiceUri? _wsUri;
  final bool _isViaDds;
  final Duration _timeout;
  final HttpClient _httpClient;
  final HttpClient? _wsHttpClient;
  final VmService _service;
  final StreamController<Object?> _incoming;
  final Completer<void> _streamClosed;
  final _logs = StreamController<DebugLogEntry>.broadcast();
  final _done = StreamController<void>.broadcast();
  final _doneCompleter = Completer<void>();

  VmServiceUri? _ddsHandoffUri;
  StreamSubscription<Object?>? _socketSubscription;
  StreamSubscription<Event>? _loggingSubscription;
  Future<void>? _disposeFuture;
  var _disposed = false;
  var _doneClosed = false;

  CtrVmServiceClient._({
    required VmServiceUri uri,
    required VmServiceUri? wsUri,
    required bool isViaDds,
    required Duration timeout,
    required HttpClient httpClient,
    required HttpClient? wsHttpClient,
    required VmService service,
    required StreamController<Object?> incoming,
    required Completer<void> streamClosed,
    VmServiceUri? ddsHandoffUri,
  }) : _uri = uri,
       _wsUri = wsUri,
       _isViaDds = isViaDds,
       _timeout = timeout,
       _httpClient = httpClient,
       _wsHttpClient = wsHttpClient,
       _service = service,
       _incoming = incoming,
       _streamClosed = streamClosed,
       _ddsHandoffUri = ddsHandoffUri;

  /// Connects to [uri], subscribes to `Logging`, `Isolate`, and `Extension`
  /// streams, and returns a live client.
  ///
  /// Follows at most one validated loopback plaintext DDS `302` redirect for
  /// WebSocket RPCs while keeping DevFS uploads on [uri].
  ///
  /// Throws a [DartbrewException] with auth tokens redacted if connection or
  /// stream subscription fails.
  static Future<CtrVmServiceClient> connect(
    VmServiceUri uri, {
    Duration timeout = defaultTimeout,
    HttpClient Function()? httpClientFactory,
    WebSocketConnector? connectWebSocket,
  }) async {
    final httpClient =
        (httpClientFactory ??
              () => uri.isSecure
                  ? createPinnedHttpClient(
                      fingerprintSha256: uri.tlsFingerprint!,
                      connectionTimeout: timeout,
                    )
                  : HttpClient())()
          ..connectionTimeout = timeout
          ..autoUncompress = false;
    HttpClient? wsHttpClient;
    VmServiceUri? wsUri;
    var isViaDds = false;
    VmServiceUri? pendingDdsHandoffUri;
    CtrVmServiceClient? clientRef;
    WebSocket? socket;
    VmService? service;
    StreamSubscription<Object?>? socketSubscription;
    final incoming = StreamController<Object?>();
    final streamClosed = Completer<void>();

    void completeClosed() {
      if (!streamClosed.isCompleted) streamClosed.complete();
    }

    Future<WebSocket> openWebSocket(Uri target) async {
      if (connectWebSocket != null) {
        return connectWebSocket(target);
      }
      try {
        return await connectNoRedirectWebSocket(
          httpClient,
          uri.webSocketUri.replace(scheme: uri.isSecure ? 'https' : 'http'),
          timeout: timeout,
          redactedTarget: uri.redacted,
          allowLoopbackDdsRedirect: true,
        );
      } on _LoopbackDdsRedirect catch (redirect) {
        final ddsUri = redirect.ddsUri;
        wsUri = ddsUri;
        isViaDds = true;
        final ddsHttpClient = HttpClient()
          ..connectionTimeout = timeout
          ..autoUncompress = false;
        wsHttpClient = ddsHttpClient;
        return connectNoRedirectWebSocket(
          ddsHttpClient,
          ddsUri.webSocketUri.replace(scheme: 'http'),
          timeout: timeout,
          redactedTarget: ddsUri.redacted,
          allowLoopbackDdsRedirect: false,
        );
      }
    }

    try {
      final connectFuture = openWebSocket(uri.webSocketUri);
      socket = await connectFuture.timeout(
        timeout,
        onTimeout: () {
          unawaited(
            connectFuture.then(
              (lateSocket) => lateSocket.close().catchError((Object _) {}),
              onError: (Object _) {},
            ),
          );
          throw TimeoutException('WebSocket connection timed out', timeout);
        },
      );
      socket.pingInterval = _pingInterval;
      final activeSocket = socket;
      socketSubscription = activeSocket.listen(
        (Object? data) {
          if (data is String &&
              data.contains('DartDevelopmentServiceConnected')) {
            final handoff = _extractDdsHandoffUri(data);
            if (handoff != null) {
              pendingDdsHandoffUri = handoff;
              if (clientRef != null) {
                clientRef._ddsHandoffUri = handoff;
              }
            }
          }
          if (!incoming.isClosed) incoming.add(data);
        },
        onDone: completeClosed,
        onError: (Object _) => completeClosed(),
        cancelOnError: true,
      );
      service = VmService(
        incoming.stream,
        (String message) {
          try {
            activeSocket.add(message);
          } on Object {
            completeClosed();
          }
        },
        disposeHandler: () async {
          try {
            await activeSocket.close();
          } on Object {
            // Socket may already be disconnected.
          }
          completeClosed();
        },
        streamClosed: streamClosed.future,
        wsUri: wsUri?.redacted ?? uri.redacted,
      );

      final client = CtrVmServiceClient._(
        uri: uri,
        wsUri: wsUri,
        isViaDds: isViaDds,
        timeout: timeout,
        httpClient: httpClient,
        wsHttpClient: wsHttpClient,
        service: service,
        incoming: incoming,
        streamClosed: streamClosed,
        ddsHandoffUri: pendingDdsHandoffUri,
      );
      clientRef = client;
      client._socketSubscription = socketSubscription;
      client._loggingSubscription = service.onLoggingEvent.listen(
        client._onLoggingEvent,
        onError: (Object _) {},
      );
      unawaited(
        service.onDone.then(
          (_) => client._finishDone(),
          onError: (Object _) => client._finishDone(),
        ),
      );

      await Future.wait([
        service.streamListen(EventStreams.kLogging).timeout(timeout),
        service.streamListen(EventStreams.kIsolate).timeout(timeout),
        service.streamListen(EventStreams.kExtension).timeout(timeout),
      ]);
      return client;
    } on Object catch (error) {
      await socketSubscription?.cancel();
      completeClosed();
      if (service != null) {
        try {
          await service.dispose();
        } on Object {
          // Best-effort cleanup on failed connect.
        }
      } else if (socket != null) {
        try {
          await socket.close();
        } on Object {
          // Best-effort cleanup on failed connect.
        }
      }
      if (incoming.hasListener && !incoming.isClosed) {
        await incoming.close();
      } else if (!incoming.isClosed) {
        unawaited(incoming.close());
      }
      wsHttpClient?.close(force: true);
      httpClient.close(force: true);
      throw DartbrewException(
        1,
        'Failed to connect to VM Service at ${uri.redacted}: '
        '${_redactErrorWith(error, uri, wsUri, clientRef?._ddsHandoffUri ?? pendingDdsHandoffUri)}',
      );
    }
  }

  /// Whether this client's WebSocket connection is closed or disposed.
  bool get isClosed => _doneClosed || _disposed || _streamClosed.isCompleted;

  /// Whether WebSocket RPCs are routed through a loopback DDS intermediary.
  bool get isViaDds => _isViaDds;

  /// Validated loopback DDS URI reported by `DartDevelopmentServiceConnected`,
  /// or `null` if none was received.
  VmServiceUri? get ddsHandoffUri => _ddsHandoffUri;

  /// Structured logs emitted by the target VM's `Logging` stream.
  Stream<DebugLogEntry> get logs => _logs.stream;

  /// Emits when the VM Service connection closes.
  Stream<void> get onDone => _done.stream;

  /// Completes once the VM Service connection closes (safe to await late).
  Future<void> get done => _doneCompleter.future;

  /// Returns the ID of the CTR root isolate (`application`), falling back to
  /// `main` and then the first runnable isolate, or `null` if no isolates are
  /// present.
  Future<String?> findMainIsolateId() async {
    try {
      final vm = await _service.getVM().timeout(_timeout);
      final isolates = vm.isolates ?? const <IsolateRef>[];
      for (final isolate in isolates) {
        if (isolate.name == 'application' && isolate.id != null) {
          return isolate.id;
        }
      }
      for (final isolate in isolates) {
        if (isolate.name == 'main' && isolate.id != null) {
          return isolate.id;
        }
      }
      for (final isolate in isolates) {
        if (isolate.id != null) {
          return isolate.id;
        }
      }
      return null;
    } on Object catch (error) {
      throw DartbrewException(
        1,
        'Failed to query VM isolates at ${_uri.redacted}: '
        '${_redactError(error)}',
      );
    }
  }

  /// Creates a DevFS named [name] and returns its base [Uri].
  Future<Uri> createDevFs(String name) async {
    try {
      final response = await _service
          .callMethod('_createDevFS', args: {'fsName': name})
          .timeout(_timeout);
      final rawUri = response.json?['uri'];
      if (rawUri is! String || rawUri.isEmpty) {
        throw DartbrewException(
          1,
          'VM Service returned no URI for DevFS "$name" at ${_uri.redacted}.',
        );
      }
      return Uri.parse(rawUri);
    } on DartbrewException {
      rethrow;
    } on Object catch (error) {
      throw DartbrewException(
        1,
        'Failed to create DevFS "$name" at ${_uri.redacted}: '
        '${_redactError(error)}',
      );
    }
  }

  /// Uploads [bytes] to [relativePath] inside DevFS [fsName] using the gzip
  /// HTTP PUT contract expected by the Dart VM Service.
  Future<void> putDevFsFile(
    String fsName,
    String relativePath,
    List<int> bytes,
  ) async {
    HttpClientRequest? request;
    final deadline = Stopwatch()..start();
    Duration remaining() {
      final left = _timeout - deadline.elapsed;
      return left > Duration.zero ? left : Duration.zero;
    }

    try {
      final opened = await _httpClient
          .putUrl(_uri.httpUri)
          .timeout(remaining());
      request = opened;
      opened.followRedirects = false;
      opened.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      opened.headers.set(_devFsNameHeader, fsName);
      opened.headers.set(
        _devFsPathBase64Header,
        base64.encode(utf8.encode(relativePath)),
      );
      opened.headers.contentType = ContentType.binary;
      opened.add(gzip.encode(bytes));

      final response = await opened.close().timeout(
        remaining(),
        onTimeout: () {
          opened.abort();
          throw TimeoutException('DevFS upload timed out', _timeout);
        },
      );
      final body = await _readBoundedResponse(response, remaining);
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.created) {
        throw DartbrewException(
          1,
          'DevFS upload failed (HTTP ${response.statusCode}) at '
          '${_uri.redacted}: ${_truncate(_redactText(body))}',
        );
      }
      _checkDevFsResponseJson(body);
    } on DartbrewException {
      rethrow;
    } on Object catch (error) {
      if (error is TimeoutException) {
        request?.abort();
      }
      throw DartbrewException(
        1,
        'DevFS upload failed for "$relativePath" at ${_uri.redacted}: '
        '${_redactError(error)}',
      );
    }
  }

  /// Best-effort deletion of DevFS [name].
  Future<void> deleteDevFs(String name) async {
    try {
      await _service
          .callMethod('_deleteDevFS', args: {'fsName': name})
          .timeout(_timeout);
    } on Object {
      // Best-effort cleanup; the target VM may have already exited.
    }
  }

  /// Reloads [isolateId] from [kernelPath] using `_reloadKernel`.
  ///
  /// When the reload succeeds, invokes `ext.dartbrew.reassemble` and/or
  /// `ext.flutter.reassemble` only if registered on the isolate.
  Future<HotReloadOutcome> reloadKernel(
    String isolateId,
    String kernelPath, {
    bool force = false,
  }) async {
    try {
      final response = await _service
          .callMethod(
            '_reloadKernel',
            isolateId: isolateId,
            args: {'kernelFilePath': kernelPath, if (force) 'force': true},
          )
          .timeout(_timeout);
      final json = response.json ?? const <String, Object?>{};
      final success = json['success'];
      if (success == true) {
        await _invokeReassembleExtensions(isolateId);
        return const HotReloadSucceeded();
      }
      if (success == false) {
        return HotReloadRejected(_extractReloadMessage(json));
      }
      return const HotReloadFailed(
        'VM Service returned an unexpected _reloadKernel response.',
      );
    } on Object catch (error) {
      return HotReloadFailed(_redactError(error));
    }
  }

  /// Requests a hot restart from [kernelPath] via `ext.dartbrew.restart`.
  Future<void> hotRestart(String kernelPath) async {
    try {
      await _service
          .callServiceExtension(
            'ext.dartbrew.restart',
            args: {'kernelPath': kernelPath},
          )
          .timeout(_timeout);
    } on Object catch (error) {
      throw DartbrewException(
        1,
        'Hot restart failed at ${_uri.redacted}: '
        '${_redactError(error)}',
      );
    }
  }

  /// Requests a graceful exit via `ext.dartbrew.exit`.
  Future<void> requestExit() async {
    try {
      await _service
          .callServiceExtension('ext.dartbrew.exit')
          .timeout(_timeout);
    } on Object catch (error) {
      throw DartbrewException(
        1,
        'Exit request failed at ${_uri.redacted}: '
        '${_redactError(error)}',
      );
    }
  }

  /// Closes subscriptions, WebSocket, and HTTP client idempotently.
  Future<void> dispose() => _disposeFuture ??= _close();

  Future<void> _close() async {
    _disposed = true;
    await _loggingSubscription?.cancel();
    _loggingSubscription = null;
    await _socketSubscription?.cancel();
    _socketSubscription = null;
    if (!_streamClosed.isCompleted) {
      _streamClosed.complete();
    }
    try {
      await _service.dispose();
    } on Object {
      // Connection may already be closed.
    }
    if (_incoming.hasListener && !_incoming.isClosed) {
      await _incoming.close();
    } else if (!_incoming.isClosed) {
      unawaited(_incoming.close());
    }
    _wsHttpClient?.close(force: true);
    _httpClient.close(force: true);
    _finishDone();
    await _logs.close();
  }

  void _finishDone() {
    if (_doneClosed) return;
    _doneClosed = true;
    if (!_doneCompleter.isCompleted) {
      _doneCompleter.complete();
    }
    if (!_done.isClosed) {
      _done.add(null);
      unawaited(_done.close());
    }
  }

  Future<void> _invokeReassembleExtensions(String isolateId) async {
    List<String> registered;
    try {
      final isolate = await _service.getIsolate(isolateId).timeout(_timeout);
      registered = isolate.extensionRPCs ?? const [];
    } on Object {
      return;
    }
    for (final extension in _reassembleExtensions) {
      if (!registered.contains(extension)) continue;
      try {
        await _service
            .callServiceExtension(extension, isolateId: isolateId)
            .timeout(_timeout);
      } on Object {
        // Reassemble failures are non-fatal after the kernel reload succeeds.
      }
    }
  }

  void _onLoggingEvent(Event event) {
    if (_disposed || _logs.isClosed) return;
    final record = event.logRecord;
    if (record == null) return;
    final time = record.time;
    final level = record.level;
    const maxEpochMillis = 8640000000000000;
    _logs.add(
      DebugLogEntry(
        loggerName: record.loggerName?.valueAsString ?? '',
        message: record.message?.valueAsString ?? '',
        level: level != null && level >= 0 ? level : 0,
        timestamp: time != null && time >= 0 && time <= maxEpochMillis
            ? DateTime.fromMillisecondsSinceEpoch(time)
            : null,
        error: _nullableInstanceText(record.error),
        stackTrace: _nullableInstanceText(record.stackTrace),
      ),
    );
  }

  static String? _nullableInstanceText(InstanceRef? reference) {
    if (reference == null || reference.kind == 'Null') return null;
    final value = reference.valueAsString;
    if (value == null || value.isEmpty) return null;
    return value;
  }

  Future<String> _readBoundedResponse(
    HttpClientResponse response,
    Duration Function() remaining,
  ) async {
    final bytes = <int>[];
    final iterator = StreamIterator<List<int>>(response);
    try {
      while (true) {
        final left = remaining();
        if (left <= Duration.zero) {
          throw TimeoutException('DevFS response timed out', _timeout);
        }
        final hasNext = await iterator.moveNext().timeout(left);
        if (!hasNext) break;
        final chunk = iterator.current;
        if (chunk.length > maxDevFsResponseBytes - bytes.length) {
          throw DartbrewException(
            1,
            'DevFS response exceeded maximum size ($maxDevFsResponseBytes '
            'bytes) at ${_uri.redacted}.',
          );
        }
        bytes.addAll(chunk);
      }
    } finally {
      await iterator.cancel();
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  void _checkDevFsResponseJson(String body) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException catch (error) {
      throw DartbrewException(
        1,
        'DevFS upload returned invalid JSON at ${_uri.redacted}: '
        '${_truncate(_redactText(error.message))}',
      );
    }
    if (decoded is Map<String, Object?> && decoded['error'] != null) {
      throw DartbrewException(
        1,
        'DevFS upload returned RPC error at ${_uri.redacted}: '
        '${_truncate(_redactText(jsonEncode(decoded['error'])))}',
      );
    }
  }

  String _extractReloadMessage(Map<String, Object?> json) {
    final topLevelNotices = _extractNoticesMessage(json['notices']);
    if (topLevelNotices != null) return topLevelNotices;
    final details = json['details'];
    if (details is Map<String, Object?>) {
      final nestedNotices = _extractNoticesMessage(details['notices']);
      if (nestedNotices != null) return nestedNotices;
      final message = details['message'];
      if (message is String && message.isNotEmpty) {
        return _truncate(_redactText(message));
      }
    }
    return 'Hot reload rejected by VM.';
  }

  String? _extractNoticesMessage(Object? notices) {
    if (notices is! List<Object?>) return null;
    final messages = <String>[
      for (final notice in notices)
        if (notice is Map<String, Object?> && notice['message'] is String)
          notice['message'] as String,
    ];
    if (messages.isEmpty) return null;
    return _truncate(_redactText(messages.join('; ')));
  }

  String _redactError(Object error) =>
      _redactErrorWith(error, _uri, _wsUri, _ddsHandoffUri);

  String _redactText(String text) =>
      _redactTextWith(text, _uri, _wsUri, _ddsHandoffUri);

  static String _redactErrorWith(
    Object error,
    VmServiceUri uri, [
    VmServiceUri? wsUri,
    VmServiceUri? ddsHandoffUri,
  ]) => _truncate(_redactTextWith(error.toString(), uri, wsUri, ddsHandoffUri));

  static String _redactTextWith(
    String text,
    VmServiceUri uri, [
    VmServiceUri? wsUri,
    VmServiceUri? ddsHandoffUri,
  ]) {
    var result = uri.redact(text);
    if (wsUri != null) result = wsUri.redact(result);
    if (ddsHandoffUri != null) result = ddsHandoffUri.redact(result);
    return result;
  }

  static VmServiceUri? _extractDdsHandoffUri(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, Object?>) return null;
    if (decoded['method'] != 'streamNotify') return null;
    final params = decoded['params'];
    if (params is! Map<String, Object?>) return null;
    if (params['streamId'] != 'Service') return null;
    final event = params['event'];
    if (event is! Map<String, Object?>) return null;
    if (event['kind'] != 'DartDevelopmentServiceConnected') return null;
    final uri = event['uri'];
    if (uri is! String) return null;
    return tryParseLoopbackDdsUri(uri);
  }

  static String _truncate(String text) => text.length <= _maxMessageLength
      ? text
      : '${text.substring(0, _maxMessageLength)}...';
}

/// Opens a manual RFC 6455 WebSocket upgrade over [httpClient] without
/// following HTTP redirects, returning both the [WebSocket] and underlying
/// raw [Socket] so callers can force-close immediately on shutdown.
///
/// When [allowLoopbackDdsRedirect] is `true`, a single validated loopback
/// plaintext DDS `302` response throws `_LoopbackDdsRedirect` so callers can
/// hop once to DDS.
Future<({WebSocket webSocket, Socket rawSocket})>
connectNoRedirectWebSocketWithRawSocket(
  HttpClient httpClient,
  Uri upgradeUri, {
  required Duration timeout,
  required String redactedTarget,
  bool allowLoopbackDdsRedirect = false,
}) async {
  const webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
  final random = Random.secure();
  final keyBytes = List<int>.generate(16, (_) => random.nextInt(256));
  final key = base64.encode(keyBytes);
  final expectedAccept = base64.encode(
    sha1.convert(utf8.encode('$key$webSocketGuid')).bytes,
  );

  final deadline = Stopwatch()..start();
  Duration remaining() {
    final left = timeout - deadline.elapsed;
    return left > Duration.zero ? left : Duration.zero;
  }

  ({bool valid, String? value}) singleHeader(HttpHeaders headers, String name) {
    final values = headers[name];
    if (values == null || values.isEmpty) return (valid: true, value: null);
    if (values.length != 1) return (valid: false, value: null);
    return (valid: true, value: values.single);
  }

  final request = await httpClient
      .openUrl('GET', upgradeUri)
      .timeout(remaining());
  var detached = false;
  try {
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    request.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
    request.headers.set(HttpHeaders.upgradeHeader, 'websocket');
    request.headers.set('sec-websocket-version', '13');
    request.headers.set('sec-websocket-key', key);

    final response = await request.close().timeout(
      remaining(),
      onTimeout: () {
        request.abort();
        throw TimeoutException('WebSocket handshake timed out', timeout);
      },
    );
    if (allowLoopbackDdsRedirect && response.statusCode == HttpStatus.found) {
      final location = singleHeader(
        response.headers,
        HttpHeaders.locationHeader,
      );
      final ddsUri = (location.valid && location.value != null)
          ? tryParseLoopbackDdsUri(location.value!.trim())
          : null;
      if (ddsUri != null) {
        request.abort();
        detached = true;
        throw _LoopbackDdsRedirect(ddsUri);
      }
    }
    if (response.statusCode != HttpStatus.switchingProtocols) {
      throw DartbrewException(
        1,
        'WebSocket upgrade rejected (HTTP ${response.statusCode}) at '
        '$redactedTarget.',
      );
    }
    final upgrade = singleHeader(response.headers, HttpHeaders.upgradeHeader);
    if (!upgrade.valid || upgrade.value?.trim().toLowerCase() != 'websocket') {
      throw DartbrewException(
        1,
        'WebSocket upgrade missing Upgrade: websocket header at '
        '$redactedTarget.',
      );
    }
    final connectionTokens =
        (response.headers[HttpHeaders.connectionHeader] ?? const <String>[])
            .expand((value) => value.split(','))
            .map((token) => token.trim().toLowerCase());
    if (!connectionTokens.contains('upgrade')) {
      throw DartbrewException(
        1,
        'WebSocket upgrade missing Connection: Upgrade header at '
        '$redactedTarget.',
      );
    }
    final acceptHeader = singleHeader(response.headers, 'sec-websocket-accept');
    final accept = acceptHeader.valid ? acceptHeader.value?.trim() : null;
    if (accept != expectedAccept) {
      throw DartbrewException(
        1,
        'WebSocket upgrade returned invalid Sec-WebSocket-Accept at '
        '$redactedTarget.',
      );
    }
    if (response.headers['sec-websocket-extensions'] != null) {
      throw DartbrewException(
        1,
        'WebSocket upgrade returned unsolicited Sec-WebSocket-Extensions at '
        '$redactedTarget.',
      );
    }
    if (response.headers['sec-websocket-protocol'] != null) {
      throw DartbrewException(
        1,
        'WebSocket upgrade returned unsolicited Sec-WebSocket-Protocol at '
        '$redactedTarget.',
      );
    }
    final detachFuture = response.detachSocket();
    final rawSocket = await detachFuture.timeout(
      remaining(),
      onTimeout: () {
        unawaited(
          detachFuture.then(
            (lateSocket) => lateSocket.destroy(),
            onError: (Object _) {},
          ),
        );
        throw TimeoutException('WebSocket socket detach timed out', timeout);
      },
    );
    detached = true;
    final webSocket = WebSocket.fromUpgradedSocket(
      rawSocket,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
    return (webSocket: webSocket, rawSocket: rawSocket);
  } on Object {
    if (!detached) {
      request.abort();
    }
    rethrow;
  }
}

/// Opens a manual RFC 6455 WebSocket upgrade over [httpClient] without
/// following HTTP redirects.
Future<WebSocket> connectNoRedirectWebSocket(
  HttpClient httpClient,
  Uri upgradeUri, {
  required Duration timeout,
  required String redactedTarget,
  bool allowLoopbackDdsRedirect = false,
}) async => (await connectNoRedirectWebSocketWithRawSocket(
  httpClient,
  upgradeUri,
  timeout: timeout,
  redactedTarget: redactedTarget,
  allowLoopbackDdsRedirect: allowLoopbackDdsRedirect,
)).webSocket;

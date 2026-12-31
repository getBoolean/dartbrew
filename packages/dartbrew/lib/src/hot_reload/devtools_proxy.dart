import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../device/tls_session.dart';
import 'vm_service_client.dart';
import 'vm_service_uri.dart';

const _defaultProxyTimeout = Duration(seconds: 15);
const _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const _forwardedRequestHeaders = [
  'dev_fs_name',
  'dev_fs_path_b64',
  HttpHeaders.contentTypeHeader,
  HttpHeaders.acceptHeader,
];
const _forwardedResponseHeaders = [
  HttpHeaders.contentTypeHeader,
  HttpHeaders.cacheControlHeader,
  HttpHeaders.varyHeader,
  'x-content-type-options',
  'access-control-allow-origin',
  'access-control-allow-headers',
  'access-control-allow-methods',
];

final class _WebSocketPair {
  final WebSocket client;
  final Socket clientRaw;
  final WebSocket upstream;
  final Socket upstreamRaw;
  var _closing = false;
  var _destroyed = false;

  _WebSocketPair({
    required this.client,
    required this.clientRaw,
    required this.upstream,
    required this.upstreamRaw,
  });

  static bool _isWireValidCloseCode(int code) =>
      (code >= WebSocketStatus.normalClosure &&
          code <= WebSocketStatus.unsupportedData) ||
      (code >= WebSocketStatus.invalidFramePayloadData &&
          code <= WebSocketStatus.internalServerError) ||
      (code >= 3000 && code <= 4999);

  Future<void> closeGracefully({required bool fromClient}) async {
    if (_closing) return;
    _closing = true;
    final source = fromClient ? client : upstream;
    final peer = fromClient ? upstream : client;
    final rawCode = source.closeCode;
    final wireCode = rawCode != null && _isWireValidCloseCode(rawCode)
        ? rawCode
        : null;
    final rawReason = wireCode != null ? source.closeReason : null;
    final wireReason = rawReason != null && utf8.encode(rawReason).length <= 123
        ? rawReason
        : null;
    try {
      await (wireCode != null ? peer.close(wireCode, wireReason) : peer.close())
          .timeout(const Duration(seconds: 2));
    } on Object {
      // Fall through to forced socket teardown.
    } finally {
      closeNow();
    }
  }

  void closeNow() {
    if (_destroyed) return;
    _destroyed = true;
    _closing = true;
    unawaited(
      client.close(WebSocketStatus.goingAway).catchError((Object _) {}),
    );
    unawaited(
      upstream.close(WebSocketStatus.goingAway).catchError((Object _) {}),
    );
    clientRaw.destroy();
    upstreamRaw.destroy();
  }
}

/// Loopback HTTP/WebSocket proxy that terminates stock `dart devtools` (and
/// DDS) plaintext connections on `127.0.0.1` and forwards them over
/// session-pinned TLS to an authenticated CTR VM Service.
final class DevToolsTlsProxy {
  final HttpServer _server;
  final HttpClient _httpClient;
  final VmServiceUri _upstream;
  final VmServiceUri _localUri;
  final Duration _timeout;
  final List<String> _prefixSegments;
  final Set<_WebSocketPair> _activePairs = {};
  final Set<Socket> _pendingSockets = {};
  Future<void>? _disposeFuture;
  var _disposed = false;

  DevToolsTlsProxy._({
    required HttpServer server,
    required HttpClient httpClient,
    required VmServiceUri upstream,
    required VmServiceUri localUri,
    required Duration timeout,
    required List<String> prefixSegments,
  }) : _server = server,
       _httpClient = httpClient,
       _upstream = upstream,
       _localUri = localUri,
       _timeout = timeout,
       _prefixSegments = prefixSegments {
    _server.listen(
      (request) => unawaited(_handleRequest(request)),
      onError: (Object _) {},
    );
  }

  /// Starts a loopback-only proxy targeting the session-pinned [upstream].
  ///
  /// Throws an [ArgumentError] if [upstream] is not an `https`/`wss` URI with
  /// a validated [VmServiceUri.tlsFingerprint].
  static Future<DevToolsTlsProxy> start({
    required VmServiceUri upstream,
    HttpClient Function()? httpClientFactory,
    Duration timeout = _defaultProxyTimeout,
  }) async {
    final pin = upstream.tlsFingerprint;
    if (!upstream.isSecure || pin == null) {
      throw ArgumentError.value(
        upstream,
        'upstream',
        'Expected a secure VM Service URI with a TLS fingerprint.',
      );
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    HttpClient? httpClient;
    try {
      httpClient =
          (httpClientFactory ??
                () => createPinnedHttpClient(
                  fingerprintSha256: pin,
                  connectionTimeout: timeout,
                ))()
            ..connectionTimeout = timeout
            ..autoUncompress = false;
      final localUri = VmServiceUri.parse(
        'http://127.0.0.1:${server.port}${upstream.httpUri.path}',
      );
      final prefixSegments = List<String>.unmodifiable([
        for (final segment in upstream.httpUri.pathSegments)
          if (segment.isNotEmpty) segment,
      ]);
      return DevToolsTlsProxy._(
        server: server,
        httpClient: httpClient,
        upstream: upstream,
        localUri: localUri,
        timeout: timeout,
        prefixSegments: prefixSegments,
      );
    } on Object {
      httpClient?.close(force: true);
      await server.close(force: true);
      rethrow;
    }
  }

  /// Loopback plaintext endpoint passed to stock `dart devtools` / DDS.
  VmServiceUri get localUri => _localUri;

  /// Explicit loopback display URI (`http://127.0.0.1:<port>/<token>/`).
  String get localDisplayHttpUri => _localUri.displayHttpUri;

  /// Closes the proxy server, immediately destroys all active WebSocket
  /// sockets, and shuts down the upstream TLS client. Idempotent.
  Future<void> dispose() => _disposeFuture ??= _close();

  Future<void> _close() async {
    _disposed = true;
    for (final pair in _activePairs.toList()) {
      pair.closeNow();
    }
    _activePairs.clear();
    for (final socket in _pendingSockets.toList()) {
      socket.destroy();
    }
    _pendingSockets.clear();
    _httpClient.close(force: true);
    await _server.close(force: true);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    try {
      if (_disposed) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await _safeCloseResponse(request.response);
        return;
      }
      if (!_isValidHostHeader(request.headers) ||
          !_isValidOriginHeader(request.headers) ||
          !_matchesAuthPrefix(request.uri)) {
        request.response.statusCode = HttpStatus.forbidden;
        request.response.write('Forbidden');
        await _safeCloseResponse(request.response);
        return;
      }
      final upgradeHeader = _singleHeader(
        request.headers,
        HttpHeaders.upgradeHeader,
      );
      if (!upgradeHeader.valid) {
        request.response.statusCode = HttpStatus.badRequest;
        request.response.write('Bad Request');
        await _safeCloseResponse(request.response);
        return;
      }
      if (_isWebSocketUpgrade(request, upgradeHeader.value)) {
        await _proxyWebSocket(request);
        return;
      }
      await _proxyHttp(request);
    } on Object {
      if (!_disposed) {
        try {
          request.response.statusCode = HttpStatus.internalServerError;
        } on Object {
          // Headers may already be committed.
        }
        await _safeCloseResponse(request.response);
      }
    }
  }

  static ({bool valid, String? value}) _singleHeader(
    HttpHeaders headers,
    String name,
  ) {
    final values = headers[name];
    if (values == null || values.isEmpty) return (valid: true, value: null);
    if (values.length != 1) return (valid: false, value: null);
    return (valid: true, value: values.single);
  }

  bool _isValidHostHeader(HttpHeaders headers) {
    final host = _singleHeader(headers, HttpHeaders.hostHeader);
    if (!host.valid || host.value == null) return false;
    final raw = host.value!.trim().toLowerCase();
    final port = _server.port;
    return raw == '127.0.0.1:$port' || raw == 'localhost:$port';
  }

  bool _isValidOriginHeader(HttpHeaders headers) {
    final origin = _singleHeader(headers, 'origin');
    if (!origin.valid) return false;
    if (origin.value == null) return true;
    final parsed = Uri.tryParse(origin.value!.trim());
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty ||
        parsed.userInfo.isNotEmpty ||
        parsed.path.isNotEmpty ||
        parsed.hasQuery ||
        parsed.hasFragment) {
      return false;
    }
    return _isLoopbackHost(parsed.host);
  }

  bool _matchesAuthPrefix(Uri uri) {
    final rawPath = uri.path;
    if (rawPath.contains('\\')) return false;
    final rawLower = rawPath.toLowerCase();
    if (rawLower.contains('%2f') || rawLower.contains('%5c')) return false;
    final rawSegments = rawPath.split('/');
    for (final segment in rawSegments) {
      final lower = segment.toLowerCase();
      if (lower == '.' ||
          lower == '..' ||
          lower == '%2e' ||
          lower == '%2e%2e' ||
          lower == '.%2e' ||
          lower == '%2e.') {
        return false;
      }
    }
    final segments = uri.pathSegments;
    if (segments.length < _prefixSegments.length) return false;
    for (var i = 0; i < _prefixSegments.length; i++) {
      if (!equalConstantTime(segments[i], _prefixSegments[i])) {
        return false;
      }
    }
    return true;
  }

  static bool _isWebSocketUpgrade(HttpRequest request, String? upgradeHeader) {
    if (request.method != 'GET') return false;
    final upgrade = upgradeHeader?.trim().toLowerCase();
    if (upgrade != 'websocket') return false;
    final connectionTokens =
        (request.headers[HttpHeaders.connectionHeader] ?? const <String>[])
            .expand((value) => value.split(','))
            .map((token) => token.trim().toLowerCase());
    return connectionTokens.contains('upgrade');
  }

  Uri _targetUri(Uri requestUri) => Uri(
    scheme: 'https',
    host: _stripBrackets(_upstream.httpUri.host),
    port: _upstream.port,
    path: requestUri.path,
    query: requestUri.hasQuery ? requestUri.query : null,
  );

  Future<void> _proxyWebSocket(HttpRequest request) async {
    final keyHeader = _singleHeader(request.headers, 'sec-websocket-key');
    final versionHeader = _singleHeader(
      request.headers,
      'sec-websocket-version',
    );
    final key = keyHeader.valid ? keyHeader.value?.trim() : null;
    final version = versionHeader.valid ? versionHeader.value?.trim() : null;
    if (key == null || key.isEmpty || version != '13') {
      request.response.statusCode = HttpStatus.badRequest;
      await _safeCloseResponse(request.response);
      return;
    }

    final upgradeUri = _targetUri(request.uri);
    ({WebSocket webSocket, Socket rawSocket})? upstream;
    Socket? clientRaw;
    WebSocket? clientWs;
    try {
      upstream = await connectNoRedirectWebSocketWithRawSocket(
        _httpClient,
        upgradeUri,
        timeout: _timeout,
        redactedTarget: _upstream.redacted,
      );
      if (_disposed) {
        upstream.rawSocket.destroy();
        return;
      }
      _pendingSockets.add(upstream.rawSocket);

      final accept = base64.encode(
        sha1.convert(utf8.encode('$key$_webSocketGuid')).bytes,
      );
      final response = request.response
        ..statusCode = HttpStatus.switchingProtocols
        ..headers.set(HttpHeaders.upgradeHeader, 'websocket')
        ..headers.set(HttpHeaders.connectionHeader, 'Upgrade')
        ..headers.set('sec-websocket-accept', accept)
        ..bufferOutput = false;
      clientRaw = await response.detachSocket(writeHeaders: true);
      if (_disposed) {
        clientRaw.destroy();
        upstream.rawSocket.destroy();
        return;
      }
      _pendingSockets.add(clientRaw);

      clientWs = WebSocket.fromUpgradedSocket(
        clientRaw,
        serverSide: true,
        compression: CompressionOptions.compressionOff,
      );
      final pair = _WebSocketPair(
        client: clientWs,
        clientRaw: clientRaw,
        upstream: upstream.webSocket,
        upstreamRaw: upstream.rawSocket,
      );
      _pendingSockets
        ..remove(clientRaw)
        ..remove(upstream.rawSocket);
      _activePairs.add(pair);

      void teardown() {
        _activePairs.remove(pair);
        pair.closeNow();
      }

      void gracefulClose({required bool fromClient}) {
        unawaited(
          pair
              .closeGracefully(fromClient: fromClient)
              .whenComplete(() => _activePairs.remove(pair)),
        );
      }

      clientWs.listen(
        (Object? data) {
          try {
            upstream!.webSocket.add(data);
          } on Object {
            teardown();
          }
        },
        onDone: () => gracefulClose(fromClient: true),
        onError: (Object _) => teardown(),
        cancelOnError: true,
      );
      upstream.webSocket.listen(
        (Object? data) {
          try {
            clientWs!.add(data);
          } on Object {
            teardown();
          }
        },
        onDone: () => gracefulClose(fromClient: false),
        onError: (Object _) => teardown(),
        cancelOnError: true,
      );
    } on Object catch (error) {
      if (clientRaw != null) {
        _pendingSockets.remove(clientRaw);
        clientRaw.destroy();
      }
      if (upstream != null) {
        _pendingSockets.remove(upstream.rawSocket);
        upstream.rawSocket.destroy();
      }
      if (clientRaw == null && !_disposed) {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.write(_upstream.redact('Bad Gateway: $error'));
        await _safeCloseResponse(request.response);
      }
    }
  }

  Future<void> _proxyHttp(HttpRequest request) async {
    HttpClientRequest? upstreamRequest;
    var completed = false;
    final targetUri = _targetUri(request.uri);
    final deadline = Stopwatch()..start();
    Duration remaining() {
      final left = _timeout - deadline.elapsed;
      return left > Duration.zero ? left : Duration.zero;
    }

    try {
      final opened = await _httpClient
          .openUrl(request.method, targetUri)
          .timeout(remaining());
      upstreamRequest = opened;
      opened.followRedirects = false;
      opened.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      for (final name in _forwardedRequestHeaders) {
        final values = request.headers[name];
        if (values == null) continue;
        for (final value in values) {
          opened.headers.add(name, value);
        }
      }
      if (request.contentLength >= 0) {
        opened.contentLength = request.contentLength;
      }
      await opened.addStream(request).timeout(remaining());

      final upstreamResponse = await opened.close().timeout(
        remaining(),
        onTimeout: () {
          opened.abort();
          throw TimeoutException('Upstream HTTP request timed out', _timeout);
        },
      );

      final locationHeader = _singleHeader(
        upstreamResponse.headers,
        HttpHeaders.locationHeader,
      );
      if (!locationHeader.valid) {
        request.response.statusCode = HttpStatus.badGateway;
        request.response.write('Invalid upstream redirect header.');
        await _safeCloseResponse(request.response);
        return;
      }
      final rawLocation = locationHeader.value;
      String? rewrittenLocation;
      if (rawLocation != null) {
        rewrittenLocation = _rewriteLocation(rawLocation, targetUri);
        if (rewrittenLocation == null) {
          request.response.statusCode = HttpStatus.badGateway;
          request.response.write('Blocked unsafe upstream redirect.');
          await _safeCloseResponse(request.response);
          return;
        }
      }

      final response = request.response;
      response.statusCode = upstreamResponse.statusCode;
      for (final name in _forwardedResponseHeaders) {
        final values = upstreamResponse.headers[name];
        if (values == null) continue;
        for (final value in values) {
          response.headers.add(name, value);
        }
      }
      if (rewrittenLocation != null) {
        response.headers.set(HttpHeaders.locationHeader, rewrittenLocation);
      }

      if (request.method != 'HEAD' &&
          upstreamResponse.statusCode != HttpStatus.noContent &&
          upstreamResponse.statusCode != HttpStatus.notModified) {
        await response.addStream(upstreamResponse).timeout(remaining());
      } else {
        await upstreamResponse.drain<void>().catchError((Object _) {});
      }
      completed = true;
      await _safeCloseResponse(response);
    } on Object catch (error) {
      if (!_disposed) {
        try {
          request.response.statusCode = HttpStatus.badGateway;
          request.response.write(_upstream.redact('Bad Gateway: $error'));
        } on Object {
          // Headers may already be committed.
        }
        await _safeCloseResponse(request.response);
      }
    } finally {
      if (!completed) {
        upstreamRequest?.abort();
      }
    }
  }

  String? _rewriteLocation(String rawLocation, Uri targetUri) {
    if (rawLocation.contains(r'\')) return null;
    final Uri resolved;
    try {
      resolved = targetUri.resolve(rawLocation);
    } on FormatException {
      return null;
    }
    if (resolved.userInfo.isNotEmpty) return null;
    final scheme = resolved.scheme.toLowerCase();
    if (scheme != 'http' &&
        scheme != 'https' &&
        scheme != 'ws' &&
        scheme != 'wss') {
      return null;
    }
    final upstreamHost = _stripBrackets(_upstream.httpUri.host).toLowerCase();
    final resolvedHost = _stripBrackets(resolved.host).toLowerCase();
    if (resolvedHost == upstreamHost && resolved.port == _upstream.port) {
      final rewrittenScheme = (scheme == 'ws' || scheme == 'wss')
          ? 'ws'
          : 'http';
      return resolved
          .replace(
            scheme: rewrittenScheme,
            host: '127.0.0.1',
            port: _server.port,
          )
          .toString();
    }
    if (_isLoopbackHost(resolvedHost)) {
      return resolved.toString();
    }
    return null;
  }

  static bool _isLoopbackHost(String host) {
    final normalized = _stripBrackets(host).toLowerCase();
    return normalized == '127.0.0.1' ||
        normalized == 'localhost' ||
        normalized == '::1';
  }

  static String _stripBrackets(String host) =>
      host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;

  static Future<void> _safeCloseResponse(HttpResponse response) async {
    try {
      await response.close();
    } on Object {
      // Client may have disconnected.
    }
  }
}

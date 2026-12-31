import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:dartbrew/src/hot_reload/devtools_proxy.dart';
import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:test/test.dart';

Future<({HttpStatus status, String body, String? location})> _rawHttpGet(
  int port,
  String path, {
  required String hostHeader,
  String? originHeader,
  List<(String, String)> extraHeaders = const [],
}) async {
  final socket = await Socket.connect(InternetAddress.loopbackIPv4, port);
  try {
    final request = StringBuffer()
      ..write('GET $path HTTP/1.0\r\n')
      ..write('Host: $hostHeader\r\n')
      ..write('Connection: close\r\n');
    if (originHeader != null) {
      request.write('Origin: $originHeader\r\n');
    }
    for (final (name, value) in extraHeaders) {
      request.write('$name: $value\r\n');
    }
    request.write('\r\n');
    socket.write(request.toString());
    await socket.flush();
    final raw = await utf8.decodeStream(socket);
    final split = raw.indexOf('\r\n\r\n');
    final head = split >= 0 ? raw.substring(0, split) : raw;
    final body = split >= 0 ? raw.substring(split + 4) : '';
    final lines = head.split('\r\n');
    final statusCode = int.parse(lines.first.split(' ')[1]);
    String? location;
    for (final line in lines.skip(1)) {
      if (line.toLowerCase().startsWith('location:')) {
        location = line.substring('location:'.length).trim();
      }
    }
    return (status: _toHttpStatus(statusCode), body: body, location: location);
  } finally {
    socket.destroy();
  }
}

enum HttpStatus { badRequest, ok, found, forbidden, badGateway, other }

HttpStatus _toHttpStatus(int code) => switch (code) {
  200 => HttpStatus.ok,
  302 => HttpStatus.found,
  400 => HttpStatus.badRequest,
  403 => HttpStatus.forbidden,
  502 => HttpStatus.badGateway,
  _ => HttpStatus.other,
};

void main() {
  const token = 'secretProxyToken42';

  test('rejects plaintext upstream URIs', () async {
    final plain = VmServiceUri.parse('http://127.0.0.1:8181/$token/');
    await expectLater(
      DevToolsTlsProxy.start(upstream: plain),
      throwsArgumentError,
    );
  });

  test('proxies HTTP and WebSocket over pinned TLS, enforces Host/Origin/token, '
      'rewrites same-origin redirects, blocks off-loopback redirects, redacts '
      'tokens, and tears down active WebSockets on dispose', () async {
    final session = TlsSession.generate();
    final wrongSession = TlsSession.generate();
    final activeServerWs = <WebSocket>{};
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      session.serverSecurityContext(),
    );
    addTearDown(() async {
      for (final ws in activeServerWs.toList()) {
        await ws.close();
      }
      await server.close(force: true);
    });

    server.listen((request) async {
      final path = request.uri.path;
      if (path == '/$token/ws') {
        final ws = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        activeServerWs.add(ws);
        ws.listen(
          (data) => ws.add('echo:$data'),
          onDone: () => activeServerWs.remove(ws),
          onError: (_) => activeServerWs.remove(ws),
        );
        return;
      }
      if (path == '/$token/redirect-same') {
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'https://127.0.0.1:${server.port}/$token/hello',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/redirect-evil') {
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'https://example.com/steal',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/ws-final') {
        final ws = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        ws.add('final-message-before-close');
        unawaited(ws.drain<void>());
        await ws.close(WebSocketStatus.normalClosure, 'bye');
        return;
      }
      if (path == '/$token/ws-final-no-code') {
        final ws = await WebSocketTransformer.upgrade(
          request,
          compression: CompressionOptions.compressionOff,
        );
        ws.add('final-no-code-message');
        unawaited(ws.drain<void>());
        await ws.close();
        return;
      }
      if (path == '/$token/ws-final-abrupt') {
        final key = request.headers.value('sec-websocket-key')!;
        final accept = base64.encode(
          sha1
              .convert(
                utf8.encode('${key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11'),
              )
              .bytes,
        );
        final raw = await request.response.detachSocket(writeHeaders: false);
        raw.write(
          'HTTP/1.1 101 Switching Protocols\r\n'
          'Upgrade: websocket\r\n'
          'Connection: Upgrade\r\n'
          'Sec-WebSocket-Accept: $accept\r\n'
          '\r\n',
        );
        final payload = utf8.encode('final-before-abrupt-drop');
        raw.add([0x81, payload.length, ...payload]);
        await raw.flush();
        raw.destroy();
        return;
      }
      if (path == '/$token/redirect-dup') {
        request.response.statusCode = 302;
        request.response.headers.noFolding(HttpHeaders.locationHeader);
        request.response.headers.add(
          HttpHeaders.locationHeader,
          'https://127.0.0.1:${server.port}/$token/hello',
        );
        request.response.headers.add(
          HttpHeaders.locationHeader,
          'https://127.0.0.1:${server.port}/$token/other',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/redirect-backslash') {
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          r'/\evil.example/steal',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/redirect-userinfo') {
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'https://evil.example@127.0.0.1:${server.port}/$token/hello',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/redirect-scheme') {
        request.response.statusCode = 302;
        request.response.headers.set(
          HttpHeaders.locationHeader,
          'javascript:alert(1)',
        );
        await request.response.close();
        return;
      }
      if (path == '/$token/hello') {
        request.response.write('hello-from-tls');
        await request.response.close();
        return;
      }
      request.response.statusCode = 404;
      request.response.write('not found');
      await request.response.close();
    });

    final upstream = VmServiceUri.parse(
      'https://127.0.0.1:${server.port}/$token/',
      tlsFingerprint: session.fingerprintSha256,
    );
    final proxy = await DevToolsTlsProxy.start(upstream: upstream);
    final proxyPort = proxy.localUri.port;
    expect(proxy.localUri.httpUri.host, '127.0.0.1');
    expect(proxy.localUri.isSecure, isFalse);

    // Valid Host, Origin, and token succeed.
    final ok = await _rawHttpGet(
      proxyPort,
      '/$token/hello',
      hostHeader: '127.0.0.1:$proxyPort',
      originHeader: 'http://localhost:9100',
    );
    expect(ok.status, HttpStatus.ok);
    expect(ok.body, 'hello-from-tls');

    // Bad Host rejected with 403.
    final badHost = await _rawHttpGet(
      proxyPort,
      '/$token/hello',
      hostHeader: 'evil.example:$proxyPort',
    );
    expect(badHost.status, HttpStatus.forbidden);

    // Bad Origin rejected with 403 (including userinfo/path variants).
    final badOrigin = await _rawHttpGet(
      proxyPort,
      '/$token/hello',
      hostHeader: '127.0.0.1:$proxyPort',
      originHeader: 'https://evil.example',
    );
    expect(badOrigin.status, HttpStatus.forbidden);

    final userinfoOrigin = await _rawHttpGet(
      proxyPort,
      '/$token/hello',
      hostHeader: '127.0.0.1:$proxyPort',
      originHeader: 'http://evil.com@127.0.0.1:9100/x',
    );
    expect(userinfoOrigin.status, HttpStatus.forbidden);

    // Duplicate Upgrade / Sec-WebSocket-Key / Sec-WebSocket-Version return 400
    // without crashing the proxy.
    final dupUpgrade = await _rawHttpGet(
      proxyPort,
      '/$token/ws',
      hostHeader: '127.0.0.1:$proxyPort',
      extraHeaders: const [
        ('Upgrade', 'websocket'),
        ('Upgrade', 'websocket'),
        ('Connection', 'Upgrade'),
        ('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ=='),
        ('Sec-WebSocket-Version', '13'),
      ],
    );
    expect(dupUpgrade.status, HttpStatus.badRequest);

    final dupKey = await _rawHttpGet(
      proxyPort,
      '/$token/ws',
      hostHeader: '127.0.0.1:$proxyPort',
      extraHeaders: const [
        ('Upgrade', 'websocket'),
        ('Connection', 'Upgrade'),
        ('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ=='),
        ('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ=='),
        ('Sec-WebSocket-Version', '13'),
      ],
    );
    expect(dupKey.status, HttpStatus.badRequest);

    final dupVersion = await _rawHttpGet(
      proxyPort,
      '/$token/ws',
      hostHeader: '127.0.0.1:$proxyPort',
      extraHeaders: const [
        ('Upgrade', 'websocket'),
        ('Connection', 'Upgrade'),
        ('Sec-WebSocket-Key', 'dGhlIHNhbXBsZSBub25jZQ=='),
        ('Sec-WebSocket-Version', '13'),
        ('Sec-WebSocket-Version', '13'),
      ],
    );
    expect(dupVersion.status, HttpStatus.badRequest);

    // Proxy stays healthy after duplicate headers.
    final stillAlive = await _rawHttpGet(
      proxyPort,
      '/$token/hello',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(stillAlive.status, HttpStatus.ok);

    // Duplicate / backslash / userinfo redirects blocked with 502.
    for (final badRedirect in [
      '/$token/redirect-dup',
      '/$token/redirect-backslash',
      '/$token/redirect-userinfo',
    ]) {
      final resp = await _rawHttpGet(
        proxyPort,
        badRedirect,
        hostHeader: '127.0.0.1:$proxyPort',
      );
      expect(resp.status, HttpStatus.badGateway, reason: badRedirect);
    }

    // Final WebSocket frame immediately before server close is delivered intact.
    final finalWs = await WebSocket.connect(
      'ws://127.0.0.1:$proxyPort/$token/ws-final',
      compression: CompressionOptions.compressionOff,
    );
    final finalMessages = await finalWs.toList().timeout(
      const Duration(seconds: 5),
    );
    expect(finalMessages, ['final-message-before-close']);

    // Default ws.close() (1005 noStatusReceived) flushes cleanly without 1001 abort.
    final finalNoCodeWs = await WebSocket.connect(
      'ws://127.0.0.1:$proxyPort/$token/ws-final-no-code',
      compression: CompressionOptions.compressionOff,
    );
    final finalNoCodeMessages = await finalNoCodeWs.toList().timeout(
      const Duration(seconds: 5),
    );
    expect(finalNoCodeMessages, ['final-no-code-message']);
    expect(finalNoCodeWs.closeCode, WebSocketStatus.noStatusReceived);

    // Abrupt upstream drop (1006 abnormalClosure) flushes cleanly without 1001 abort.
    final finalAbruptWs = await WebSocket.connect(
      'ws://127.0.0.1:$proxyPort/$token/ws-final-abrupt',
      compression: CompressionOptions.compressionOff,
    );
    final finalAbruptMessages = await finalAbruptWs.toList().timeout(
      const Duration(seconds: 5),
    );
    expect(finalAbruptMessages, ['final-before-abrupt-drop']);
    expect(finalAbruptWs.closeCode, WebSocketStatus.noStatusReceived);

    // Wrong token rejected with 403.
    final badToken = await _rawHttpGet(
      proxyPort,
      '/wrongToken/hello',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(badToken.status, HttpStatus.forbidden);

    // Path traversal rejected with 403.
    final traversal = await _rawHttpGet(
      proxyPort,
      '/$token/../other',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(traversal.status, HttpStatus.forbidden);

    // Same-upstream redirect rewritten to loopback proxy authority.
    final sameRedirect = await _rawHttpGet(
      proxyPort,
      '/$token/redirect-same',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(sameRedirect.status, HttpStatus.found);
    expect(sameRedirect.location, 'http://127.0.0.1:$proxyPort/$token/hello');

    // Off-loopback redirect and non-http(s)/ws(s) scheme blocked with 502.
    final evilRedirect = await _rawHttpGet(
      proxyPort,
      '/$token/redirect-evil',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(evilRedirect.status, HttpStatus.badGateway);

    final badScheme = await _rawHttpGet(
      proxyPort,
      '/$token/redirect-scheme',
      hostHeader: '127.0.0.1:$proxyPort',
    );
    expect(badScheme.status, HttpStatus.badGateway);

    // WebSocket proxying works bidirectionally and tears down immediately on dispose.
    final clientWs = await WebSocket.connect(
      proxy.localUri.webSocketUri.toString(),
      compression: CompressionOptions.compressionOff,
    );
    final firstMsg = Completer<Object?>();
    final clientDone = Completer<void>();
    clientWs.listen(
      (data) {
        if (!firstMsg.isCompleted) firstMsg.complete(data);
      },
      onDone: () {
        if (!clientDone.isCompleted) clientDone.complete();
      },
      onError: (_) {
        if (!clientDone.isCompleted) clientDone.complete();
      },
    );
    clientWs.add('ping');
    expect(
      await firstMsg.future.timeout(const Duration(seconds: 5)),
      'echo:ping',
    );

    await proxy.dispose();
    await clientDone.future.timeout(const Duration(seconds: 2));
    await proxy.dispose(); // idempotent

    // Wrong upstream fingerprint fails with 502 and redacts token.
    final wrongUpstream = VmServiceUri.parse(
      'https://127.0.0.1:${server.port}/$token/',
      tlsFingerprint: wrongSession.fingerprintSha256,
    );
    final wrongProxy = await DevToolsTlsProxy.start(upstream: wrongUpstream);
    addTearDown(wrongProxy.dispose);
    final wrongResp = await _rawHttpGet(
      wrongProxy.localUri.port,
      '/$token/hello',
      hostHeader: '127.0.0.1:${wrongProxy.localUri.port}',
    );
    expect(wrongResp.status, HttpStatus.badGateway);
    expect(wrongResp.body, isNot(contains(token)));
    expect(
      sha256.convert(utf8.encode(wrongResp.body)).toString(),
      hasLength(64),
    );
  });
}

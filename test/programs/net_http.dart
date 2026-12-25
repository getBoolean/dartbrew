import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'network_stack/lib/test_certificates.dart';

// The expired leaf certificate is valid 2010-01-01 .. 2020-01-01.
const _kWrongHostCertPem = '''
-----BEGIN CERTIFICATE-----
MIIBsDCCAVagAwIBAgICEAIwCgYIKoZIzj0EAwIwGzEZMBcGA1UEAwwQZGFydGJy
ZXcgVGVzdCBDQTAgFw0yMDAxMDEwMDAwMDBaGA8yMDk5MTIzMTIzNTk1OVowGDEW
MBQGA1UEAwwNd3JvbmcuZXhhbXBsZTBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IA
BGy47wi65EcgPagm0L7F1l4qiQpWbTXPhE8VxtLhDHYqlMhQES6Vf5Ddxuf1GG2O
77sMHuNJP9iY1QyKMHJnS/6jgYowgYcwCQYDVR0TBAIwADALBgNVHQ8EBAMCBaAw
EwYDVR0lBAwwCgYIKwYBBQUHAwEwGAYDVR0RBBEwD4INd3JvbmcuZXhhbXBsZTAd
BgNVHQ4EFgQU4NGWeTzcc2yyH10BAWJFUag6jP0wHwYDVR0jBBgwFoAULCw74qNs
N39e7nCSTdPHHffpp68wCgYIKoZIzj0EAwIDSAAwRQIgC2ykmSTIkUuSZbIgi70U
GaB1AXbKoWGk/YO/ecgUd4cCIQDrfJ8ZryB6fZNmObKr6/Ki24RqwuzxD1iQqjdo
yqIO9g==
-----END CERTIFICATE-----
''';

const _kWrongHostKeyPem = '''
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIN5lG+z8EIsUFyeAKY668Hub1bHU6iirfNsBlWbtw4NIoAoGCCqGSM49
AwEHoUQDQgAEbLjvCLrkRyA9qCbQvsXWXiqJClZtNc+ETxXG0uEMdiqUyFARLpV/
kN3G5/UYbY7vuwwe40k/2JjVDIowcmdL/g==
-----END EC PRIVATE KEY-----
''';

const _kExpiredCertPem = '''
-----BEGIN CERTIFICATE-----
MIIBrTCCAVKgAwIBAgICEAMwCgYIKoZIzj0EAwIwGzEZMBcGA1UEAwwQZGFydGJy
ZXcgVGVzdCBDQTAeFw0xMDAxMDEwMDAwMDBaFw0yMDAxMDEwMDAwMDBaMBQxEjAQ
BgNVBAMMCWxvY2FsaG9zdDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABB4993a6
9jYM/RS2VyHFV8GE72lLP0EBDAsvjhgasFIuymDJefmFCwHd810eJsFXVuTbI3oM
vYCN4DJyLzc8k3ajgYwwgYkwCQYDVR0TBAIwADALBgNVHQ8EBAMCBaAwEwYDVR0l
BAwwCgYIKwYBBQUHAwEwGgYDVR0RBBMwEYcEfwAAAYIJbG9jYWxob3N0MB0GA1Ud
DgQWBBQ3knb+/E3Lxw1CfYYUNWx0ZPky7zAfBgNVHSMEGDAWgBQsLDvio2w3f17u
cJJN08cd9+mnrzAKBggqhkjOPQQDAgNJADBGAiEA+5xqDhnOKc9KuwaGUyHBgVfd
7hKSdEn1SFpgFTWT3hACIQDBnl9qEpxO+UONcJbSyTBTiMtZPLUxWQM+RTvTwslL
8Q==
-----END CERTIFICATE-----
''';

const _kExpiredKeyPem = '''
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIONX71yBASqKWdB0X5YYCKp5C0oiMAxkZ6AToe4HXjOYoAoGCCqGSM49
AwEHoUQDQgAEHj33drr2Ngz9FLZXIcVXwYTvaUs/QQEMCy+OGBqwUi7KYMl5+YUL
Ad3zXR4mwVdW5Nsjegy9gI3gMnIvNzyTdg==
-----END EC PRIVATE KEY-----
''';

SecurityContext _serverContext(String certPem, String keyPem) {
  return SecurityContext()
    ..useCertificateChainBytes(utf8.encode(certPem))
    ..usePrivateKeyBytes(utf8.encode(keyPem));
}

SecurityContext _trustedClientContext() {
  return SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(kTestCaPem));
}

Future<String> _httpsGet(int port, SecurityContext context) async {
  final client = HttpClient(context: context);
  try {
    final request = await client.getUrl(Uri.parse('https://127.0.0.1:$port/'));
    final response = await request.close();
    return await response.transform(utf8.decoder).join();
  } finally {
    client.close(force: true);
  }
}

Future<bool> _expectHandshakeFailure(
  String certPem,
  String keyPem,
  SecurityContext clientContext,
) async {
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    _serverContext(certPem, keyPem),
  );
  final sub = server.listen((HttpRequest req) {
    req.response.write('should-not-trust');
    req.response.close();
  });
  try {
    await _httpsGet(server.port, clientContext);
    return false;
  } on HandshakeException {
    return true;
  } finally {
    await sub.cancel();
    await server.close(force: true);
  }
}

Future<void> _testHttpsAndTlsVerification() async {
  // 1. Valid HTTPS GET + gzip compression with custom trusted CA.
  final server = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    _serverContext(kValidCertPem, kValidKeyPem),
  );
  server.autoCompress = true;
  final sub = server.listen((HttpRequest req) async {
    if (req.uri.path == '/ws') {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((Object? message) {
        ws.add('echo:$message');
      });
      return;
    }
    req.response.headers.contentType = ContentType.text;
    req.response.write('https-gzip-ok:' * 8);
    await req.response.close();
  });

  final body = await _httpsGet(server.port, _trustedClientContext());
  print('https-valid:${body == 'https-gzip-ok:' * 8}');

  // 2. WebSocket over TLS (wss://) echo round-trip.
  final wsClient = HttpClient(context: _trustedClientContext());
  final ws = await WebSocket.connect(
    'wss://127.0.0.1:${server.port}/ws',
    customClient: wsClient,
  );
  ws.add('ctr-ws');
  final wsReply = await ws.first.timeout(const Duration(seconds: 5));
  await ws.close();
  wsClient.close(force: true);
  print('wss-echo:$wsReply');

  // 3. Untrusted CA using defaultContext (loads compiled-in Mozilla roots!).
  var untrustedRejected = false;
  try {
    await _httpsGet(server.port, SecurityContext.defaultContext);
  } on HandshakeException {
    untrustedRejected = true;
  }
  print('tls-untrusted-rejected:$untrustedRejected');

  await sub.cancel();
  await server.close(force: true);

  // 4. Hostname mismatch (valid CA, wrong SAN).
  final wrongHostRejected = await _expectHandshakeFailure(
    _kWrongHostCertPem,
    _kWrongHostKeyPem,
    _trustedClientContext(),
  );
  print('tls-wrong-host-rejected:$wrongHostRejected');

  // 5. Expired certificate (valid CA, valid SAN, expired 2020-01-01).
  final expiredRejected = await _expectHandshakeFailure(
    _kExpiredCertPem,
    _kExpiredKeyPem,
    _trustedClientContext(),
  );
  print('tls-expired-rejected:$expiredRejected');

  // The preceding failed handshake can leave a worker's TLS error queue
  // populated. Loading the next chain must still validate that chain.
  final recovered = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    _serverContext(kValidCertPem, kValidKeyPem),
  );
  final subscription = recovered.listen((request) {
    request.response.write('recovered');
    request.response.close();
  });
  try {
    final body = await _httpsGet(recovered.port, _trustedClientContext());
    print('tls-recovery:$body');
  } finally {
    await subscription.cancel();
    await recovered.close(force: true);
  }

  try {
    SecurityContext().useCertificateChainBytes(utf8.encode('invalid'));
    throw StateError('Invalid certificate chain accepted');
  } on TlsException {
    print('tls-malformed-rejected:true');
  }
}

Future<void> _testPlainHttpAndWebSocket() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.autoCompress = true;
  final sub = server.listen((HttpRequest req) async {
    if (req.uri.path == '/ws') {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.listen((Object? msg) => ws.add('ws:$msg'));
      return;
    }
    req.response.write('http-ok');
    await req.response.close();
  });

  final client = HttpClient();
  final req = await client.getUrl(
    Uri.parse('http://127.0.0.1:${server.port}/'),
  );
  final resp = await req.close();
  final text = await resp.transform(utf8.decoder).join();
  client.close(force: true);
  print('http-get:$text');

  final ws = await WebSocket.connect('ws://127.0.0.1:${server.port}/ws');
  ws.add('hello');
  final reply = await ws.first.timeout(const Duration(seconds: 5));
  await ws.close();
  print('ws-echo:$reply');

  await sub.cancel();
  await server.close(force: true);
}

Future<void> main() async {
  await _testPlainHttpAndWebSocket();
  await _testHttpsAndTlsVerification();
}

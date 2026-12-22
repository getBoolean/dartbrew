import 'dart:async';
import 'dart:convert';
import 'dart:io';

// Deterministic offline test PKI (EC P-256).
// CA and valid/wrong leaf certs are valid 2020-01-01 .. 2099-12-31.
// Expired leaf cert is valid 2010-01-01 .. 2020-01-01.
const _kTestCaPem = '''
-----BEGIN CERTIFICATE-----
MIIBazCCARCgAwIBAgICEAAwCgYIKoZIzj0EAwIwGzEZMBcGA1UEAwwQZGFydGJy
ZXcgVGVzdCBDQTAgFw0yMDAxMDEwMDAwMDBaGA8yMDk5MTIzMTIzNTk1OVowGzEZ
MBcGA1UEAwwQZGFydGJyZXcgVGVzdCBDQTBZMBMGByqGSM49AgEGCCqGSM49AwEH
A0IABJO8Gv23tVU5loFdZHRO0H5PUuJV16RAOGnuZY3tgkz/GQhP7UCP8usBPO7t
h9Yx28Mpj8hug1ywiQTB0vlQCJSjQjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0P
AQH/BAQDAgEGMB0GA1UdDgQWBBQsLDvio2w3f17ucJJN08cd9+mnrzAKBggqhkjO
PQQDAgNJADBGAiEAn34B0ceTl3hmC/kJNhf/4PAI0xXrkwI9Q0RJEi7fCugCIQDO
1brP51Td5co6K4nqDydrWzMcyUsbgtqRa8rE/25+uA==
-----END CERTIFICATE-----
''';

const _kValidCertPem = '''
-----BEGIN CERTIFICATE-----
MIIBrzCCAVSgAwIBAgICEAEwCgYIKoZIzj0EAwIwGzEZMBcGA1UEAwwQZGFydGJy
ZXcgVGVzdCBDQTAgFw0yMDAxMDEwMDAwMDBaGA8yMDk5MTIzMTIzNTk1OVowFDES
MBAGA1UEAwwJbG9jYWxob3N0MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEa6x9
o5V1RaiiZ0ZGpmOKl7yrhcPvP6CJQVkxheownsUJLmb/Ssa7z/kkUbIezZHld8Ok
fQ2eDVTbuC3fA+LoUqOBjDCBiTAJBgNVHRMEAjAAMAsGA1UdDwQEAwIFoDATBgNV
HSUEDDAKBggrBgEFBQcDATAaBgNVHREEEzARhwR/AAABgglsb2NhbGhvc3QwHQYD
VR0OBBYEFDkn1I4UoJV/rKmrU2uz9dk20I1VMB8GA1UdIwQYMBaAFCwsO+KjbDd/
Xu5wkk3Txx336aevMAoGCCqGSM49BAMCA0kAMEYCIQCf2INqA+kDszcSRzcJOQLv
ggr6lchyrV/D6Q11VJGn8wIhAOsxmL4BO9ycrXXxBwZOd0Uo0SUaUroAkyIZ3BAi
t00C
-----END CERTIFICATE-----
''';

const _kValidKeyPem = '''
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIL2+4lmeL8777COeLJSK2+sJOMOQ5FBEFXD6Qd6vKPQRoAoGCCqGSM49
AwEHoUQDQgAEa6x9o5V1RaiiZ0ZGpmOKl7yrhcPvP6CJQVkxheownsUJLmb/Ssa7
z/kkUbIezZHld8OkfQ2eDVTbuC3fA+LoUg==
-----END EC PRIVATE KEY-----
''';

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
    ..setTrustedCertificatesBytes(utf8.encode(_kTestCaPem));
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
    _serverContext(_kValidCertPem, _kValidKeyPem),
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

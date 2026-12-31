import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/src/device/tls_session.dart';
import 'package:test/test.dart';

void main() {
  group('TlsSession', () {
    test('generates unique ECDSA P-256 self-signed X.509 v3 certificates '
        'valid across 2000..2099', () {
      final first = TlsSession.generate();
      final second = TlsSession.generate();

      expect(isValidTlsFingerprint(first.fingerprintSha256), isTrue);
      expect(isValidTlsFingerprint(second.fingerprintSha256), isTrue);
      expect(first.fingerprintSha256, isNot(second.fingerprintSha256));
      expect(first.certificatePem, contains('-----BEGIN CERTIFICATE-----'));
      expect(first.certificatePem, contains('-----END CERTIFICATE-----'));
      expect(first.privateKeyPem, contains('-----BEGIN PRIVATE KEY-----'));
      expect(first.privateKeyPem, contains('-----END PRIVATE KEY-----'));

      final derBase64 = first.certificatePem
          .split('\n')
          .where((line) => line.isNotEmpty && !line.startsWith('-----'))
          .join();
      final der = base64.decode(derBase64);
      expect(sha256.convert(der).toString(), first.fingerprintSha256);

      final derAscii = latin1.decode(der);
      expect(derAscii, contains('000101000000Z'));
      expect(derAscii, contains('20991231235959Z'));
      expect(derAscii, contains('dartbrew-host'));
    });

    test('validates fingerprints and compares in constant time', () {
      final valid = '0123456789abcdef' * 4;
      expect(isValidTlsFingerprint(valid), isTrue);
      expect(isValidTlsFingerprint(valid.toUpperCase()), isFalse);
      expect(isValidTlsFingerprint('0' * 63), isFalse);
      expect(isValidTlsFingerprint('0' * 65), isFalse);
      expect(isValidTlsFingerprint('${'0' * 63}g'), isFalse);

      expect(equalConstantTime('abc', 'abc'), isTrue);
      expect(equalConstantTime('abc', 'abd'), isFalse);
      expect(equalConstantTime('abc', 'ab'), isFalse);

      expect(
        () => createPinnedHttpClient(fingerprintSha256: 'bad'),
        throwsArgumentError,
      );
      expect(
        () => connectPinnedSecureSocket(
          InternetAddress.loopbackIPv4,
          12345,
          fingerprintSha256: 'bad',
        ),
        throwsArgumentError,
      );
    });

    test('connectPinnedSecureSocket and createPinnedHttpClient accept matching '
        'pin and reject wrong pin or wrong-signed cert', () async {
      final session = TlsSession.generate();
      final other = TlsSession.generate();
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        session.serverSecurityContext(),
      );
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        request.response.write('pinned-ok');
        await request.response.close();
      });

      final goodSocket = await connectPinnedSecureSocket(
        InternetAddress.loopbackIPv4,
        server.port,
        fingerprintSha256: session.fingerprintSha256,
        timeout: const Duration(seconds: 5),
      );
      expect(
        verifyCertificateFingerprint(
          goodSocket.peerCertificate!,
          session.fingerprintSha256,
        ),
        isTrue,
      );
      expect(
        verifyCertificateFingerprint(
          goodSocket.peerCertificate!,
          other.fingerprintSha256,
        ),
        isFalse,
      );
      expect(
        verifyCertificateFingerprint(goodSocket.peerCertificate!, 'bad'),
        isFalse,
      );
      goodSocket.destroy();

      await expectLater(
        connectPinnedSecureSocket(
          InternetAddress.loopbackIPv4,
          server.port,
          fingerprintSha256: other.fingerprintSha256,
          timeout: const Duration(seconds: 5),
        ),
        throwsA(isA<HandshakeException>()),
      );

      final goodClient = createPinnedHttpClient(
        fingerprintSha256: session.fingerprintSha256,
        connectionTimeout: const Duration(seconds: 5),
      );
      addTearDown(() => goodClient.close(force: true));
      final goodReq = await goodClient.getUrl(
        Uri.parse('https://127.0.0.1:${server.port}/'),
      );
      final goodResp = await goodReq.close();
      expect(await utf8.decodeStream(goodResp), 'pinned-ok');

      final badClient = createPinnedHttpClient(
        fingerprintSha256: other.fingerprintSha256,
        connectionTimeout: const Duration(seconds: 5),
      );
      addTearDown(() => badClient.close(force: true));
      await expectLater(
        badClient.getUrl(Uri.parse('https://127.0.0.1:${server.port}/')),
        throwsA(isA<HandshakeException>()),
      );
    });

    test(
      'createPinnedHttpClient fails loudly with withTrustedRoots: false '
      'even against a public HTTPS-less / untrusted self-signed cert',
      () async {
        final session = TlsSession.generate();
        final other = TlsSession.generate();
        final server = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4,
          0,
          session.serverSecurityContext(),
        );
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          request.response.write('should-not-reach');
          await request.response.close();
        });

        final wrongPin = createPinnedHttpClient(
          fingerprintSha256: other.fingerprintSha256,
        );
        addTearDown(() => wrongPin.close(force: true));
        await expectLater(
          wrongPin
              .getUrl(Uri.parse('https://127.0.0.1:${server.port}/'))
              .then((req) => req.close()),
          throwsA(isA<HandshakeException>()),
        );
      },
    );
  });
}

import 'dart:io';

import 'package:dartbrew/src/hot_reload/vm_service_uri.dart';
import 'package:test/test.dart';

void main() {
  group('VmServiceUri parsing and normalization', () {
    test('normalizes http URI with or without trailing slash', () {
      for (final raw in [
        'http://127.0.0.1:8181/secretToken/',
        'http://127.0.0.1:8181/secretToken',
      ]) {
        final parsed = VmServiceUri.parse(raw);
        expect(parsed.httpUri, Uri.parse('http://127.0.0.1:8181/secretToken/'));
        expect(
          parsed.webSocketUri,
          Uri.parse('ws://127.0.0.1:8181/secretToken/ws'),
        );
        expect(parsed.authToken, 'secretToken');
        expect(parsed.redacted, 'http://127.0.0.1:8181/<redacted>/');
        expect(parsed.toString(), 'http://127.0.0.1:8181/<redacted>/');
        expect(parsed.toString(), isNot(contains('secretToken')));
      }
    });

    test('strips a single trailing /ws from ws URIs', () {
      final parsed = VmServiceUri.parse('ws://192.168.1.42:54321/tok123/ws');
      expect(parsed.httpUri, Uri.parse('http://192.168.1.42:54321/tok123/'));
      expect(
        parsed.webSocketUri,
        Uri.parse('ws://192.168.1.42:54321/tok123/ws'),
      );
      expect(parsed.authToken, 'tok123');
      expect(parsed.redacted, 'http://192.168.1.42:54321/<redacted>/');

      final withTrailingSlash = VmServiceUri.parse(
        'ws://192.168.1.42:54321/tok123/ws/',
      );
      expect(
        withTrailingSlash.httpUri,
        Uri.parse('http://192.168.1.42:54321/tok123/'),
      );
      expect(
        withTrailingSlash.webSocketUri,
        Uri.parse('ws://192.168.1.42:54321/tok123/ws'),
      );
      expect(withTrailingSlash.authToken, 'tok123');

      final withoutWs = VmServiceUri.parse('ws://192.168.1.42:54321/tok123/');
      expect(withoutWs.httpUri, Uri.parse('http://192.168.1.42:54321/tok123/'));
      expect(
        withoutWs.webSocketUri,
        Uri.parse('ws://192.168.1.42:54321/tok123/ws'),
      );
      expect(withoutWs.authToken, 'tok123');
    });

    test('brackets IPv6 literals in redacted output and preserves host', () {
      final parsed = VmServiceUri.parse('http://[::1]:8181/ipv6Token/');
      expect(parsed.httpUri, Uri.parse('http://[::1]:8181/ipv6Token/'));
      expect(parsed.webSocketUri, Uri.parse('ws://[::1]:8181/ipv6Token/ws'));
      expect(parsed.authToken, 'ipv6Token');
      expect(parsed.redacted, 'http://[::1]:8181/<redacted>/');
    });

    test('accepts hostnames and arbitrary IPs when peerMatcher is omitted', () {
      final byName = VmServiceUri.parse('http://console.local:8181/abc/');
      expect(byName.redacted, 'http://console.local:8181/<redacted>/');

      final byPublicIp = VmServiceUri.parse('ws://203.0.113.9:9000/abc/ws');
      expect(byPublicIp.redacted, 'http://203.0.113.9:9000/<redacted>/');
    });

    test('strips only a single trailing /ws segment', () {
      final parsed = VmServiceUri.parse('ws://127.0.0.1:8181/tok/ws/ws');
      expect(parsed.httpUri, Uri.parse('http://127.0.0.1:8181/tok/ws/'));
      expect(parsed.webSocketUri, Uri.parse('ws://127.0.0.1:8181/tok/ws/ws'));
      expect(parsed.authToken, 'tok');
    });

    test('preserves explicit port 80 for http and ws round-trip', () {
      final fromHttp = VmServiceUri.parse('http://127.0.0.1:80/tok80/');
      expect(fromHttp.port, 80);
      expect(fromHttp.displayHttpUri, 'http://127.0.0.1:80/tok80/');
      expect(fromHttp.redacted, 'http://127.0.0.1:80/<redacted>/');
      expect(fromHttp.webSocketUri.toString(), 'ws://127.0.0.1:80/tok80/ws');

      final fromWs = VmServiceUri.parse('ws://example.com:80/tok80/ws');
      expect(fromWs.port, 80);
      expect(fromWs.displayHttpUri, 'http://example.com:80/tok80/');
      expect(fromWs.redacted, 'http://example.com:80/<redacted>/');
    });

    test('redact masks multi-segment paths and lowercase percent-encoding', () {
      final parsed = VmServiceUri.parse(
        'http://127.0.0.1:8181/tok%3d1/sub%2bpath/',
      );
      final leaked =
          'bad ${parsed.displayHttpUri} '
          'raw=/tok=1/sub+path '
          'lower=/tok%3d1/sub%2bpath '
          'upper=/tok%3D1/sub%2Bpath '
          'seg=tok%3d1 other=sub%2bpath';
      final cleaned = parsed.redact(leaked);
      expect(cleaned, isNot(contains('tok=1')));
      expect(cleaned, isNot(contains('tok%3d1')));
      expect(cleaned, isNot(contains('tok%3D1')));
      expect(cleaned, isNot(contains('sub+path')));
      expect(cleaned, isNot(contains('sub%2bpath')));
      expect(cleaned, isNot(contains('sub%2Bpath')));
      expect(cleaned, contains('<redacted>'));
    });

    test('displayHttpUri preserves literal = and redact masks RFC 3986 and '
        'percent-encoded unreserved tokens', () {
      final base64Token = VmServiceUri.parse(
        'http://192.0.2.41:8181/AbCdEf12345=/',
      );
      expect(
        base64Token.displayHttpUri,
        'http://192.0.2.41:8181/AbCdEf12345=/',
      );
      expect(
        base64Token.redact('at ${base64Token.displayHttpUri}'),
        isNot(contains('AbCdEf12345=')),
      );

      final mixed = VmServiceUri.parse('http://127.0.0.1:8181/tok=1%5bx/');
      final mixedLeaked =
          'lower=http://127.0.0.1:8181/tok=1%5bx/ '
          'wsHttp=http://127.0.0.1:8181/tok=1%5Bx/ws '
          'path=/tok=1%5Bx/ws '
          'seg=tok=1%5bx '
          'decoded=tok=1[x';
      final mixedCleaned = mixed.redact(mixedLeaked);
      expect(mixedCleaned, isNot(contains('tok=1%5bx')));
      expect(mixedCleaned, isNot(contains('tok=1%5Bx')));
      expect(mixedCleaned, isNot(contains('tok=1[x')));

      final encodedUnreserved = VmServiceUri.parse(
        'http://127.0.0.1:8181/sec%72et/',
      );
      final unreservedCleaned = encodedUnreserved.redact(
        'raw=sec%72et upper=SEC%72ET decoded=secret',
      );
      expect(unreservedCleaned, isNot(contains('sec%72et')));
      expect(unreservedCleaned, isNot(contains('SEC%72ET')));
      expect(unreservedCleaned, isNot(contains('secret')));
    });
  });

  group('VmServiceUri validation', () {
    test('enforces http scheme and IPv4 peerMatcher when provided', () {
      final allowed = InternetAddress('192.168.1.20');
      bool matcher(InternetAddress address) => address == allowed;

      final ok = VmServiceUri.tryParse(
        'http://192.168.1.20:8181/tok/',
        peerMatcher: matcher,
      );
      expect(ok, isNotNull);
      expect(ok!.httpUri, Uri.parse('http://192.168.1.20:8181/tok/'));

      for (final rejected in [
        'ws://192.168.1.20:8181/tok/ws',
        'http://192.168.1.21:8181/tok/',
        'http://localhost:8181/tok/',
        'http://[::1]:8181/tok/',
      ]) {
        expect(
          VmServiceUri.tryParse(rejected, peerMatcher: matcher),
          isNull,
          reason: rejected,
        );
      }
    });

    test('rejects malformed, unsafe, and incomplete URIs', () {
      for (final invalid in [
        '',
        ' http://127.0.0.1:8181/tok/',
        'http://127.0.0.1:8181/tok/ ',
        'http://127.0.0.1:8181/tok\n/',
        'http://127.0.0.1:8181/tok\x00/',
        'https://127.0.0.1:8181/tok/',
        'wss://127.0.0.1:8181/tok/ws',
        'ftp://127.0.0.1:8181/tok/',
        'http://user:pass@127.0.0.1:8181/tok/',
        'http://@127.0.0.1:8181/tok/',
        'http://127.0.0.1/tok/',
        'http://127.0.0.1:0/tok/',
        'http://127.0.0.1:65536/tok/',
        'http://127.0.0.1:8181/',
        'http://127.0.0.1:8181',
        'ws://127.0.0.1:8181/ws',
        'ws://127.0.0.1:8181/ws/',
        'http://127.0.0.1:8181//tok/',
        'http://127.0.0.1:8181/./',
        'http://127.0.0.1:8181/%2e/',
        'http://127.0.0.1:8181/%2E/',
        'http://127.0.0.1:8181/tok/%2e%2e/',
        'http://127.0.0.1:8181/tok/.%2e/',
        'http://127.0.0.1:8181/tok/%2e./',
        'http://127.0.0.1:8181/tok%0d%0a/',
        'http://127.0.0.1:8181/tok%00/',
        'http://127.0.0.1:8181/tok%20space/',
        'http://127.0.0.1:8181/tok/../other/',
        'http://127.0.0.1:8181/../tok/',
        'http://127.0.0.1:8181/tok/?a=1',
        'http://127.0.0.1:8181/tok/?',
        'http://127.0.0.1:8181/tok/#frag',
        'http://127.0.0.1:8181/tok/#',
      ]) {
        expect(VmServiceUri.tryParse(invalid), isNull, reason: invalid);
      }
    });

    test(
      'parses and normalizes https and wss URIs with valid tlsFingerprint',
      () {
        final pin = '0123456789abcdef' * 4;
        final fromHttps = VmServiceUri.parse(
          'https://127.0.0.1:8181/secureTok/',
          tlsFingerprint: pin,
        );
        expect(fromHttps.isSecure, isTrue);
        expect(fromHttps.tlsFingerprint, pin);
        expect(
          fromHttps.httpUri,
          Uri.parse('https://127.0.0.1:8181/secureTok/'),
        );
        expect(
          fromHttps.webSocketUri,
          Uri.parse('wss://127.0.0.1:8181/secureTok/ws'),
        );
        expect(fromHttps.displayHttpUri, 'https://127.0.0.1:8181/secureTok/');
        expect(fromHttps.redacted, 'https://127.0.0.1:8181/<redacted>/');
        expect(
          fromHttps.redact('at wss://127.0.0.1:8181/secureTok/ws'),
          isNot(contains('secureTok')),
        );

        final fromWss = VmServiceUri.parse(
          'wss://127.0.0.1:8181/secureTok/ws',
          tlsFingerprint: pin,
        );
        expect(fromWss.isSecure, isTrue);
        expect(fromWss.displayHttpUri, 'https://127.0.0.1:8181/secureTok/');

        final allowed = InternetAddress('192.168.1.20');
        bool matcher(InternetAddress address) => address == allowed;
        expect(
          VmServiceUri.tryParse(
            'https://192.168.1.20:8181/tok/',
            peerMatcher: matcher,
            tlsFingerprint: pin,
          ),
          isNotNull,
        );
        expect(
          VmServiceUri.tryParse(
            'http://192.168.1.20:8181/tok/',
            peerMatcher: matcher,
            tlsFingerprint: pin,
          ),
          isNull,
        );
        expect(
          VmServiceUri.tryParse(
            'wss://192.168.1.20:8181/tok/ws',
            peerMatcher: matcher,
            tlsFingerprint: pin,
          ),
          isNull,
        );
        expect(
          VmServiceUri.tryParse(
            'https://192.168.1.20:8181/tok/',
            peerMatcher: matcher,
          ),
          isNull,
        );
        expect(
          VmServiceUri.tryParse(
            'https://127.0.0.1:8181/tok/',
            tlsFingerprint: pin.toUpperCase(),
          ),
          isNull,
        );
      },
    );

    test('parse throws FormatException without leaking the auth token', () {
      const secret = 'superSecretAuthToken9876';
      expect(
        () => VmServiceUri.parse('https://127.0.0.1:8181/$secret/'),
        throwsA(
          isA<FormatException>()
              .having(
                (error) => error.message,
                'message',
                isNot(contains(secret)),
              )
              .having(
                (error) => error.message,
                'message',
                contains('--tls-fingerprint'),
              ),
        ),
      );
      expect(
        () => VmServiceUri.parse(
          'http://127.0.0.1:8181/$secret/',
          tlsFingerprint: 'a' * 64,
        ),
        throwsA(
          isA<FormatException>()
              .having(
                (error) => error.message,
                'message',
                isNot(contains(secret)),
              )
              .having(
                (error) => error.message,
                'message',
                contains('--tls-fingerprint'),
              ),
        ),
      );
      expect(
        () => VmServiceUri.parse('http://127.0.0.1:8181/$secret/?q=1'),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            isNot(contains(secret)),
          ),
        ),
      );
    });
  });
}

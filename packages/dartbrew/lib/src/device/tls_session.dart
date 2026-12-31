import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

final _fingerprintPattern = RegExp(r'^[0-9a-f]{64}$');

/// Returns `true` when [value] is a lowercase 64-hex SHA-256 fingerprint.
bool isValidTlsFingerprint(String value) => _fingerprintPattern.hasMatch(value);

/// Compares [left] and [right] in constant time relative to string length.
///
/// Returns `false` immediately if their lengths differ.
bool equalConstantTime(String left, String right) {
  final leftBytes = utf8.encode(left);
  final rightBytes = utf8.encode(right);
  if (leftBytes.length != rightBytes.length) return false;
  var diff = 0;
  for (var i = 0; i < leftBytes.length; i++) {
    diff |= leftBytes[i] ^ rightBytes[i];
  }
  return diff == 0;
}

/// Ephemeral session-pinned TLS credentials for one dartbrew run.
///
/// Generates a fresh ECDSA P-256 keypair and self-signed X.509 v3 certificate
/// valid from `2000-01-01T00:00:00Z` to `2099-12-31T23:59:59Z` so consoles
/// with RTC skew still accept the certificate when pinned by SHA-256.
final class TlsSession {
  static const _oidEcdsaWithSha256 = [1, 2, 840, 10045, 4, 3, 2];
  static const _oidEcPublicKey = [1, 2, 840, 10045, 2, 1];
  static const _oidSecp256r1 = [1, 2, 840, 10045, 3, 1, 7];
  static const _oidCommonName = [2, 5, 4, 3];
  static const _oidBasicConstraints = [2, 5, 29, 19];
  static const _oidKeyUsage = [2, 5, 29, 15];

  static const _notBeforeUtc = '000101000000Z';
  static const _notAfterGeneralized = '20991231235959Z';
  static const _commonName = 'dartbrew-host';

  /// PEM-encoded self-signed X.509 v3 certificate.
  final String certificatePem;

  /// PEM-encoded PKCS#8 ECDSA P-256 private key.
  final String privateKeyPem;

  /// Lowercase 64-hex SHA-256 digest of the DER-encoded certificate.
  final String fingerprintSha256;

  const TlsSession._({
    required this.certificatePem,
    required this.privateKeyPem,
    required this.fingerprintSha256,
  });

  /// Generates a fresh ephemeral [TlsSession] using a CSPRNG-seeded
  /// [FortunaRandom] and ECDSA P-256 (`secp256r1`).
  static TlsSession generate() {
    final csprng = Random.secure();
    final seed = Uint8List.fromList(
      List<int>.generate(32, (_) => csprng.nextInt(256)),
    );
    final fortuna = FortunaRandom()..seed(KeyParameter(seed));
    final domain = ECCurve_secp256r1();
    final keyGenerator = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(domain), fortuna));
    final pair = keyGenerator.generateKeyPair();
    final privateKey = pair.privateKey;
    final publicKey = pair.publicKey;

    final publicPoint = publicKey.Q!;
    final xBytes = _bigIntToFixedBytes(publicPoint.x!.toBigInteger()!, 32);
    final yBytes = _bigIntToFixedBytes(publicPoint.y!.toBigInteger()!, 32);
    final uncompressedPoint = Uint8List(65)
      ..[0] = 0x04
      ..setRange(1, 33, xBytes)
      ..setRange(33, 65, yBytes);

    final serialBytes = Uint8List.fromList(
      List<int>.generate(8, (_) => csprng.nextInt(256)),
    );
    serialBytes[0] = (serialBytes[0] & 0x7f) | 0x01;

    final signatureAlgorithm = _derSequence(_derOid(_oidEcdsaWithSha256));
    final name = _derSequence(
      _derSet(
        _derSequence([
          ..._derOid(_oidCommonName),
          ..._derUtf8String(_commonName),
        ]),
      ),
    );
    final validity = _derSequence([
      ..._derUtcTime(_notBeforeUtc),
      ..._derGeneralizedTime(_notAfterGeneralized),
    ]);
    final subjectPublicKeyInfo = _derSequence([
      ..._derSequence([..._derOid(_oidEcPublicKey), ..._derOid(_oidSecp256r1)]),
      ..._derBitString(uncompressedPoint),
    ]);
    final basicConstraintsExt = _derSequence([
      ..._derOid(_oidBasicConstraints),
      ..._derBoolean(true),
      ..._derOctetString(_derSequence(const [])),
    ]);
    final keyUsageExt = _derSequence([
      ..._derOid(_oidKeyUsage),
      ..._derBoolean(true),
      ..._derOctetString(_derBitString(const [0x80], unusedBits: 7)),
    ]);
    final extensions = _derExplicit(
      3,
      _derSequence([...basicConstraintsExt, ...keyUsageExt]),
    );
    final tbsCertificate = _derSequence([
      ..._derExplicit(0, _derIntegerBytes(const [2])),
      ..._derIntegerBytes(serialBytes),
      ...signatureAlgorithm,
      ...name,
      ...validity,
      ...name,
      ...subjectPublicKeyInfo,
      ...extensions,
    ]);

    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter<ECPrivateKey>(privateKey));
    final signature =
        signer.generateSignature(Uint8List.fromList(tbsCertificate))
            as ECSignature;
    final signatureDer = _derSequence([
      ..._derIntegerBigInt(signature.r),
      ..._derIntegerBigInt(signature.s),
    ]);

    final certificateDer = Uint8List.fromList(
      _derSequence([
        ...tbsCertificate,
        ...signatureAlgorithm,
        ..._derBitString(signatureDer),
      ]),
    );

    final privateKeyBytes = _bigIntToFixedBytes(privateKey.d!, 32);
    final sec1Key = _derSequence([
      ..._derIntegerBytes(const [1]),
      ..._derOctetString(privateKeyBytes),
      ..._derExplicit(0, _derOid(_oidSecp256r1)),
      ..._derExplicit(1, _derBitString(uncompressedPoint)),
    ]);
    final pkcs8Der = Uint8List.fromList(
      _derSequence([
        ..._derIntegerBytes(const [0]),
        ..._derSequence([
          ..._derOid(_oidEcPublicKey),
          ..._derOid(_oidSecp256r1),
        ]),
        ..._derOctetString(sec1Key),
      ]),
    );

    final fingerprint = sha256.convert(certificateDer).toString();
    return TlsSession._(
      certificatePem: _encodePem('CERTIFICATE', certificateDer),
      privateKeyPem: _encodePem('PRIVATE KEY', pkcs8Der),
      fingerprintSha256: fingerprint,
    );
  }

  /// Returns a [SecurityContext] configured exclusively with this session's
  /// certificate and private key (no trusted OS roots).
  SecurityContext serverSecurityContext() =>
      SecurityContext(withTrustedRoots: false)
        ..useCertificateChainBytes(utf8.encode(certificatePem))
        ..usePrivateKeyBytes(utf8.encode(privateKeyPem));

  static Uint8List _bigIntToFixedBytes(BigInt value, int length) {
    final result = Uint8List(length);
    var remaining = value;
    for (var i = length - 1; i >= 0 && remaining > BigInt.zero; i--) {
      result[i] = (remaining & BigInt.from(0xff)).toInt();
      remaining >>= 8;
    }
    if (remaining != BigInt.zero) {
      throw ArgumentError.value(value, 'value', 'Exceeds $length bytes.');
    }
    return result;
  }

  static List<int> _derLength(int length) {
    if (length < 128) return [length];
    final bytes = <int>[];
    var remaining = length;
    while (remaining > 0) {
      bytes.add(remaining & 0xff);
      remaining >>= 8;
    }
    return [0x80 | bytes.length, ...bytes.reversed];
  }

  static List<int> _derTlv(int tag, List<int> content) => [
    tag,
    ..._derLength(content.length),
    ...content,
  ];

  static List<int> _derSequence(List<int> content) => _derTlv(0x30, content);

  static List<int> _derSet(List<int> content) => _derTlv(0x31, content);

  static List<int> _derExplicit(int tagNumber, List<int> content) =>
      _derTlv(0xa0 | tagNumber, content);

  static List<int> _derBoolean(bool value) =>
      _derTlv(0x01, [value ? 0xff : 0x00]);

  static List<int> _derIntegerBytes(List<int> unsignedBytes) {
    if (unsignedBytes.isEmpty) return _derTlv(0x02, const [0]);
    var start = 0;
    while (start < unsignedBytes.length - 1 && unsignedBytes[start] == 0) {
      start++;
    }
    final needsSignPad = (unsignedBytes[start] & 0x80) != 0;
    return _derTlv(0x02, [
      if (needsSignPad) 0x00,
      ...unsignedBytes.sublist(start),
    ]);
  }

  static List<int> _derIntegerBigInt(BigInt value) {
    if (value < BigInt.zero) {
      throw ArgumentError.value(
        value,
        'value',
        'Expected non-negative BigInt.',
      );
    }
    if (value == BigInt.zero) return _derIntegerBytes(const [0]);
    final bytes = <int>[];
    var remaining = value;
    while (remaining > BigInt.zero) {
      bytes.add((remaining & BigInt.from(0xff)).toInt());
      remaining >>= 8;
    }
    return _derIntegerBytes(bytes.reversed.toList());
  }

  static List<int> _derBitString(List<int> bytes, {int unusedBits = 0}) =>
      _derTlv(0x03, [unusedBits, ...bytes]);

  static List<int> _derOctetString(List<int> bytes) => _derTlv(0x04, bytes);

  static List<int> _derOid(List<int> arcs) {
    final encoded = <int>[40 * arcs[0] + arcs[1]];
    for (var i = 2; i < arcs.length; i++) {
      var value = arcs[i];
      if (value == 0) {
        encoded.add(0);
        continue;
      }
      final chunk = <int>[];
      while (value > 0) {
        chunk.add(value & 0x7f);
        value >>= 7;
      }
      for (var j = chunk.length - 1; j >= 0; j--) {
        encoded.add(j == 0 ? chunk[j] : (chunk[j] | 0x80));
      }
    }
    return _derTlv(0x06, encoded);
  }

  static List<int> _derUtf8String(String value) =>
      _derTlv(0x0c, utf8.encode(value));

  static List<int> _derUtcTime(String value) =>
      _derTlv(0x17, ascii.encode(value));

  static List<int> _derGeneralizedTime(String value) =>
      _derTlv(0x18, ascii.encode(value));

  static String _encodePem(String label, List<int> der) {
    final b64 = base64.encode(der);
    final buffer = StringBuffer('-----BEGIN $label-----\n');
    for (var offset = 0; offset < b64.length; offset += 64) {
      final end = offset + 64 < b64.length ? offset + 64 : b64.length;
      buffer.writeln(b64.substring(offset, end));
    }
    buffer.writeln('-----END $label-----');
    return buffer.toString();
  }
}

/// Returns `true` when [certificate]'s DER SHA-256 digest matches
/// [expectedSha256] in constant time.
bool verifyCertificateFingerprint(
  X509Certificate certificate,
  String expectedSha256,
) {
  if (!isValidTlsFingerprint(expectedSha256)) return false;
  final actual = sha256.convert(certificate.der).toString();
  return equalConstantTime(actual, expectedSha256);
}

/// Creates an [HttpClient] that trusts no OS root CAs and accepts only a
/// server certificate matching [fingerprintSha256].
///
/// Throws an [ArgumentError] if [fingerprintSha256] is not 64 lowercase hex
/// characters.
HttpClient createPinnedHttpClient({
  required String fingerprintSha256,
  Duration? connectionTimeout,
}) {
  if (!isValidTlsFingerprint(fingerprintSha256)) {
    throw ArgumentError.value(
      fingerprintSha256,
      'fingerprintSha256',
      'Expected 64 lowercase hexadecimal characters.',
    );
  }
  final client = HttpClient(context: SecurityContext(withTrustedRoots: false));
  client.badCertificateCallback = (cert, host, port) =>
      verifyCertificateFingerprint(cert, fingerprintSha256);
  client.autoUncompress = false;
  if (connectionTimeout != null) {
    client.connectionTimeout = connectionTimeout;
  }
  return client;
}

/// Opens a TLS socket to [host]:[port] that trusts no OS root CAs and accepts
/// only a peer certificate matching [fingerprintSha256].
///
/// Throws an [ArgumentError] if [fingerprintSha256] is not 64 lowercase hex
/// characters.
Future<SecureSocket> connectPinnedSecureSocket(
  Object host,
  int port, {
  required String fingerprintSha256,
  Duration? timeout,
}) {
  if (!isValidTlsFingerprint(fingerprintSha256)) {
    throw ArgumentError.value(
      fingerprintSha256,
      'fingerprintSha256',
      'Expected 64 lowercase hexadecimal characters.',
    );
  }
  return SecureSocket.connect(
    host,
    port,
    context: SecurityContext(withTrustedRoots: false),
    onBadCertificate: (cert) =>
        verifyCertificateFingerprint(cert, fingerprintSha256),
    timeout: timeout,
  );
}

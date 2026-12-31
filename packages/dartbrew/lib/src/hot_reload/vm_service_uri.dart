import 'dart:io';

import '../device/tls_session.dart';

/// A validated and normalized VM Service endpoint URI.
///
/// The [authToken] is redacted from [redacted] and [toString] so accidental
/// logging cannot expose the service token.
final class VmServiceUri {
  static final _controlOrWhitespacePattern = RegExp(r'[\s\x00-\x1f\x7f]');
  static final _digitsPattern = RegExp(r'^[0-9]+$');

  /// Normalized HTTP/HTTPS endpoint ending with `/<segments>/`.
  final Uri httpUri;

  /// Normalized WebSocket endpoint (`ws(s)://<host>:<port>/<segments>/ws`).
  final Uri webSocketUri;

  /// Explicit HTTP/HTTPS display URI that always includes `:<port>`, even for
  /// default ports.
  final String displayHttpUri;

  /// Validated explicit TCP port (`1..65535`).
  final int port;

  /// Extracted authentication token segment (the first path segment).
  final String authToken;

  /// Lowercase 64-hex SHA-256 certificate fingerprint for `https`/`wss` URIs,
  /// or `null` for plaintext `http`/`ws` URIs.
  final String? tlsFingerprint;

  /// Safe display form with the authentication token replaced by `<redacted>`.
  final String redacted;

  final List<String> _baseSegments;
  final List<String> _rawBaseSegments;

  /// Whether this endpoint uses session-pinned TLS (`https`/`wss`).
  bool get isSecure => httpUri.scheme == 'https';

  const VmServiceUri._({
    required this.httpUri,
    required this.webSocketUri,
    required this.displayHttpUri,
    required this.port,
    required this.authToken,
    required this.tlsFingerprint,
    required this.redacted,
    required List<String> baseSegments,
    required List<String> rawBaseSegments,
  }) : _baseSegments = baseSegments,
       _rawBaseSegments = rawBaseSegments;

  /// Parses [raw] as a VM Service URI, returning `null` if invalid.
  ///
  /// Accepts `http`/`ws` (when [tlsFingerprint] is `null`) and `https`/`wss`
  /// (when [tlsFingerprint] is a valid lowercase 64-hex SHA-256 fingerprint).
  /// When [peerMatcher] is provided, [raw] must use `http` (plaintext) or
  /// `https` (pinned TLS) and an IPv4 literal host accepted by [peerMatcher].
  static VmServiceUri? tryParse(
    String raw, {
    bool Function(InternetAddress address)? peerMatcher,
    String? tlsFingerprint,
  }) {
    if (raw.isEmpty ||
        _controlOrWhitespacePattern.hasMatch(raw) ||
        raw.contains('?') ||
        raw.contains('#')) {
      return null;
    }
    final schemeEnd = raw.indexOf('://');
    if (schemeEnd == -1) {
      return null;
    }
    final scheme = raw.substring(0, schemeEnd);
    final bool isSecure;
    if (scheme == 'http' || scheme == 'ws') {
      if (tlsFingerprint != null) return null;
      isSecure = false;
    } else if (scheme == 'https' || scheme == 'wss') {
      if (tlsFingerprint == null || !isValidTlsFingerprint(tlsFingerprint)) {
        return null;
      }
      isSecure = true;
    } else {
      return null;
    }
    final pathStart = raw.indexOf('/', schemeEnd + 3);
    if (pathStart == -1) {
      return null;
    }
    final rawAuthority = raw.substring(schemeEnd + 3, pathStart);
    if (rawAuthority.isEmpty || rawAuthority.contains('@')) {
      return null;
    }
    final port = _parseExplicitPort(rawAuthority);
    if (port == null || port < 1 || port > 65535) {
      return null;
    }
    final rawPath = raw.substring(pathStart);
    if (rawPath.split('/').any((segment) {
      final decoded = segment.toLowerCase();
      return decoded == '.' ||
          decoded == '..' ||
          decoded == '%2e' ||
          decoded == '%2e%2e' ||
          decoded == '.%2e' ||
          decoded == '%2e.';
    })) {
      return null;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    if (peerMatcher != null) {
      final expectedScheme = isSecure ? 'https' : 'http';
      if (scheme != expectedScheme) return null;
      final address = InternetAddress.tryParse(_stripBrackets(uri.host));
      if (address == null ||
          address.type != InternetAddressType.IPv4 ||
          !peerMatcher(address)) {
        return null;
      }
    }

    final rawSegments = uri.pathSegments;
    if (rawSegments.isEmpty || rawSegments.first.isEmpty) {
      return null;
    }
    var end = rawSegments.length;
    while (end > 0 && rawSegments[end - 1].isEmpty) {
      end--;
    }
    final baseSegments = rawSegments.sublist(0, end);
    if (baseSegments.isEmpty) {
      return null;
    }
    final rawSplit = rawPath.substring(1).split('/');
    var rawEnd = rawSplit.length;
    while (rawEnd > 0 && rawSplit[rawEnd - 1].isEmpty) {
      rawEnd--;
    }
    final rawBaseSegments = rawSplit.sublist(0, rawEnd);
    final strippedWs =
        (scheme == 'ws' || scheme == 'wss') && baseSegments.last == 'ws';
    if (strippedWs) {
      baseSegments.removeLast();
      if (rawBaseSegments.isNotEmpty) {
        rawBaseSegments.removeLast();
      }
    }
    if (baseSegments.isEmpty ||
        baseSegments.any(
          (segment) =>
              segment.isEmpty ||
              segment == '.' ||
              segment == '..' ||
              segment.contains('/') ||
              segment.contains('\\') ||
              _controlOrWhitespacePattern.hasMatch(segment),
        )) {
      return null;
    }

    final bareHost = _stripBrackets(uri.host);
    final authorityHost = bareHost.contains(':') ? '[$bareHost]' : bareHost;
    final authToken = baseSegments.first;
    final httpScheme = isSecure ? 'https' : 'http';
    final wsScheme = isSecure ? 'wss' : 'ws';
    final httpUri = Uri(
      scheme: httpScheme,
      host: bareHost,
      port: port,
      pathSegments: [...baseSegments, ''],
    );
    final webSocketUri = Uri(
      scheme: wsScheme,
      host: bareHost,
      port: port,
      pathSegments: [...baseSegments, 'ws'],
    );
    return VmServiceUri._(
      httpUri: httpUri,
      webSocketUri: webSocketUri,
      displayHttpUri: '$httpScheme://$authorityHost:$port${httpUri.path}',
      port: port,
      authToken: authToken,
      tlsFingerprint: tlsFingerprint,
      redacted: '$httpScheme://$authorityHost:$port/<redacted>/',
      baseSegments: List.unmodifiable(baseSegments),
      rawBaseSegments: List.unmodifiable(rawBaseSegments),
    );
  }

  /// Replaces full URIs and every path/token segment (decoded, RFC 3986
  /// path-encoded, component-encoded, and raw forms, case-insensitively when
  /// percent-encoded) inside [text].
  String redact(String text) {
    final bareHost = _stripBrackets(httpUri.host);
    final authorityHost = bareHost.contains(':') ? '[$bareHost]' : bareHost;
    final bareDisplayHttp = displayHttpUri.substring(
      0,
      displayHttpUri.length - 1,
    );
    final normalizedHttp = httpUri.toString();
    final bareNormalizedHttp = normalizedHttp.endsWith('/')
        ? normalizedHttp.substring(0, normalizedHttp.length - 1)
        : normalizedHttp;
    final rawHttpPath = '/${_rawBaseSegments.join('/')}';
    final uriCandidates = <String>{
      displayHttpUri,
      bareDisplayHttp,
      normalizedHttp,
      bareNormalizedHttp,
      webSocketUri.toString(),
      webSocketUri.replace(scheme: 'http').toString(),
      webSocketUri.replace(scheme: 'https').toString(),
      webSocketUri.replace(scheme: 'ws').toString(),
      webSocketUri.replace(scheme: 'wss').toString(),
      'http://$authorityHost:$port$rawHttpPath/',
      'http://$authorityHost:$port$rawHttpPath',
      'https://$authorityHost:$port$rawHttpPath/',
      'https://$authorityHost:$port$rawHttpPath',
      'ws://$authorityHost:$port$rawHttpPath/ws',
      'wss://$authorityHost:$port$rawHttpPath/ws',
      'http://$authorityHost:$port$rawHttpPath/ws',
      'https://$authorityHost:$port$rawHttpPath/ws',
    }.toList()..sort((a, b) => b.length.compareTo(a.length));

    var result = text;
    for (final candidate in uriCandidates) {
      result = _replaceCandidate(result, candidate, redacted);
    }

    final normalizedPath = httpUri.path.endsWith('/')
        ? httpUri.path.substring(0, httpUri.path.length - 1)
        : httpUri.path;
    final pathCandidates = <String>{
      '/${_baseSegments.join('/')}',
      normalizedPath,
      '/${_baseSegments.map(Uri.encodeComponent).join('/')}',
      rawHttpPath,
    }.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final candidate in pathCandidates) {
      if (candidate == '/' || candidate.isEmpty) continue;
      result = _replaceCandidate(result, candidate, '/<redacted>');
    }

    final segmentCandidates = <String>{
      ..._rawBaseSegments,
      for (final segment in _baseSegments) ...[
        segment,
        _encodePathSegment(segment),
        Uri.encodeComponent(segment),
      ],
    }.toList()..sort((a, b) => b.length.compareTo(a.length));
    for (final segment in segmentCandidates) {
      if (segment.isEmpty) continue;
      result = _replaceCandidate(result, segment, '<redacted>');
    }
    return result;
  }

  static String _encodePathSegment(String segment) {
    final encoded = Uri(pathSegments: [segment]).path;
    return encoded.startsWith('/') ? encoded.substring(1) : encoded;
  }

  static String _replaceCandidate(
    String text,
    String candidate,
    String replacement,
  ) => candidate.contains('%')
      ? text.replaceAll(
          RegExp(RegExp.escape(candidate), caseSensitive: false),
          replacement,
        )
      : text.replaceAll(candidate, replacement);

  static int? _parseExplicitPort(String rawAuthority) {
    final String portRaw;
    if (rawAuthority.startsWith('[')) {
      final close = rawAuthority.indexOf(']');
      if (close == -1 ||
          close + 1 >= rawAuthority.length ||
          rawAuthority[close + 1] != ':') {
        return null;
      }
      portRaw = rawAuthority.substring(close + 2);
    } else {
      final colon = rawAuthority.lastIndexOf(':');
      if (colon <= 0 || rawAuthority.indexOf(':') != colon) {
        return null;
      }
      portRaw = rawAuthority.substring(colon + 1);
    }
    if (!_digitsPattern.hasMatch(portRaw)) {
      return null;
    }
    return int.tryParse(portRaw);
  }

  /// Parses [raw] as a VM Service URI, throwing a [FormatException] whose
  /// message never includes the raw URI or authentication token.
  static VmServiceUri parse(
    String raw, {
    bool Function(InternetAddress address)? peerMatcher,
    String? tlsFingerprint,
  }) {
    final parsed = tryParse(
      raw,
      peerMatcher: peerMatcher,
      tlsFingerprint: tlsFingerprint,
    );
    if (parsed != null) return parsed;
    if (peerMatcher != null) {
      throw const FormatException(
        'Invalid VM Service URI: expected http://<ipv4>:<port>/<token>/ or '
        'https://<ipv4>:<port>/<token>/ (with --tls-fingerprint) from the '
        'connected device.',
      );
    }
    final schemeEnd = raw.indexOf('://');
    final scheme = schemeEnd == -1 ? '' : raw.substring(0, schemeEnd);
    if ((scheme == 'https' || scheme == 'wss') && tlsFingerprint == null) {
      throw const FormatException(
        'Secure VM Service URIs (https:// or wss://) require '
        '--tls-fingerprint <64-hex-sha256>.',
      );
    }
    if ((scheme == 'http' || scheme == 'ws') && tlsFingerprint != null) {
      throw const FormatException(
        '--tls-fingerprint can only be used with https:// or wss:// VM '
        'Service URIs.',
      );
    }
    throw const FormatException(
      'Invalid VM Service URI: expected http://<host>:<port>/<token>/, '
      'ws://<host>:<port>/<token>/ws, or https:// / wss:// with '
      '--tls-fingerprint <64-hex-sha256>.',
    );
  }

  static String _stripBrackets(String host) =>
      host.startsWith('[') && host.endsWith(']')
      ? host.substring(1, host.length - 1)
      : host;

  @override
  String toString() => redacted;
}

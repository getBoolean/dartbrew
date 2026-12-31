import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

import '../errors.dart';
import '../../sdk_manifest.dart' show BuildMode;
import 'tls_session.dart';

/// Maximum length of the base64url-encoded JSON application arguments token
/// accepted on both netloader (`--ctr-args=`) and `ctr-runtime-run.cfg`
/// (`args=`). Keeps total netloader argv well within the 3072-byte protocol
/// ceiling and config lines within the launcher's line buffer.
const maxEncodedArgumentsLength = 2048;

/// Encodes [arguments] as an unpadded base64url UTF-8 JSON array, or returns
/// `null` when [arguments] is empty.
///
/// Throws a [DartbrewException] when the encoded token exceeds
/// [maxEncodedArgumentsLength] bytes.
String? encodeRunArguments(List<String> arguments) {
  if (arguments.isEmpty) return null;
  final encoded = base64Url
      .encode(utf8.encode(jsonEncode(arguments)))
      .replaceAll('=', '');
  if (encoded.length > maxEncodedArgumentsLength) {
    throw DartbrewException(
      1,
      'Encoded program arguments take ${encoded.length} bytes; the maximum '
      'is $maxEncodedArgumentsLength.',
    );
  }
  return encoded;
}

/// The identity fields produced by a target build and echoed by the launcher.
abstract interface class BuildRecord {
  String get fixture;
  BuildMode get mode;
  String get compatibility;
  String get artifactSha256;
  String get buildId;
}

/// Where a run executes, as the launcher reports it in `environment`.
enum RunEnvironment {
  /// A console.
  hardware,

  /// The Azahar emulator.
  azahar,

  /// The CTR runtime's host VM driver (`make -C runtime/ctr host-vm`).
  host,
}

/// Lowercase 32-hex-digit run ID format used across receipts and staging paths.
final runIdPattern = RegExp(r'^[a-f0-9]{32}$');

/// A new random 32-hex-digit run ID.
String newRunId([Random? random]) {
  final source = random ?? Random.secure();
  return List.generate(
    16,
    (_) => source.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

/// VM Service launch configuration passed on launcher argv only.
///
/// Never included in `run.json`, `ctr-runtime-run.cfg`, or `begin` matching.
final class VmServiceLaunchOptions {
  final int port;
  final bool stayResident;

  VmServiceLaunchOptions({this.port = 0, this.stayResident = false}) {
    RangeError.checkValueInInterval(port, 0, 65535, 'port');
  }

  @override
  bool operator ==(Object other) =>
      other is VmServiceLaunchOptions &&
      other.port == port &&
      other.stayResident == stayResident;

  @override
  int get hashCode => Object.hash(port, stayResident);
}

/// Hybrid test coordinate passed inside application arguments only.
///
/// Never included in `run.json`, `verdict.json`, or `begin` matching.
final class HybridLaunchOptions {
  /// Prefix of the compact hybrid coordinate passed to the test entrypoint.
  static const argPrefix = '--dartbrew-hybrid=';

  /// Placeholder host expanded by the CTR runtime (`ReadArgs` / `ReadConfig`)
  /// to the resolved host IPv4 address (`identity.address`).
  static const peerHost = 'peer';

  static final _tokenPattern = RegExp(r'^[0-9a-f]{64}$');

  final String token;
  final int port;
  final String? tlsFingerprint;

  HybridLaunchOptions({
    required this.token,
    required this.port,
    this.tlsFingerprint,
  }) {
    if (!_tokenPattern.hasMatch(token)) {
      throw ArgumentError.value(
        token,
        'token',
        'Expected 64 lowercase hexadecimal characters.',
      );
    }
    if (tlsFingerprint != null && !isValidTlsFingerprint(tlsFingerprint!)) {
      throw ArgumentError.value(
        tlsFingerprint,
        'tlsFingerprint',
        'Expected 64 lowercase hexadecimal characters.',
      );
    }
    RangeError.checkValueInInterval(port, 1, 65535, 'port');
  }

  /// Formats the coordinate argument using [host] (or [peerHost]).
  String toArgument({String host = peerHost, int? port}) {
    final pin = tlsFingerprint;
    final suffix = pin == null ? '' : ':$pin';
    return '$argPrefix$host:${port ?? this.port}:$token$suffix';
  }

  @override
  bool operator ==(Object other) =>
      other is HybridLaunchOptions &&
      other.token == token &&
      other.port == port &&
      other.tlsFingerprint == tlsFingerprint;

  @override
  int get hashCode => Object.hash(token, port, tlsFingerprint);
}

/// The identity of one run: what the host tells the launcher it started, and
/// what the launcher's `begin` record must echo back.
///
/// It owns every encoding of the identity: `run.json`, the
/// `ctr-runtime-run.cfg` text, the launcher's argv tokens and the `begin`
/// record match (see the "Launcher contract" runbook section).
final class RunIdentity {
  /// The launcher contract schema.
  final int schema;
  final String runId;
  final String fixture;
  final BuildMode mode;
  final String compatibility;
  final String artifactSha256;
  final String buildId;
  final RunEnvironment environment;

  /// Per-launch application arguments passed to Dart `main(List<String>)`.
  /// Never included in build or artifact identity.
  final List<String> arguments;

  /// Optional VM Service launch flags emitted only via [launcherArguments].
  final VmServiceLaunchOptions? vmService;

  /// Optional hybrid test host coordinate emitted only in launch arguments
  /// (`runConfig`/`launcherArguments`), never in `run.json` or `begin`.
  final HybridLaunchOptions? hybrid;

  /// Optional lowercase 64-hex SHA-256 fingerprint of the session's ephemeral
  /// TLS certificate. Never included in `run.json` or `begin` matching.
  final String? hostTlsSha256;

  RunIdentity({
    required this.schema,
    required this.runId,
    required this.fixture,
    required this.mode,
    required this.compatibility,
    required this.artifactSha256,
    required this.buildId,
    required this.environment,
    this.arguments = const [],
    this.vmService,
    this.hybrid,
    this.hostTlsSha256,
  }) {
    if (hostTlsSha256 != null && !isValidTlsFingerprint(hostTlsSha256!)) {
      throw ArgumentError.value(
        hostTlsSha256,
        'hostTlsSha256',
        'Expected 64 lowercase hexadecimal characters.',
      );
    }
  }

  /// The identity of a new run of [build] in [environment], with [runId] or
  /// else a new random one.
  RunIdentity.ofBuild(
    BuildRecord build, {
    required this.schema,
    required this.environment,
    String? runId,
    this.arguments = const [],
    this.vmService,
    this.hybrid,
    this.hostTlsSha256,
  }) : runId = runId ?? newRunId(),
       fixture = build.fixture,
       mode = build.mode,
       compatibility = build.compatibility,
       artifactSha256 = build.artifactSha256,
       buildId = build.buildId {
    if (hostTlsSha256 != null && !isValidTlsFingerprint(hostTlsSha256!)) {
      throw ArgumentError.value(
        hostTlsSha256,
        'hostTlsSha256',
        'Expected 64 lowercase hexadecimal characters.',
      );
    }
  }

  /// The fields in the order the launcher reads `ctr-runtime-run.cfg`, with
  /// the values `run.json` and the `begin` record carry.
  Map<String, Object> get _fields => {
    'schema': schema,
    'run_id': runId,
    'fixture': fixture,
    'mode': mode.name,
    'compatibility': compatibility,
    'artifact_sha256': artifactSha256,
    'build_id': buildId,
    'environment': environment.name,
  };

  /// Writes this identity as `run.json` in [directory].
  void writeRunRecord(String directory) => File(
    p.join(directory, 'run.json'),
  ).writeAsStringSync('${jsonEncode(_fields)}\n');

  /// The `ctr-runtime-run.cfg` text: one `key=value` line per field, then,
  /// when [host] is given, the `host=` line naming the listener the launcher
  /// connects to, then an optional `args=` line when [arguments] or [hybrid]
  /// is non-empty.
  String runConfig({({InternetAddress address, int port})? host}) {
    final effectiveArguments = [
      ...arguments,
      if (host != null && hybrid != null)
        hybrid!.toArgument(host: host.address.address, port: host.port),
    ];
    final encodedArgs = encodeRunArguments(effectiveArguments);
    return [
      for (final MapEntry(:key, :value) in _fields.entries) '$key=$value\n',
      if (host != null) 'host=${host.address.address}:${host.port}\n',
      if (host != null && hostTlsSha256 != null) 'host_tls=$hostTlsSha256\n',
      if (encodedArgs != null) 'args=$encodedArgs\n',
    ].join();
  }

  /// The launcher's argv tokens for this identity and the host listener on
  /// [hostPort], plus `--ctr-args=` when [arguments] or [hybrid] is non-empty.
  ///
  /// Linked fields (`compatibility` and `mode` always, and `fixture` and
  /// `build_id` when [isSplitJit] is `false`) are omitted because the launcher
  /// backfills them from its embedded build identity.
  ///
  /// When [hybrid] is set, [hybridHost] defaults to
  /// [HybridLaunchOptions.peerHost] (`peer`), which the console launcher
  /// expands from the connected host's IPv4 address (`ResolveHybridPeerArg`).
  List<String> launcherArguments(
    int hostPort, {
    String? hybridHost,
    bool isSplitJit = false,
  }) {
    final fields = _fields;
    final effectiveArguments = [
      ...arguments,
      if (hybrid != null)
        hybrid!.toArgument(
          host: hybridHost ?? HybridLaunchOptions.peerHost,
          port: hostPort,
        ),
    ];
    final encodedArgs = encodeRunArguments(effectiveArguments);
    return [
      for (final key in [
        'schema',
        'run_id',
        'artifact_sha256',
        'environment',
        if (isSplitJit) ...const ['fixture', 'build_id'],
      ])
        '--ctr-run=$key=${fields[key]}',
      '--ctr-host-port=$hostPort',
      if (hostTlsSha256 != null) '--ctr-host-tls=$hostTlsSha256',
      if (encodedArgs != null) '--ctr-args=$encodedArgs',
      if (vmService case final service?) ...[
        '--ctr-vm-service=${service.port}',
        if (service.stayResident) '--ctr-stay-resident',
      ],
    ];
  }

  /// Whether the `begin` record [record] carries exactly this identity, with
  /// every field equal in value and JSON type.
  bool matchesBegin(Map<String, Object?> record) =>
      _fields.entries.every((field) => record[field.key] == field.value);
}

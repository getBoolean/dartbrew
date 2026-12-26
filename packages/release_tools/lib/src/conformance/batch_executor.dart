import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartbrew/native_build.dart'
    show ctrDebugInfoOption, packageNamePattern;
import 'package:path/path.dart' as p;

import 'batch_harness.dart';
import 'bounded_file.dart';
import 'models.dart';
import 'qualification.dart' show isRunId;

/// Maximum allowed batch size to prevent resource exhaustion.
const int maxBatchSize = 500;

/// Maximum allowed per-test timeout in seconds (1 hour).
const int maxPerTestTimeoutSeconds = 3600;

/// Maximum allowed batch or build timeout in seconds (2 hours).
const int maxBatchTimeoutSeconds = 7200;

/// Thrown when a conformance batch fails due to host/CLI/device infrastructure
/// rather than a test compile error or runtime crash (must fail fast without
/// bisecting the batch).
final class ConformanceInfrastructureException implements Exception {
  const ConformanceInfrastructureException(this.message);

  final String message;

  @override
  String toString() => 'ConformanceInfrastructureException: $message';
}

/// Configuration for a single conformance runner invocation.
final class ConformanceRunConfig {
  const ConformanceRunConfig({
    required this.dartSdk,
    required this.suites,
    required this.mode,
    required this.environment,
    this.statusFilePath,
    this.inventoryPath,
    this.progressFile,
    this.resumeFrom,
    this.reportOnly = false,
    this.ctrSdkPath,
    this.dartbrewExecutable,
    this.dartbrewScript,
    this.azaharPath,
    this.deviceIp,
    this.paired = false,
    this.hostPort,
    this.shardIndex = 1,
    this.shardCount = 1,
    this.batchSize = 40,
    this.perTestTimeout = const Duration(seconds: 15),
    this.batchTimeout = const Duration(seconds: 180),
    this.buildTimeout = const Duration(seconds: 300),
  });

  final Directory dartSdk;
  final List<String> suites;
  final ConformanceMode mode;
  final ConformanceEnvironment environment;
  final String? statusFilePath;
  final String? inventoryPath;
  final File? progressFile;
  final File? resumeFrom;
  final bool reportOnly;
  final String? ctrSdkPath;
  final String? dartbrewExecutable;
  final String? dartbrewScript;
  final String? azaharPath;
  final String? deviceIp;
  final bool paired;
  final int? hostPort;
  final int shardIndex;
  final int shardCount;
  final int batchSize;
  final Duration perTestTimeout;
  final Duration batchTimeout;
  final Duration buildTimeout;
}

/// Typed outcome returned by a [BatchExecutor] for one batch execution.
sealed class BatchExecutionOutcome {
  const BatchExecutionOutcome({required this.events, this.diagnostic = ''});

  /// Authenticated `CTR_CONFORMANCE` events emitted prior to exit/crash/timeout.
  final List<BatchEvent> events;

  /// Bounded diagnostic text captured from stdout/stderr for reporting.
  final String diagnostic;
}

/// The batch compiled and executed cleanly to `batch_done`.
final class BatchCompleted extends BatchExecutionOutcome {
  const BatchCompleted({required super.events, super.diagnostic, this.receipt});
  final BatchReceipt? receipt;
}

/// Some pinned SDK programs intentionally terminate the whole process from
/// inside their main function. They cannot issue a harness end event.
/// A matching start, explicit exit(0) and a clean device verdict are required.
final class BatchProcessExit extends BatchExecutionOutcome {
  const BatchProcessExit._({required super.events, required this.receipt});
  final BatchReceipt receipt;
}

BatchProcessExit? verifiedProcessExit({
  required TestCase test,
  required BatchExecutionOutcome execution,
  required int exitCode,
  required String output,
}) {
  if (!test.expectsExitZero || execution is! BatchCrashed || exitCode != 0) {
    return null;
  }
  if (execution.events case [
    BatchTestStart(index: 0, :final id),
  ] when id == test.id) {
    if (_lastRecord(output) case {'exit_code': final int code} when code == 0) {
      try {
        return BatchProcessExit._(
          events: execution.events,
          receipt: readDeviceReceipt(output, 1),
        );
      } on FormatException {
        return null;
      }
    }
  }
  return null;
}

/// The batch failed during compilation, snapshot generation, or linking.
final class BatchCompileFailed extends BatchExecutionOutcome {
  const BatchCompileFailed({super.diagnostic})
    : super(events: const <BatchEvent>[]);
}

/// The batch compiled and started but terminated abnormally before `batch_done`.
final class BatchCrashed extends BatchExecutionOutcome {
  const BatchCrashed({required super.events, super.diagnostic});
}

/// The batch exceeded its outer execution timeout before completing.
final class BatchTimedOut extends BatchExecutionOutcome {
  const BatchTimedOut({required super.events, super.diagnostic});
}

/// Strategy interface that compiles and executes a generated conformance batch.
abstract interface class BatchExecutor {
  Future<BatchExecutionOutcome> executeBatch({
    required List<TestCase> tests,
    required Directory workspace,
    required File entrypoint,
    required String batchToken,
    required ConformanceRunConfig config,
  });
}

final RegExp _ipv4OctetPattern = RegExp(r'^(?:0|[1-9][0-9]{0,2})$');

/// Strictly validates a dotted-decimal IPv4 address for `--ip`.
///
/// Rejects leading/trailing whitespace, signs (`+`/`-`), leading zeros, and
/// out-of-range octets so untrusted strings cannot inject CLI flags.
bool isValidIpv4(String value) {
  final parts = value.split('.');
  if (parts.length != 4) return false;
  for (final part in parts) {
    if (!_ipv4OctetPattern.hasMatch(part)) return false;
    final octet = int.parse(part);
    if (octet > 255) return false;
  }
  return true;
}

/// Validates [config] bounds and subprocess option safety.
///
/// Throws [FormatException] or [ArgumentError] on invalid values.
void validateRunConfig(ConformanceRunConfig config) {
  if (config.reportOnly &&
      (config.progressFile != null ||
          config.inventoryPath == null ||
          config.environment == ConformanceEnvironment.host)) {
    throw const FormatException(
      '--report-only requires a device --inventory and cannot write --progress.',
    );
  }
  if (config.resumeFrom case final input?) {
    if (config.inventoryPath == null ||
        config.ctrSdkPath == null ||
        config.environment == ConformanceEnvironment.host) {
      throw const FormatException(
        '--resume-from requires a device environment, --inventory and --ctr-sdk.',
      );
    }
    if (config.progressFile case final output?) {
      if (p.equals(input.absolute.path, output.absolute.path) ||
          (output.existsSync() &&
              FileSystemEntity.identicalSync(input.path, output.path))) {
        throw const FormatException(
          'Use separate --resume-from and --progress files.',
        );
      }
    }
  }
  if (config.paired && config.environment != ConformanceEnvironment.hardware) {
    throw const FormatException('--link requires --environment hardware.');
  }
  final port = config.hostPort;
  if (port != null &&
      (port < 1 ||
          port > 65535 ||
          config.environment == ConformanceEnvironment.host)) {
    throw const FormatException(
      '--host-port requires a device run and a port from 1 to 65535.',
    );
  }
  if (config.shardCount < 1 ||
      config.shardIndex < 1 ||
      config.shardIndex > config.shardCount) {
    throw ArgumentError(
      'Invalid shard ${config.shardIndex}/${config.shardCount}.',
    );
  }
  if (config.batchSize < 1 || config.batchSize > maxBatchSize) {
    throw ArgumentError(
      'batchSize must be between 1 and $maxBatchSize, got ${config.batchSize}.',
    );
  }
  if (config.perTestTimeout.inSeconds < 1 ||
      config.perTestTimeout.inSeconds > maxPerTestTimeoutSeconds) {
    throw ArgumentError(
      'perTestTimeout must be between 1s and ${maxPerTestTimeoutSeconds}s.',
    );
  }
  if (config.batchTimeout.inSeconds < 1 ||
      config.batchTimeout.inSeconds > maxBatchTimeoutSeconds) {
    throw ArgumentError(
      'batchTimeout must be between 1s and ${maxBatchTimeoutSeconds}s.',
    );
  }
  if (config.buildTimeout.inSeconds < 1 ||
      config.buildTimeout.inSeconds > maxBatchTimeoutSeconds) {
    throw ArgumentError(
      'buildTimeout must be between 1s and ${maxBatchTimeoutSeconds}s.',
    );
  }
  if (config.deviceIp != null) {
    if (config.environment != ConformanceEnvironment.hardware) {
      throw const FormatException(
        'deviceIp is only valid when environment is hardware.',
      );
    }
    if (!isValidIpv4(config.deviceIp!)) {
      throw FormatException(
        'Invalid IPv4 address for deviceIp: "${config.deviceIp}".',
      );
    }
  }
  _validateOptionalPath(config.ctrSdkPath, 'ctrSdkPath');
  _validateOptionalPath(config.azaharPath, 'azaharPath');
  _validateOptionalPath(config.dartbrewExecutable, 'dartbrewExecutable');
  _validateOptionalPath(config.dartbrewScript, 'dartbrewScript');
}

void _validateOptionalPath(String? value, String label) {
  if (value == null) return;
  if (value.isEmpty) {
    throw FormatException('$label must not be empty.');
  }
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) {
      throw FormatException('Control character in $label.');
    }
  }
}

bool _isSafePackageUri(String value) {
  if (value.isEmpty || value.startsWith('/') || value.contains('\\')) {
    return false;
  }
  if (value.contains(':') ||
      value.contains('%') ||
      value.contains('?') ||
      value.contains('#')) {
    return false;
  }
  for (final unit in value.codeUnits) {
    if (unit < 0x20 || unit == 0x7F) return false;
  }
  final segments = value.split('/');
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    final isTrailingSlash = i == segments.length - 1 && segment.isEmpty;
    if (isTrailingSlash) continue;
    if (segment.isEmpty || segment == '.' || segment == '..') return false;
  }
  return true;
}

String? _safeLocalFilePath(Uri uri) {
  if (uri.scheme != 'file') return null;
  if (uri.hasAuthority && uri.host.isNotEmpty) return null;
  if (uri.hasQuery || uri.hasFragment) return null;
  try {
    return uri.toFilePath(windows: Platform.isWindows);
  } on UnsupportedError {
    return null;
  } on ArgumentError {
    return null;
  }
}

/// Writes `pubspec.yaml` and `.dart_tool/package_config.json` inside
/// [workspace], resolving upstream SDK packages (such as `expect`,
/// `async_helper`, `smith`, and `meta`) strictly within [dartSdk].
Future<File> writeBatchWorkspace({
  required Directory dartSdk,
  required Directory workspace,
}) async {
  if (!await dartSdk.exists()) {
    throw FileSystemException('Dart SDK directory not found', dartSdk.path);
  }
  final canonicalSdk = await dartSdk.resolveSymbolicLinks();
  final packages = <Map<String, Object?>>[];
  final seen = <String>{};

  final sdkConfig = File(
    p.join(canonicalSdk, '.dart_tool', 'package_config.json'),
  );
  if (await sdkConfig.exists()) {
    final resolvedConfigPath = await sdkConfig.resolveSymbolicLinks();
    if (!isWithinDirectory(canonicalSdk, resolvedConfigPath)) {
      throw FormatException(
        'SDK package_config.json escapes Dart SDK root: $resolvedConfigPath',
      );
    }
    final decoded = jsonDecode(
      await readBoundedTextFile(File(resolvedConfigPath)),
    );
    if (decoded is Map<String, Object?>) {
      final entries = decoded['packages'];
      final baseUri = Uri.directory(p.dirname(resolvedConfigPath));
      if (entries is List<Object?>) {
        for (final entry in entries) {
          if (entry is! Map<String, Object?>) continue;
          final name = entry['name'];
          final rootUriRaw = entry['rootUri'];
          if (name is! String || rootUriRaw is! String) continue;
          // The SDK map includes samples whose names are not accepted by
          // dartbrew. Tests importing an omitted package still fail to build.
          if (!packageNamePattern.hasMatch(name) || seen.contains(name)) {
            continue;
          }

          final Uri resolvedRoot;
          try {
            resolvedRoot = baseUri.resolve(rootUriRaw);
          } on FormatException {
            continue;
          }
          final rootPath = _safeLocalFilePath(resolvedRoot);
          if (rootPath == null) continue;
          // Enforce lexical containment before touching the filesystem so
          // escaping or remote paths are never probed via exists()/stat().
          final lexicalRoot = p.normalize(p.absolute(rootPath));
          if (!isWithinDirectory(canonicalSdk, lexicalRoot)) continue;

          final rootDir = Directory(lexicalRoot);
          if (!await rootDir.exists()) continue;
          final canonicalRoot = await rootDir.resolveSymbolicLinks();
          if (!isWithinDirectory(canonicalSdk, canonicalRoot)) continue;

          final packageUriRaw = entry['packageUri'];
          final packageUri = packageUriRaw is String ? packageUriRaw : 'lib/';
          if (!_isSafePackageUri(packageUri)) continue;

          final Uri resolvedPackageUri;
          try {
            resolvedPackageUri = Uri.directory(
              canonicalRoot,
            ).resolve(packageUri);
          } on FormatException {
            continue;
          }
          final packagePath = _safeLocalFilePath(resolvedPackageUri);
          if (packagePath == null) continue;
          final lexicalPackageDir = p.normalize(p.absolute(packagePath));
          if (!isWithinDirectory(canonicalSdk, lexicalPackageDir) ||
              !isWithinDirectory(canonicalRoot, lexicalPackageDir)) {
            continue;
          }
          final packageDir = Directory(lexicalPackageDir);
          if (!await packageDir.exists()) continue;
          final canonicalPackageDir = await packageDir.resolveSymbolicLinks();
          if (!isWithinDirectory(canonicalSdk, canonicalPackageDir) ||
              !isWithinDirectory(canonicalRoot, canonicalPackageDir)) {
            continue;
          }

          seen.add(name);
          packages.add(<String, Object?>{
            'name': name,
            'rootUri': Uri.directory(canonicalRoot).toString(),
            'packageUri': packageUri,
            if (entry['languageVersion'] is String)
              'languageVersion': entry['languageVersion'],
          });
        }
      }
    }
  }

  for (final rootRelative in const ['pkg', 'third_party/pkg']) {
    final directory = Directory(p.join(canonicalSdk, rootRelative));
    if (!await directory.exists()) continue;
    final canonicalRootDir = await directory.resolveSymbolicLinks();
    if (!isWithinDirectory(canonicalSdk, canonicalRootDir)) continue;

    await for (final entity in Directory(
      canonicalRootDir,
    ).list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (!packageNamePattern.hasMatch(name) || seen.contains(name)) continue;
      final canonicalPackageDir = await entity.resolveSymbolicLinks();
      if (!isWithinDirectory(canonicalSdk, canonicalPackageDir)) continue;

      final libDir = Directory(p.join(canonicalPackageDir, 'lib'));
      if (!await libDir.exists()) continue;
      final canonicalLibDir = await libDir.resolveSymbolicLinks();
      if (!isWithinDirectory(canonicalSdk, canonicalLibDir)) continue;

      seen.add(name);
      packages.add(<String, Object?>{
        'name': name,
        'rootUri': Uri.directory(canonicalPackageDir).toString(),
        'packageUri': 'lib/',
      });
    }
  }

  if (!seen.contains('ctr_conformance_batch')) {
    packages.add(<String, Object?>{
      'name': 'ctr_conformance_batch',
      'rootUri': '../',
      'packageUri': 'lib/',
    });
  }

  final pubspec = File(p.join(workspace.path, 'pubspec.yaml'));
  if (!await pubspec.exists()) {
    await pubspec.writeAsString(
      'name: ctr_conformance_batch\n'
      'publish_to: none\n'
      'environment:\n'
      "  sdk: '>=3.0.0 <4.0.0'\n",
    );
  }

  final dartToolDirectory = Directory(p.join(workspace.path, '.dart_tool'));
  await dartToolDirectory.create(recursive: true);
  final packageConfigFile = File(
    p.join(dartToolDirectory.path, 'package_config.json'),
  );
  final payload = <String, Object?>{'configVersion': 2, 'packages': packages};
  await packageConfigFile.writeAsString(
    '${const JsonEncoder.withIndent('  ').convert(payload)}\n',
  );
  return packageConfigFile;
}

/// Builds the exact `dartbrew` argv for a non-host conformance batch run.
///
/// Exposed for unit testing of CLI parity (`-d azahar`, `-d console`,
/// `-d <ipv4>`, `--packages`, `--mode`, `--timeout`).
List<String> buildDartbrewBatchArgs({
  required File entrypoint,
  required String packageConfigPath,
  required ConformanceRunConfig config,
  TestCase? profile,
}) {
  validateRunConfig(config);
  final deviceTarget = switch (config.environment) {
    ConformanceEnvironment.azahar => 'azahar',
    ConformanceEnvironment.hardware => config.deviceIp ?? 'console',
    ConformanceEnvironment.host => throw ArgumentError(
      'Host environment does not invoke dartbrew.',
    ),
  };
  return <String>[
    'run',
    '--verdict',
    if (config.paired) '--link',
    if (config.hostPort case final port?) ...['--host-port', '$port'],
    if (config.inventoryPath != null) config.mode.configurationDefine,
    if (profile?.enableAsserts ?? true)
      '--enable-asserts'
    else
      '--no-enable-asserts',
    if (profile != null) ...[
      for (final flag in profile.vmOptions)
        if (flag != ctrDebugInfoOption || config.mode == ConformanceMode.aot)
          '--vm-option=$flag',
      ...profile.sharedOptions,
    ],
    '--mode',
    config.mode.name,
    '-d',
    deviceTarget,
    '--packages',
    packageConfigPath,
    if (config.ctrSdkPath != null) ...['--sdk', config.ctrSdkPath!],
    if (config.azaharPath != null) ...['--azahar', config.azaharPath!],
    '--timeout',
    '${config.batchTimeout.inSeconds}',
    entrypoint.path,
  ];
}

/// A zero exit from the child harness alone does not establish that the
/// launcher finished cleaning up or that dartbrew identified the artifact.
Object? _lastRecord(String output) {
  final last = const LineSplitter().convert(output.trimRight()).lastOrNull;
  if (last == null) return null;
  try {
    return jsonDecode(last);
  } on FormatException {
    return null;
  }
}

BatchReceipt readDeviceReceipt(String output, int count) {
  if (_lastRecord(output)
      case {
        'outcome': 'pass',
        'reason': null,
        'run_id': final String id,
        'artifact_sha256': final String digest,
        'sdk_manifest_sha256': final String sdk,
      }
      when RegExp(r'^[a-f0-9]{32}$').hasMatch(id) &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(sdk) &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
    return (
      runId: id,
      artifactSha256: digest,
      sdkManifestSha256: sdk,
      count: count,
    );
  }
  throw const ConformanceInfrastructureException(
    'Missing or invalid final dartbrew device verdict.',
  );
}

final RegExp _stageBuildFailurePattern = RegExp(
  r'\b(?:packages|kernel|snapshot|assemble-[a-z0-9_-]+|link|soft-math)\s+failed\s*\(',
);

/// Classifies a subprocess run of `dartbrew` into a typed
/// [BatchExecutionOutcome], throwing [ConformanceInfrastructureException] on
/// CLI/configuration/device setup errors so they fail fast instead of bisecting.
BatchExecutionOutcome classifyDartbrewResult({
  required int exitCode,
  required bool timedOut,
  required List<BatchEvent> events,
  required int expectedTestCount,
  required String diagnostic,
}) {
  final hasDone = events.any(
    (event) => event is BatchDoneEvent && event.count == expectedTestCount,
  );
  final hasStart = events.any((event) => event is BatchTestStart);
  final trimmed = _trimDiagnostic(diagnostic);

  if (diagnostic.contains('Could not confirm the return to dartbrew-link') ||
      diagnostic.contains('dartbrew-link transfer failed') ||
      diagnostic.contains('dartbrew-link timed out')) {
    throw ConformanceInfrastructureException(
      'Console did not confirm the transfer or return. Stopping before the next upload.\n$trimmed',
    );
  }

  // dartbrew's own run deadline can expire before the outer build + run
  // deadline. Only its final verdict distinguishes this from a lost stream.
  final verdict = _lastRecord(diagnostic);
  final deviceTimeout = switch (verdict) {
    {
      'outcome': 'incomplete',
      'stream_end': 'userTimeout',
      'run_id': final String id,
    } =>
      exitCode == 1 && isRunId(id),
    _ => false,
  };
  if (timedOut || deviceTimeout) {
    return BatchTimedOut(events: events, diagnostic: trimmed);
  }

  if (hasDone && exitCode == 0) {
    return BatchCompleted(events: events, diagnostic: trimmed);
  }

  if (!hasStart && exitCode != 0) {
    if (exitCode == 64 || exitCode == 65 || exitCode == 78) {
      throw ConformanceInfrastructureException(
        'dartbrew exited with code $exitCode before executing tests:\n$trimmed',
      );
    }
    // A device can fail while installing OtherResources, before the first
    // test starts. An "OS Error:" in that stack is not a compiler diagnostic.
    if (verdict case {
      'outcome': 'fail',
      'run_id': final String runId,
    } when isRunId(runId)) {
      return BatchCrashed(events: events, diagnostic: trimmed);
    }
    if (_stageBuildFailurePattern.hasMatch(diagnostic) ||
        diagnostic.contains('Compile failed') ||
        diagnostic.contains('compile failed') ||
        diagnostic.contains('front_end') ||
        diagnostic.contains('gen_snapshot')) {
      return BatchCompileFailed(diagnostic: trimmed);
    }
    if (diagnostic.contains('Azahar') ||
        diagnostic.contains('No CTR device') ||
        diagnostic.contains('Could not connect') ||
        diagnostic.contains('sdk.json') ||
        diagnostic.contains('devkitARM')) {
      throw ConformanceInfrastructureException(
        'Device or toolchain setup failed before running tests:\n$trimmed',
      );
    }
    if (diagnostic.contains('Error:')) {
      return BatchCompileFailed(diagnostic: trimmed);
    }
  }

  return BatchCrashed(events: events, diagnostic: trimmed);
}

/// Default [BatchExecutor] that runs batches via subprocesses:
/// - [ConformanceEnvironment.host]: runs the harness directly on the host VM.
/// - [ConformanceEnvironment.azahar] / [ConformanceEnvironment.hardware]:
///   invokes `dartbrew run` with explicit argv (never a shell).
final class SubprocessBatchExecutor implements BatchExecutor {
  const SubprocessBatchExecutor();

  @override
  Future<BatchExecutionOutcome> executeBatch({
    required List<TestCase> tests,
    required Directory workspace,
    required File entrypoint,
    required String batchToken,
    required ConformanceRunConfig config,
  }) async {
    if (config.environment == ConformanceEnvironment.host) {
      return _executeOnHost(
        expectedTestCount: tests.length,
        profile: config.inventoryPath == null ? null : tests.first,
        workspace: workspace,
        entrypoint: entrypoint,
        batchToken: batchToken,
        config: config,
      );
    }
    return _executeViaDartbrew(
      expectedTestCount: tests.length,
      profile: config.inventoryPath == null ? null : tests.first,
      workspace: workspace,
      entrypoint: entrypoint,
      batchToken: batchToken,
      config: config,
    );
  }

  Future<BatchExecutionOutcome> _executeOnHost({
    required int expectedTestCount,
    required TestCase? profile,
    required Directory workspace,
    required File entrypoint,
    required String batchToken,
    required ConformanceRunConfig config,
  }) async {
    final packageConfigPath = p.join(
      workspace.path,
      '.dart_tool',
      'package_config.json',
    );
    final result = await _runBounded(
      Platform.resolvedExecutable,
      // The run subcommand regenerates the package map from the empty
      // pubspec, losing the SDK checkout's expect and async_helper packages.
      [
        if (profile?.enableAsserts ?? true) '--enable-asserts',
        if (config.inventoryPath != null)
          '-Dtest_runner.configuration=dartk-vm-release-${Platform.operatingSystem}',
        if (profile != null) ...[
          ...profile.vmOptions,
          ...profile.sharedOptions,
        ],
        '--packages=$packageConfigPath',
        entrypoint.path,
      ],
      workingDirectory: workspace.path,
      timeout: config.batchTimeout,
      batchToken: batchToken,
      maxEvents: expectedTestCount * 2 + 2,
    );
    final hasDone = result.events.any(
      (event) => event is BatchDoneEvent && event.count == expectedTestCount,
    );
    final hasStart = result.events.any((event) => event is BatchTestStart);
    final diagnostic = _trimDiagnostic(
      '${result.stderrDiagnostic}\n${result.stdoutDiagnostic}',
    );

    if (result.timedOut) {
      return BatchTimedOut(events: result.events, diagnostic: diagnostic);
    }
    if (hasDone && result.exitCode == 0) {
      return BatchCompleted(events: result.events, diagnostic: diagnostic);
    }
    if (!hasStart &&
        result.exitCode != 0 &&
        (result.exitCode == 254 || diagnostic.contains('Error:'))) {
      return BatchCompileFailed(diagnostic: diagnostic);
    }
    return BatchCrashed(events: result.events, diagnostic: diagnostic);
  }

  Future<BatchExecutionOutcome> _executeViaDartbrew({
    required int expectedTestCount,
    required TestCase? profile,
    required Directory workspace,
    required File entrypoint,
    required String batchToken,
    required ConformanceRunConfig config,
  }) async {
    final executable = config.dartbrewExecutable ?? Platform.resolvedExecutable;
    final arguments = <String>[];
    if (config.dartbrewExecutable == null) {
      final script = config.dartbrewScript;
      if (script == null || script.isEmpty) {
        throw const ConformanceInfrastructureException(
          'Either --dartbrew-bin or --dartbrew-script must be configured for '
          'non-host conformance runs.',
        );
      }
      // Always pass an absolute path so `dart run` can never interpret a
      // leading `-` in a relative script path as a Dart VM option.
      final absoluteScript = p.normalize(p.absolute(script));
      arguments.addAll(['run', absoluteScript]);
    }
    final packageConfigPath = p.join(
      workspace.path,
      '.dart_tool',
      'package_config.json',
    );
    arguments.addAll(
      buildDartbrewBatchArgs(
        entrypoint: entrypoint,
        profile: profile,
        packageConfigPath: packageConfigPath,
        config: config,
      ),
    );

    final result = await _runBounded(
      executable,
      arguments,
      workingDirectory: workspace.path,
      timeout: config.buildTimeout + config.batchTimeout,
      batchToken: batchToken,
      maxEvents: expectedTestCount * 2 + 2,
    );
    final classification = classifyDartbrewResult(
      exitCode: result.exitCode,
      timedOut: result.timedOut,
      events: result.events,
      expectedTestCount: expectedTestCount,
      diagnostic: '${result.stderrDiagnostic}\n${result.stdoutDiagnostic}',
    );
    if (classification is! BatchCompleted) {
      if (expectedTestCount == 1 && profile != null) {
        return verifiedProcessExit(
              test: profile,
              execution: classification,
              exitCode: result.exitCode,
              output: result.stdoutDiagnostic,
            ) ??
            classification;
      }
      return classification;
    }
    return BatchCompleted(
      events: classification.events,
      diagnostic: classification.diagnostic,
      receipt: readDeviceReceipt(result.stdoutDiagnostic, expectedTestCount),
    );
  }
}

const int _maxDiagnosticHeadBytes = 32 * 1024;
const int _maxDiagnosticTailBytes = 32 * 1024;
const int _maxProtocolLineChars = 16 * 1024;
const Duration _gracefulShutdownWindow = Duration(seconds: 3);
const Duration pipeDrainTimeout = Duration(seconds: 2);

Future<
  ({
    int exitCode,
    List<BatchEvent> events,
    String stdoutDiagnostic,
    String stderrDiagnostic,
    bool timedOut,
  })
>
_runBounded(
  String executable,
  List<String> arguments, {
  required String workingDirectory,
  required Duration timeout,
  required String batchToken,
  required int maxEvents,
}) async {
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
  );
  // Close stdin immediately so tests reading stdin observe EOF instead of hanging.
  unawaited(process.stdin.close().catchError((Object _) {}));

  final stdoutCollector = _StreamingConformanceCollector(
    process.stdout,
    batchToken: batchToken,
    maxEvents: maxEvents,
  );
  final stderrCollector = _HeadTailCollector(process.stderr);

  var timedOut = false;
  int exitCode;
  try {
    exitCode = await process.exitCode.timeout(timeout);
  } on TimeoutException {
    timedOut = true;
    exitCode = await terminateProcessTree(process);
  }

  final stdoutResult = await stdoutCollector.finish(pipeDrainTimeout);
  final stderrDiagnostic = await stderrCollector.finish(pipeDrainTimeout);
  return (
    exitCode: exitCode,
    events: stdoutResult.events,
    stdoutDiagnostic: stdoutResult.diagnostic,
    stderrDiagnostic: stderrDiagnostic,
    timedOut: timedOut,
  );
}

Future<int> terminateProcessTree(Process process) async {
  final rootPid = process.pid;
  if (Platform.isWindows) {
    // Run `taskkill /T /F` BEFORE `process.kill()` so the parent PID is still
    // alive and owns its descendant tree (`azahar`, `gen_snapshot`, `gcc`).
    try {
      await Process.run('taskkill', [
        '/T',
        '/F',
        '/PID',
        '$rootPid',
      ]).timeout(const Duration(seconds: 3));
    } on Object {
      // Fall back to direct kill below.
    }
    process.kill(ProcessSignal.sigkill);
    return process.exitCode.timeout(pipeDrainTimeout, onTimeout: () => -1);
  }

  // On POSIX, snapshot transitive descendants and their start timestamps BEFORE
  // signaling the parent so children cannot escape by reparenting to PID 1,
  // and recycled PIDs are never mistakenly SIGKILLed after the grace window.
  final beforeSnapshot = await _posixProcessSnapshot();
  final rootStartTime = beforeSnapshot[rootPid]?.startTime;
  final initialDescendants = _collectDescendants(beforeSnapshot, rootPid);
  process.kill(ProcessSignal.sigterm);
  for (final childPid in initialDescendants.keys) {
    Process.killPid(childPid, ProcessSignal.sigterm);
  }

  var parentTimedOut = false;
  int exitCode;
  try {
    exitCode = await process.exitCode.timeout(_gracefulShutdownWindow);
  } on TimeoutException {
    parentTimedOut = true;
    exitCode = -1;
  }

  final afterSnapshot = await _posixProcessSnapshot();
  final surviving = selectSurvivingPosixDescendants(
    rootPid: rootPid,
    rootStartTime: rootStartTime,
    parentStillAlive: parentTimedOut,
    initialDescendants: initialDescendants,
    afterSnapshot: afterSnapshot,
  );
  for (final childPid in surviving) {
    Process.killPid(childPid, ProcessSignal.sigkill);
  }
  if (parentTimedOut) {
    process.kill(ProcessSignal.sigkill);
    exitCode = await process.exitCode.timeout(
      pipeDrainTimeout,
      onTimeout: () => -1,
    );
  }
  return exitCode;
}

/// Process table entry parsed from POSIX `ps -eo pid=,ppid=,lstart=`.
typedef PosixProcessInfo = ({int ppid, String startTime});

/// Selects descendant PIDs safe to `SIGKILL` after the graceful shutdown window:
/// - Pre-`SIGTERM` descendants are included only if still present in
///   [afterSnapshot] with the exact same `startTime` (preventing PID-reuse kills).
/// - Newly spawned descendants of [rootPid] are walked only when
///   [parentStillAlive] is true AND [rootPid]'s `startTime` still matches
///   [rootStartTime] (preventing post-reap `rootPid` reuse walks).
Set<int> selectSurvivingPosixDescendants({
  required int rootPid,
  required String? rootStartTime,
  required bool parentStillAlive,
  required Map<int, String> initialDescendants,
  required Map<int, PosixProcessInfo> afterSnapshot,
}) {
  final toKill = <int>{};
  for (final entry in initialDescendants.entries) {
    final after = afterSnapshot[entry.key];
    if (after != null && after.startTime == entry.value) {
      toKill.add(entry.key);
    }
  }
  if (parentStillAlive &&
      rootStartTime != null &&
      afterSnapshot[rootPid]?.startTime == rootStartTime) {
    toKill.addAll(_collectDescendants(afterSnapshot, rootPid).keys);
  }
  return toKill;
}

Map<int, String> _collectDescendants(
  Map<int, PosixProcessInfo> snapshot,
  int rootPid,
) {
  final childrenByParent = <int, List<int>>{};
  for (final entry in snapshot.entries) {
    childrenByParent
        .putIfAbsent(entry.value.ppid, () => <int>[])
        .add(entry.key);
  }
  final descendants = <int, String>{};
  final queue = <int>[rootPid];
  while (queue.isNotEmpty) {
    final current = queue.removeLast();
    for (final child in childrenByParent[current] ?? const <int>[]) {
      if (child <= 0 || child == rootPid) continue;
      final info = snapshot[child];
      if (info != null && !descendants.containsKey(child)) {
        descendants[child] = info.startTime;
        queue.add(child);
      }
    }
  }
  return descendants;
}

final RegExp _psLinePattern = RegExp(r'^\s*(\d+)\s+(\d+)\s+(.+?)\s*$');

/// Snapshots PID, PPID, and start timestamp via POSIX `ps -eo pid=,ppid=,lstart=`.
Future<Map<int, PosixProcessInfo>> _posixProcessSnapshot() async {
  final ProcessResult result;
  try {
    result = await Process.run(
      'ps',
      ['-eo', 'pid=,ppid=,lstart='],
      environment: const {'LC_ALL': 'C'},
    ).timeout(const Duration(seconds: 2));
  } on Object {
    return const <int, PosixProcessInfo>{};
  }
  if (result.exitCode != 0) return const <int, PosixProcessInfo>{};
  final snapshot = <int, PosixProcessInfo>{};
  for (final line in const LineSplitter().convert(result.stdout as String)) {
    final match = _psLinePattern.firstMatch(line);
    if (match == null) continue;
    final pid = int.tryParse(match.group(1)!);
    final ppid = int.tryParse(match.group(2)!);
    final startTime = match.group(3)!;
    if (pid == null || ppid == null || pid <= 0) continue;
    snapshot[pid] = (ppid: ppid, startTime: startTime);
  }
  return snapshot;
}

/// Streams stdout line-by-line so `CTR_CONFORMANCE` events are parsed
/// incrementally regardless of total stdout volume, while capping diagnostic
/// retention to bounded head + tail buffers.
final class _StreamingConformanceCollector {
  _StreamingConformanceCollector(
    Stream<List<int>> stream, {
    required String batchToken,
    required this.maxEvents,
  }) : _parser = BatchOutputParser(batchToken) {
    _subscription = stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(_onChunk, onDone: _onDone, onError: (_) => _onDone());
  }

  final BatchOutputParser _parser;
  final int maxEvents;
  final List<BatchEvent> _events = <BatchEvent>[];
  final _HeadTailBuffer _diagnostic = _HeadTailBuffer();
  final StringBuffer _currentLine = StringBuffer();
  bool _lineOverflowed = false;
  final Completer<void> _done = Completer<void>();
  late final StreamSubscription<String> _subscription;

  void _onChunk(String chunk) {
    _diagnostic.add(chunk);
    var start = 0;
    while (true) {
      final newline = chunk.indexOf('\n', start);
      if (newline == -1) {
        _appendLinePiece(chunk.substring(start));
        break;
      }
      _appendLinePiece(chunk.substring(start, newline));
      _flushLine();
      start = newline + 1;
    }
  }

  void _appendLinePiece(String piece) {
    if (_lineOverflowed) return;
    if (_currentLine.length + piece.length > _maxProtocolLineChars) {
      _lineOverflowed = true;
      _currentLine.clear();
      return;
    }
    _currentLine.write(piece);
  }

  void _flushLine() {
    if (!_lineOverflowed &&
        _currentLine.isNotEmpty &&
        _events.length < maxEvents) {
      final parsed = _parser.parse(_currentLine.toString());
      if (parsed != null) {
        _events.add(parsed);
      }
    }
    _currentLine.clear();
    _lineOverflowed = false;
  }

  void _onDone() {
    _flushLine();
    if (!_done.isCompleted) _done.complete();
  }

  Future<({List<BatchEvent> events, String diagnostic})> finish(
    Duration drainTimeout,
  ) async {
    try {
      await _done.future.timeout(drainTimeout);
    } on TimeoutException {
      await _subscription.cancel();
      _flushLine();
    }
    return (
      events: List<BatchEvent>.unmodifiable(_events),
      diagnostic: _diagnostic.build(),
    );
  }
}

/// Collects UTF-8 subprocess output up to [maxBytes] and stops waiting if a
/// surviving grandchild keeps the pipe open past [drainTimeout].
final class BoundedStringCollector {
  BoundedStringCollector(Stream<List<int>> stream, {required this.maxBytes}) {
    _subscription = stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          _add,
          onDone: () {
            if (!_done.isCompleted) _done.complete();
          },
          onError: (_) {
            _truncated = true;
            if (!_done.isCompleted) _done.complete();
          },
        );
  }

  final int maxBytes;
  final StringBuffer _buffer = StringBuffer();
  int _length = 0;
  bool _truncated = false;
  final Completer<void> _done = Completer<void>();
  late final StreamSubscription<String> _subscription;

  void _add(String chunk) {
    if (chunk.isEmpty || _length >= maxBytes) {
      if (chunk.isNotEmpty) _truncated = true;
      return;
    }
    final remaining = maxBytes - _length;
    if (chunk.length <= remaining) {
      _buffer.write(chunk);
      _length += chunk.length;
    } else {
      _buffer.write(chunk.substring(0, remaining));
      _length = maxBytes;
      _truncated = true;
    }
  }

  Future<({String text, bool truncated})> finish(Duration drainTimeout) async {
    try {
      await _done.future.timeout(drainTimeout);
    } on TimeoutException {
      _truncated = true;
      await _subscription.cancel();
    }
    return (text: _buffer.toString(), truncated: _truncated);
  }
}

final class _HeadTailCollector {
  _HeadTailCollector(Stream<List<int>> stream) {
    _subscription = stream
        .transform(const Utf8Decoder(allowMalformed: true))
        .listen(
          _buffer.add,
          onDone: () {
            if (!_done.isCompleted) _done.complete();
          },
          onError: (_) {
            if (!_done.isCompleted) _done.complete();
          },
        );
  }

  final _HeadTailBuffer _buffer = _HeadTailBuffer();
  final Completer<void> _done = Completer<void>();
  late final StreamSubscription<String> _subscription;

  Future<String> finish(Duration drainTimeout) async {
    try {
      await _done.future.timeout(drainTimeout);
    } on TimeoutException {
      await _subscription.cancel();
    }
    return _buffer.build();
  }
}

/// Retains at most [_maxDiagnosticHeadBytes] from the start and
/// [_maxDiagnosticTailBytes] from the end so neither early nor late errors
/// are lost when a subprocess produces large output.
final class _HeadTailBuffer {
  final StringBuffer _head = StringBuffer();
  int _headLength = 0;
  String _tail = '';
  bool _truncated = false;

  void add(String chunk) {
    if (chunk.isEmpty) return;
    if (_headLength < _maxDiagnosticHeadBytes) {
      final remaining = _maxDiagnosticHeadBytes - _headLength;
      if (chunk.length <= remaining) {
        _head.write(chunk);
        _headLength += chunk.length;
        return;
      }
      _head.write(chunk.substring(0, remaining));
      _headLength = _maxDiagnosticHeadBytes;
      _appendTail(chunk.substring(remaining));
      return;
    }
    _appendTail(chunk);
  }

  void _appendTail(String piece) {
    _truncated = true;
    final combined = '$_tail$piece';
    if (combined.length > _maxDiagnosticTailBytes) {
      _tail = combined.substring(combined.length - _maxDiagnosticTailBytes);
    } else {
      _tail = combined;
    }
  }

  String build() {
    if (!_truncated) return _head.toString();
    return '${_head.toString()}\n... [output truncated] ...\n$_tail';
  }
}

String _trimDiagnostic(String text) {
  final trimmed = text.trim();
  if (trimmed.length <= 2048) return trimmed;
  return '${trimmed.substring(0, 1024)}\n...\n${trimmed.substring(trimmed.length - 1024)}';
}

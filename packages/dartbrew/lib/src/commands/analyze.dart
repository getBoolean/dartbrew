import 'dart:io';

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:path/path.dart' as p;

import '../cache/cache.dart';
import '../process/process.dart';
import '../sdk/sdk.dart';

/// Manifest prefix for staged CTR analyzer SDK library assets.
const ctrSdkLibPrefix = 'ctr-sdk-lib/';

/// Manifest key for the CTR analyzer SDK version file.
const ctrSdkVersionAsset = 'ctr-sdk-lib/version';

/// Manifest key for the filtered CTR `libraries.dart` metadata file.
const ctrSdkLibrariesAsset =
    'ctr-sdk-lib/lib/_internal/sdk_library_metadata/lib/libraries.dart';

const _analysisServerMarkers = [
  'bin/snapshots/analysis_server_aot.dart.snapshot',
  'bin/snapshots/analysis_server.dart.snapshot',
];

/// Result of splitting dartbrew-owned options from arguments forwarded to
/// `dart analyze`.
final class ParsedAnalyzeArguments {
  final bool useHost;
  final String? sdkOverride;
  final bool isHelp;
  final bool hasExplicitSdkPath;
  final List<String> forwardedArgs;

  const ParsedAnalyzeArguments({
    required this.useHost,
    required this.sdkOverride,
    required this.isHelp,
    required this.hasExplicitSdkPath,
    required this.forwardedArgs,
  });
}

/// Parses arguments passed to `dartbrew analyze`.
///
/// Before `--`, strips `--host` and `--sdk <dir>` / `--sdk=<dir>`, detects
/// `-h`/`--help` and `--sdk-path` / `--sdk-path=<dir>`, and forwards all other
/// arguments verbatim. `--` and everything following it are forwarded verbatim.
///
/// Throws a [UsageException] when `--sdk` is missing a value or is empty.
ParsedAnalyzeArguments parseAnalyzeArguments(
  List<String> arguments,
  String usage,
) {
  var useHost = false;
  String? sdkOverride;
  var isHelp = false;
  var hasExplicitSdkPath = false;
  final forwarded = <String>[];

  for (var i = 0; i < arguments.length; i++) {
    final arg = arguments[i];
    if (arg == '--') {
      forwarded.addAll(arguments.sublist(i));
      break;
    }
    if (arg == '--host') {
      useHost = true;
      continue;
    }
    if (arg == '--sdk') {
      if (i + 1 >= arguments.length || arguments[i + 1].isEmpty) {
        throw UsageException('--sdk requires a non-empty directory.', usage);
      }
      sdkOverride = arguments[++i];
      continue;
    }
    if (arg.startsWith('--sdk=')) {
      final value = arg.substring('--sdk='.length);
      if (value.isEmpty) {
        throw UsageException('--sdk requires a non-empty directory.', usage);
      }
      sdkOverride = value;
      continue;
    }
    if (arg == '-h' || arg == '--help') {
      isHelp = true;
      forwarded.add(arg);
      continue;
    }
    if (arg == '--sdk-path' || arg.startsWith('--sdk-path=')) {
      hasExplicitSdkPath = true;
      forwarded.add(arg);
      continue;
    }
    forwarded.add(arg);
  }

  return ParsedAnalyzeArguments(
    useHost: useHost,
    sdkOverride: sdkOverride,
    isHelp: isHelp,
    hasExplicitSdkPath: hasExplicitSdkPath,
    forwardedArgs: List.unmodifiable(forwarded),
  );
}

/// Materializes the sealed `ctr-sdk-lib/` analyzer overlay into [cache] (or
/// the user's `dartbrew/analyzer-sdk` cache bucket) keyed by
/// [NativeSdk.manifestSha256], and returns the overlay directory.
///
/// Throws a [FormatException] if the SDK does not ship `ctr-sdk-lib/`, if any
/// asset path under `ctr-sdk-lib/` is unexpected, or if digest verification
/// fails.
Future<Directory> materializeCtrAnalyzerSdk(
  NativeSdk sdk, {
  NativeCache? cache,
  Map<String, String>? environment,
}) async {
  final files = sdk.manifest.files;
  if (!files.containsKey(ctrSdkVersionAsset) ||
      !files.containsKey(ctrSdkLibrariesAsset)) {
    throw const FormatException(
      'SDK does not ship CTR analyzer libraries (ctr-sdk-lib/). '
      'Rebuild the SDK or pass --host.',
    );
  }
  final keys =
      files.keys.where((key) => key.startsWith(ctrSdkLibPrefix)).toList()
        ..sort();
  for (final key in keys) {
    final suffix = key.substring(ctrSdkLibPrefix.length);
    if (suffix != 'version' && !suffix.startsWith('lib/')) {
      throw FormatException('Unexpected CTR analyzer library asset path: $key');
    }
  }
  final analyzerCache =
      cache ?? NativeCache.forUserAnalyzerSdk(environment: environment);
  return analyzerCache.getOrBuild(sdk.manifestSha256, (work) async {
    for (final key in keys) {
      final suffix = key.substring(ctrSdkLibPrefix.length);
      final source = File(sdk.asset(key));
      final destination = File(p.joinAll([work.path, ...suffix.split('/')]));
      await destination.parent.create(recursive: true);
      await source.copy(destination.path);
    }
    for (final marker in _analysisServerMarkers) {
      final markerFile = File(p.joinAll([work.path, ...marker.split('/')]));
      await markerFile.parent.create(recursive: true);
      await markerFile.writeAsBytes(const <int>[], flush: true);
    }
  });
}

/// The CTR-aware `analyze` command, ready for `CommandRunner.addCommand`.
Command<int> analyzeCommand({
  ProcessStarter start = startProcess,
  String Function()? sdkDir,
  NativeCache? cache,
  Map<String, String>? environment,
}) => _AnalyzeCommand(
  start: start,
  sdkDir: sdkDir ?? _defaultSdkDirectory,
  cache: cache,
  environment: environment,
);

String _defaultSdkDirectory() => p.dirname(Platform.resolvedExecutable);

final class _AnalyzeCommand extends Command<int> {
  final ProcessStarter _start;
  final String Function() _sdkDir;
  final NativeCache? _cache;
  final Map<String, String>? _environment;

  _AnalyzeCommand({
    required ProcessStarter start,
    required String Function() sdkDir,
    required NativeCache? cache,
    required Map<String, String>? environment,
  }) : _start = start,
       _sdkDir = sdkDir,
       _cache = cache,
       _environment = environment;

  @override
  String get name => 'analyze';

  @override
  final ArgParser argParser = ArgParser.allowAnything();

  @override
  String get description =>
      'Run "dart analyze" using the CTR target SDK libraries by default.\n'
      '\n'
      'Pass --host to analyze against the bundled host Dart SDK instead, or '
      '--sdk <dir> to select the dartbrew SDK directory. All other arguments '
      'are forwarded to "dart analyze".';

  @override
  Future<int> run() async {
    final parsed = parseAnalyzeArguments(argResults!.arguments, usage);
    final directory =
        parsed.sdkOverride ?? globalSdkOption(globalResults) ?? _sdkDir();
    if (parsed.useHost || parsed.isHelp || parsed.hasExplicitSdkPath) {
      final sdk = await NativeSdk.load(directory, quick: true);
      final process = await _start(sdk.tool('dart'), [
        'analyze',
        ...parsed.forwardedArgs,
      ], mode: ProcessStartMode.inheritStdio);
      return process.exitCode;
    }
    final sdk = await NativeSdk.load(directory, quick: false);
    final overlay = await materializeCtrAnalyzerSdk(
      sdk,
      cache: _cache,
      environment: _environment,
    );
    final process = await _start(sdk.tool('dart'), [
      'analyze',
      '--sdk-path=${overlay.path}',
      ...parsed.forwardedArgs,
    ], mode: ProcessStartMode.inheritStdio);
    return process.exitCode;
  }
}

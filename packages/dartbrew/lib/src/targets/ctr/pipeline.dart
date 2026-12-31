import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../../sdk_manifest.dart' show BuildMode;
import '../../device/run_identity.dart' show BuildRecord;
import '../../process/process.dart';
import '../../process/stage_runner.dart';
import '../../sdk/devkitpro.dart';
import '../../sdk/sdk.dart';
import 'build_cache.dart';
import 'build_options.dart';
import 'elf_audit.dart' show validateSharedLibraryClosure;
import 'hooks.dart';
import 'jit_runner.dart';
import 'link_template.dart';
import 'native_build.dart';
import 'native_config.dart';
import 'native_elf.dart';
import 'native_sources.dart';
import 'project_assets.dart';
import 'project_pubspec.dart';
import 'romfs.dart';
import 'romfs_package_config.dart';
import 'smdh.dart';
import 'symbol_table.dart';
import 'toolchain_config.dart';

export '../../../sdk_manifest.dart' show BuildMode;
export 'native_sources.dart' show StagedSharedLibrary;

/// The longest fixture identity token the launcher's fixed fields hold.
const fixtureMaxLength = 64;

/// Identity tokens must match this; the launcher stores them in fixed fields.
final fixturePattern = RegExp('^[A-Za-z0-9_-]{1,$fixtureMaxLength}\$');

/// The fixture identity token for [entry] in [project]: the pubspec `name`,
/// or the entry file's base name when there is no pubspec name, reduced to
/// [fixturePattern].
String fixtureFor(String project, String entry) {
  var token = (readPubspecName(project) ?? p.basenameWithoutExtension(entry))
      .replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  if (token.length > fixtureMaxLength) {
    token = token.substring(0, fixtureMaxLength);
  }
  return token.isEmpty ? 'app' : token;
}

/// The kernel compiler arguments that compile [entry] to [output] for
/// [mode], resolving packages with [packageConfig] when it exists and
/// forwarding compile-time [defines], [enableAsserts], [verbosity],
/// [nativeAssets], and [writeNativeSymbols].
List<String> kernelArguments(
  NativeSdk sdk, {
  required BuildMode mode,
  required File packageConfig,
  required String output,
  required String entry,
  bool linkPlatform = true,
  Map<String, String> defines = const {},
  bool enableAsserts = false,
  List<String> experiments = const [],
  String? verbosity,
  String? nativeAssets,
  String? writeNativeSymbols,
  String? depfile,
}) => [
  if (mode == BuildMode.aot) '--aot',
  if (!linkPlatform) '--no-link-platform',
  if (enableAsserts) '--enable-asserts',
  if (experiments.isNotEmpty) '--enable-experiment=${experiments.join(',')}',
  if (verbosity != null) '--verbosity=$verbosity',
  if (nativeAssets != null) '--native-assets=$nativeAssets',
  if (writeNativeSymbols != null) '--write-native-symbols=$writeNativeSymbols',
  if (depfile != null) '--depfile=$depfile',
  '--platform=${sdk.asset(sdk.manifest.runtime.platform)}',
  if (packageConfig.existsSync()) '--packages=${packageConfig.path}',
  for (final MapEntry(:key, :value) in defines.entries) '-D$key=$value',
  '--output=$output',
  entry,
];

/// Inputs for one kernel compilation step performed by a [KernelCompiler].
final class KernelCompileRequest {
  final BuildMode mode;
  final File packageConfig;
  final String output;
  final String entry;
  final bool linkPlatform;
  final BuildOptions options;
  final String? nativeAssets;
  final String? writeNativeSymbols;
  final String? depfile;
  final String stage;

  const KernelCompileRequest({
    required this.mode,
    required this.packageConfig,
    required this.output,
    required this.entry,
    this.linkPlatform = true,
    this.options = const BuildOptions(),
    this.nativeAssets,
    this.writeNativeSymbols,
    this.depfile,
    this.stage = 'kernel',
  });
}

/// Replaces batch `ctr-kernel` execution in [buildCtrApplication].
typedef KernelCompiler = Future<void> Function(KernelCompileRequest request);

/// The inputs for building one CTR application via [buildCtrApplication].
final class CtrBuildRequest {
  final NativeSdk sdk;
  final String project;
  final String entry;
  final BuildMode mode;
  final String fixture;
  final Directory work;
  final File application;
  final bool offline;
  final bool allowSplitJit;
  final BuildOptions buildOptions;
  final ProcessStarter start;
  final StringSink? warnings;
  final Map<String, String>? environment;
  final BuildProcesses? processes;
  final DevkitPro? devkitPro;
  final ValidatedCtrBuildInputs? validatedInputs;
  final KernelCompiler? kernelCompiler;

  const CtrBuildRequest({
    required this.sdk,
    required this.project,
    required this.entry,
    required this.mode,
    required this.fixture,
    required this.work,
    required this.application,
    this.offline = false,
    this.allowSplitJit = false,
    this.buildOptions = const BuildOptions(),
    this.start = startProcess,
    this.warnings,
    this.environment,
    this.processes,
    this.devkitPro,
    this.validatedInputs,
    this.kernelCompiler,
  });
}

/// The payload produced by [buildCtrApplication] for launch transports.
sealed class CtrLaunchArtifact {
  const CtrLaunchArtifact();
}

/// A standalone `.3dsx` executable containing the app (AOT or embedded JIT).
final class EmbeddedAppArtifact extends CtrLaunchArtifact {
  const EmbeddedAppArtifact();
}

/// A split JIT build pairing a cached `platform.dill` runner `.3dsx` with an
/// unlinked `--no-link-platform` app `.dill` kernel.
final class SplitJitArtifact extends CtrLaunchArtifact {
  final File runner;
  final File kernel;

  const SplitJitArtifact({required this.runner, required this.kernel});
}

/// The result of [buildCtrApplication].
final class CtrBuild implements BuildRecord {
  /// The written `.3dsx` (or `.dill` for split JIT) file and its bytes.
  final File application;
  final Uint8List artifact;
  final CtrLaunchArtifact launchArtifact;
  @override
  final BuildMode mode;
  @override
  final String fixture;
  @override
  final String compatibility;
  @override
  final String buildId;
  @override
  final String artifactSha256;
  final String payloadSha256;
  final String? elfSha256;
  final String sdkManifestSha256;

  /// The runtime's `sdk_head` value from the SDK manifest.
  final String sdkHead;

  /// The SHA-256 digest of the embedded RomFS image, or null when the app has
  /// no declared assets or staged shared libraries.
  final String? romfsSha256;

  /// Dynamic `.so` libraries produced by project declarations or build hooks.
  final List<StagedSharedLibrary> sharedLibraries;

  /// Complete list of input files captured for incremental cache validation,
  /// or `null` when dependency tracking was incomplete.
  final List<String>? trackedInputs;

  CtrBuild({
    required this.application,
    required this.artifact,
    required this.mode,
    required this.fixture,
    required this.compatibility,
    required this.buildId,
    required this.artifactSha256,
    required this.payloadSha256,
    this.elfSha256,
    required this.sdkManifestSha256,
    required this.sdkHead,
    this.romfsSha256,
    this.sharedLibraries = const [],
    this.trackedInputs,
    CtrLaunchArtifact? launchArtifact,
  }) : launchArtifact = launchArtifact ?? const EmbeddedAppArtifact();
}

/// Returns ARM assembly embedding [kernelFileName] as `ctr_kernel` in `.rodata`.
String kernelPayloadAssembly(String kernelFileName) =>
    '.section .rodata\n.balign 16\n.global ctr_kernel\nctr_kernel:\n'
    '.incbin ${jsonEncode(kernelFileName)}\n'
    '.section .note.GNU-stack,"",%progbits\n';

/// Returns the ARMv6K assembler arguments compiling [sourcePath] to [objectPath].
List<String> ctrAssembleArguments(String sourcePath, String objectPath) => [
  '-march=armv6k',
  '-mfpu=vfp',
  '-mfloat-abi=hard',
  sourcePath,
  '-o',
  objectPath,
];

String programAssembly(
  String mode,
  String fixture,
  String compatibility,
  String buildId,
  int kernelSize, {
  bool hasRomfs = false,
  bool enableAsserts = false,
  bool externalKernel = false,
  List<String> vmOptions = const [],
}) {
  if (externalKernel && mode != 'jit') {
    throw ArgumentError.value(
      externalKernel,
      'externalKernel',
      'External kernel requires JIT mode.',
    );
  }
  if (externalKernel && hasRomfs) {
    throw ArgumentError.value(
      hasRomfs,
      'hasRomfs',
      'External kernel runners cannot embed RomFS.',
    );
  }
  for (final option in vmOptions) {
    if (!supportsCtrVmOption(option)) {
      throw ArgumentError.value(option, 'vmOptions');
    }
  }
  final payload = mode == 'aot'
      ? '_kDartSnapshotData, _kDartSnapshotText, 0, 0'
      : '0, 0, ctr_kernel, $kernelSize';
  final flags =
      (hasRomfs ? 1 : 0) | (enableAsserts ? 2 : 0) | (externalKernel ? 4 : 0);
  final values = {
    'ctr_fixture': fixture,
    'ctr_mode': mode,
    'ctr_compatibility': compatibility,
    'ctr_build_id': buildId,
  };
  final strings = [
    for (final MapEntry(:key, :value) in values.entries)
      '$key:\n.asciz ${jsonEncode(value)}',
    if (vmOptions.isNotEmpty) ...[
      '.global ctr_vm_options',
      'ctr_vm_options:',
      for (final option in vmOptions) '.asciz ${jsonEncode(option)}',
      '.byte 0',
    ],
  ];
  return '''.section .rodata.ctr_program,"a",%progbits
.balign 4
.global ctr_program
.type ctr_program,%object
ctr_program:
.word $payload
.word ctr_fixture, ctr_mode, ctr_compatibility, ctr_build_id
.word $flags
.size ctr_program, 36
${strings.join('\n')}
.section .note.GNU-stack,"",%progbits
''';
}

File _packageConfig(String project, BuildOptions options) {
  final explicit = options.packagesPath;
  if (explicit != null) return File(explicit);
  validateSafePubProject(project);
  return File(p.join(project, '.dart_tool', 'package_config.json'));
}

Future<void> _resolvePackages(
  SdkStageRunner run,
  String project,
  BuildOptions options,
  bool offline,
) async {
  if (options.packagesPath != null ||
      FileSystemEntity.typeSync(
            p.join(project, 'pubspec.yaml'),
            followLinks: false,
          ) !=
          FileSystemEntityType.file ||
      isPackageConfigFresh(project)) {
    return;
  }
  await run(
    'dart',
    ['pub', 'get', if (offline) '--offline'],
    'packages',
    cwd: project,
  );
}

Future<void> _compileKernel(
  SdkStageRunner run, {
  required BuildMode mode,
  required File packageConfig,
  required String output,
  required String entry,
  required BuildOptions options,
  bool linkPlatform = true,
  String stage = 'kernel',
  String? nativeAssets,
  String? writeNativeSymbols,
  String? depfile,
}) => run(
  'kernel',
  kernelArguments(
    run.sdk,
    mode: mode,
    packageConfig: packageConfig,
    output: output,
    entry: entry,
    linkPlatform: linkPlatform,
    defines: options.defines,
    enableAsserts: options.enableAsserts,
    experiments: options.experiments,
    verbosity: options.verbosity,
    nativeAssets: nativeAssets,
    writeNativeSymbols: writeNativeSymbols,
    depfile: depfile,
  ),
  stage,
);

/// Validated project inputs shared between cache lookups and full builds.
typedef ValidatedCtrBuildInputs = ({
  Uint8List smdh,
  RomfsAssetTree? declaredAssets,
  CtrNativeConfig nativeConfig,
  File? debugInfo,
  File packageConfig,
  bool bundlePackageConfig,
});

/// Validates SMDH metadata, `dartbrew.assets`, `dartbrew.native`, VM options,
/// package config bundling, and package paths before any build stage or cache
/// lookup runs.
ValidatedCtrBuildInputs validateCtrBuildInputs({
  required String project,
  required String entry,
  required BuildMode mode,
  required Directory work,
  required BuildOptions buildOptions,
  StringSink? warnings,
}) {
  final smdh = projectSmdh(
    project,
    fallbackTitle: p.basenameWithoutExtension(entry),
    warnings: warnings ?? stderr,
  );
  final declaredAssets = resolveProjectAssets(project);
  final nativeConfig = readCtrNativeConfig(project);
  final bundlePackageConfig =
      buildOptions.bundlePackageConfig ?? readBundlePackageConfig(project);
  final aot = mode == BuildMode.aot;
  if (!aot &&
      buildOptions.vmOptions.any(
        (s) =>
            s.replaceAll('_', '-') ==
            '--always-generate-trampolines-for-testing',
      )) {
    throw const FormatException('Branch trampoline testing requires AOT.');
  }
  final debugInfo = buildOptions.vmOptions.contains(ctrDebugInfoOption)
      ? File(p.join(work.path, 'debug.so'))
      : null;
  if (debugInfo != null && !aot) {
    throw const FormatException('Separate debugging information requires AOT.');
  }
  final packageConfig = _packageConfig(project, buildOptions);
  return (
    smdh: smdh,
    declaredAssets: declaredAssets,
    nativeConfig: nativeConfig,
    debugInfo: debugInfo,
    packageConfig: packageConfig,
    bundlePackageConfig: bundlePackageConfig,
  );
}

/// Builds a standalone CTR kernel for a JIT isolate. The parent application
/// owns all assets and native libraries, including this kernel if bundled.
Future<void> buildCtrKernel({
  required NativeSdk sdk,
  required String project,
  required String entry,
  required String output,
  required Directory work,
  required BuildOptions options,
  required bool offline,
  required ProcessStarter start,
}) => BuildProcesses.scoped(start, (processes) async {
  final packages = _packageConfig(project, options);
  final run = SdkStageRunner(sdk, work, start: processes.start);
  await _resolvePackages(run, project, options, offline);
  await _compileKernel(
    run,
    mode: BuildMode.jit,
    packageConfig: packages,
    output: output,
    entry: entry,
    options: options,
  );
});

/// Compiles [request] into its CTR `.3dsx` binary.
///
/// Runs the `packages` (only when the project has a `pubspec.yaml`), build
/// hooks (when packages declare `hook/build.dart`), `kernel`, `snapshot` (AOT
/// only), project native C/C++ builds (when declared in `dartbrew.native`),
/// `assemble-payload`, `assemble-program`, optional `assemble-exports`, and
/// `link` stages with the SDK's tools. Intermediate files, per-stage logs and
/// `commands.json` go into [CtrBuildRequest.work], which must already exist.
/// A failed stage throws a [StageFailure] and the application file is not
/// written.
///
/// Project metadata (SMDH), `dartbrew.assets`, and `dartbrew.native` are
/// validated before any build stage runs.
Future<CtrBuild> buildCtrApplication(
  CtrBuildRequest request,
) => BuildProcesses.scoped(request.start, (processes) async {
  final sdk = request.sdk;
  final project = request.project;
  final entry = request.entry;
  final mode = request.mode;
  final fixture = request.fixture;
  final work = request.work;

  final buildOptions = request.buildOptions;
  final aot = mode == BuildMode.aot;
  final (
    :smdh,
    :declaredAssets,
    :nativeConfig,
    :debugInfo,
    :packageConfig,
    :bundlePackageConfig,
  ) = request.validatedInputs ??
      validateCtrBuildInputs(
        project: project,
        entry: entry,
        mode: mode,
        work: work,
        buildOptions: buildOptions,
        warnings: request.warnings,
      );

  final run = SdkStageRunner(sdk, work, start: processes.start);
  final devkitPro =
      request.devkitPro ??
      await DevkitPro.discover(
        environment: request.environment,
        start: processes.start,
      );
  final advice = devkitPro.mismatchAdvice(sdk.manifest.runtime.devkitPro);
  final toolchain = CtrToolchainConfig.resolve(devkitPro: devkitPro, sdk: sdk);

  await _resolvePackages(run, project, buildOptions, request.offline);
  final bundledPackageConfig = bundlePackageConfig
      ? generateRomfsPackageConfig(
          packageConfigFile: packageConfig,
          projectRoot: project,
        )
      : null;

  Future<String> runToolOutput(String toolName, List<String> args) =>
      processes.run(devkitPro.tool(toolName), args);

  final hookResult = await runCtrBuildHooks(
    sdk: sdk,
    projectRoot: Directory(project),
    toolchain: toolchain,
    packageConfig: packageConfig,
    nativeConfig: nativeConfig,
    work: work,
    run: run,
    runToolOutput: runToolOutput,
  );

  final packageIncludeDirs = resolvePackageIncludeDirs(
    nativeConfig.includePackages,
    packageConfig,
  );
  final compiledNative = await compileProjectNativeSources(
    config: nativeConfig,
    toolchain: toolchain,
    work: work,
    run: run,
    runToolOutput: runToolOutput,
    extraIncludeDirs: packageIncludeDirs,
    extraSharedLibraries: hookResult.sharedLibraries,
    failureAdvice: advice,
  );

  final allSharedLibraries = _mergeSharedLibraries(
    compiledNative.sharedLibraries,
    hookResult.sharedLibraries,
  );
  final sharedLibraryDeps = await validateSharedLibraryClosure(
    allSharedLibraries,
    run: runToolOutput,
  );

  final hasNativeWork =
      !nativeConfig.isEmpty ||
      !hookResult.isEmpty ||
      allSharedLibraries.isNotEmpty;
  final nativeSymbolsFile = File(p.join(work.path, 'native_symbols.json'));

  const maxSplitKernelBytes = 16 * 1024 * 1024;
  final canTrySplitJit =
      request.allowSplitJit &&
      !aot &&
      !bundlePackageConfig &&
      declaredAssets == null &&
      nativeConfig.isEmpty &&
      hookResult.isEmpty &&
      !hookResult.hasHooks &&
      allSharedLibraries.isEmpty &&
      debugInfo == null;
  final kernel = p.join(work.path, 'application.dill');
  final appKernel = aot ? kernel : p.join(work.path, 'app.dill');
  final runtime = sdk.manifest.runtime;
  final profile = switch (mode) {
    BuildMode.aot => runtime.aot,
    BuildMode.jit => runtime.jit,
  };
  final compatibility = profile.compatibility;
  final sdkHash = sdk.manifestSha256;

  final kernelDepfile = File(p.join(work.path, 'kernel.d'));
  List<String>? kernelDeps;

  Future<void> compileKernel({
    required String output,
    required bool linkPlatform,
    String stage = 'kernel',
    String? nativeAssets,
    String? writeNativeSymbols,
    String? depfile,
  }) async {
    final injected = request.kernelCompiler;
    if (injected != null) {
      await injected(
        KernelCompileRequest(
          mode: mode,
          packageConfig: packageConfig,
          output: output,
          entry: entry,
          linkPlatform: linkPlatform,
          options: buildOptions,
          nativeAssets: nativeAssets,
          writeNativeSymbols: writeNativeSymbols,
          depfile: depfile,
          stage: stage,
        ),
      );
      return;
    }
    await _compileKernel(
      run,
      mode: mode,
      packageConfig: packageConfig,
      output: output,
      entry: entry,
      linkPlatform: linkPlatform,
      options: buildOptions,
      stage: stage,
      nativeAssets: nativeAssets,
      writeNativeSymbols: writeNativeSymbols,
      depfile: depfile,
    );
  }

  List<String>? collectTrackedInputs() {
    if (kernelDeps == null ||
        !hookResult.hasCompleteDependencies ||
        !compiledNative.hasCompleteDependencies) {
      return null;
    }
    return (<String>{
      p.normalize(p.absolute(entry)),
      ...kernelDeps,
      ...hookResult.dependencies,
      ...compiledNative.dependencies,
    }.toList()..sort());
  }

  if (canTrySplitJit) {
    await compileKernel(
      output: appKernel,
      linkPlatform: false,
      writeNativeSymbols: nativeSymbolsFile.path,
      depfile: kernelDepfile.path,
    );
    kernelDeps = parseDepfile(kernelDepfile);
    final kernelSymbols = _readKernelNativeSymbols(nativeSymbolsFile);
    final kernelSize = File(appKernel).lengthSync();
    final needsEmbedded =
        kernelSymbols.any((s) => !ctrBaselineProcessSymbols.contains(s)) ||
        kernelSize > maxSplitKernelBytes;
    if (!needsEmbedded) {
      final native =
          await NativeBuild(
            sdk: sdk,
            devkitPro: devkitPro,
            environment: request.environment,
            start: request.start,
          ).build(
            mode: mode.name,
            sdkManifestSha256: sdkHash,
            processes: processes,
          );
      final splitRunner =
          await SplitJitRunnerCache(
            sdk: sdk,
            devkitPro: devkitPro,
            environment: request.environment,
            start: request.start,
          ).getOrBuild(
            native: native,
            enableAsserts: buildOptions.enableAsserts,
            vmOptions: buildOptions.vmOptions,
            processes: processes,
          );
      final splitKernelFile = File(
        p.setExtension(request.application.path, '.dill'),
      );
      File(appKernel).copySync(splitKernelFile.path);
      final kernelBytes = splitKernelFile.readAsBytesSync();
      final kernelSha256 = sha256.convert(kernelBytes).toString();
      final buildId = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                sdkHash,
                mode.name,
                fixture,
                kernelSha256,
                {'runner': splitRunner.sha256},
                if (buildOptions.enableAsserts) 'asserts',
                if (buildOptions.experiments.isNotEmpty)
                  {'experiments': buildOptions.experiments},
                if (buildOptions.vmOptions.isNotEmpty) buildOptions.vmOptions,
              ]),
            ),
          )
          .toString();
      return CtrBuild(
        application: splitKernelFile,
        artifact: kernelBytes,
        mode: mode,
        fixture: fixture,
        compatibility: compatibility,
        buildId: buildId,
        artifactSha256: kernelSha256,
        payloadSha256: kernelSha256,
        sdkManifestSha256: sdkHash,
        sdkHead: runtime.sdkHead,
        trackedInputs: collectTrackedInputs(),
        launchArtifact: SplitJitArtifact(
          runner: splitRunner.runner,
          kernel: splitKernelFile,
        ),
      );
    }
    await _concatenateFiles([
      File(sdk.asset(runtime.platform)),
      File(appKernel),
    ], File(kernel));
  } else {
    await compileKernel(
      output: appKernel,
      linkPlatform: aot,
      nativeAssets: hookResult.nativeAssetsFile?.path,
      writeNativeSymbols: nativeSymbolsFile.path,
      depfile: kernelDepfile.path,
    );
    kernelDeps = parseDepfile(kernelDepfile);
    if (!aot) {
      await _concatenateFiles([
        File(sdk.asset(runtime.platform)),
        File(appKernel),
      ], File(kernel));
    }
  }
  final assembly = File(p.join(work.path, 'payload.S'));
  if (aot) {
    debugInfo?.createSync(exclusive: true);
    await run('snapshot', [
      '--snapshot_kind=app-aot-assembly',
      if (debugInfo != null) '--save-debugging-info=${debugInfo.path}',
      if (buildOptions.enableAsserts) '--enable_asserts',
      // The pinned dartkp test configuration only applies the JIT
      // optimization counter threshold to the runtime.
      for (final flag in buildOptions.vmOptions)
        if (flag != ctrDebugInfoOption &&
            !isCtrLauncherOption(flag) &&
            !flag
                .replaceAll('_', '-')
                .startsWith('--optimization-counter-threshold='))
          flag,
      '--assembly=${assembly.path}',
      kernel,
    ], 'snapshot');
  } else {
    assembly.writeAsStringSync(kernelPayloadAssembly('application.dill'));
  }

  final romfsTree = _mergeRomfs(
    declaredAssets,
    allSharedLibraries,
    debugInfo,
    bundledPackageConfig,
  );
  final romfs = romfsTree == null ? null : encodeRomfs(romfsTree);
  final romfsHash = romfs == null ? null : sha256.convert(romfs).toString();
  final payloadHash = await fileDigest(File(aot ? assembly.path : kernel));

  final native = await NativeBuild(
    sdk: sdk,
    devkitPro: devkitPro,
    environment: request.environment,
    start: request.start,
  ).build(mode: mode.name, sdkManifestSha256: sdkHash, processes: processes);

  final kernelSymbols = _readKernelNativeSymbols(nativeSymbolsFile);
  final nativeInputs = <String>[];
  String? exportsHash;
  if (hasNativeWork || kernelSymbols.isNotEmpty) {
    final projectAndHookElfs = [
      ...compiledNative.objectPaths,
      ...hookResult.staticLibraries,
    ];
    final (:objectPath, :assemblySha256) = await buildCtrExportTable(
      projectAndHookElfs: projectAndHookElfs,
      explicitExports: nativeConfig.exports,
      kernelNativeSymbols: kernelSymbols,
      sharedLibraries: allSharedLibraries,
      sharedLibraryDeps: sharedLibraryDeps,
      runtimeArchive: native.runtimeArchive,
      ioArchive: native.ioArchive,
      devkitPro: devkitPro,
      work: work,
      run: run,
      runToolOutput: runToolOutput,
      failureAdvice: advice,
    );
    exportsHash = assemblySha256;
    if (objectPath != null) nativeInputs.add(objectPath);
    nativeInputs.addAll(compiledNative.objectPaths);
    if (hookResult.staticLibraries.isNotEmpty) {
      nativeInputs.addAll([
        '--start-group',
        ...hookResult.staticLibraries,
        '--end-group',
      ]);
    }
  }

  final nativeDigest =
      compiledNative.objectDigests.isEmpty &&
          hookResult.assetDigests.isEmpty &&
          exportsHash == null &&
          allSharedLibraries.isEmpty
      ? null
      : sha256
            .convert(
              utf8.encode(
                jsonEncode([
                  ...compiledNative.objectDigests,
                  ...hookResult.assetDigests,
                  ?exportsHash,
                  for (final s in allSharedLibraries)
                    '${s.fileName}:${s.sha256Hex}',
                ]),
              ),
            )
            .toString();

  final buildId = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            sdkHash,
            mode.name,
            fixture,
            payloadHash,
            if (romfsHash != null) {'romfs': romfsHash},
            if (bundlePackageConfig) 'bundle_package_config',
            if (nativeDigest != null) {'native': nativeDigest},
            if (buildOptions.enableAsserts) 'asserts',
            if (buildOptions.experiments.isNotEmpty)
              {'experiments': buildOptions.experiments},
            if (buildOptions.vmOptions.isNotEmpty) buildOptions.vmOptions,
          ]),
        ),
      )
      .toString();
  final program = File(p.join(work.path, 'program.S'))
    ..writeAsStringSync(
      programAssembly(
        mode.name,
        fixture,
        compatibility,
        buildId,
        File(kernel).lengthSync(),
        hasRomfs: romfs != null,
        enableAsserts: buildOptions.enableAsserts,
        vmOptions: [
          for (final flag in buildOptions.vmOptions)
            if (flag != ctrDebugInfoOption &&
                (!aot || !isCtrCompilerOption(flag)))
              flag,
        ],
      ),
    );
  for (final source in [assembly, program]) {
    await run(
      'as',
      ctrAssembleArguments(source.path, p.setExtension(source.path, '.o')),
      'assemble-${p.basenameWithoutExtension(source.path)}',
      executable: devkitPro.tool('as'),
      failureAdvice: advice,
    );
  }
  final elf = File(p.join(work.path, 'application.elf'));
  final linkArguments = await ctrLinkArguments(
    runtime.linkTemplate,
    launcher: native.launcherObjects,
    nativeInputs: nativeInputs,
    outputs: {
      'map': p.join(work.path, 'link.map'),
      'elf': elf.path,
      'program': p.join(work.path, 'program.o'),
      'payload': p.join(work.path, 'payload.o'),
      'soft_math': native.softMath,
      'io': native.ioArchive,
      'runtime': native.runtimeArchive,
    },
    targetFile: devkitPro.targetFile,
  );
  await run(
    'ld',
    linkArguments,
    'link',
    executable: devkitPro.tool('ld'),
    failureAdvice: advice,
  );
  final elfHash = await fileDigest(elf);
  processes.check();
  final artifact = encode3dsx(elf.readAsBytesSync(), smdh: smdh, romfs: romfs);
  request.application.writeAsBytesSync(artifact);
  return CtrBuild(
    application: request.application,
    artifact: artifact,
    mode: mode,
    fixture: fixture,
    compatibility: compatibility,
    buildId: buildId,
    artifactSha256: sha256.convert(artifact).toString(),
    payloadSha256: payloadHash,
    elfSha256: elfHash,
    sdkManifestSha256: sdkHash,
    sdkHead: runtime.sdkHead,
    romfsSha256: romfsHash,
    sharedLibraries: allSharedLibraries,
    trackedInputs: collectTrackedInputs(),
  );
}, parent: request.processes);

Future<void> _concatenateFiles(List<File> inputs, File output) async {
  final sink = output.openWrite();
  try {
    for (final input in inputs) {
      await sink.addStream(input.openRead());
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
}

Set<String> _readKernelNativeSymbols(File? file) {
  if (file == null || !file.existsSync()) return const {};
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded case {'symbols': final List<Object?> symbols}) {
    return {
      for (final s in symbols)
        if (s is String) s,
    };
  }
  return const {};
}

List<StagedSharedLibrary> _mergeSharedLibraries(
  List<StagedSharedLibrary> projectLibs,
  List<StagedSharedLibrary> hookLibs,
) {
  if (projectLibs.isEmpty && hookLibs.isEmpty) return const [];
  final merged = <StagedSharedLibrary>[];
  final seen = <String>{};
  for (final lib in [...projectLibs, ...hookLibs]) {
    if (!seen.add(lib.fileName.toLowerCase())) {
      throw FormatException(
        'Duplicate shared library filename "${lib.fileName}" across project '
        'declarations and build hooks.',
      );
    }
    merged.add(lib);
  }
  merged.sort((a, b) => a.fileName.compareTo(b.fileName));
  return List.unmodifiable(merged);
}

RomfsAssetTree? _mergeRomfs(
  RomfsAssetTree? assets,
  List<StagedSharedLibrary> sharedLibraries,
  File? debugInfo,
  Uint8List? bundledPackageConfig,
) {
  if (sharedLibraries.isEmpty &&
      debugInfo == null &&
      bundledPackageConfig == null) {
    return assets;
  }
  final dirs = <String>{
    if (assets != null) ...assets.directories,
    if (sharedLibraries.isNotEmpty) 'lib',
  };
  final files = <String, Uint8List>{if (assets != null) ...assets.files};
  if (bundledPackageConfig != null) {
    const configDir = '.dart_tool';
    final configDirLower = configDir.toLowerCase();
    final configPathLower = ctrRomfsPackageConfigPath.toLowerCase();
    for (final existingDir in dirs) {
      final lower = existingDir.toLowerCase();
      if (lower == configDirLower && existingDir != configDir) {
        throw FormatException(
          'Bundled "$ctrRomfsPackageConfigPath" collides with declared '
          'dartbrew.assets directory "$existingDir".',
        );
      }
      if (lower == configPathLower) {
        throw FormatException(
          'Bundled "$ctrRomfsPackageConfigPath" collides with declared '
          'dartbrew.assets directory "$existingDir".',
        );
      }
    }
    for (final existingFile in files.keys) {
      final lower = existingFile.toLowerCase();
      if (lower == configDirLower || lower == configPathLower) {
        throw FormatException(
          'Bundled "$ctrRomfsPackageConfigPath" collides with declared '
          'dartbrew.assets entry "$existingFile".',
        );
      }
      if (lower.startsWith('$configDirLower/') &&
          !existingFile.startsWith('$configDir/')) {
        throw FormatException(
          'Bundled "$ctrRomfsPackageConfigPath" collides with declared '
          'dartbrew.assets entry "$existingFile".',
        );
      }
    }
    dirs.add(configDir);
    files[ctrRomfsPackageConfigPath] = bundledPackageConfig;
  }
  if (debugInfo != null) {
    if (files.containsKey('debug.so') || dirs.contains('debug.so')) {
      throw const FormatException('debug.so collides with a declared asset.');
    }
    if (debugInfo.lengthSync() == 0) {
      throw const FormatException(
        'gen_snapshot produced no debugging information.',
      );
    }
    files['debug.so'] = debugInfo.readAsBytesSync();
  }
  for (final lib in sharedLibraries) {
    final romfsPath = 'lib/${lib.fileName}';
    if (files.containsKey(romfsPath)) {
      throw FormatException(
        'Staged shared library "$romfsPath" collides with declared '
        'dartbrew.assets entry.',
      );
    }
    final type = FileSystemEntity.typeSync(lib.file.path, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw FormatException(
        'Staged shared library "${lib.fileName}" is missing or not a regular '
        'file: ${lib.file.path}',
      );
    }
    final length = lib.file.lengthSync();
    if (length > ctrMaxSharedObjectBytes) {
      throw FormatException(
        'Staged shared library "${lib.fileName}" exceeds maximum CTR size '
        '($ctrMaxSharedObjectBytes bytes): $length bytes.',
      );
    }
    files[romfsPath] = lib.file.readAsBytesSync();
  }
  final sortedDirs = dirs.toList()..sort();
  final sortedFiles = <String, Uint8List>{
    for (final key in files.keys.toList()..sort()) key: files[key]!,
  };
  return RomfsAssetTree(directories: sortedDirs, files: sortedFiles);
}

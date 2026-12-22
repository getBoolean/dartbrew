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
import 'build_options.dart';
import 'link_template.dart';
import 'native_build.dart';
import 'native_elf.dart';
import 'project_assets.dart';
import 'project_pubspec.dart';
import 'romfs.dart';
import 'smdh.dart';

export '../../../sdk_manifest.dart' show BuildMode;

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
/// forwarding compile-time [defines], [enableAsserts], and [verbosity].
List<String> kernelArguments(
  NativeSdk sdk, {
  required BuildMode mode,
  required File packageConfig,
  required String output,
  required String entry,
  Map<String, String> defines = const {},
  bool enableAsserts = false,
  String? verbosity,
}) => [
  if (mode == BuildMode.aot) '--aot',
  if (enableAsserts) '--enable-asserts',
  if (verbosity != null) '--verbosity=$verbosity',
  '--platform=${sdk.asset(sdk.manifest.runtime.platform)}',
  if (packageConfig.existsSync()) '--packages=${packageConfig.path}',
  for (final MapEntry(:key, :value) in defines.entries) '-D$key=$value',
  '--output=$output',
  entry,
];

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
  final BuildOptions buildOptions;
  final ProcessStarter start;
  final StringSink? warnings;
  final Map<String, String>? environment;
  final BuildProcesses? processes;

  const CtrBuildRequest({
    required this.sdk,
    required this.project,
    required this.entry,
    required this.mode,
    required this.fixture,
    required this.work,
    required this.application,
    this.offline = false,
    this.buildOptions = const BuildOptions(),
    this.start = startProcess,
    this.warnings,
    this.environment,
    this.processes,
  });
}

/// The result of [buildCtrApplication].
final class CtrBuild implements BuildRecord {
  /// The written `.3dsx` file and its bytes.
  final File application;
  final Uint8List artifact;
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
  final String elfSha256;
  final String sdkManifestSha256;

  /// The runtime's `sdk_head` value from the SDK manifest.
  final String sdkHead;

  /// The SHA-256 digest of the embedded RomFS image, or null when the app has
  /// no declared assets.
  final String? romfsSha256;

  const CtrBuild({
    required this.application,
    required this.artifact,
    required this.mode,
    required this.fixture,
    required this.compatibility,
    required this.buildId,
    required this.artifactSha256,
    required this.payloadSha256,
    required this.elfSha256,
    required this.sdkManifestSha256,
    required this.sdkHead,
    this.romfsSha256,
  });
}

String programAssembly(
  String mode,
  String fixture,
  String compatibility,
  String buildId,
  int kernelSize, {
  bool hasRomfs = false,
  bool enableAsserts = false,
}) {
  final payload = mode == 'aot'
      ? '_kDartSnapshotData, _kDartSnapshotText, 0, 0'
      : '0, 0, ctr_kernel, $kernelSize';
  final flags = (hasRomfs ? 1 : 0) | (enableAsserts ? 2 : 0);
  final values = {
    'ctr_fixture': fixture,
    'ctr_mode': mode,
    'ctr_compatibility': compatibility,
    'ctr_build_id': buildId,
  };
  return '''.section .rodata.ctr_program,"a",%progbits
.balign 4
.global ctr_program
.type ctr_program,%object
ctr_program:
.word $payload
.word ctr_fixture, ctr_mode, ctr_compatibility, ctr_build_id
.word $flags
.size ctr_program, 36
${values.entries.map((e) => '${e.key}:\n.asciz ${jsonEncode(e.value)}').join('\n')}
.section .note.GNU-stack,"",%progbits
''';
}

/// Compiles [request] into its CTR `.3dsx` binary.
///
/// Runs the `packages` (only when the project has a `pubspec.yaml`),
/// `kernel`, `snapshot` (AOT only), `assemble-payload`, `assemble-program`
/// and `link` stages with the SDK's tools. Intermediate files, per-stage logs
/// and `commands.json` go into [CtrBuildRequest.work], which must already
/// exist. A failed stage throws a [StageFailure] and the application file is
/// not written.
///
/// Project metadata (SMDH) and declared `dartbrew.assets` (RomFS) are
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

  final smdh = projectSmdh(
    project,
    fallbackTitle: p.basenameWithoutExtension(entry),
    warnings: request.warnings ?? stderr,
  );
  final assets = resolveProjectAssets(project);
  final romfs = assets == null ? null : encodeRomfs(assets);
  final romfsHash = romfs == null ? null : sha256.convert(romfs).toString();

  final buildOptions = request.buildOptions;
  final explicitPackages = buildOptions.packagesPath;
  if (explicitPackages == null) {
    validateSafePubProject(project);
  }
  final packageConfig = File(
    explicitPackages ?? p.join(project, '.dart_tool', 'package_config.json'),
  );

  final run = SdkStageRunner(sdk, work, start: processes.start);
  final devkitPro = await DevkitPro.discover(
    environment: request.environment,
    start: processes.start,
  );
  final advice = devkitPro.mismatchAdvice(sdk.manifest.runtime.devkitPro);
  final aot = mode == BuildMode.aot;

  if (explicitPackages == null &&
      FileSystemEntity.typeSync(
            p.join(project, 'pubspec.yaml'),
            followLinks: false,
          ) ==
          FileSystemEntityType.file) {
    await run(
      'dart',
      ['pub', 'get', if (request.offline) '--offline'],
      'packages',
      cwd: project,
    );
  }
  final kernel = p.join(work.path, 'application.dill');
  await run(
    'kernel',
    kernelArguments(
      sdk,
      mode: mode,
      packageConfig: packageConfig,
      output: kernel,
      entry: entry,
      defines: buildOptions.defines,
      enableAsserts: buildOptions.enableAsserts,
      verbosity: buildOptions.verbosity,
    ),
    'kernel',
  );
  final assembly = File(p.join(work.path, 'payload.S'));
  if (aot) {
    await run('snapshot', [
      '--snapshot_kind=app-aot-assembly',
      if (buildOptions.enableAsserts) '--enable_asserts',
      '--assembly=${assembly.path}',
      kernel,
    ], 'snapshot');
  } else {
    assembly.writeAsStringSync(
      '.section .rodata\n.balign 16\n.global ctr_kernel\nctr_kernel:\n'
      '.incbin "application.dill"\n.section .note.GNU-stack,"",%progbits\n',
    );
  }
  final runtime = sdk.manifest.runtime;
  final profile = switch (mode) {
    BuildMode.aot => runtime.aot,
    BuildMode.jit => runtime.jit,
  };
  final compatibility = profile.compatibility;
  final payloadHash = await fileDigest(File(aot ? assembly.path : kernel));
  final sdkHash = sdk.manifestSha256;
  final buildId = sha256
      .convert(
        utf8.encode(
          jsonEncode([
            sdkHash,
            mode.name,
            fixture,
            payloadHash,
            ?romfsHash,
            if (buildOptions.enableAsserts) 'asserts',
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
      ),
    );
  for (final source in [assembly, program]) {
    await run(
      'as',
      [
        '-march=armv6k',
        '-mfpu=vfp',
        '-mfloat-abi=hard',
        source.path,
        '-o',
        p.setExtension(source.path, '.o'),
      ],
      'assemble-${p.basenameWithoutExtension(source.path)}',
      executable: devkitPro.tool('as'),
      failureAdvice: advice,
    );
  }
  final elf = File(p.join(work.path, 'application.elf'));
  final native = await NativeBuild(
    sdk: sdk,
    devkitPro: devkitPro,
    environment: request.environment,
    start: request.start,
  ).build(mode: mode.name, sdkManifestSha256: sdkHash, processes: processes);
  final linkArguments = await ctrLinkArguments(
    runtime.linkTemplate,
    launcher: native.launcherObjects,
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
  );
}, parent: request.processes);

import 'dart:io';

import 'package:path/path.dart' as p;

import '../../process/stage_runner.dart';
import '../../sdk/package_config.dart';
import '../../sdk/sdk.dart' show fileDigest;
import 'build_cache.dart'
    show
        buildCachePathKey,
        isUncOrDevicePath,
        maxTrackedBuildInputs,
        parseDepfile;
import 'elf_audit.dart';
import 'native_config.dart';
import 'toolchain_config.dart';

/// A staged dynamic shared library (`.so`) built for CTR.
final class StagedSharedLibrary {
  /// Filename placed under `lib/` (e.g., `libsample.so`).
  final String fileName;

  /// Absolute path to the compiled `.so` in the build work directory.
  final File file;

  /// SHA-256 digest of the `.so` file bytes.
  final String sha256Hex;

  const StagedSharedLibrary({
    required this.fileName,
    required this.file,
    required this.sha256Hex,
  });
}

/// Outputs of compiling a project's declared C/C++ sources and `.so` targets.
final class CompiledNativeSources {
  final List<String> objectPaths;
  final List<StagedSharedLibrary> sharedLibraries;
  final List<String> objectDigests;
  final List<String> dependencies;
  final bool hasCompleteDependencies;

  const CompiledNativeSources({
    this.objectPaths = const [],
    this.sharedLibraries = const [],
    this.objectDigests = const [],
    this.dependencies = const [],
    this.hasCompleteDependencies = true,
  });
}

/// Resolves optional `include_packages` (`<packageRoot>/native`) directories
/// from [packageConfig].
List<String> resolvePackageIncludeDirs(
  List<String> packageNames,
  File packageConfig,
) {
  if (packageNames.isEmpty) return const [];
  final config = PackageConfig.read(packageConfig);
  final dirs = <String>[];
  for (final name in packageNames) {
    final entry = config.find(name);
    if (entry == null) {
      throw FormatException(
        'Declared native include package "$name" was not found in '
        '${packageConfig.path}.',
      );
    }
    final nativeDir = Directory(p.join(entry.rootPath, 'native'));
    final type = FileSystemEntity.typeSync(nativeDir.path, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw FormatException(
        'Declared native include package "$name" has no native/ directory at '
        '${nativeDir.path}.',
      );
    }
    dirs.add(nativeDir.path);
  }
  return List.unmodifiable(dirs);
}

/// Compiles all project C/C++ sources declared in [config] into ARMv6K
/// hard-float `.o` files and `.so` shared libraries under [work], auditing
/// every output against ARMv6K hardware limits.
Future<CompiledNativeSources> compileProjectNativeSources({
  required CtrNativeConfig config,
  required CtrToolchainConfig toolchain,
  required Directory work,
  required SdkStageRunner run,
  required Future<String> Function(String toolName, List<String> arguments)
  runToolOutput,
  List<String> extraIncludeDirs = const [],
  String? failureAdvice,
}) async {
  if (config.sources.isEmpty && config.sharedLibraries.isEmpty) {
    return const CompiledNativeSources();
  }
  final outDir = Directory(p.join(work.path, 'project-native'))
    ..createSync(recursive: true);
  final allIncludeDirs = [...config.includeDirs, ...extraIncludeDirs];

  final objects = <String>[];
  final digests = <String>[];
  final dependencies = <String>{};
  final seenDepKeys = <String>{};
  var hasCompleteDependencies = true;

  void collectNativeDeps(String depfilePath) {
    final parsed = parseDepfile(File(depfilePath));
    if (parsed == null) {
      hasCompleteDependencies = false;
      return;
    }
    for (final rawDep in parsed) {
      if (isUncOrDevicePath(rawDep)) {
        hasCompleteDependencies = false;
        return;
      }
      final depPath = p.normalize(p.absolute(rawDep));
      if (isUncOrDevicePath(depPath)) {
        hasCompleteDependencies = false;
        return;
      }
      if (!seenDepKeys.add(buildCachePathKey(depPath))) continue;
      if (FileSystemEntity.typeSync(depPath, followLinks: false) !=
          FileSystemEntityType.file) {
        hasCompleteDependencies = false;
        return;
      }
      if (dependencies.length >= maxTrackedBuildInputs) {
        hasCompleteDependencies = false;
        return;
      }
      dependencies.add(depPath);
    }
  }

  for (var i = 0; i < config.sources.length; i++) {
    final source = config.sources[i];
    final isCpp = _isCppSource(source);
    final toolName = isCpp ? 'g++' : 'gcc';
    final objPath = p.join(
      outDir.path,
      'proj_${i}_${p.basenameWithoutExtension(source)}.o',
    );
    final depfilePath = p.setExtension(objPath, '.d');
    await run(
      toolName,
      [
        ...toolchain.compileFlags(
          isCpp: isCpp,
          includeDirs: allIncludeDirs,
          defines: config.defines,
        ),
        '-MMD',
        '-MF',
        depfilePath,
        '-c',
        source,
        '-o',
        objPath,
      ],
      'compile-native-$i',
      executable: toolchain.devkitPro.tool(toolName),
      failureAdvice: failureAdvice,
    );
    collectNativeDeps(depfilePath);
    await auditCtrElf(
      objPath,
      run: runToolOutput,
      label: 'project native object ${p.basename(source)}',
    );
    objects.add(objPath);
    digests.add(await fileDigest(File(objPath)));
  }

  final sharedLibs = <StagedSharedLibrary>[];
  for (var s = 0; s < config.sharedLibraries.length; s++) {
    final spec = config.sharedLibraries[s];
    final shlibDir = Directory(p.join(outDir.path, 'shlib_$s'))
      ..createSync(recursive: true);
    final shlibObjs = <String>[];
    final mergedIncludes = [...allIncludeDirs, ...spec.includeDirs];
    final mergedDefines = {...config.defines, ...spec.defines};
    for (var i = 0; i < spec.sources.length; i++) {
      final source = spec.sources[i];
      final isCpp = _isCppSource(source);
      final toolName = isCpp ? 'g++' : 'gcc';
      final objPath = p.join(
        shlibDir.path,
        'obj_${i}_${p.basenameWithoutExtension(source)}.o',
      );
      final depfilePath = p.setExtension(objPath, '.d');
      await run(
        toolName,
        [
          ...toolchain.compileFlags(
            isCpp: isCpp,
            isShared: true,
            includeDirs: mergedIncludes,
            defines: mergedDefines,
          ),
          '-MMD',
          '-MF',
          depfilePath,
          '-c',
          source,
          '-o',
          objPath,
        ],
        'compile-shlib-$s-$i',
        executable: toolchain.devkitPro.tool(toolName),
        failureAdvice: failureAdvice,
      );
      collectNativeDeps(depfilePath);
      shlibObjs.add(objPath);
    }
    final soFile = File(p.join(outDir.path, spec.fileName));
    await run(
      'gcc',
      [...toolchain.sharedLibraryLinkFlags, ...shlibObjs, '-o', soFile.path],
      'link-shlib-$s',
      executable: toolchain.devkitPro.tool('gcc'),
      failureAdvice: failureAdvice,
    );
    await auditCtrElf(
      soFile.path,
      run: runToolOutput,
      isSharedLibrary: true,
      label: 'shared library ${spec.fileName}',
    );
    final soSize = soFile.lengthSync();
    if (soSize > ctrMaxSharedObjectBytes) {
      throw FormatException(
        'Shared library ${spec.fileName} exceeds maximum CTR size '
        '($ctrMaxSharedObjectBytes bytes): $soSize bytes.',
      );
    }
    final digest = await fileDigest(soFile);
    sharedLibs.add(
      StagedSharedLibrary(
        fileName: spec.fileName,
        file: soFile,
        sha256Hex: digest,
      ),
    );
  }

  return CompiledNativeSources(
    objectPaths: List.unmodifiable(objects),
    sharedLibraries: List.unmodifiable(sharedLibs),
    objectDigests: List.unmodifiable(digests),
    dependencies: List.unmodifiable(dependencies.toList()..sort()),
    hasCompleteDependencies: hasCompleteDependencies,
  );
}

bool _isCppSource(String path) => switch (p.extension(path).toLowerCase()) {
  '.cc' || '.cpp' || '.cxx' => true,
  _ => false,
};

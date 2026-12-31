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
  List<StagedSharedLibrary> extraSharedLibraries = const [],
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
  Directory? depsDir;
  final extraNames = <String>{};
  if (extraSharedLibraries.isNotEmpty) {
    final depsPath = p.join(outDir.path, 'deps');
    final existingType = FileSystemEntity.typeSync(
      depsPath,
      followLinks: false,
    );
    if (existingType == FileSystemEntityType.directory) {
      Directory(depsPath).deleteSync(recursive: true);
    } else if (existingType != FileSystemEntityType.notFound) {
      throw FormatException(
        'Expected shared library dependency directory or absent path: '
        '$depsPath',
      );
    }
    depsDir = Directory(depsPath)..createSync(recursive: true);
    final seenExtraLower = <String>{};
    for (final lib in extraSharedLibraries) {
      if (!isValidCtrSharedLibraryName(lib.fileName) ||
          isBannedHostSharedLibrary(lib.fileName)) {
        throw FormatException(
          'Invalid extra shared library name "${lib.fileName}".',
        );
      }
      if (!seenExtraLower.add(lib.fileName.toLowerCase())) {
        throw FormatException(
          'Duplicate extra shared library name "${lib.fileName}" '
          '(case-insensitive).',
        );
      }
      if (FileSystemEntity.typeSync(lib.file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw FormatException(
          'Extra shared library "${lib.fileName}" is missing or not a regular '
          'file: ${lib.file.path}',
        );
      }
      lib.file.copySync(p.join(depsDir.path, lib.fileName));
      extraNames.add(lib.fileName);
    }
  }
  final orderedSpecs = _topologicallySortSharedLibraries(
    config.sharedLibraries,
    extraNames,
  );
  for (var s = 0; s < orderedSpecs.length; s++) {
    final spec = orderedSpecs[s];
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
      [
        ...toolchain.sharedLibraryLinkFlags,
        '-Wl,-soname,${spec.fileName}',
        ...shlibObjs,
        if (spec.dependsOn.isNotEmpty) ...[
          '-L${outDir.path}',
          '-Xlinker',
          '-rpath-link',
          '-Xlinker',
          outDir.path,
          if (depsDir != null) ...[
            '-L${depsDir.path}',
            '-Xlinker',
            '-rpath-link',
            '-Xlinker',
            depsDir.path,
          ],
          '-Wl,--allow-shlib-undefined',
          '-Wl,--no-as-needed',
          for (final dep in spec.dependsOn) '-l:$dep',
        ],
        '-o',
        soFile.path,
      ],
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

List<SharedLibrarySpec> _topologicallySortSharedLibraries(
  List<SharedLibrarySpec> specs,
  Set<String> extraNames,
) {
  if (specs.isEmpty) return const [];
  final byName = {for (final spec in specs) spec.fileName: spec};
  final inDegree = <String, int>{for (final spec in specs) spec.fileName: 0};
  final dependents = <String, List<String>>{
    for (final spec in specs) spec.fileName: <String>[],
  };

  for (final spec in specs) {
    final seenDeps = <String>{};
    for (final dep in spec.dependsOn) {
      if (!seenDeps.add(dep)) continue;
      if (byName.containsKey(dep)) {
        inDegree[spec.fileName] = inDegree[spec.fileName]! + 1;
        dependents[dep]!.add(spec.fileName);
      } else if (!extraNames.contains(dep)) {
        throw FormatException(
          'Shared library "${spec.fileName}" depends on "$dep", which is not '
          'declared in this project or provided by build hooks.',
        );
      }
    }
  }

  final ready = [
    for (final spec in specs)
      if (inDegree[spec.fileName] == 0) spec.fileName,
  ]..sort();
  final ordered = <SharedLibrarySpec>[];
  while (ready.isNotEmpty) {
    final current = ready.removeAt(0);
    ordered.add(byName[current]!);
    for (final dependent in dependents[current]!) {
      final remaining = inDegree[dependent]! - 1;
      inDegree[dependent] = remaining;
      if (remaining == 0) {
        ready.add(dependent);
        ready.sort();
      }
    }
  }

  if (ordered.length != specs.length) {
    final color = <String, int>{};
    final stack = <String>[];
    void findCycle(String name) {
      color[name] = 1;
      stack.add(name);
      for (final dep in byName[name]!.dependsOn) {
        if (!byName.containsKey(dep)) continue;
        final state = color[dep] ?? 0;
        if (state == 1) {
          final cycle = [...stack.sublist(stack.indexOf(dep)), dep];
          throw FormatException(
            'Cyclic shared library dependency: ${cycle.join(' -> ')}.',
          );
        }
        if (state == 0) findCycle(dep);
      }
      stack.removeLast();
      color[name] = 2;
    }

    for (final spec in specs) {
      if ((color[spec.fileName] ?? 0) == 0) findCycle(spec.fileName);
    }
    throw const FormatException('Cyclic shared library dependency detected.');
  }
  return ordered;
}

bool _isCppSource(String path) => switch (p.extension(path).toLowerCase()) {
  '.cc' || '.cpp' || '.cxx' => true,
  _ => false,
};

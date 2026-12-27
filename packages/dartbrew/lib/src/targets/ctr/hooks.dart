import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../../errors.dart';
import '../../process/stage_runner.dart';
import '../../sdk/package_config.dart';
import '../../sdk/sdk.dart';
import 'build_cache.dart'
    show
        buildCachePathKey,
        isUncOrDevicePath,
        maxTrackedBuildInputs,
        relativePathSegmentsWithin;
import 'elf_audit.dart';
import 'hook_defaults.dart';
import 'native_config.dart';
import 'native_sources.dart';
import 'project_pubspec.dart' show resolveSafeProjectEntry;
import 'toolchain_config.dart';

/// Outputs produced by executing `package:hooks` build hooks for CTR.
final class CtrHookResult {
  /// Static `.a` archives to link into the `.3dsx` application.
  final List<String> staticLibraries;

  /// Dynamic `.so` libraries to stage alongside the app (and in RomFS for
  /// netloader runs).
  final List<StagedSharedLibrary> sharedLibraries;

  /// Generated `native_assets.yaml` file passed via `--native-assets`, or null
  /// when no code assets were produced.
  final File? nativeAssetsFile;

  /// Deterministic SHA-256 digests of all produced static and dynamic assets.
  final List<String> assetDigests;

  /// Hook script and declared dependency files recorded by `output.json`.
  final List<String> dependencies;

  /// Whether every executed hook declared a complete set of regular-file
  /// dependencies.
  final bool hasCompleteDependencies;

  const CtrHookResult({
    this.staticLibraries = const [],
    this.sharedLibraries = const [],
    this.nativeAssetsFile,
    this.assetDigests = const [],
    this.dependencies = const [],
    this.hasCompleteDependencies = true,
  });

  static const empty = CtrHookResult();

  bool get isEmpty =>
      staticLibraries.isEmpty &&
      sharedLibraries.isEmpty &&
      nativeAssetsFile == null;
}

/// Discovers packages in [packageConfig] declaring `hook/build.dart`, runs
/// each hook under the `package:hooks` v2 JSON protocol with the CTR compiler
/// wrapper, audits every produced ELF asset for ARMv6K compatibility, and
/// emits `native_assets.yaml`.
///
/// Fails loudly if any package declares an unsupported `hook/link.dart` or
/// produces a downloaded host/glibc/ARMv7 prebuilt instead of compiling with
/// devkitARM.
Future<CtrHookResult> runCtrBuildHooks({
  required NativeSdk sdk,
  required CtrToolchainConfig toolchain,
  required File packageConfig,
  required Directory projectRoot,
  required CtrNativeConfig nativeConfig,
  required Directory work,
  required SdkStageRunner run,
  required Future<String> Function(String toolName, List<String> arguments)
  runToolOutput,
  File? compilerWrapperExecutable,
}) async {
  if (!packageConfig.existsSync()) return CtrHookResult.empty;
  final absPackageConfig = File(p.normalize(p.absolute(packageConfig.path)));
  final config = PackageConfig.read(absPackageConfig, allowEmptyObject: true);
  final hookPackages = _discoverHookPackages(config);
  if (hookPackages.isEmpty) return CtrHookResult.empty;

  final hooksDir = Directory(p.join(work.path, 'hooks'))
    ..createSync(recursive: true);
  final packagesWorkDir = Directory(p.join(hooksDir.path, 'packages'))
    ..createSync(recursive: true);
  final wrappers = await _stageCompilerWrappers(
    sdk: sdk,
    toolchain: toolchain,
    directory: Directory(p.join(hooksDir.path, 'wrappers')),
    overrideWrapper: compilerWrapperExecutable,
  );

  final staticLibraries = <String>[];
  final sharedLibraries = <StagedSharedLibrary>[];
  final seenSharedNames = <String>{};
  final assetDigests = <String>[];
  final nativeAssetsMap = <String, List<String>>{};
  final dependencies = <String>{};
  var hasCompleteDependencies = true;

  for (final (:pkg, :buildHook) in hookPackages) {
    final pkgWorkPath = p.normalize(p.join(packagesWorkDir.path, pkg.name));
    if (!p.isWithin(packagesWorkDir.path, pkgWorkPath)) {
      throw FormatException(
        'Refusing unsafe hook work directory for package "${pkg.name}".',
      );
    }
    final pkgWork = Directory(pkgWorkPath)..createSync(recursive: true);
    final outDirShared = Directory(p.join(pkgWork.path, 'shared'))
      ..createSync(recursive: true);
    final inputFile = File(p.join(pkgWork.path, 'input.json'));
    final outputFile = File(p.join(pkgWork.path, 'output.json'));
    final userDefines = resolveHookUserDefines(
      packageName: pkg.name,
      sdk: sdk,
      projectOverrides: nativeConfig.hookUserDefines,
    );
    final inputJson = buildHookInputJson(
      packageName: pkg.name,
      packageRoot: Directory(pkg.rootPath),
      projectRoot: projectRoot,
      outDirShared: outDirShared,
      outFile: outputFile,
      linkMode: nativeConfig.linkMode,
      cc: wrappers.cc,
      ld: wrappers.ld,
      ar: wrappers.ar,
      userDefines: userDefines,
    );
    inputFile.writeAsStringSync('${jsonEncode(inputJson)}\n');
    await run(
      'dart',
      [
        // Use the application's resolved packages. Running pub in the hook
        // package can change its dependency versions and run host hooks.
        '--packages=${absPackageConfig.path}',
        // The hooks schema has no CTR OS value. Keep a real Linux ARM
        // host distinguishable from a CTR cross build.
        '-Ddartbrew.target=ctr',
        buildHook.path,
        '--config=${inputFile.path}',
      ],
      'hook-${pkg.name}',
      cwd: pkg.rootPath,
    );
    final (
      :assets,
      dependencies: hookDeps,
      hasCompleteDependencies: depsOk,
    ) = _parseHookOutput(
      packageName: pkg.name,
      pkgRootPath: pkg.rootPath,
      pkgWorkPath: pkgWork.path,
      outputFile: outputFile,
    );
    if (depsOk) {
      dependencies.add(buildHook.path);
      dependencies.addAll(hookDeps);
    } else {
      hasCompleteDependencies = false;
    }
    final allowedAssetRoots = [
      p.normalize(p.absolute(pkgWork.path)),
      p.normalize(p.absolute(pkg.rootPath)),
    ];
    for (final asset in assets) {
      final assetFile = asset.file != null
          ? _validateHookAssetFile(
              asset.file!,
              packageName: pkg.name,
              assetId: asset.id,
              allowedRoots: allowedAssetRoots,
            )
          : null;
      switch (asset.linkModeType) {
        case 'static':
          if (assetFile == null) {
            throw FormatException(
              'Static code asset "${asset.id}" from "${pkg.name}" has no file.',
            );
          }
          await _auditHookBinary(
            packageName: pkg.name,
            assetId: asset.id,
            path: assetFile.path,
            isSharedLibrary: false,
            runToolOutput: runToolOutput,
          );
          staticLibraries.add(assetFile.path);
          assetDigests.add(await fileDigest(assetFile));
          nativeAssetsMap[asset.id] = const ['process'];
        case 'dynamic_loading_bundle':
          if (assetFile == null) {
            throw FormatException(
              'Dynamic code asset "${asset.id}" from "${pkg.name}" has no file.',
            );
          }
          final soSize = assetFile.lengthSync();
          if (soSize > ctrMaxSharedObjectBytes) {
            throw FormatException(
              'Dynamic code asset "${asset.id}" from "${pkg.name}" exceeds '
              'maximum CTR shared library size ($ctrMaxSharedObjectBytes '
              'bytes): $soSize bytes.',
            );
          }
          await _auditHookBinary(
            packageName: pkg.name,
            assetId: asset.id,
            path: assetFile.path,
            isSharedLibrary: true,
            runToolOutput: runToolOutput,
          );
          final fileName = p.basename(assetFile.path);
          if (!ctrSharedLibraryNamePattern.hasMatch(fileName) ||
              fileName.contains('..')) {
            throw FormatException(
              'Dynamic code asset "${asset.id}" from "${pkg.name}" produced '
              'invalid shared library filename "$fileName".',
            );
          }
          if (!seenSharedNames.add(fileName)) {
            throw FormatException(
              'Duplicate shared library "$fileName" produced by build hooks.',
            );
          }
          final digest = await fileDigest(assetFile);
          sharedLibraries.add(
            StagedSharedLibrary(
              fileName: fileName,
              file: assetFile,
              sha256Hex: digest,
            ),
          );
          assetDigests.add(digest);
          nativeAssetsMap[asset.id] = ['relative', fileName];
        case 'dynamic_loading_process':
          nativeAssetsMap[asset.id] = const ['process'];
        case 'dynamic_loading_executable':
          nativeAssetsMap[asset.id] = const ['executable'];
        case 'dynamic_loading_system':
          final systemUri = asset.systemUri;
          if (systemUri == null || systemUri.isEmpty) {
            throw FormatException(
              'System code asset "${asset.id}" from "${pkg.name}" has no uri.',
            );
          }
          nativeAssetsMap[asset.id] = ['system', systemUri];
        default:
          throw FormatException(
            'Unsupported link mode "${asset.linkModeType}" for code asset '
            '"${asset.id}" from package "${pkg.name}".',
          );
      }
    }
  }

  File? nativeAssetsFile;
  if (nativeAssetsMap.isNotEmpty) {
    nativeAssetsFile = File(p.join(hooksDir.path, 'native_assets.yaml'))
      ..writeAsStringSync(encodeNativeAssetsYaml(nativeAssetsMap));
  }
  return CtrHookResult(
    staticLibraries: List.unmodifiable(staticLibraries),
    sharedLibraries: List.unmodifiable(sharedLibraries),
    nativeAssetsFile: nativeAssetsFile,
    assetDigests: List.unmodifiable(assetDigests),
    dependencies: List.unmodifiable(dependencies.toList()..sort()),
    hasCompleteDependencies: hasCompleteDependencies,
  );
}

/// Builds the `package:hooks` v2 `BuildInput` JSON document for one package.
Map<String, Object?> buildHookInputJson({
  required String packageName,
  required Directory packageRoot,
  required Directory projectRoot,
  required Directory outDirShared,
  required File outFile,
  required NativeLinkMode linkMode,
  required File cc,
  required File ld,
  required File ar,
  required Map<String, Object?> userDefines,
}) => {
  'out_dir_shared': outDirShared.path,
  'out_file': outFile.path,
  'package_name': packageName,
  'package_root': packageRoot.path,
  if (userDefines.isNotEmpty)
    'user_defines': {
      'workspace_pubspec': {
        // hooks v2 resolves relative source paths against the directory URI.
        'base_path': projectRoot.absolute.uri.toFilePath(),
        'defines': userDefines,
      },
    },
  'config': {
    'build_asset_types': const ['code_assets/code'],
    'linking_enabled': false,
    'extensions': {
      'code_assets': {
        // `code_assets` v2.1 validates target_os against its closed enum
        // [android, ios, linux, macos, windows]; CTR uses Linux+ARM ELF
        // conventions while the CTR compiler wrapper enforces ARMv6K flags.
        'target_os': 'linux',
        'target_architecture': 'arm',
        'link_mode_preference': linkMode == NativeLinkMode.staticLink
            ? 'static'
            : 'dynamic',
        'c_compiler': {'cc': cc.path, 'ld': ld.path, 'ar': ar.path},
      },
    },
  },
};

/// Encodes [assetsById] as a `native_assets.yaml` document for `ctr_arm`.
String encodeNativeAssetsYaml(Map<String, List<String>> assetsById) {
  final sorted = <String, List<String>>{
    for (final key in assetsById.keys.toList()..sort()) key: assetsById[key]!,
  };
  return '${jsonEncode({
    'format-version': [1, 0, 0],
    'native-assets': {'ctr_arm': sorted},
  })}\n';
}

Future<({File cc, File ld, File ar})> _stageCompilerWrappers({
  required NativeSdk sdk,
  required CtrToolchainConfig toolchain,
  required Directory directory,
  File? overrideWrapper,
}) async {
  directory.createSync(recursive: true);
  final suffix = Platform.isWindows ? '.exe' : '';
  final wrapperRel = 'bin/ctr-cc-wrapper$suffix';
  final File sourceWrapper;
  if (overrideWrapper != null) {
    sourceWrapper = overrideWrapper;
  } else if (sdk.manifest.files.containsKey(wrapperRel)) {
    sourceWrapper = File(sdk.asset(wrapperRel));
  } else {
    throw DartbrewException(
      78,
      'Missing CTR compiler wrapper ($wrapperRel) in SDK; rebuild or update '
      'the dartbrew SDK to run package:hooks.',
    );
  }
  final cfgLines = <String>[
    'gcc=${toolchain.devkitPro.tool('gcc')}',
    'ld=${toolchain.devkitPro.tool('ld')}',
    'ar=${toolchain.devkitPro.tool('ar')}',
    for (final flag in toolchain.cflags) 'flag=$flag',
    'flag=-D__3DS__',
    'flag=-I${toolchain.libctruIncludeDir}',
    if (toolchain.sdkRuntimeIncludeDir != null)
      'flag=-I${toolchain.sdkRuntimeIncludeDir}',
    for (final flag in toolchain.sharedLibraryLinkFlags)
      if (!toolchain.cflags.contains(flag) &&
          flag != '-fPIC' &&
          flag != '-shared')
        'shared_flag=$flag',
  ];
  for (final line in cfgLines) {
    if (line.contains('\r') || line.contains('\n') || line.contains('\x00')) {
      throw FormatException(
        'Refusing toolchain.cfg entry containing control characters: '
        '${jsonEncode(line)}',
      );
    }
  }
  File(
    p.join(directory.path, 'toolchain.cfg'),
  ).writeAsStringSync('${cfgLines.join('\n')}\n');

  // The archive marks the wrapper executable. File.copy preserves that bit
  // on Unix, including when the host has no system utilities on PATH.
  Future<File> copyTool(String name) =>
      sourceWrapper.copy(p.join(directory.path, '$name$suffix'));

  // Names deliberately contain `-gcc`, `-ld`, and `-gcc-ar` so
  // `native_toolchain_c`'s recognizers identify GNU GCC/LD/AR tools.
  return (
    cc: await copyTool('ctr-gcc'),
    ld: await copyTool('ctr-ld'),
    ar: await copyTool('ctr-gcc-ar'),
  );
}

Future<void> _auditHookBinary({
  required String packageName,
  required String assetId,
  required String path,
  required bool isSharedLibrary,
  required Future<String> Function(String toolName, List<String> arguments)
  runToolOutput,
}) async {
  try {
    await auditCtrElf(
      path,
      run: runToolOutput,
      isSharedLibrary: isSharedLibrary,
      label: 'hook asset "$assetId" from package "$packageName"',
    );
  } on FormatException catch (error) {
    final hint = ctrHookDefaults[packageName]?.sourceBuildHint;
    throw FormatException(
      'Package "$packageName" produced a binary incompatible with CTR '
      '(likely a downloaded host/Linux prebuilt instead of compiling with '
      'devkitARM): ${error.message}'
      '${hint != null ? ' $hint' : ' Configure this package to build from C/C++ source for CTR.'}',
    );
  }
}

typedef _ParsedCodeAsset = ({
  String id,
  String linkModeType,
  File? file,
  String? systemUri,
});

File _validateHookAssetFile(
  File assetFile, {
  required String packageName,
  required String assetId,
  required List<String> allowedRoots,
}) {
  final rawPath = assetFile.path;
  if (rawPath.contains('\x00') || isUncOrDevicePath(rawPath)) {
    throw FormatException(
      'Build hook for package "$packageName" returned invalid asset path for '
      '"$assetId".',
    );
  }
  final absPath = p.normalize(p.absolute(rawPath));
  if (isUncOrDevicePath(absPath)) {
    throw FormatException(
      'Build hook for package "$packageName" returned invalid asset path for '
      '"$assetId".',
    );
  }
  String? matchingRoot;
  List<String>? segments;
  for (final root in allowedRoots) {
    final relSegments = relativePathSegmentsWithin(root, absPath);
    if (relSegments != null) {
      matchingRoot = root;
      segments = relSegments;
      break;
    }
  }
  if (matchingRoot == null || segments == null) {
    throw FormatException(
      'Build hook for package "$packageName" returned asset "$assetId" outside '
      'its build or package directory: $rawPath',
    );
  }
  final (:resolvedPath, :type) = resolveSafeProjectEntry(
    matchingRoot,
    segments,
    declaration: rawPath,
    field: 'hook asset "$assetId" from package "$packageName"',
  );
  if (type != FileSystemEntityType.file) {
    throw FormatException(
      'Build hook for package "$packageName" returned non-regular asset file '
      'for "$assetId": $rawPath',
    );
  }
  return File(resolvedPath);
}

({
  List<_ParsedCodeAsset> assets,
  List<String> dependencies,
  bool hasCompleteDependencies,
})
_parseHookOutput({
  required String packageName,
  required String pkgRootPath,
  required String pkgWorkPath,
  required File outputFile,
}) {
  final type = FileSystemEntity.typeSync(outputFile.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    throw FormatException(
      'Build hook for package "$packageName" succeeded without writing '
      '${outputFile.path}.',
    );
  }
  if (type != FileSystemEntityType.file) {
    throw FormatException(
      'Hook output for package "$packageName" must be a regular file, not a '
      'symbolic link or special file: ${outputFile.path}',
    );
  }
  final length = outputFile.lengthSync();
  if (length > maxConfigBytes) {
    throw FormatException(
      'Hook output for package "$packageName" exceeds maximum size '
      '($maxConfigBytes bytes): ${outputFile.path}',
    );
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(outputFile.readAsStringSync());
  } on FormatException catch (error) {
    throw FormatException(
      'Invalid hook output JSON from package "$packageName": ${error.message}',
    );
  }
  if (decoded is! Map<String, Object?>) {
    throw FormatException(
      'Hook output from package "$packageName" must be a JSON object.',
    );
  }
  final rawDeps = decoded['dependencies'];
  final dependencies = <String>[];
  final seenDepKeys = <String>{};
  final normalizedPkgRoot = p.normalize(p.absolute(pkgRootPath));
  final normalizedPkgWork = p.normalize(p.absolute(pkgWorkPath));
  var hasCompleteDependencies = false;
  if (rawDeps is List<Object?> &&
      rawDeps.isNotEmpty &&
      rawDeps.length <= maxTrackedBuildInputs) {
    hasCompleteDependencies = true;
    for (final rawDep in rawDeps) {
      if (rawDep is! String ||
          rawDep.isEmpty ||
          rawDep.contains('\x00') ||
          isUncOrDevicePath(rawDep)) {
        hasCompleteDependencies = false;
        break;
      }
      final depPath = p.normalize(
        p.isAbsolute(rawDep) ? rawDep : p.join(normalizedPkgRoot, rawDep),
      );
      if (isUncOrDevicePath(depPath)) {
        hasCompleteDependencies = false;
        break;
      }
      if (!seenDepKeys.add(buildCachePathKey(depPath))) continue;
      String? enclosingRoot;
      List<String>? relSegments;
      final rootSegments = relativePathSegmentsWithin(
        normalizedPkgRoot,
        depPath,
      );
      if (rootSegments != null) {
        enclosingRoot = normalizedPkgRoot;
        relSegments = rootSegments;
      } else {
        final workSegments = relativePathSegmentsWithin(
          normalizedPkgWork,
          depPath,
        );
        if (workSegments != null) {
          enclosingRoot = normalizedPkgWork;
          relSegments = workSegments;
        }
      }
      if (enclosingRoot != null && relSegments != null) {
        try {
          final (:resolvedPath, :type) = resolveSafeProjectEntry(
            enclosingRoot,
            relSegments,
            declaration: rawDep,
            field: 'hook dependency from package "$packageName"',
          );
          if (type != FileSystemEntityType.file) {
            hasCompleteDependencies = false;
            break;
          }
          dependencies.add(resolvedPath);
        } on Object {
          hasCompleteDependencies = false;
          break;
        }
      } else {
        if (FileSystemEntity.typeSync(depPath, followLinks: false) !=
            FileSystemEntityType.file) {
          hasCompleteDependencies = false;
          break;
        }
        dependencies.add(depPath);
      }
      if (dependencies.length > maxTrackedBuildInputs) {
        hasCompleteDependencies = false;
        break;
      }
    }
    if (!hasCompleteDependencies) dependencies.clear();
  }
  final depList = dependencies;
  final rawAssets = decoded['assets'];
  if (rawAssets == null) {
    return (
      assets: const [],
      dependencies: depList,
      hasCompleteDependencies: hasCompleteDependencies,
    );
  }
  if (rawAssets is! List<Object?>) {
    throw FormatException(
      'Hook output `assets` from package "$packageName" must be a list.',
    );
  }
  final result = <_ParsedCodeAsset>[];
  for (final raw in rawAssets) {
    if (raw is! Map<String, Object?>) {
      throw FormatException(
        'Hook output `assets` entries from package "$packageName" must be '
        'JSON objects.',
      );
    }
    if (raw['type'] != 'code_assets/code') continue;
    final encoding = raw['encoding'];
    if (encoding is! Map<String, Object?>) {
      throw FormatException(
        'Malformed code asset encoding from package "$packageName".',
      );
    }
    final id = encoding['id'];
    final linkMode = encoding['link_mode'];
    if (id is! String ||
        id.isEmpty ||
        linkMode is! Map<String, Object?> ||
        linkMode['type'] is! String) {
      throw FormatException(
        'Malformed code asset metadata from package "$packageName".',
      );
    }
    final rawFile = encoding['file'];
    final file = rawFile is String && rawFile.isNotEmpty ? File(rawFile) : null;
    final uri = linkMode['uri'];
    result.add((
      id: id,
      linkModeType: linkMode['type']! as String,
      file: file,
      systemUri: uri is String ? uri : null,
    ));
  }
  return (
    assets: result,
    dependencies: depList,
    hasCompleteDependencies: hasCompleteDependencies,
  );
}

List<({PackageConfigEntry pkg, File buildHook})> _discoverHookPackages(
  PackageConfig config,
) {
  final hookPackages = <({PackageConfigEntry pkg, File buildHook})>[];
  for (final pkg in config.packages) {
    final hookDirPath = p.join(pkg.rootPath, 'hook');
    final hookDirType = FileSystemEntity.typeSync(
      hookDirPath,
      followLinks: false,
    );
    if (hookDirType == FileSystemEntityType.notFound) continue;
    if (hookDirType == FileSystemEntityType.link) {
      throw FormatException(
        'Package "${pkg.name}" has a symbolic link or junction at hook/: '
        '$hookDirPath',
      );
    }
    if (hookDirType != FileSystemEntityType.directory) continue;

    final linkHook = File(p.join(hookDirPath, 'link.dart'));
    if (FileSystemEntity.typeSync(linkHook.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FormatException(
        'Package "${pkg.name}" declares hook/link.dart, which is not yet '
        'supported on CTR.',
      );
    }
    final buildHook = File(p.join(hookDirPath, 'build.dart'));
    final buildHookType = FileSystemEntity.typeSync(
      buildHook.path,
      followLinks: false,
    );
    if (buildHookType == FileSystemEntityType.link) {
      throw FormatException(
        'Package "${pkg.name}" has a symbolic link at hook/build.dart: '
        '${buildHook.path}',
      );
    }
    if (buildHookType == FileSystemEntityType.file) {
      hookPackages.add((pkg: pkg, buildHook: buildHook));
    }
  }
  hookPackages.sort((a, b) => a.pkg.name.compareTo(b.pkg.name));
  return hookPackages;
}

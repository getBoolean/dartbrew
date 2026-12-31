import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../../cache/cache.dart';
import '../../sdk/devkitpro.dart';
import '../../sdk/package_config.dart';
import '../../sdk/sdk.dart';
import 'build_options.dart';
import 'native_config.dart';
import 'pipeline.dart';
import 'project_pubspec.dart';
import 'romfs.dart';
import 'safe_yaml.dart';

/// Maximum byte size accepted for `build_cache.json` and dependency files.
const maxBuildCacheBytes = 4 * 1024 * 1024;

/// Maximum number of unique tracked input files accepted in a build cache.
const maxTrackedBuildInputs = 16384;

/// Maximum byte size for an individual tracked build input file (64 MiB).
const maxCachedInputFileBytes = 64 * 1024 * 1024;

/// Maximum byte size accepted for a cached `.3dsx` artifact (256 MiB).
const maxCachedArtifactBytes = 256 * 1024 * 1024;

/// Maximum byte size accepted for a cached split-JIT `.dill` kernel (16 MiB).
const maxSplitKernelArtifactBytes = 16 * 1024 * 1024;

/// Maximum number of staged shared libraries accepted in a build cache.
const maxCachedSharedLibraries = 256;

/// File name of the per-output incremental build cache metadata record.
const buildCacheFileName = 'build_cache.json';

/// Returns `true` when [path] starts with two slash/backslash characters
/// (`\\`, `//`, `\/`, or `/\`), covering Windows UNC, device, and
/// extended-length prefixes.
bool isUncOrDevicePath(String path) =>
    path.length >= 2 &&
    (path.codeUnitAt(0) == 0x5C || path.codeUnitAt(0) == 0x2F) &&
    (path.codeUnitAt(1) == 0x5C || path.codeUnitAt(1) == 0x2F);

/// Canonical deduplication key for filesystem paths (case-folded on
/// case-insensitive Windows and macOS volumes).
String buildCachePathKey(String path) {
  final normalized = p.normalize(p.absolute(path));
  return (Platform.isWindows || Platform.isMacOS)
      ? normalized.toLowerCase()
      : normalized;
}

/// Returns the relative segments of [candidate] inside [root], comparing
/// prefix segments case-insensitively on Windows and macOS, or `null` when
/// [candidate] is not strictly within [root].
List<String>? relativePathSegmentsWithin(String root, String candidate) {
  final rootParts = p.split(p.normalize(p.absolute(root)));
  final targetParts = p.split(p.normalize(p.absolute(candidate)));
  if (targetParts.length <= rootParts.length) return null;
  final foldCase = Platform.isWindows || Platform.isMacOS;
  for (var i = 0; i < rootParts.length; i++) {
    final a = foldCase ? rootParts[i].toLowerCase() : rootParts[i];
    final b = foldCase ? targetParts[i].toLowerCase() : targetParts[i];
    if (a != b) return null;
  }
  return targetParts.sublist(rootParts.length);
}

const _readChunkBytes = 65536;
final _digestPattern = RegExp(r'^[0-9a-f]{64}$');

/// Returns `true` when [project]'s `.dart_tool/package_config.json` is safe
/// to reuse without running `dart pub get`.
///
/// Fails closed (returns `false`) on workspaces, missing/symlinked files or
/// `.dart_tool`, stale timestamps relative to `pubspec.yaml`, `pubspec.lock`,
/// `pubspec_overrides.yaml`, or dependency manifests, deleted
/// `pubspec_overrides.yaml` still recorded in `pubspec.lock`, empty/stub
/// configs, or missing dependency directories.
bool isPackageConfigFresh(String project) {
  try {
    final root = p.normalize(p.absolute(project));
    final dartToolDir = p.join(root, '.dart_tool');
    final pubspecFile = File(p.join(root, 'pubspec.yaml'));
    final lockFile = File(p.join(root, 'pubspec.lock'));
    final overridesFile = File(p.join(root, 'pubspec_overrides.yaml'));
    final packageConfigFile = File(p.join(dartToolDir, 'package_config.json'));
    if (FileSystemEntity.typeSync(dartToolDir, followLinks: false) !=
            FileSystemEntityType.directory ||
        !_isRegularFile(pubspecFile.path) ||
        !_isRegularFile(lockFile.path) ||
        !_isRegularFile(packageConfigFile.path)) {
      return false;
    }
    final pubspec = _readSafeYamlMapOrNull(pubspecFile);
    if (pubspec == null) return false;
    if (_declaresWorkspace(pubspec)) return false;

    final overridesType = FileSystemEntity.typeSync(
      overridesFile.path,
      followLinks: false,
    );
    if (overridesType != FileSystemEntityType.notFound) {
      if (overridesType != FileSystemEntityType.file) return false;
      final overrides = _readSafeYamlMapOrNull(overridesFile);
      if (overrides == null || _declaresWorkspace(overrides)) return false;
    } else {
      // Deleting pubspec_overrides.yaml leaves pubspec.yaml and pubspec.lock
      // timestamps unchanged; fail closed whenever pubspec.yaml also declares
      // dependency_overrides or pubspec.lock still marks overridden packages.
      if (pubspec['dependency_overrides'] != null) return false;
      final lockMap = _readSafeYamlMapOrNull(lockFile);
      if (lockMap == null || _lockHasOverrides(lockMap)) return false;
    }

    final configMtime = packageConfigFile.statSync().modified;
    if (configMtime.isBefore(pubspecFile.statSync().modified) ||
        configMtime.isBefore(lockFile.statSync().modified)) {
      return false;
    }
    if (overridesType == FileSystemEntityType.file &&
        configMtime.isBefore(overridesFile.statSync().modified)) {
      return false;
    }

    final config = PackageConfig.read(packageConfigFile);
    if (config.packages.isEmpty) return false;
    final projectName = pubspec['name'];
    if (projectName is! String || projectName.isEmpty) return false;
    final ownEntry = config.find(projectName);
    if (ownEntry == null || !p.equals(p.normalize(ownEntry.rootPath), root)) {
      return false;
    }

    for (final entry in config.packages) {
      if (FileSystemEntity.typeSync(entry.rootPath, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
      for (final manifestName in const [
        'pubspec.yaml',
        'pubspec_overrides.yaml',
      ]) {
        final manifestPath = p.join(entry.rootPath, manifestName);
        final manifestType = FileSystemEntity.typeSync(
          manifestPath,
          followLinks: false,
        );
        if (manifestType == FileSystemEntityType.notFound) continue;
        if (manifestType != FileSystemEntityType.file) return false;
        if (configMtime.isBefore(File(manifestPath).statSync().modified)) {
          return false;
        }
      }
    }
    return true;
  } on Object {
    return false;
  }
}

bool _isRegularFile(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false) ==
    FileSystemEntityType.file;

bool _verifyNoSymlinksUnder(
  String root,
  String target, {
  required bool expectFile,
}) {
  final normalizedRoot = p.normalize(p.absolute(root));
  final normalizedTarget = p.normalize(p.absolute(target));
  final parts = relativePathSegmentsWithin(normalizedRoot, normalizedTarget);
  if (parts == null || parts.isEmpty) return false;
  var current = normalizedRoot;
  for (var i = 0; i < parts.length; i++) {
    current = p.join(current, parts[i]);
    final type = FileSystemEntity.typeSync(current, followLinks: false);
    if (type == FileSystemEntityType.link) return false;
    final isLeaf = i == parts.length - 1;
    if (!isLeaf && type != FileSystemEntityType.directory) return false;
    if (isLeaf && expectFile && type != FileSystemEntityType.file) return false;
    if (isLeaf && !expectFile && type != FileSystemEntityType.directory) {
      return false;
    }
  }
  return true;
}

Uint8List? _readBoundedBytes(File file, int maxBytes) {
  if (!_isRegularFile(file.path)) return null;
  RandomAccessFile? raf;
  try {
    raf = file.openSync(mode: FileMode.read);
    final builder = BytesBuilder(copy: false);
    final buffer = Uint8List(_readChunkBytes);
    var total = 0;
    while (true) {
      final count = raf.readIntoSync(buffer);
      if (count == 0) break;
      total += count;
      if (total > maxBytes) return null;
      builder.add(Uint8List.fromList(Uint8List.sublistView(buffer, 0, count)));
    }
    return builder.takeBytes();
  } on Object {
    return null;
  } finally {
    raf?.closeSync();
  }
}

String? _readBoundedUtf8(File file, int maxBytes) {
  final bytes = _readBoundedBytes(file, maxBytes);
  if (bytes == null) return null;
  try {
    return utf8.decode(bytes);
  } on FormatException {
    return null;
  }
}

Future<String?> _boundedFileDigest(String path, int maxBytes) async {
  if (!_isRegularFile(path)) return null;
  RandomAccessFile? raf;
  try {
    raf = await File(path).open(mode: FileMode.read);
    late final Digest digest;
    final hasher = sha256.startChunkedConversion(
      ChunkedConversionSink<Digest>.withCallback((chunks) {
        digest = chunks.single;
      }),
    );
    final buffer = Uint8List(_readChunkBytes);
    var total = 0;
    while (true) {
      final count = await raf.readInto(buffer);
      if (count == 0) break;
      total += count;
      if (total > maxBytes) return null;
      hasher.addSlice(buffer, 0, count, false);
    }
    hasher.close();
    return digest.toString();
  } on Object {
    return null;
  } finally {
    await raf?.close();
  }
}

YamlMap? _readSafeYamlMapOrNull(File file) {
  final source = _readBoundedUtf8(file, maxPubspecBytes);
  if (source == null) return null;
  validateSafeYamlSource(source, file.path);
  final parsed = loadYaml(source, sourceUrl: file.uri);
  return parsed is YamlMap ? parsed : null;
}

bool _declaresWorkspace(YamlMap map) =>
    map['resolution'] == 'workspace' || map.containsKey('workspace');

bool _lockHasOverrides(YamlMap lockMap) {
  final packages = lockMap['packages'];
  if (packages is! YamlMap) return false;
  for (final value in packages.values) {
    if (value is YamlMap) {
      final dep = value['dependency'];
      if (dep == 'direct overridden' || dep == 'transitive overridden') {
        return true;
      }
    }
  }
  return false;
}

/// Parses a Ninja/Make dependency file produced by `ctr-kernel --depfile` or
/// `gcc -MMD -MF`.
///
/// Uses bounded streaming reads, handles backslash-newline continuations,
/// escaped spaces/backslashes, and Windows drive-letter colons, rejects
/// multi-rule depfiles, deduplicates entries, and caps unique entries at
/// [maxTrackedBuildInputs]. Returns `null` on any malformed or unsafe input.
List<String>? parseDepfile(File depfile) {
  final raw = _readBoundedUtf8(depfile, maxBuildCacheBytes);
  if (raw == null || raw.isEmpty || raw.contains('\x00')) return null;

  final joined = raw.replaceAll(RegExp(r'\\\r?\n'), ' ');
  final lines = joined.split('\n');
  final nonEmpty = [
    for (final line in lines)
      if (line.trim().isNotEmpty) line,
  ];
  if (nonEmpty.isEmpty) return null;
  for (var idx = 1; idx < nonEmpty.length; idx++) {
    if (_findDepfileSeparator(nonEmpty[idx]) >= 0) return null;
  }

  final ruleText = nonEmpty.join(' ');
  final separator = _findDepfileSeparator(ruleText);
  if (separator < 0) return null;

  final depsText = ruleText.substring(separator + 1);
  final deps = <String>[];
  final seenKeys = <String>{};
  var i = 0;
  final len = depsText.length;
  bool isWs(int c) => c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A;

  while (i < len) {
    while (i < len && isWs(depsText.codeUnitAt(i))) {
      i++;
    }
    if (i >= len) break;
    final buf = StringBuffer();
    while (i < len && !isWs(depsText.codeUnitAt(i))) {
      final c = depsText.codeUnitAt(i);
      if (c == 0x5C && i + 1 < len) {
        final next = depsText.codeUnitAt(i + 1);
        if (next == 0x5C ||
            next == 0x20 ||
            next == 0x3A ||
            next == 0x23 ||
            next == 0x09) {
          buf.writeCharCode(next);
          i += 2;
          continue;
        }
        buf.writeCharCode(c);
        i++;
        continue;
      }
      if (c == 0x24 && i + 1 < len && depsText.codeUnitAt(i + 1) == 0x24) {
        buf.writeCharCode(0x24);
        i += 2;
        continue;
      }
      buf.writeCharCode(c);
      i++;
    }
    final token = buf.toString();
    if (token.isEmpty || token.contains('\x00') || isUncOrDevicePath(token)) {
      return null;
    }
    final key = (Platform.isWindows || Platform.isMacOS)
        ? token.toLowerCase()
        : token;
    if (seenKeys.add(key)) {
      deps.add(token);
      if (deps.length > maxTrackedBuildInputs) return null;
    }
  }
  return deps.isEmpty ? null : deps;
}

int _findDepfileSeparator(String text) {
  final len = text.length;
  var i = 0;
  while (i < len) {
    final c = text.codeUnitAt(i);
    if (c == 0x5C && i + 1 < len) {
      final next = text.codeUnitAt(i + 1);
      if (next == 0x5C || next == 0x20 || next == 0x3A || next == 0x23) {
        i += 2;
        continue;
      }
    }
    if (c == 0x3A) {
      final next = i + 1 < len ? text.codeUnitAt(i + 1) : -1;
      if (next == -1 ||
          next == 0x20 ||
          next == 0x09 ||
          next == 0x0D ||
          next == 0x0A) {
        return i;
      }
    }
    i++;
  }
  return -1;
}

/// Computes the canonical SHA-256 fingerprint of all build configuration,
/// manifests, per-package hook states, assets, SMDH metadata, toolchain
/// versions, and native settings that affect a CTR application build.
///
/// Returns `null` (fail closed) when `devkitARM` or `libctru` version is
/// `'unknown'`, when any present manifest or package config is non-regular
/// (including symbolic links), or when `packageConfig` cannot be parsed.
Future<String?> computeCtrBuildConfigSha256({
  required NativeSdk sdk,
  required DevkitPro devkitPro,
  required BuildMode mode,
  required String fixture,
  required String project,
  required String entry,
  required File application,
  required bool allowSplitJit,
  required BuildOptions buildOptions,
  required Uint8List smdh,
  required RomfsAssetTree? declaredAssets,
  required CtrNativeConfig nativeConfig,
  required File packageConfig,
}) async {
  if (devkitPro.versions.devkitARM == 'unknown' ||
      devkitPro.versions.libctru == 'unknown') {
    return null;
  }
  final projectRoot = p.normalize(p.absolute(project));
  final normalizedEntry = p.normalize(p.absolute(entry));
  final normalizedApp = p.normalize(p.absolute(application.path));
  final normalizedPackageConfig = p.normalize(p.absolute(packageConfig.path));

  Future<({bool ok, String? digest})> optionalFileHash(String path) async {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return (ok: true, digest: null);
    if (type != FileSystemEntityType.file) return (ok: false, digest: null);
    final digest = await _boundedFileDigest(path, maxCachedInputFileBytes);
    return (ok: digest != null, digest: digest);
  }

  final pubspecHash = await optionalFileHash(
    p.join(projectRoot, 'pubspec.yaml'),
  );
  final lockHash = await optionalFileHash(p.join(projectRoot, 'pubspec.lock'));
  final overridesHash = await optionalFileHash(
    p.join(projectRoot, 'pubspec_overrides.yaml'),
  );
  final pkgConfigHash = await optionalFileHash(normalizedPackageConfig);
  if (!pubspecHash.ok ||
      !lockHash.ok ||
      !overridesHash.ok ||
      !pkgConfigHash.ok) {
    return null;
  }

  final hookStates = <List<String>>[];
  if (pkgConfigHash.digest != null) {
    final PackageConfig parsedConfig;
    try {
      parsedConfig = PackageConfig.read(
        File(normalizedPackageConfig),
        allowEmptyObject: true,
      );
    } on Object {
      return null;
    }
    final sortedPackages = [...parsedConfig.packages]
      ..sort((a, b) => a.name.compareTo(b.name));
    for (final pkg in sortedPackages) {
      final hookDir = p.join(pkg.rootPath, 'hook');
      hookStates.add([
        pkg.name,
        pkg.rootPath,
        FileSystemEntity.typeSync(hookDir, followLinks: false).toString(),
        FileSystemEntity.typeSync(
          p.join(hookDir, 'build.dart'),
          followLinks: false,
        ).toString(),
        FileSystemEntity.typeSync(
          p.join(hookDir, 'link.dart'),
          followLinks: false,
        ).toString(),
      ]);
    }
  }

  final sortedDefines = _sortedStringMap(buildOptions.defines);
  final assetRecord = declaredAssets == null
      ? null
      : {
          'directories': declaredAssets.directories,
          'files': [
            for (final MapEntry(:key, :value) in declaredAssets.files.entries)
              [key, sha256.convert(value).toString()],
          ],
        };
  final nativeRecord = {
    'sources': nativeConfig.sources,
    'include_dirs': nativeConfig.includeDirs,
    'include_packages': nativeConfig.includePackages,
    'defines': _sortedNullableStringMap(nativeConfig.defines),
    'exports': nativeConfig.exports,
    'link_mode': nativeConfig.linkMode.value,
    'shared_libraries': [
      for (final lib in nativeConfig.sharedLibraries)
        {
          'file_name': lib.fileName,
          'sources': lib.sources,
          'include_dirs': lib.includeDirs,
          'defines': _sortedNullableStringMap(lib.defines),
          'depends_on': lib.dependsOn,
        },
    ],
    'hook_user_defines': _canonicalize(nativeConfig.hookUserDefines),
  };
  final payload = [
    'ctr-build-cache-v1',
    sdk.manifestSha256,
    devkitPro.root,
    devkitPro.armRoot,
    devkitPro.versions.devkitARM,
    devkitPro.versions.libctru,
    mode.name,
    fixture,
    projectRoot,
    normalizedEntry,
    normalizedApp,
    allowSplitJit,
    {
      'enable_asserts': buildOptions.enableAsserts,
      'defines': sortedDefines,
      'experiments': buildOptions.experiments,
      'vm_options': buildOptions.vmOptions,
      'packages_path': buildOptions.packagesPath,
      'verbosity': buildOptions.verbosity,
      'bundle_package_config': buildOptions.bundlePackageConfig,
    },
    sha256.convert(smdh).toString(),
    pubspecHash.digest,
    lockHash.digest,
    overridesHash.digest,
    pkgConfigHash.digest,
    hookStates,
    assetRecord,
    nativeRecord,
  ];
  return sha256.convert(utf8.encode(jsonEncode(payload))).toString();
}

Map<String, String> _sortedStringMap(Map<String, String> map) => {
  for (final key in map.keys.toList()..sort()) key: map[key]!,
};

Map<String, String?> _sortedNullableStringMap(Map<String, String?> map) => {
  for (final key in map.keys.toList()..sort()) key: map[key],
};

Object? _canonicalize(Object? value) => switch (value) {
  final Map<Object?, Object?> map => {
    for (final key in map.keys.whereType<String>().toList()..sort())
      key: _canonicalize(map[key]),
  },
  final List<Object?> list => [for (final item in list) _canonicalize(item)],
  _ => value,
};

/// Loads and verifies `<output>/build_cache.json`, returning the cached
/// [CtrBuild] only when configuration, SDK identity, every tracked input
/// SHA-256, the output artifact, any split-JIT runner, and any staged `.so`
/// files all pass integrity and containment checks.
///
/// Returns `null` on any miss, corruption, symlink, bound violation, or
/// mismatch.
Future<CtrBuild?> tryLoadCtrBuildCache({
  required Directory output,
  required Directory work,
  required NativeSdk sdk,
  required BuildMode mode,
  required String fixture,
  required String entry,
  required String projectRoot,
  required bool allowSplitJit,
  required File expectedApplication,
  required String expectedConfigSha256,
  Map<String, String>? environment,
}) async {
  final cacheFile = File(p.join(output.path, buildCacheFileName));
  if (!_isRegularFile(cacheFile.path)) return null;
  try {
    final rawText = _readBoundedUtf8(cacheFile, maxBuildCacheBytes);
    if (rawText == null) return null;
    final decoded = jsonDecode(rawText);
    if (decoded is! Map<String, Object?>) return null;
    final expectedCompatibility = switch (mode) {
      BuildMode.aot => sdk.manifest.runtime.aot.compatibility,
      BuildMode.jit => sdk.manifest.runtime.jit.compatibility,
    };
    if (decoded['schema'] != 1 ||
        decoded['config_sha256'] != expectedConfigSha256 ||
        decoded['mode'] != mode.name ||
        decoded['fixture'] != fixture ||
        decoded['sdk_manifest_sha256'] != sdk.manifestSha256) {
      return null;
    }
    final compatibility = decoded['compatibility'];
    final buildId = decoded['build_id'];
    final artifactSha256 = decoded['artifact_sha256'];
    final payloadSha256 = decoded['payload_sha256'];
    final sdkHead = decoded['sdk_head'];
    final romfsSha256 = decoded['romfs_sha256'];
    final appPath = decoded['application_path'];
    final launchKind = decoded['launch_kind'];
    final rawInputs = decoded['inputs'];
    final rawShared = decoded['shared_libraries'];
    if (compatibility != expectedCompatibility ||
        sdkHead != sdk.manifest.runtime.sdkHead ||
        buildId is! String ||
        !_digestPattern.hasMatch(buildId) ||
        artifactSha256 is! String ||
        !_digestPattern.hasMatch(artifactSha256) ||
        payloadSha256 is! String ||
        !_digestPattern.hasMatch(payloadSha256) ||
        (romfsSha256 != null &&
            (romfsSha256 is! String ||
                !_digestPattern.hasMatch(romfsSha256))) ||
        appPath is! String ||
        appPath.contains('\x00') ||
        isUncOrDevicePath(appPath) ||
        rawInputs is! Map<String, Object?> ||
        rawInputs.isEmpty ||
        rawInputs.length > maxTrackedBuildInputs ||
        rawShared is! List<Object?> ||
        rawShared.length > maxCachedSharedLibraries) {
      return null;
    }

    final normalizedProjectRoot = p.normalize(p.absolute(projectRoot));
    final normalizedEntry = p.normalize(p.absolute(entry));
    final seenInputs = <String>{};
    var sawEntry = false;
    for (final MapEntry(key: rawPath, value: rawDigest) in rawInputs.entries) {
      if (!p.isAbsolute(rawPath) ||
          rawPath.contains('\x00') ||
          isUncOrDevicePath(rawPath) ||
          rawDigest is! String ||
          !_digestPattern.hasMatch(rawDigest)) {
        return null;
      }
      final normalizedPath = p.normalize(p.absolute(rawPath));
      if (isUncOrDevicePath(normalizedPath)) return null;
      if (!seenInputs.add(buildCachePathKey(normalizedPath))) return null;
      if (p.equals(normalizedPath, normalizedEntry)) sawEntry = true;
      if (relativePathSegmentsWithin(normalizedProjectRoot, normalizedPath) !=
              null &&
          !_verifyNoSymlinksUnder(
            normalizedProjectRoot,
            normalizedPath,
            expectFile: true,
          )) {
        return null;
      }
      final actual = await _boundedFileDigest(
        normalizedPath,
        maxCachedInputFileBytes,
      );
      if (actual != rawDigest) return null;
    }
    if (!sawEntry) return null;

    final normalizedOutput = p.normalize(p.absolute(output.path));
    final normalizedApp = p.normalize(p.absolute(appPath));
    if (isUncOrDevicePath(normalizedApp)) return null;
    final expectedAppPath = switch (launchKind) {
      'embedded' => p.normalize(p.absolute(expectedApplication.path)),
      'split_jit' when allowSplitJit && mode == BuildMode.jit => p.normalize(
        p.absolute(p.setExtension(expectedApplication.path, '.dill')),
      ),
      _ => null,
    };
    if (expectedAppPath == null ||
        !p.equals(normalizedApp, expectedAppPath) ||
        !_verifyNoSymlinksUnder(
          normalizedOutput,
          normalizedApp,
          expectFile: true,
        )) {
      return null;
    }
    final maxAppBytes = launchKind == 'split_jit'
        ? maxSplitKernelArtifactBytes
        : maxCachedArtifactBytes;
    final artifactBytes = _readBoundedBytes(File(normalizedApp), maxAppBytes);
    if (artifactBytes == null ||
        sha256.convert(artifactBytes).toString() != artifactSha256) {
      return null;
    }

    final CtrLaunchArtifact launchArtifact;
    String? elfSha256;
    if (launchKind == 'embedded') {
      final rawElf = decoded['elf_sha256'];
      if (rawElf is! String || !_digestPattern.hasMatch(rawElf)) return null;
      elfSha256 = rawElf;
      launchArtifact = const EmbeddedAppArtifact();
    } else {
      if (decoded['elf_sha256'] != null) return null;
      final runnerPath = decoded['runner_path'];
      final runnerSha256 = decoded['runner_sha256'];
      if (runnerPath is! String ||
          runnerPath.contains('\x00') ||
          isUncOrDevicePath(runnerPath) ||
          runnerSha256 is! String ||
          !_digestPattern.hasMatch(runnerSha256)) {
        return null;
      }
      final cacheRoot = p.normalize(
        p.absolute(NativeCache.forUser(environment: environment).root.path),
      );
      if (FileSystemEntity.typeSync(p.dirname(cacheRoot), followLinks: false) !=
              FileSystemEntityType.directory ||
          FileSystemEntity.typeSync(cacheRoot, followLinks: false) !=
              FileSystemEntityType.directory) {
        return null;
      }
      final normalizedRunner = p.normalize(p.absolute(runnerPath));
      if (isUncOrDevicePath(normalizedRunner)) return null;
      final relParts = relativePathSegmentsWithin(cacheRoot, normalizedRunner);
      if (relParts == null ||
          relParts.length != 2 ||
          !_digestPattern.hasMatch(relParts[0]) ||
          relParts[1] != 'runner.3dsx' ||
          !_verifyNoSymlinksUnder(
            cacheRoot,
            normalizedRunner,
            expectFile: true,
          )) {
        return null;
      }
      final actualRunnerSha = await _boundedFileDigest(
        normalizedRunner,
        maxCachedArtifactBytes,
      );
      if (actualRunnerSha != runnerSha256) return null;
      launchArtifact = SplitJitArtifact(
        runner: File(normalizedRunner),
        kernel: File(normalizedApp),
      );
    }

    final normalizedWork = p.normalize(p.absolute(work.path));
    final sharedLibraries = <StagedSharedLibrary>[];
    final seenSharedNames = <String>{};
    var totalSharedBytes = 0;
    for (final rawLib in rawShared) {
      if (rawLib is! Map<String, Object?>) return null;
      final fileName = rawLib['file_name'];
      final libPath = rawLib['path'];
      final digest = rawLib['sha256'];
      if (fileName is! String ||
          !isValidCtrSharedLibraryName(fileName) ||
          isBannedHostSharedLibrary(fileName) ||
          !seenSharedNames.add(fileName.toLowerCase()) ||
          libPath is! String ||
          libPath.contains('\x00') ||
          isUncOrDevicePath(libPath) ||
          digest is! String ||
          !_digestPattern.hasMatch(digest)) {
        return null;
      }
      final normalizedLib = p.normalize(p.absolute(libPath));
      if (isUncOrDevicePath(normalizedLib) ||
          p.basename(normalizedLib) != fileName ||
          !_verifyNoSymlinksUnder(
            normalizedWork,
            normalizedLib,
            expectFile: true,
          )) {
        return null;
      }
      totalSharedBytes += File(normalizedLib).lengthSync();
      if (totalSharedBytes > ctrMaxTotalSharedObjectBytes) return null;
      final actualLibSha = await _boundedFileDigest(
        normalizedLib,
        ctrMaxSharedObjectBytes,
      );
      if (actualLibSha != digest) return null;
      sharedLibraries.add(
        StagedSharedLibrary(
          fileName: fileName,
          file: File(normalizedLib),
          sha256Hex: digest,
        ),
      );
    }

    return CtrBuild(
      application: File(normalizedApp),
      artifact: artifactBytes,
      mode: mode,
      fixture: fixture,
      compatibility: compatibility as String,
      buildId: buildId,
      artifactSha256: artifactSha256,
      payloadSha256: payloadSha256,
      elfSha256: elfSha256,
      sdkManifestSha256: sdk.manifestSha256,
      sdkHead: sdkHead as String,
      romfsSha256: romfsSha256 as String?,
      sharedLibraries: List.unmodifiable(sharedLibraries),
      launchArtifact: launchArtifact,
    );
  } on Object {
    return null;
  }
}

/// Atomically writes `<output>/build_cache.json` for [build] when
/// [CtrBuild.trackedInputs] is non-empty and every input is a safe regular
/// file within size and count bounds.
Future<void> saveCtrBuildCache({
  required Directory output,
  required CtrBuild build,
  required String configSha256,
  required String entry,
  required String projectRoot,
}) async {
  final tracked = build.trackedInputs;
  if (tracked == null || tracked.isEmpty) return;

  final normalizedProjectRoot = p.normalize(p.absolute(projectRoot));
  final normalizedEntry = p.normalize(p.absolute(entry));
  final seenKeys = <String>{};
  final uniquePaths = <String>[];
  for (final raw in [normalizedEntry, ...tracked]) {
    if (raw.contains('\x00') || isUncOrDevicePath(raw)) return;
    final normalized = p.normalize(p.absolute(raw));
    if (isUncOrDevicePath(normalized)) return;
    if (seenKeys.add(buildCachePathKey(normalized))) {
      uniquePaths.add(normalized);
      if (uniquePaths.length > maxTrackedBuildInputs) return;
    }
  }
  uniquePaths.sort();

  final inputs = <String, String>{};
  for (final path in uniquePaths) {
    if (relativePathSegmentsWithin(normalizedProjectRoot, path) != null &&
        !_verifyNoSymlinksUnder(
          normalizedProjectRoot,
          path,
          expectFile: true,
        )) {
      return;
    }
    final digest = await _boundedFileDigest(path, maxCachedInputFileBytes);
    if (digest == null) return;
    inputs[path] = digest;
  }

  final String launchKind;
  String? runnerPath;
  String? runnerSha256;
  switch (build.launchArtifact) {
    case EmbeddedAppArtifact():
      launchKind = 'embedded';
    case SplitJitArtifact(:final runner):
      launchKind = 'split_jit';
      final normalizedRunner = p.normalize(p.absolute(runner.path));
      if (normalizedRunner.contains('\x00') ||
          isUncOrDevicePath(runner.path) ||
          isUncOrDevicePath(normalizedRunner)) {
        return;
      }
      final digest = await _boundedFileDigest(
        normalizedRunner,
        maxCachedArtifactBytes,
      );
      if (digest == null) return;
      runnerPath = normalizedRunner;
      runnerSha256 = digest;
  }

  final record = <String, Object?>{
    'schema': 1,
    'config_sha256': configSha256,
    'inputs': inputs,
    'application_path': p.normalize(p.absolute(build.application.path)),
    'mode': build.mode.name,
    'fixture': build.fixture,
    'compatibility': build.compatibility,
    'build_id': build.buildId,
    'artifact_sha256': build.artifactSha256,
    'payload_sha256': build.payloadSha256,
    'elf_sha256': build.elfSha256,
    'sdk_manifest_sha256': build.sdkManifestSha256,
    'sdk_head': build.sdkHead,
    'romfs_sha256': build.romfsSha256,
    'launch_kind': launchKind,
    'runner_path': runnerPath,
    'runner_sha256': runnerSha256,
    'shared_libraries': [
      for (final lib in build.sharedLibraries)
        {
          'file_name': lib.fileName,
          'path': p.normalize(p.absolute(lib.file.path)),
          'sha256': lib.sha256Hex,
        },
    ],
  };

  if (FileSystemEntity.typeSync(output.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return;
  }
  final cachePath = p.join(output.path, buildCacheFileName);
  final existingType = FileSystemEntity.typeSync(cachePath, followLinks: false);
  if (existingType != FileSystemEntityType.notFound &&
      existingType != FileSystemEntityType.file) {
    throw FileSystemException(
      'Refusing to overwrite non-regular build cache file',
      cachePath,
    );
  }
  final random = Random.secure();
  final nonce = List.generate(
    8,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final tempFile = File('$cachePath.tmp.$pid.$nonce');
  try {
    tempFile.createSync(exclusive: true);
    tempFile.writeAsStringSync('${jsonEncode(record)}\n');
    tempFile.renameSync(cachePath);
  } on Object {
    if (tempFile.existsSync()) {
      try {
        tempFile.deleteSync();
      } on Object {
        // Ignore cleanup failure.
      }
    }
    rethrow;
  }
}

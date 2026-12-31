import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dartbrew/native_build.dart';
import 'package:path/path.dart' as p;

import 'build_identity.dart';
import 'compile_plan.dart';
import 'precompiler.dart';
import 'sdk_build.dart';
import 'sqlite_source.dart';

/// SDK library keys retained in the CTR analyzer's filtered `libraries.dart`.
const ctrAnalyzerSdkLibraries = <String>{
  'async',
  'cli',
  'collection',
  'convert',
  'core',
  'developer',
  'ffi',
  '_http',
  '_internal',
  'io',
  'isolate',
  'math',
  'nativewrappers',
  'typed_data',
  '_vm',
  'vmservice_io',
};

const _ctrSdkLibExtraFiles = ['html/dartium/nativewrappers.dart'];

const _ctrSdkLibSubdirs = [
  'async',
  'cli',
  'collection',
  'convert',
  'core',
  'developer',
  'ffi',
  '_http',
  'internal',
  'io',
  'isolate',
  'math',
  'typed_data',
  '_vm',
  'vmservice',
];

const _ctrSdkLibInternalFiles = ['allowed_experiments.json', 'fix_data.yaml'];

const _ctrSdkLibInternalSubdirs = [
  'ctr',
  'sdk_library_metadata',
  'vm',
  'vm_shared',
];

const _ctrSdkLibAllowedExtensions = {'.dart', '.json', '.yaml'};

const _ctrSdkLibrariesAsset =
    'ctr-sdk-lib/lib/_internal/sdk_library_metadata/lib/libraries.dart';

/// Filters `sdk/lib/_internal/sdk_library_metadata/lib/libraries.dart` so its
/// `libraries` map contains only [ctrAnalyzerSdkLibraries].
///
/// Throws a [FormatException] if the map structure is missing or malformed, if
/// a required library is absent, if a duplicate key appears, or if an excluded
/// library remains in the output.
String filterCtrSdkLibrariesDart(String source) {
  final parsed = _parseLibrariesMap(source);
  final foundKeys = {for (final entry in parsed.entries) entry.key};
  final missing = ctrAnalyzerSdkLibraries.difference(foundKeys).toList()
    ..sort();
  if (missing.isNotEmpty) {
    throw FormatException(
      'Missing required CTR SDK libraries in libraries.dart: '
      '${missing.join(', ')}',
    );
  }
  final retained = parsed.entries
      .where((entry) => ctrAnalyzerSdkLibraries.contains(entry.key))
      .toList();
  final buffer = StringBuffer()
    ..write(source.substring(0, parsed.openBrace + 1))
    ..writeln();
  for (final entry in retained) {
    buffer
      ..write('  ')
      ..write(entry.text)
      ..writeln(',');
  }
  buffer.write(source.substring(parsed.closeBrace));
  final output = buffer.toString();

  final verified = _parseLibrariesMap(output);
  final verifiedKeys = {for (final entry in verified.entries) entry.key};
  final unexpected = verifiedKeys.difference(ctrAnalyzerSdkLibraries).toList()
    ..sort();
  if (unexpected.isNotEmpty) {
    throw FormatException(
      'Excluded libraries remained after filtering libraries.dart: '
      '${unexpected.join(', ')}',
    );
  }
  final missingAfter = ctrAnalyzerSdkLibraries.difference(verifiedKeys).toList()
    ..sort();
  if (missingAfter.isNotEmpty) {
    throw FormatException(
      'Required CTR SDK libraries lost after filtering libraries.dart: '
      '${missingAfter.join(', ')}',
    );
  }
  return output;
}

/// Stages the subset of Dart SDK libraries required by `dartbrew analyze`
/// into `ctr-sdk-lib/` inside [bundle], recording each file's SHA-256 digest
/// in [shipped].
Future<void> stageCtrSdkLib({
  required Directory sourceSdk,
  required String dartVersion,
  required Directory bundle,
  required Map<String, String> shipped,
}) async {
  if (dartVersion.trim().isEmpty || dartVersion.contains(RegExp(r'[\r\n]'))) {
    throw FormatException(
      'Invalid dartVersion for ctr-sdk-lib/version: ${jsonEncode(dartVersion)}',
    );
  }

  final versionFile = File(p.join(bundle.path, 'ctr-sdk-lib', 'version'));
  await versionFile.parent.create(recursive: true);
  await versionFile.writeAsString('$dartVersion\n');
  shipped['ctr-sdk-lib/version'] = await fileDigest(versionFile);

  final sdkDir = p.join(sourceSdk.path, 'sdk');
  final libDir = p.join(sdkDir, 'lib');
  final internalDir = p.join(libDir, '_internal');
  for (final ancestor in [sdkDir, libDir, internalDir]) {
    _assertNotSymbolicLink(ancestor);
  }

  String? filteredLibrariesText;

  Future<void> stageDirectory(Directory sourceDir, String destPrefix) async {
    _assertNotSymbolicLink(sourceDir.path);
    if (!sourceDir.existsSync()) {
      throw FileSystemException(
        'Missing required SDK library directory',
        sourceDir.path,
      );
    }
    final entities = sourceDir.listSync(recursive: true, followLinks: false)
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final entity in entities) {
      final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw FormatException(
          'Refusing symbolic link while staging ctr-sdk-lib: ${entity.path}',
        );
      }
      if (type != FileSystemEntityType.file) continue;
      final extension = p.extension(entity.path).toLowerCase();
      if (!_ctrSdkLibAllowedExtensions.contains(extension)) continue;
      final rel = p
          .split(p.relative(entity.path, from: sourceDir.path))
          .join('/');
      final asset = '$destPrefix/$rel';
      final destination = File(p.joinAll([bundle.path, ...asset.split('/')]));
      await destination.parent.create(recursive: true);
      if (asset == _ctrSdkLibrariesAsset) {
        final filtered = filterCtrSdkLibrariesDart(
          await File(entity.path).readAsString(),
        );
        await destination.writeAsString(filtered);
        filteredLibrariesText = filtered;
      } else {
        await File(entity.path).copy(destination.path);
      }
      shipped[asset] = await fileDigest(destination);
    }
  }

  for (final subdir in _ctrSdkLibSubdirs) {
    await stageDirectory(
      Directory(p.join(libDir, subdir)),
      'ctr-sdk-lib/lib/$subdir',
    );
  }
  for (final name in _ctrSdkLibInternalFiles) {
    final sourcePath = p.join(internalDir, name);
    _assertNotSymbolicLink(sourcePath);
    final type = FileSystemEntity.typeSync(sourcePath, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Missing required SDK _internal file',
        sourcePath,
      );
    }
    final asset = 'ctr-sdk-lib/lib/_internal/$name';
    final destination = File(p.joinAll([bundle.path, ...asset.split('/')]));
    await destination.parent.create(recursive: true);
    await File(sourcePath).copy(destination.path);
    shipped[asset] = await fileDigest(destination);
  }
  for (final rel in _ctrSdkLibExtraFiles) {
    final parts = rel.split('/');
    var current = libDir;
    for (final segment in parts.take(parts.length - 1)) {
      current = p.join(current, segment);
      _assertNotSymbolicLink(current);
    }
    final sourcePath = p.join(current, parts.last);
    _assertNotSymbolicLink(sourcePath);
    final type = FileSystemEntity.typeSync(sourcePath, followLinks: false);
    if (type != FileSystemEntityType.file) {
      throw FileSystemException(
        'Missing required SDK library file',
        sourcePath,
      );
    }
    final asset = 'ctr-sdk-lib/lib/$rel';
    final destination = File(p.joinAll([bundle.path, ...asset.split('/')]));
    await destination.parent.create(recursive: true);
    await File(sourcePath).copy(destination.path);
    shipped[asset] = await fileDigest(destination);
  }
  for (final subdir in _ctrSdkLibInternalSubdirs) {
    await stageDirectory(
      Directory(p.join(internalDir, subdir)),
      'ctr-sdk-lib/lib/_internal/$subdir',
    );
  }
  final filtered = filteredLibrariesText;
  if (filtered == null) {
    throw const FormatException(
      'Missing sdk/lib/_internal/sdk_library_metadata/lib/libraries.dart',
    );
  }
  for (final entry in _parseLibrariesMap(filtered).entries) {
    final libraryPath = _extractLibraryInfoPath(entry.key, entry.text);
    final expectedAsset = 'ctr-sdk-lib/lib/$libraryPath';
    if (!shipped.containsKey(expectedAsset)) {
      throw FormatException(
        'Retained CTR SDK library "${entry.key}" references missing backing '
        'file "$expectedAsset"',
      );
    }
  }
}

final _libraryInfoCtorPattern = RegExp(r'(?:const\s+)?LibraryInfo\s*\(');

String _extractLibraryInfoPath(String libraryKey, String entryText) {
  final colon = entryText.indexOf(':');
  if (colon < 0) {
    throw FormatException(
      'Malformed LibraryInfo entry for "$libraryKey" in libraries.dart',
    );
  }
  var i = _skipTrivia(entryText, colon + 1);
  final match = _libraryInfoCtorPattern.matchAsPrefix(entryText, i);
  if (match == null) {
    throw FormatException(
      'Expected LibraryInfo constructor for "$libraryKey" in libraries.dart',
    );
  }
  i = _skipTrivia(entryText, match.end);
  final isRaw = _isRawStringPrefix(entryText, i);
  if (isRaw) i++;
  final end = _scanStringLiteral(entryText, i, precedingIsRaw: isRaw);
  if (end == null) {
    throw FormatException(
      'Expected string library path for "$libraryKey" in libraries.dart',
    );
  }
  final path = _decodeStringLiteral(entryText.substring(i, end));
  if (path.isEmpty) {
    throw FormatException(
      'Empty library path for "$libraryKey" in libraries.dart',
    );
  }
  return path;
}

void _assertNotSymbolicLink(String path) {
  if (FileSystemEntity.typeSync(path, followLinks: false) ==
      FileSystemEntityType.link) {
    throw FormatException(
      'Refusing symbolic link while staging ctr-sdk-lib: $path',
    );
  }
}

final _librariesHeaderPattern = RegExp(
  r'const\s+Map<String,\s*LibraryInfo>\s+libraries\s*=\s*(?:const\s*)?\{',
);

({int openBrace, int closeBrace, List<({String key, String text})> entries})
_parseLibrariesMap(String source) {
  final openBrace = _findLibrariesOpenBrace(source);
  final entries = <({String key, String text})>[];
  final seen = <String>{};
  var i = openBrace + 1;

  while (true) {
    i = _skipTrivia(source, i);
    if (i >= source.length) {
      throw const FormatException(
        'Unterminated libraries map in libraries.dart',
      );
    }
    if (source[i] == '}') {
      return (openBrace: openBrace, closeBrace: i, entries: entries);
    }
    final entryStart = i;
    final keyEnd = _scanStringLiteral(source, i, precedingIsRaw: false);
    if (keyEnd == null) {
      throw FormatException(
        'Expected string library key in libraries.dart at offset $i',
      );
    }
    final key = _decodeStringLiteral(source.substring(i, keyEnd));
    if (!seen.add(key)) {
      throw FormatException('Duplicate library key "$key" in libraries.dart');
    }
    i = _skipTrivia(source, keyEnd);
    if (i >= source.length || source[i] != ':') {
      throw FormatException(
        'Expected ":" after library key "$key" in libraries.dart',
      );
    }
    i += 1;

    var parenDepth = 0;
    var bracketDepth = 0;
    var braceDepth = 0;
    int? entryEnd;
    while (i < source.length) {
      i = _skipTrivia(source, i);
      if (i >= source.length) break;
      final ch = source[i];
      if (ch == '"' || ch == "'") {
        final isRaw = _isRawStringPrefix(source, i);
        final end = _scanStringLiteral(source, i, precedingIsRaw: isRaw);
        if (end == null) {
          throw FormatException(
            'Unterminated string literal inside "$key" in libraries.dart',
          );
        }
        i = end;
        continue;
      }
      if (ch == '(') {
        parenDepth++;
        i++;
      } else if (ch == ')') {
        parenDepth--;
        i++;
      } else if (ch == '[') {
        bracketDepth++;
        i++;
      } else if (ch == ']') {
        bracketDepth--;
        i++;
      } else if (ch == '{') {
        braceDepth++;
        i++;
      } else if (ch == '}') {
        if (parenDepth == 0 && bracketDepth == 0 && braceDepth == 0) {
          entryEnd = i;
          break;
        }
        braceDepth--;
        i++;
      } else if (ch == ',' &&
          parenDepth == 0 &&
          bracketDepth == 0 &&
          braceDepth == 0) {
        entryEnd = i;
        i++;
        break;
      } else {
        i++;
      }
    }
    if (entryEnd == null) {
      throw FormatException('Unterminated entry "$key" in libraries.dart');
    }
    final text = source.substring(entryStart, entryEnd).trimRight();
    entries.add((key: key, text: text));
  }
}

int _findLibrariesOpenBrace(String source) {
  var i = 0;
  while (i < source.length) {
    i = _skipTrivia(source, i);
    if (i >= source.length) break;
    final ch = source[i];
    if (ch == '"' || ch == "'") {
      final isRaw = _isRawStringPrefix(source, i);
      final end = _scanStringLiteral(source, i, precedingIsRaw: isRaw);
      if (end == null) {
        throw const FormatException(
          'Unterminated string literal in libraries.dart',
        );
      }
      i = end;
      continue;
    }
    if (ch == 'c' && source.startsWith('const', i)) {
      final match = _librariesHeaderPattern.matchAsPrefix(source, i);
      if (match != null) return match.end - 1;
    }
    i++;
  }
  throw const FormatException(
    'Could not locate "const Map<String, LibraryInfo> libraries" map in '
    'libraries.dart',
  );
}

int _skipTrivia(String source, int start) {
  var i = start;
  while (i < source.length) {
    final code = source.codeUnitAt(i);
    if (code == 0x20 || code == 0x09 || code == 0x0A || code == 0x0D) {
      i++;
      continue;
    }
    if (code == 0x2F && i + 1 < source.length) {
      final next = source.codeUnitAt(i + 1);
      if (next == 0x2F) {
        i += 2;
        while (i < source.length && source.codeUnitAt(i) != 0x0A) {
          i++;
        }
        continue;
      }
      if (next == 0x2A) {
        i += 2;
        var depth = 1;
        while (i < source.length && depth > 0) {
          if (i + 1 < source.length &&
              source.codeUnitAt(i) == 0x2F &&
              source.codeUnitAt(i + 1) == 0x2A) {
            depth++;
            i += 2;
          } else if (i + 1 < source.length &&
              source.codeUnitAt(i) == 0x2A &&
              source.codeUnitAt(i + 1) == 0x2F) {
            depth--;
            i += 2;
          } else {
            i++;
          }
        }
        if (depth != 0) {
          throw const FormatException(
            'Unterminated block comment in libraries.dart',
          );
        }
        continue;
      }
    }
    break;
  }
  return i;
}

bool _isRawStringPrefix(String source, int quoteIndex) {
  if (quoteIndex <= 0 || source[quoteIndex - 1] != 'r') return false;
  if (quoteIndex == 1) return true;
  final prev = source.codeUnitAt(quoteIndex - 2);
  final isIdent =
      (prev >= 0x30 && prev <= 0x39) ||
      (prev >= 0x41 && prev <= 0x5A) ||
      (prev >= 0x61 && prev <= 0x7A) ||
      prev == 0x5F ||
      prev == 0x24;
  return !isIdent;
}

int? _scanStringLiteral(
  String source,
  int start, {
  required bool precedingIsRaw,
}) {
  final quote = source[start];
  if (quote != '"' && quote != "'") return null;
  final triple = quote * 3;
  final isTriple = source.startsWith(triple, start);
  final delimiter = isTriple ? triple : quote;
  var i = start + delimiter.length;
  while (i < source.length) {
    if (!precedingIsRaw && source[i] == r'\') {
      i += 2;
      continue;
    }
    if (source.startsWith(delimiter, i)) return i + delimiter.length;
    i++;
  }
  return null;
}

String _decodeStringLiteral(String literal) {
  final quote = literal[0];
  final delimiterLen = literal.startsWith(quote * 3) ? 3 : 1;
  return literal.substring(delimiterLen, literal.length - delimiterLen);
}

/// Arguments passed to `compile_platform.dart` so `platform.dill` records
/// portable `org-dartlang-sdk://` URIs instead of builder-host paths.
List<String> platformCompileArguments({
  required String sourcePath,
  required String platformPath,
  required String outlinePath,
}) => [
  p.join(sourcePath, 'pkg/front_end/tool/compile_platform.dart'),
  '--target=vm',
  '-Ddart.vm.product=false',
  '-Ddart.isVM=true',
  '--single-root-scheme=org-dartlang-sdk',
  '--single-root-base=$sourcePath',
  'dart:core,dart:io,dart:_ctr',
  'org-dartlang-sdk:///sdk/lib/_internal/ctr/platform.json',
  p.join(
    sourcePath,
    'tools/sdks/dart-sdk/lib/_internal/vm_platform_strong.dill',
  ),
  platformPath,
  outlinePath,
];

/// Collects the source and header closure from both configured target graphs.
/// The returned document is the runtime record; probe data is producer-only.
Future<Map<String, Object?>> buildRuntime({
  required Directory repository,
  required Directory source,
  required Directory buildRoot,
  required Directory output,
  required File genSnapshot,
  int jobs = 3,
}) async {
  if (FileSystemEntity.typeSync(output.path) != FileSystemEntityType.notFound) {
    throw FileSystemException('Output already exists', output.path);
  }
  if (jobs < 1) throw ArgumentError.value(jobs, 'jobs', 'must be positive');
  final manifestFile = File(
    p.join(repository.path, 'toolchain', 'versions.json'),
  );
  final manifest =
      jsonDecode(manifestFile.readAsStringSync()) as Map<String, Object?>;
  final profile = TargetProfile.load(
    File(p.join(repository.path, 'toolchain', 'target-ctr.json')),
  );
  final install = await DevkitPro.discover(
    environment: {
      'DEVKITPRO': p.dirname(profile.libctru),
      'DEVKITARM': p.dirname(p.dirname(profile.compilerPrefix)),
    },
  );
  final versions = (
    gcc: (await _output(install.tool('gcc'), ['-dumpfullversion'])).trim(),
    devkitArm: install.versions.devkitARM,
    libctru: install.versions.libctru,
  );
  final mismatches = toolchainMismatches(
    pinned: pinnedToolchain(manifest),
    installed: versions,
  );
  if (mismatches.isNotEmpty) throw SdkBuildFailure(mismatches.join('; '));
  final sourcePath = source.resolveSymbolicLinksSync();
  return _RuntimeBuilder(
    repository: repository,
    sourcePath: sourcePath,
    manifestFile: manifestFile,
    manifest: manifest,
    profile: profile,
    install: install,
    devkitArmVersion: versions.devkitArm,
    libctruVersion: versions.libctru,
    buildRoot: buildRoot,
    output: output,
    genSnapshot: genSnapshot,
    jobs: jobs,
  ).run();
}

final class _RuntimeBuilder {
  final Directory repository;
  final String sourcePath;
  final File manifestFile;
  final Map<String, Object?> manifest;
  final TargetProfile profile;
  final DevkitPro install;
  final String devkitArmVersion;
  final String libctruVersion;
  final Directory buildRoot;
  final Directory output;
  final File genSnapshot;
  final int jobs;

  _RuntimeBuilder({
    required this.repository,
    required this.sourcePath,
    required this.manifestFile,
    required this.manifest,
    required this.profile,
    required this.install,
    required this.devkitArmVersion,
    required this.libctruVersion,
    required this.buildRoot,
    required this.output,
    required this.genSnapshot,
    required this.jobs,
  });

  Future<String> _verifiedHead() async {
    final verified = await _output('python3', [
      p.join(repository.path, 'toolchain/bootstrap.py'),
      'verify',
      '--source',
      sourcePath,
      '--manifest',
      manifestFile.absolute.path,
    ]);
    return (jsonDecode(
              const LineSplitter()
                  .convert(verified)
                  .lastWhere((l) => l.startsWith('{')),
            )
            as Map<String, Object?>)['head']!
        as String;
  }

  Future<Map<String, Object?>> run() async {
    final head = await _verifiedHead();
    output.parent.createSync(recursive: true);
    final work = await output.parent.createTemp('runtime-build-');
    final bundle = Directory(p.join(work.path, 'component'))..createSync();
    final run = StageRunner(work);
    try {
      final (:units, :modes, :files, :snapshotHash) = await _captureModes(head);
      final shipped = await _stageBundleFiles(bundle, files, units);
      final platform = await _buildPlatform(work, run);
      await _copyFile(bundle, platform, 'platform.dill', shipped);
      final record = {
        'schema': 1,
        'sdk_head': head,
        'snapshot_hash': snapshotHash,
        'platform': 'platform.dill',
        'devkitpro': {'devkitARM': devkitArmVersion, 'libctru': libctruVersion},
        'compile_plan': 'compile-plan.json',
        'native_src': 'native-src',
        'modes': modes,
        'link_template': ctrLinkTemplate,
        'files': shipped,
      };
      File(
        p.join(bundle.path, 'runtime.json'),
      ).writeAsStringSync(jsonEncode(record));
      await _buildAndVerifyProbe(work, bundle, shipped, modes, platform, run);
      if (await _verifiedHead() != head) {
        throw const FormatException(
          'Source identity changed while producing runtime',
        );
      }
      await bundle.rename(output.path);
      await work.delete(recursive: true);
      return record;
    } catch (_) {
      stderr.writeln('Failed runtime build retained at ${work.path}');
      rethrow;
    }
  }

  Future<
    ({
      Map<String, List<Map<String, Object>>> units,
      Map<String, Map<String, String>> modes,
      Map<String, File> files,
      String snapshotHash,
    })
  >
  _captureModes(String head) async {
    final units = <String, List<Map<String, Object>>>{};
    final modes = <String, Map<String, String>>{};
    final files = <String, File>{};
    final snapshotHashes = <String>{};
    for (final mode in BuildMode.values) {
      final identity = BuildIdentity.of(
        manifest: manifest,
        profile: profile,
        component: SdkComponent.target,
        mode: mode,
      );
      final build = p.join(
        buildRoot.path,
        'target-${mode.name}-${identity.cacheKey.substring(0, 16)}',
      );
      final existing = File(p.join(build, 'compatibility.json'));
      if (!existing.existsSync() ||
          jsonEncode(jsonDecode(existing.readAsStringSync())) !=
              jsonEncode(identity.toJson())) {
        throw SdkBuildFailure(
          'Build current ${mode.name} target with build_sdk before producing the runtime: $build',
        );
      }
      final version = generatedIdentity(
        File(p.join(build, 'gen/runtime/version.cc')).readAsStringSync(),
        head,
      );
      snapshotHashes.add(version['snapshot_hash']!);
      modes[mode.name] = {'compatibility': identity.cacheKey};
      final captured = await captureCompilePlan(
        sourcePath: sourcePath,
        build: build,
        mode: mode,
        profile: profile,
        repository: repository,
        run: _output,
      );
      units[mode.name] = captured.units;
      files.addAll(captured.files);
    }
    if (snapshotHashes.length != 1) {
      throw const FormatException(
        'Runtime snapshot hashes differ between modes',
      );
    }
    return (
      units: units,
      modes: modes,
      files: files,
      snapshotHash: snapshotHashes.single,
    );
  }

  Future<Map<String, String>> _stageBundleFiles(
    Directory bundle,
    Map<String, File> files,
    Map<String, List<Map<String, Object>>> units,
  ) async {
    final shipped = <String, String>{};
    final localSqlite = Platform.environment['DARTBREW_SQLITE3_SOURCE'];
    final sqlite = await sqliteAmalgamation(
      localSource: localSqlite == null ? null : File(localSqlite),
    );
    final amalgamation = File(
      p.join(bundle.path, ctrBundledSqlite3SourceAsset),
    );
    await amalgamation.parent.create(recursive: true);
    await amalgamation.writeAsBytes(sqlite);
    shipped[ctrBundledSqlite3SourceAsset] = sqliteSourceSha256;
    await _copyFile(
      bundle,
      File(p.join(repository.path, 'release/licenses/sqlite3.LICENSE')),
      'source-notices/sqlite3.LICENSE',
      shipped,
    );
    final licenses = <String>{};
    for (final name in files.keys.toList()..sort()) {
      await _copyFile(bundle, files[name]!, 'native-src/$name', shipped);
      final segments = p.split(name);
      if (segments.length > 3 &&
          segments[0] == 'sdk' &&
          segments[1] == 'third_party') {
        licenses.add(segments[2]);
      }
    }
    for (final name in licenses.toList()..sort()) {
      final direct = File(p.join(sourcePath, 'third_party', name, 'LICENSE'));
      final nested = File(
        p.join(sourcePath, 'third_party', name, 'src', 'LICENSE'),
      );
      await _copyFile(
        bundle,
        direct.existsSync() ? direct : nested,
        'source-notices/$name.LICENSE',
        shipped,
      );
    }
    await _copyFile(
      bundle,
      File(p.join(repository.path, 'release/licenses/ca-certificates.LICENSE')),
      'source-notices/mozilla-root-certificates.LICENSE',
      shipped,
    );
    await _copyFile(
      bundle,
      File(p.join(sourcePath, 'LICENSE')),
      'source-notices/dart.LICENSE',
      shipped,
    );
    await _copyFile(
      bundle,
      File(p.join(repository.path, 'LICENSE')),
      'source-notices/dartbrew.LICENSE',
      shipped,
    );
    await stageCtrSdkLib(
      sourceSdk: Directory(sourcePath),
      dartVersion:
          (manifest['dart']! as Map<String, Object?>)['version']! as String,
      bundle: bundle,
      shipped: shipped,
    );
    final compilePlan = File(p.join(bundle.path, 'compile-plan.json'));
    compilePlan.writeAsStringSync(
      jsonEncode({
        'schema': 1,
        'cflags': profile.cflags,
        'soft_math_source': 'toolchain/soft_math_bridge.cc',
        'modes': units,
      }),
    );
    shipped['compile-plan.json'] = await fileDigest(compilePlan);
    return shipped;
  }

  Future<File> _buildPlatform(Directory work, StageRunner run) async {
    final dart = p.join(sourcePath, 'tools/sdks/dart-sdk/bin/dart');
    final packages =
        '--packages=${p.join(sourcePath, '.dart_tool/package_config.json')}';
    // The front end writes a host-specific dependency sidecar beside its output.
    final platform = File(p.join(work.path, 'platform.dill'));
    await run.call(
      dart,
      platformCompileArguments(
        sourcePath: sourcePath,
        platformPath: platform.path,
        outlinePath: p.join(work.path, 'outline.dill'),
      ),
      'platform',
    );
    await run.call(dart, [
      packages,
      p.join(repository.path, 'runtime/ctr/test/check_retention.dart'),
      platform.path,
    ], 'retention');
    return platform;
  }

  Future<void> _buildAndVerifyProbe(
    Directory work,
    Directory bundle,
    Map<String, String> shipped,
    Map<String, Map<String, String>> modes,
    File platform,
    StageRunner run,
  ) async {
    final dart = p.join(sourcePath, 'tools/sdks/dart-sdk/bin/dart');
    final packages =
        '--packages=${p.join(sourcePath, '.dart_tool/package_config.json')}';
    final tools = p.join(repository.path, 'toolchain');
    final probe = File(p.join(work.path, 'probe.dill'));
    final assembly = File(p.join(work.path, 'reference.S'));
    await run.call(dart, [
      packages,
      p.join(tools, 'native_kernel.dart'),
      '--aot',
      '--platform=${platform.path}',
      '--output=${probe.path}',
      p.join(repository.path, 'test/programs/hello.dart'),
    ], 'probe-kernel');
    await run.call(genSnapshot.path, [
      '--snapshot_kind=app-aot-assembly',
      '--assembly=${assembly.path}',
      probe.path,
    ], 'probe-snapshot');
    final proof = await _proveBundle(
      work: work,
      repository: repository,
      bundle: bundle,
      shipped: shipped,
      modes: modes,
      install: install,
      run: run,
      assembly: assembly,
      jobs: jobs,
      cflags: profile.cflags,
    );
    await probe.copy(p.join(bundle.path, 'probe.dill'));
    File(p.join(bundle.path, 'probe.json')).writeAsStringSync(
      jsonEncode({
        'kernel': 'probe.dill',
        'kernel_sha256': await fileDigest(probe),
        'assembly_sha256': await fileDigest(assembly),
        'reference_precompiler_sha256': await fileDigest(genSnapshot),
        'native_build': proof,
      }),
    );
  }

  Future<void> _copyFile(
    Directory bundle,
    File file,
    String relative,
    Map<String, String> shipped,
  ) async {
    final destination = File(p.join(bundle.path, relative));
    await destination.parent.create(recursive: true);
    await file.copy(destination.path);
    shipped[relative] = await fileDigest(destination);
  }
}

Future<Map<String, Object>> _proveBundle({
  required Directory work,
  required Directory repository,
  required Directory bundle,
  required Map<String, String> shipped,
  required Map<String, Map<String, String>> modes,
  required DevkitPro install,
  required StageRunner run,
  required File assembly,
  required int jobs,
  required List<String> cflags,
}) async {
  final manifestHash = await fileDigest(
    File(p.join(bundle.path, 'runtime.json')),
  );
  final native = NativeBuild.fromRuntime(
    files: shipped.keys,
    nativeSrc: 'native-src',
    compilePlan: 'compile-plan.json',
    cacheDirectory: Directory(p.join(work.path, 'proof-cache')),
    devkitPro: install,
    qualified: install.versions,
    maxJobs: jobs,
    asset: (name) {
      final expected = shipped[name];
      if (expected == null) {
        throw FormatException('Unsealed runtime member: $name');
      }
      final file = File(p.join(bundle.path, name));
      if (!p.isWithin(bundle.path, file.resolveSymbolicLinksSync()) ||
          sha256.convert(file.readAsBytesSync()).toString() != expected) {
        throw FormatException('Runtime source digest or path mismatch: $name');
      }
      return file.path;
    },
  );
  final stub = File(p.join(work.path, 'main.cc'))
    ..writeAsStringSync('int main() { return 0; }\n');
  final mainObject = p.setExtension(stub.path, '.o');
  await run.call(install.tool('g++'), [
    ...cflags,
    '-c',
    stub.path,
    '-o',
    mainObject,
  ], 'compile-link-probe');
  final proof = <String, Object>{};
  for (final mode in BuildMode.values) {
    final built = await native.build(
      mode: mode.name,
      sdkManifestSha256: manifestHash,
    );
    await run.call('make', [
      '-C',
      p.join(repository.path, 'runtime/ctr'),
      'barrier-check',
      'RUNTIME=${built.runtimeArchive}',
      'OBJDUMP=${install.tool("objdump")}',
    ], 'barriers-${mode.name}');
    await run.call('make', [
      '-C',
      p.join(repository.path, 'runtime/ctr'),
      'io-barrier-check',
      'IO_ARCHIVE=${built.ioArchive}',
      'OBJDUMP=${install.tool("objdump")}',
    ], 'io-barriers-${mode.name}');
    // Force unreferenced I/O objects into the link to expose missing OS symbols.
    final ioLink = await ctrLinkArguments(
      ctrLinkTemplate
          .where(
            (arg) => !const {
              '--gc-sections',
              '{program}',
              '{payload}',
            }.contains(arg),
          )
          .toList(),
      outputs: {
        'soft_math': built.softMath,
        'runtime': built.runtimeArchive,
        'io': built.ioArchive,
        'elf': p.join(work.path, 'io-${mode.name}.elf'),
        'map': p.join(work.path, 'io-${mode.name}.map'),
      },
      launcher: [mainObject],
      targetFile: install.targetFile,
    );
    await run.call(install.tool('ld'), [
      for (final arg in ioLink)
        if (arg == built.ioArchive) ...[
          '--whole-archive',
          arg,
          '--no-whole-archive',
        ] else
          arg,
    ], 'verify-io-${mode.name}');
    final modeProof = <String, Object>{
      'barrier_check': 'pass',
      'io_barrier_check': 'pass',
      'runtime_archive_sha256': await fileDigest(File(built.runtimeArchive)),
      'io_archive_sha256': await fileDigest(File(built.ioArchive)),
      'whole_io_link_sha256': await fileDigest(
        File(p.join(work.path, 'io-${mode.name}.elf')),
      ),
    };
    proof[mode.name] = modeProof;
    if (mode == BuildMode.jit) continue;
    final program = File(p.join(work.path, 'program.S'))
      ..writeAsStringSync(
        programAssembly(
          'aot',
          'hello',
          modes['aot']!['compatibility']!,
          manifestHash,
          0,
        ),
      );
    for (final src in [assembly, program]) {
      await run.call(install.tool('as'), [
        '-march=armv6k',
        '-mfpu=vfp',
        '-mfloat-abi=hard',
        src.path,
        '-o',
        p.setExtension(src.path, '.o'),
      ], 'assemble-${p.basenameWithoutExtension(src.path)}');
    }
    final args = await ctrLinkArguments(
      ctrLinkTemplate,
      outputs: {
        'program': p.setExtension(program.path, '.o'),
        'payload': p.setExtension(assembly.path, '.o'),
        'soft_math': built.softMath,
        'io': built.ioArchive,
        'runtime': built.runtimeArchive,
        'elf': p.join(work.path, 'hello.elf'),
        'map': p.join(work.path, 'hello.map'),
      },
      launcher: built.launcherObjects,
      targetFile: install.targetFile,
    );
    await run.call(install.tool('ld'), args, 'link-hello');
    modeProof['hello_elf_sha256'] = await fileDigest(
      File(p.join(work.path, 'hello.elf')),
    );
  }
  return proof;
}

Future<String> _output(
  String executable,
  List<String> arguments, {
  String? cwd,
}) async {
  final result = await Process.run(
    executable,
    arguments,
    workingDirectory: cwd,
  );
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      arguments,
      result.stderr.toString(),
      result.exitCode,
    );
  }
  return result.stdout as String;
}
